import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import VideoToolbox

/// A decoded picture ready for display.
struct DecodedFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let telemetry: VideoTelemetry?
    /// `CACurrentMediaTime()` when the decoder emitted the frame.
    let decodedAt: CFTimeInterval

    var width: Int { CVPixelBufferGetWidth(pixelBuffer) }
    var height: Int { CVPixelBufferGetHeight(pixelBuffer) }
}

/// Hardware H.264 decoder: one Annex B access unit in, one `CVPixelBuffer` out.
///
/// - Every access unit with slices is submitted to VideoToolbox; compressed P-slices are never
///   skipped to "catch up". Back-pressure is handled after decode by the 1-slot `FrameMailbox`.
/// - Until a decodable IDR (with SPS/PPS) has been seen — at start, after `reset()`, or after any
///   decode error — non-IDR access units are dropped and `onNeedKeyframe` is invoked (rate limited).
/// - A changed SPS/PPS recreates both the format description and the decompression session. An
///   SPS and PPS delivered in different access units are staged until both are present.
/// - A decode error reported by the output callback invalidates the session, so the recovery IDR
///   decodes on a fresh one.
/// - Output from a superseded generation (after `reset()`, a parameter-set change, or an error)
///   is discarded, never deposited into the mailbox.
///
/// `decode` and `reset` must be called from one serial queue. The lock only guards state shared
/// with the VideoToolbox output callback, and is never held across a VideoToolbox call.
final class VideoDecoder: @unchecked Sendable {
    enum Outcome: Equatable, Sendable {
        case submitted
        /// The payload carried no slice NALs (e.g. parameter sets or SEI only).
        case noSlices
        case droppedAwaitingKeyframe
        case missingParameterSets
        case formatError(OSStatus)
        case decodeError(OSStatus)
        /// The payload violated the Annex B bounds (oversized prefix, too many NAL units).
        case parseError(AnnexBParser.ParseError)
    }

    struct Stats: Equatable, Sendable {
        var submitted: UInt64 = 0
        var decoded: UInt64 = 0
        var decodeErrors: UInt64 = 0
        var droppedAwaitingKeyframe: UInt64 = 0
        var sessionsCreated: UInt64 = 0
        var keyframeRequests: UInt64 = 0
    }

    let mailbox: FrameMailbox<DecodedFrame>
    /// Invoked (outside any lock, on an arbitrary thread) when the stream needs a new IDR.
    var onNeedKeyframe: (@Sendable () -> Void)?
    /// Invoked after each decoded frame is deposited into the mailbox.
    var onFrameDecoded: (@Sendable () -> Void)?

