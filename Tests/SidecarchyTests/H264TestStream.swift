import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import XCTest
@testable import Sidecarchy

/// Generates real H.264 Annex B access units in-process with VideoToolbox, shaped like the
/// sender's video payloads (WIRE-PROTOCOL.md §3): one access unit per payload, `SPS, PPS, IDR`
/// on keyframes, 4-byte start codes, optional `{"cap":…,"snd":…}` prefix.
struct H264TestStream {
    struct AccessUnit {
        let annexB: Data
        let isKeyframe: Bool
    }

    let width: Int
    let height: Int
    let units: [AccessUnit]
    let sps: Data
    let pps: Data

    /// Encodes `frameCount` frames (first is IDR, the rest P-frames unless `keyframeEvery` says otherwise).
    static func make(width: Int, height: Int, frameCount: Int, keyframeEvery: Int = 0, sourceFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) throws -> H264TestStream {
        var sessionOut: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &sessionOut
        )
        guard status == noErr, let session = sessionOut else {
            throw XCTSkip("VideoToolbox H.264 encoder unavailable (OSStatus \(status))")
        }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 1000 as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)

        let collector = SampleCollector()
        for i in 0..<frameCount {
            let pixelBuffer = try makeFrame(width: width, height: height, index: i, format: sourceFormat)
            let forceKey = i == 0 || (keyframeEvery > 0 && i % keyframeEvery == 0)
            let props = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
            let encodeStatus = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 60),
                duration: CMTime(value: 1, timescale: 60),
                frameProperties: props,
                infoFlagsOut: nil
            ) { status, _, sample in
                collector.append(status: status, sample: sample)
            }
            XCTAssertEqual(encodeStatus, noErr)
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        }
        let samples = collector.samples
        guard samples.count == frameCount else {
            throw XCTSkip("encoder produced \(samples.count)/\(frameCount) samples (status \(collector.lastError))")
        }

        var units: [AccessUnit] = []
        var sps = Data(), pps = Data()
        for sample in samples {
            let isKey = Self.isKeyframe(sample)
            var au = Data()
            if isKey, let fd = CMSampleBufferGetFormatDescription(sample) {
                let sets = try parameterSets(fd)
                sps = sets.sps
                pps = sets.pps
                au.append(contentsOf: [0, 0, 0, 1]); au.append(sps)
                au.append(contentsOf: [0, 0, 0, 1]); au.append(pps)
            }
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            XCTAssertEqual(CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer), kCMBlockBufferNoErr)
            let avcc = Data(bytes: try XCTUnwrap(pointer), count: length)
            for nal in try XCTUnwrap(AVCC.split(avcc)) {
                // The sender strips AUD/filler; VideoToolbox may emit SEI, which we keep.
                if nal.type == NALType.accessUnitDelimiter || nal.type == NALType.filler { continue }
                au.append(contentsOf: [0, 0, 0, 1])
                au.append(nal.bytes)
            }
            units.append(AccessUnit(annexB: au, isKeyframe: isKey))
        }
        return H264TestStream(width: width, height: height, units: units, sps: sps, pps: pps)
    }

    /// The payload as the sender puts it on the wire, optionally with a telemetry prefix.
    func payload(_ index: Int, telemetry: Bool = true) -> Data {
        guard telemetry else { return units[index].annexB }
        let prefix = Data(#"{"cap":\#(1000.0 + Double(index)),"snd":\#(1001.5 + Double(index))}"#.utf8)
        return prefix + units[index].annexB
    }

    private static func isKeyframe(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first
        else { return true }
        return !((first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
    }

    private static func parameterSets(_ fd: CMFormatDescription) throws -> (sps: Data, pps: Data) {
        func set(_ index: Int) throws -> Data {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fd, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            )
            XCTAssertEqual(status, noErr)
            return Data(bytes: try XCTUnwrap(pointer), count: size)
        }
        return (try set(0), try set(1))
    }

    /// NV12 test pattern: a moving luma gradient with neutral chroma.
    static func makeFrame(width: Int, height: Int, index: Int, format: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) throws -> CVPixelBuffer {
        let pb = try makeNV12(width: width, height: height, format: format)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        for row in 0..<height {
            for col in 0..<width {
                y[row * yStride + col] = UInt8(truncatingIfNeeded: 16 + ((col + row + index * 8) % 200))
            }
        }
        let c = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        for row in 0..<(height / 2) {
            for col in 0..<width { c[row * cStride + col] = 128 }
        }
        return pb
    }

    static func makeNV12(width: Int, height: Int, format: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) throws -> CVPixelBuffer {
        var out: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attrs as CFDictionary, &out)
        XCTAssertEqual(status, kCVReturnSuccess)
        return try XCTUnwrap(out)
    }
}

private final class SampleCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var _samples: [CMSampleBuffer] = []
    private var _lastError: OSStatus = noErr

    func append(status: OSStatus, sample: CMSampleBuffer?) {
        lock.lock(); defer { lock.unlock() }
        if status != noErr { _lastError = status }
        if let sample { _samples.append(sample) }
    }

    var samples: [CMSampleBuffer] { lock.lock(); defer { lock.unlock() }; return _samples }
    var lastError: OSStatus { lock.lock(); defer { lock.unlock() }; return _lastError }
}

/// Thread-safe counter for callbacks.
final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    func increment() { lock.lock(); _count += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
}

extension TestClient {
    /// Control frames of a given `type`, in order.
    func frames(ofType type: String) -> [ControlMessage] {
        frames.compactMap { ControlMessage(payload: $0) }.filter { $0.type == type }
    }

    /// Waits until a control frame of `type` has arrived (count ≥ `atLeast`).
    func waitForFrame(_ type: String, atLeast: Int = 1, timeout: TimeInterval = 5) -> ControlMessage? {
        _ = waitUntil(timeout: timeout) { self.frames(ofType: type).count >= atLeast }
        let matches = frames(ofType: type)
        return matches.count >= atLeast ? matches[atLeast - 1] : nil
    }
}
