import XCTest
@testable import Sidecarchy

final class AnnexBParserTests: XCTestCase {
    private let sc4: [UInt8] = [0, 0, 0, 1]
    private let sc3: [UInt8] = [0, 0, 1]
    private let sps: [UInt8] = [0x67, 0x42, 0xC0, 0x1F, 0xDA]
    private let pps: [UInt8] = [0x68, 0xCE, 0x3C, 0x80]
    private let idr: [UInt8] = [0x65, 0x88, 0x84, 0x21, 0x7F]
    private let idr2: [UInt8] = [0x65, 0x44, 0x22, 0x11]
    private let pSlice: [UInt8] = [0x41, 0x9A, 0x02, 0x7C]
    private let sei: [UInt8] = [0x06, 0x05, 0x10, 0x80]
    private let aud: [UInt8] = [0x09, 0xF0]
    private let filler: [UInt8] = [0x0C, 0xFF, 0xFF, 0x80]

    func testSharedKeyframeVector() throws {
        let k = try XCTUnwrap(try Vectors.load().wire["video_keyframe"] as? [String: Any])
        let payload = try XCTUnwrap(Hex.decode(k["payload_hex"] as! String))
        let au = AnnexBParser.accessUnit(payload)
        XCTAssertEqual(au.allTypes.map(Int.init), k["expected_nal_types"] as? [Int])
        XCTAssertEqual(au.telemetryPrefix.map { String(decoding: $0, as: UTF8.self) }, k["telemetry_utf8"] as? String)
        XCTAssertEqual(au.telemetry?.cap, 1000.5)
        XCTAssertEqual(au.telemetry?.snd, 1002.25)
        XCTAssertEqual(au.sps.map(Hex.encode), "6742c01f")
        XCTAssertEqual(au.pps.map(Hex.encode), "68ce3c80")
        XCTAssertEqual(au.sampleNALUs.map { Hex.encode($0.bytes) }, ["65888400"])
        XCTAssertTrue(au.isIDR)
        XCTAssertTrue(au.hasParameterSets)
        XCTAssertEqual(Hex.encode(au.avccSample), "0000000465888400")
        // Agrees with the Phase 0 inspector.
        XCTAssertEqual(AnnexB.parse(payload).nalTypes, au.allTypes)
        // Without the prefix, the Annex B body parses identically and has no telemetry.
        let bare = AnnexBParser.accessUnit(try XCTUnwrap(Hex.decode(k["annexb_hex"] as! String)))
        XCTAssertNil(bare.telemetryPrefix)
        XCTAssertNil(bare.telemetry)
        XCTAssertEqual(bare.allTypes, au.allTypes)
    }

    func testThreeAndFourByteStartCodes() {
        let mixed = Data(sc4 + sps + sc3 + pps + sc4 + idr)
        let au = AnnexBParser.accessUnit(mixed)
        XCTAssertEqual(au.allTypes, [7, 8, 5])
        XCTAssertEqual(au.sps, Data(sps))
        XCTAssertEqual(au.pps, Data(pps))
        XCTAssertEqual(au.sampleNALUs, [NALUnit(Data(idr))])

        let three = Data(sc3 + pSlice + sc3 + pSlice)
        XCTAssertEqual(AnnexBParser.split(three).nalus.map(\.bytes), [Data(pSlice), Data(pSlice)])
    }