    /// NV12 output formats, in preference order. VideoToolbox picks the one matching the
    /// stream's VUI `video_full_range_flag` (`420v` limited range, `420f` full range), so
    /// full-range streams are not squeezed into limited range.
    static let pixelFormats: [OSType] = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    ]

    private let keyframeRequestInterval: CFTimeInterval
    private let now: @Sendable () -> CFTimeInterval
    private let lock = NSLock()

    // Guarded by `lock`.
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var sps: Data?
    private var pps: Data?
    /// Newest SPS/PPS seen, possibly in different access units, not yet applied.
    private var stagedSPS: Data?
    private var stagedPPS: Data?
    private var awaitingKeyframe = true
    private var lastKeyframeRequest: CFTimeInterval = -.infinity
    private var generation: UInt64 = 0
    private var frameIndex: Int64 = 0
    private var _stats = Stats()
    private var _dimensions: CMVideoDimensions?

    init(
        mailbox: FrameMailbox<DecodedFrame> = FrameMailbox(),
        keyframeRequestInterval: CFTimeInterval = 0.5,
        now: @escaping @Sendable () -> CFTimeInterval = { CACurrentMediaTime() }
    ) {
        self.mailbox = mailbox
        self.keyframeRequestInterval = keyframeRequestInterval
        self.now = now
    }

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    var stats: Stats {
        lock.lock(); defer { lock.unlock() }
        return _stats
    }

    var isAwaitingKeyframe: Bool {
        lock.lock(); defer { lock.unlock() }
        return awaitingKeyframe
    }

    /// Coded dimensions from the active SPS.
    var dimensions: CMVideoDimensions? {
        lock.lock(); defer { lock.unlock() }
        return _dimensions
    }

    /// Pixel buffer attributes requested from VideoToolbox: IOSurface-backed, Metal-compatible
    /// NV12, limited (`420v`) or full (`420f`) range as signalled by the stream.
    static var outputAttributes: [CFString: Any] {
        [
            kCVPixelBufferPixelFormatTypeKey: pixelFormats.map { NSNumber(value: $0) },
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
    }

    /// Drops the session and parameter sets; the next decodable frame must be an IDR with SPS/PPS.
    func reset() {
        lock.lock()
        let old = session
        session = nil
        formatDescription = nil
        sps = nil
        pps = nil
        stagedSPS = nil
        stagedPPS = nil
        _dimensions = nil
        awaitingKeyframe = true
        lastKeyframeRequest = -.infinity
        generation &+= 1
        lock.unlock()
        if let old { VTDecompressionSessionInvalidate(old) }
        mailbox.clear()
    }

    @discardableResult
    func decode(_ payload: Data) -> Outcome {
        let au: H264AccessUnit
        do {
            au = try AnnexBParser.accessUnit(payload)
        } catch {
            lock.lock()
            _stats.decodeErrors += 1
            awaitingKeyframe = true
            let request = shouldRequestKeyframeLocked()
            lock.unlock()
            if request { onNeedKeyframe?() }
            return .parseError(error)
        }
        return decode(au)
    }

    @discardableResult
    func decode(_ au: H264AccessUnit) -> Outcome {
        lock.lock()
        // 1. Parameter sets: stage them (an SPS may arrive before its PPS), then (re)build the
        //    format description once both are known and either changed.
        if let s = au.sps { stagedSPS = s }
        if let p = au.pps { stagedPPS = p }
        if let newSPS = stagedSPS ?? sps, let newPPS = stagedPPS ?? pps, newSPS != sps || newPPS != pps {
            stagedSPS = nil
            stagedPPS = nil
            let stale = session
            session = nil
            generation &+= 1
            switch Self.makeFormatDescription(sps: newSPS, pps: newPPS) {
            case .success(let fd):
                formatDescription = fd
                sps = newSPS
                pps = newPPS
                _dimensions = CMVideoFormatDescriptionGetDimensions(fd)
                // Inter frames cannot reference pictures decoded under the previous parameter sets.
                awaitingKeyframe = true
                lock.unlock()
                if let stale { VTDecompressionSessionInvalidate(stale) }
                lock.lock()
            case .failure(let status):
                formatDescription = nil
                sps = nil
                pps = nil
                _dimensions = nil
                awaitingKeyframe = true
                let request = shouldRequestKeyframeLocked()
                lock.unlock()
                if let stale { VTDecompressionSessionInvalidate(stale) }
                if request { onNeedKeyframe?() }
                return .formatError(status.status)
            }
        }

        guard au.hasSlices else {
            lock.unlock()
            return .noSlices
        }

        // 2. Recovery: wait for a self-contained IDR.
        if awaitingKeyframe && !au.isIDR {
            _stats.droppedAwaitingKeyframe += 1
            let request = shouldRequestKeyframeLocked()
            lock.unlock()
            if request { onNeedKeyframe?() }
            return .droppedAwaitingKeyframe
        }
        guard let fd = formatDescription else {
            awaitingKeyframe = true
            _stats.droppedAwaitingKeyframe += 1
            let request = shouldRequestKeyframeLocked()
            lock.unlock()
            if request { onNeedKeyframe?() }
            return .missingParameterSets
        }

        // 3. Session. Created outside the lock (VTDecompressionSessionCreate may block on XPC);
        //    the output callback can only invalidate a session, never install one, so the
        //    format description is re-checked before the new session is stored.
        var activeSession = session
        if activeSession == nil {
            lock.unlock()
            let created = Self.makeSession(formatDescription: fd)
            lock.lock()
            switch created {
            case .success(let s):
                guard formatDescription === fd, session == nil else {
                    // Only reachable if `decode`/`reset` broke the single-queue contract.
                    awaitingKeyframe = true
                    lock.unlock()
                    VTDecompressionSessionInvalidate(s)
                    return .missingParameterSets
                }
                session = s
                activeSession = s
                _stats.sessionsCreated += 1
            case .failure(let status):
                awaitingKeyframe = true
                let request = shouldRequestKeyframeLocked()
                lock.unlock()
                if request { onNeedKeyframe?() }
                return .formatError(status.status)
            }
            // A callback error may have demanded a keyframe while the lock was released.
            if awaitingKeyframe && !au.isIDR {
                _stats.droppedAwaitingKeyframe += 1
                let request = shouldRequestKeyframeLocked()
                lock.unlock()
                if request { onNeedKeyframe?() }
                return .droppedAwaitingKeyframe
            }
        }
        if au.isIDR { awaitingKeyframe = false }
        let gen = generation
        frameIndex += 1
        let pts = CMTime(value: frameIndex, timescale: 60)
        _stats.submitted += 1
        lock.unlock()

        // 4. Sample buffer (AVCC, one access unit) and decode.
        guard let sample = Self.makeSampleBuffer(avcc: au.avccSample, formatDescription: fd, pts: pts) else {
            return fail(status: kVTParameterErr, generation: gen, invalidateSession: false)
        }
        let telemetry = au.telemetry
        let status = VTDecompressionSessionDecodeFrame(
            activeSession!,
            sampleBuffer: sample,
            flags: [._1xRealTimePlayback],
            infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _ in
            self?.handleOutput(status: status, imageBuffer: imageBuffer, telemetry: telemetry, generation: gen)
        }
        if status != noErr {
            // e.g. kVTInvalidSessionErr after the app was suspended: rebuild on the next IDR.
            return fail(status: status, generation: gen, invalidateSession: true)
        }
        return .submitted
    }

    private func fail(status: OSStatus, generation gen: UInt64, invalidateSession: Bool) -> Outcome {
        lock.lock()
        _stats.decodeErrors += 1
        awaitingKeyframe = true
        var stale: VTDecompressionSession?
        if invalidateSession, gen == generation {
            stale = session
            session = nil
            generation &+= 1
        }
        let request = shouldRequestKeyframeLocked()
        lock.unlock()
        if let stale { VTDecompressionSessionInvalidate(stale) }
        if request { onNeedKeyframe?() }
        return .decodeError(status)
    }

    /// Current output generation (tests and diagnostics).
    var currentGeneration: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return generation
    }

    /// VideoToolbox output callback (internal for tests).
    func handleOutput(status: OSStatus, imageBuffer: CVImageBuffer?, telemetry: VideoTelemetry?, generation gen: UInt64) {
        if status != noErr {
            lock.lock()
            guard gen == generation else { lock.unlock(); return }
            _stats.decodeErrors += 1
            awaitingKeyframe = true
            // The session may be wedged: drop it so the recovery IDR builds a fresh one, and
            // retire this generation so its remaining output is ignored.
            let stale = session
            session = nil
            generation &+= 1
            let request = shouldRequestKeyframeLocked()
            lock.unlock()
            if let stale {
                // Never invalidate a session from inside its own output callback.
                let box = SessionBox(stale)
                DispatchQueue.global(qos: .userInitiated).async { VTDecompressionSessionInvalidate(box.session) }
            }
            if request { onNeedKeyframe?() }
            return
        }
        guard let imageBuffer else { return }
        lock.lock()
        // Output decoded under a superseded generation (reset, new parameter sets, error) must
        // not reach the display. Depositing under the lock keeps `reset()` (which bumps the
        // generation before clearing the mailbox) from interleaving with a stale deposit.
        guard gen == generation else { lock.unlock(); return }
        _stats.decoded += 1
        mailbox.deposit(DecodedFrame(pixelBuffer: imageBuffer, telemetry: telemetry, decodedAt: now()))
        lock.unlock()
        onFrameDecoded?()
    }

    private func shouldRequestKeyframeLocked() -> Bool {
        let t = now()
        guard t - lastKeyframeRequest >= keyframeRequestInterval else { return false }
        lastKeyframeRequest = t
        _stats.keyframeRequests += 1
        return true
    }

    // MARK: CoreMedia / VideoToolbox plumbing

    static func makeFormatDescription(sps: Data, pps: Data) -> Result<CMVideoFormatDescription, OSStatusError> {
        var fd: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { (s: UnsafeRawBufferPointer) -> OSStatus in
            pps.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> OSStatus in
                guard let sp = s.bindMemory(to: UInt8.self).baseAddress,
                      let pp = p.bindMemory(to: UInt8.self).baseAddress
                else { return kCMFormatDescriptionError_InvalidParameter }
                let pointers = [sp, pp]
                let sizes = [s.count, p.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: Int32(AVCC.lengthSize),
                    formatDescriptionOut: &fd
                )
            }
        }
        guard status == noErr, let fd else { return .failure(OSStatusError(status: status == noErr ? kCMFormatDescriptionError_InvalidParameter : status)) }
        return .success(fd)
    }

    static func makeSession(formatDescription fd: CMVideoFormatDescription) -> Result<VTDecompressionSession, OSStatusError> {
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: fd,
            decoderSpecification: nil,
            imageBufferAttributes: outputAttributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        guard status == noErr, let session else { return .failure(OSStatusError(status: status)) }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        return .success(session)
    }

    static func makeSampleBuffer(avcc: Data, formatDescription fd: CMVideoFormatDescription, pts: CMTime) -> CMSampleBuffer? {
        guard !avcc.isEmpty else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ) == noErr, let block else { return nil }
        let copied = avcc.withUnsafeBytes { raw -> OSStatus in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard copied == noErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var size = avcc.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: fd,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        ) == noErr else { return nil }
        return sample
    }
}

/// Moves a `VTDecompressionSession` to another queue for invalidation.
private final class SessionBox: @unchecked Sendable {
    let session: VTDecompressionSession
    init(_ session: VTDecompressionSession) { self.session = session }
}

struct OSStatusError: Error, Equatable, Sendable {
    let status: OSStatus
}
