import CoreVideo
import VideoToolbox
import XCTest
@testable import Sidecarchy

final class VideoDecoderTests: XCTestCase {
    private func makeDecoder(interval: CFTimeInterval = 0) -> (VideoDecoder, CallCounter) {
        let decoder = VideoDecoder(keyframeRequestInterval: interval)
        let kf = CallCounter()
        decoder.onNeedKeyframe = { kf.increment() }
        return (decoder, kf)
    }

    func testFormatDescriptionFromRealParameterSets() throws {
        let stream = try H264TestStream.make(width: 320, height: 240, frameCount: 1)
        guard case .success(let fd) = VideoDecoder.makeFormatDescription(sps: stream.sps, pps: stream.pps) else {
            return XCTFail("valid SPS/PPS must build a format description")
        }
        let dims = CMVideoFormatDescriptionGetDimensions(fd)
        XCTAssertEqual(dims.width, 320)
        XCTAssertEqual(dims.height, 240)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(fd), kCMVideoCodecType_H264)
    }

    func testDecodesRealIDRAndPFramesIntoMetalCompatibleBuffers() throws {
        let stream = try H264TestStream.make(width: 320, height: 240, frameCount: 6)
        XCTAssertTrue(stream.units[0].isKeyframe)
        XCTAssertFalse(stream.units[1].isKeyframe)
        let (decoder, kf) = makeDecoder()
        for i in stream.units.indices {
            XCTAssertEqual(decoder.decode(stream.payload(i)), .submitted, "AU \(i)")
        }
        XCTAssertTrue(waitUntil { decoder.stats.decoded == 6 }, "decoded \(decoder.stats)")
        XCTAssertEqual(kf.count, 0)
        XCTAssertEqual(decoder.stats.sessionsCreated, 1)
        XCTAssertEqual(decoder.stats.droppedAwaitingKeyframe, 0, "P-frames are never dropped before decode")
        XCTAssertEqual(decoder.dimensions?.width, 320)

        let frame = try XCTUnwrap(decoder.mailbox.take())
        XCTAssertEqual(frame.width, 320)
        XCTAssertEqual(frame.height, 240)
        XCTAssertEqual(frame.telemetry?.cap, 1005, "telemetry of the newest access unit travels with its picture")
        let pb = frame.pixelBuffer
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(pb), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(CVPixelBufferGetPlaneCount(pb), 2)
        XCTAssertNotNil(CVPixelBufferGetIOSurface(pb), "decoder output must be IOSurface-backed for zero-copy Metal")
        let c = decoder.mailbox.counters
        XCTAssertEqual(c.deposited, 6)
        XCTAssertEqual(c.dropped, 5, "undisplayed decoded frames are replaced, not queued")
    }

    func testPFrameBeforeIDRIsDroppedAndRequestsKeyframe() throws {
        let stream = try H264TestStream.make(width: 160, height: 96, frameCount: 3)
        let (decoder, kf) = makeDecoder()
        XCTAssertEqual(decoder.decode(stream.payload(1)), .droppedAwaitingKeyframe)
        XCTAssertEqual(kf.count, 1)
        XCTAssertTrue(decoder.isAwaitingKeyframe)
        XCTAssertEqual(decoder.stats.submitted, 0)
        // Recovery on the next IDR.
        XCTAssertEqual(decoder.decode(stream.payload(0)), .submitted)
        XCTAssertEqual(decoder.decode(stream.payload(1)), .submitted)
        XCTAssertFalse(decoder.isAwaitingKeyframe)
        XCTAssertTrue(waitUntil { decoder.stats.decoded == 2 })
    }

    func testIDRWithoutParameterSetsRequestsKeyframe() throws {
        let stream = try H264TestStream.make(width: 160, height: 96, frameCount: 1)
        let bareIDR = try AnnexBParser.accessUnit(stream.payload(0))
        let withoutParams = H264AccessUnit(telemetryPrefix: nil, sps: nil, pps: nil, sampleNALUs: bareIDR.sampleNALUs, allTypes: [5])
        let (decoder, kf) = makeDecoder()
        XCTAssertEqual(decoder.decode(withoutParams), .missingParameterSets)
        XCTAssertEqual(kf.count, 1)
        XCTAssertEqual(decoder.mailbox.counters.deposited, 0)
    }

    func testMalformedVectorKeyframeRequestsKeyframeThenRecovers() throws {
        // The shared vector's SPS/PPS are structurally truncated: decoding must fail closed and
        // ask for a keyframe instead of crashing or emitting a frame.
        let k = try XCTUnwrap(try Vectors.load().wire["video_keyframe"] as? [String: Any])
        let payload = try XCTUnwrap(Hex.decode(k["payload_hex"] as! String))
        let (decoder, kf) = makeDecoder()
        let outcome = decoder.decode(payload)
        switch outcome {
        case .formatError, .decodeError, .submitted: break
        default: XCTFail("unexpected outcome \(outcome)")
        }
        XCTAssertTrue(waitUntil { kf.count >= 1 }, "outcome \(outcome) must request a keyframe")
        XCTAssertTrue(decoder.isAwaitingKeyframe)
        XCTAssertEqual(decoder.stats.decoded, 0)

        let stream = try H264TestStream.make(width: 160, height: 96, frameCount: 2)
        XCTAssertEqual(decoder.decode(stream.payload(0)), .submitted)
        XCTAssertEqual(decoder.decode(stream.payload(1)), .submitted)
        XCTAssertTrue(waitUntil { decoder.stats.decoded == 2 })
    }

    func testMidStreamSPSChangeRecreatesSession() throws {
        let a = try H264TestStream.make(width: 320, height: 240, frameCount: 3)
        let b = try H264TestStream.make(width: 640, height: 352, frameCount: 3)
        XCTAssertNotEqual(a.sps, b.sps)
        let (decoder, kf) = makeDecoder()
        for i in a.units.indices { XCTAssertEqual(decoder.decode(a.payload(i)), .submitted) }
        XCTAssertTrue(waitUntil { decoder.stats.decoded == 3 })
        for i in b.units.indices { XCTAssertEqual(decoder.decode(b.payload(i)), .submitted) }
        XCTAssertTrue(waitUntil { decoder.stats.decoded == 6 })
        XCTAssertEqual(decoder.stats.sessionsCreated, 2)
        XCTAssertEqual(decoder.dimensions?.width, 640)
        XCTAssertEqual(decoder.dimensions?.height, 352)
        let frame = try XCTUnwrap(decoder.mailbox.take())
        XCTAssertEqual(frame.width, 640)
        XCTAssertEqual(kf.count, 0)
    }

    func testNewParameterSetsWithoutIDRDropInterFramesAndRequestKeyframe() throws {
        let a = try H264TestStream.make(width: 320, height: 240, frameCount: 3)
        let b = try H264TestStream.make(width: 640, height: 352, frameCount: 1)
        let (decoder, kf) = makeDecoder()
        XCTAssertEqual(decoder.decode(a.payload(0)), .submitted)
        XCTAssertEqual(decoder.decode(a.payload(1)), .submitted)
        let params = Data([0, 0, 0, 1]) + b.sps + Data([0, 0, 0, 1]) + b.pps
        XCTAssertEqual(decoder.decode(params), .noSlices)
        XCTAssertTrue(decoder.isAwaitingKeyframe)
        XCTAssertEqual(decoder.decode(a.payload(2)), .droppedAwaitingKeyframe)
        XCTAssertEqual(kf.count, 1)
        XCTAssertEqual(decoder.decode(b.payload(0)), .submitted)
        XCTAssertFalse(decoder.isAwaitingKeyframe)
    }

    func testRepeatedParameterSetsDoNotRecreateSession() throws {
        let stream = try H264TestStream.make(width: 160, height: 96, frameCount: 4, keyframeEvery: 2)
        let (decoder, _) = makeDecoder()
        for i in stream.units.indices { XCTAssertEqual(decoder.decode(stream.payload(i)), .submitted) }
        XCTAssertTrue(waitUntil { decoder.stats.decoded == 4 })
        XCTAssertEqual(decoder.stats.sessionsCreated, 1)
    }

    func testResetRequiresNewKeyframeAndRateLimitsRequests() throws {
        let stream = try H264TestStream.make(width: 160, height: 96, frameCount: 4)
        let (decoder, kf) = makeDecoder(interval: 60)
        XCTAssertEqual(decoder.decode(stream.payload(0)), .submitted)
        decoder.reset()
        XCTAssertTrue(decoder.isAwaitingKeyframe)
        XCTAssertNil(decoder.dimensions)
        for i in 1...3 { XCTAssertEqual(decoder.decode(stream.payload(i)), .droppedAwaitingKeyframe) }
        XCTAssertEqual(kf.count, 1, "keyframe requests are rate limited")
        XCTAssertEqual(decoder.stats.droppedAwaitingKeyframe, 3)
    }

    func testParameterSetOnlyPayloadHasNoSlices() throws {
        let stream = try H264TestStream.make(width: 160, height: 96, frameCount: 1)
        let params = Data([0, 0, 0, 1]) + stream.sps + Data([0, 0, 0, 1]) + stream.pps
        let (decoder, kf) = makeDecoder()
        XCTAssertEqual(decoder.decode(params), .noSlices)
        XCTAssertEqual(decoder.dimensions?.width, 160)
        XCTAssertEqual(kf.count, 0)
    }

    func testOutputAttributesRequestMetalCompatibleNV12() {
        let attrs = VideoDecoder.outputAttributes
        let formats = (attrs[kCVPixelBufferPixelFormatTypeKey] as? [NSNumber])?.map(\.uint32Value)
        XCTAssertEqual(formats, [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange],
                       "both limited (420v) and full (420f) range NV12 must be acceptable")
        XCTAssertEqual(attrs[kCVPixelBufferMetalCompatibilityKey] as? Bool, true)
        XCTAssertNotNil(attrs[kCVPixelBufferIOSurfacePropertiesKey])
    }

    // MARK: Generation checks, callback errors, staging, full range

    func testOutputFromSupersededGenerationIsNeverDeposited() throws {
        let (decoder, _) = makeDecoder()
        let gen = decoder.currentGeneration
        decoder.reset()
        XCTAssertNotEqual(decoder.currentGeneration, gen)
        let pb = try H264TestStream.makeNV12(width: 64, height: 64)
        decoder.handleOutput(status: noErr, imageBuffer: pb, telemetry: nil, generation: gen)
        XCTAssertTrue(decoder.mailbox.isEmpty, "a frame decoded before reset() must not reach the display")
        XCTAssertEqual(decoder.stats.decoded, 0)
        // The current generation still deposits.
        decoder.handleOutput(status: noErr, imageBuffer: pb, telemetry: nil, generation: decoder.currentGeneration)
        XCTAssertFalse(decoder.mailbox.isEmpty)
        XCTAssertEqual(decoder.stats.decoded, 1)
    }

    func testDecodeThenResetLeavesMailboxEmpty() throws {
        let stream = try H264TestStream.make(width: 160, height: 96, frameCount: 1)
        let (decoder, _) = makeDecoder()
        XCTAssertEqual(decoder.decode(stream.payload(0)), .submitted)
        decoder.reset()
        _ = waitUntil(timeout: 0.3) { false }
        XCTAssertTrue(decoder.mailbox.isEmpty)
    }

    func testCallbackErrorInvalidatesSessionSoRecoveryIDRUsesFreshSession() throws {
        let stream = try H264TestStream.make(width: 160, height: 96, frameCount: 3)
        let (decoder, kf) = makeDecoder()
        XCTAssertEqual(decoder.decode(stream.payload(0)), .submitted)
        XCTAssertTrue(waitUntil { decoder.stats.decoded == 1 })
        XCTAssertEqual(decoder.stats.sessionsCreated, 1)
        let gen = decoder.currentGeneration
        decoder.handleOutput(status: kVTVideoDecoderBadDataErr, imageBuffer: nil, telemetry: nil, generation: gen)
        XCTAssertEqual(decoder.stats.decodeErrors, 1)
        XCTAssertTrue(decoder.isAwaitingKeyframe)
        XCTAssertEqual(kf.count, 1)
        XCTAssertNotEqual(decoder.currentGeneration, gen, "the broken session's generation is retired")
        // A second error from the same (retired) generation is ignored.
        decoder.handleOutput(status: kVTVideoDecoderBadDataErr, imageBuffer: nil, telemetry: nil, generation: gen)
        XCTAssertEqual(decoder.stats.decodeErrors, 1)
        XCTAssertEqual(decoder.decode(stream.payload(1)), .droppedAwaitingKeyframe)
        XCTAssertEqual(decoder.decode(stream.payload(0)), .submitted)
        XCTAssertEqual(decoder.stats.sessionsCreated, 2, "recovery IDR must decode on a fresh VTDecompressionSession")
        XCTAssertTrue(waitUntil { decoder.stats.decoded == 2 })
    }

    func testSPSAndPPSInSeparateAccessUnitsAreStaged() throws {
        let stream = try H264TestStream.make(width: 160, height: 96, frameCount: 1)
        let idr = try AnnexBParser.accessUnit(stream.payload(0))
        let (decoder, kf) = makeDecoder()
        XCTAssertEqual(decoder.decode(Data([0, 0, 0, 1]) + stream.sps), .noSlices)
        XCTAssertNil(decoder.dimensions, "SPS alone cannot build a format description")
        let ppsAndIDR = H264AccessUnit(telemetryPrefix: nil, sps: nil, pps: stream.pps, sampleNALUs: idr.sampleNALUs, allTypes: [8, 5])
        XCTAssertEqual(decoder.decode(ppsAndIDR), .submitted, "staged SPS + new PPS must form a format description")
        XCTAssertEqual(decoder.dimensions?.width, 160)
        XCTAssertTrue(waitUntil { decoder.stats.decoded == 1 })
        XCTAssertEqual(kf.count, 0)
    }

    func testFullRangeVUIDecodesInto420f() throws {
        let stream = try H264TestStream.make(width: 160, height: 96, frameCount: 2, sourceFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        guard case .success(let fd) = VideoDecoder.makeFormatDescription(sps: stream.sps, pps: stream.pps) else {
            return XCTFail("format description")
        }
        let fullRange = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool
        guard fullRange == true else {
            throw XCTSkip("encoder did not signal video_full_range_flag in the SPS VUI")
        }
        let (decoder, _) = makeDecoder()
        for i in stream.units.indices { XCTAssertEqual(decoder.decode(stream.payload(i)), .submitted) }
        XCTAssertTrue(waitUntil { decoder.stats.decoded == 2 })
        let frame = try XCTUnwrap(decoder.mailbox.take())
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(frame.pixelBuffer), kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                       "a full-range stream must not be squeezed into a limited-range 420v buffer")
        XCTAssertTrue(YCbCrColorimetry(pixelBuffer: frame.pixelBuffer).fullRange)

        // And a limited-range stream still decodes to 420v.
        let limited = try H264TestStream.make(width: 160, height: 96, frameCount: 1)
        let (decoder2, _) = makeDecoder()
        XCTAssertEqual(decoder2.decode(limited.payload(0)), .submitted)
        XCTAssertTrue(waitUntil { decoder2.stats.decoded == 1 })
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(try XCTUnwrap(decoder2.mailbox.take()).pixelBuffer), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    }
}