    func testTelemetryPrefixStripping() {
        let prefix = Array(#"{"cap":1796340000123.4,"snd":1796340000130.2}"#.utf8)
        for startCode in [sc3, sc4] {
            let au = AnnexBParser.accessUnit(Data(prefix + startCode + pSlice))
            XCTAssertEqual(au.telemetryPrefix, Data(prefix))
            XCTAssertEqual(au.telemetry?.cap, 1796340000123.4)
            XCTAssertEqual(au.telemetry?.snd, 1796340000130.2)
            XCTAssertEqual(au.sampleNALUs.map(\.bytes), [Data(pSlice)])
        }
        XCTAssertNil(AnnexBParser.accessUnit(Data(Array("not json".utf8) + sc4 + pSlice)).telemetry)
    }

    func testAUDAndFillerStripped() {
        let au = AnnexBParser.accessUnit(Data(sc4 + aud + sc4 + pSlice + sc4 + filler))
        XCTAssertEqual(au.allTypes, [9, 1, 12])
        XCTAssertEqual(au.sampleNALUs.map(\.type), [1])
        XCTAssertFalse(au.isIDR)
        XCTAssertTrue(au.hasSlices)
    }

    func testMultiSliceIDRWithSEIIsOneSample() {
        let payload = Data(sc4 + aud + sc4 + sps + sc4 + pps + sc4 + sei + sc4 + idr + sc4 + idr2)
        let au = AnnexBParser.accessUnit(payload)
        XCTAssertEqual(au.sampleNALUs.map(\.type), [6, 5, 5], "SEI and every slice of the picture stay in one access unit")
        XCTAssertTrue(au.isIDR)
        let avcc = au.avccSample
        XCTAssertEqual(avcc.count, 3 * 4 + sei.count + idr.count + idr2.count)
        XCTAssertEqual(AVCC.split(avcc), [NALUnit(Data(sei)), NALUnit(Data(idr)), NALUnit(Data(idr2))])
    }

    func testParameterSetChangeDetection() {
        let a = AnnexBParser.accessUnit(Data(sc4 + sps + sc4 + pps + sc4 + idr))
        let changedSPS = [0x67, 0x64, 0x00, 0x28, 0xAC] as [UInt8]
        let b = AnnexBParser.accessUnit(Data(sc4 + changedSPS + sc4 + pps + sc4 + idr))
        XCTAssertNotEqual(a.sps, b.sps)
        XCTAssertEqual(a.pps, b.pps)
        let p = AnnexBParser.accessUnit(Data(sc4 + pSlice))
        XCTAssertNil(p.sps)
        XCTAssertNil(p.pps)
        XCTAssertFalse(p.hasParameterSets)
    }

    func testEmulationPreventionBytesAreNotStartCodes() {
        let escaped: [UInt8] = [0x41, 0x00, 0x00, 0x03, 0x01, 0x00, 0x00, 0x03, 0x00, 0x7F]
        let nalus = AnnexBParser.split(Data(sc4 + escaped)).nalus
        XCTAssertEqual(nalus.map(\.bytes), [Data(escaped)])
    }

    func testAVCCLengthPrefixIsFourByteBigEndian() {
        let big = NALUnit(Data([0x41] + Array(repeating: 0xAB, count: 0x0102_03)))
        let avcc = AVCC.lengthPrefixed([NALUnit(Data(sps)), big])
        XCTAssertEqual(Array(avcc.prefix(4)), [0, 0, 0, 5])
        XCTAssertEqual(Array(avcc[9..<13]), [0x00, 0x01, 0x02, 0x04])
        XCTAssertEqual(AVCC.split(avcc), [NALUnit(Data(sps)), big])
        XCTAssertNil(AVCC.split(Data([0, 0, 0, 9, 0x41])), "truncated AVCC must be rejected")
    }

    func testPayloadWithoutStartCodeHasNoNALs() {
        let au = AnnexBParser.accessUnit(Data(#"{"cap":1}"#.utf8))
        XCTAssertTrue(au.allTypes.isEmpty)
        XCTAssertNil(au.telemetryPrefix)
        XCTAssertFalse(au.hasSlices)
    }

    func testRealEncodedStreamRoundTrips() throws {
        let stream = try H264TestStream.make(width: 160, height: 96, frameCount: 3)
        let first = AnnexBParser.accessUnit(stream.payload(0))
        XCTAssertTrue(first.isIDR)
        XCTAssertEqual(first.sps, stream.sps)
        XCTAssertEqual(first.pps, stream.pps)
        XCTAssertNotNil(first.telemetry)
        let second = AnnexBParser.accessUnit(stream.payload(1))
        XCTAssertFalse(second.isIDR)
        XCTAssertTrue(second.sampleNALUs.contains { $0.type == NALType.slice })
    }
}
