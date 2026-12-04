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
        let bareIDR = AnnexBParser.accessUnit(stream.payload(0))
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
        XCTAssertEqual(attrs[kCVPixelBufferPixelFormatTypeKey] as? OSType, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(attrs[kCVPixelBufferMetalCompatibilityKey] as? Bool, true)
        XCTAssertNotNil(attrs[kCVPixelBufferIOSurfacePropertiesKey])
    }
}
