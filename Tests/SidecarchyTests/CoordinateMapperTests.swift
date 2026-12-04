import XCTest
@testable import Sidecarchy

final class CoordinateMapperTests: XCTestCase {
    private func assertPoint(_ p: CGPoint?, _ x: CGFloat, _ y: CGFloat, file: StaticString = #filePath, line: UInt = #line) {
        guard let p else { return XCTFail("nil point", file: file, line: line) }
        XCTAssertEqual(p.x, x, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(p.y, y, accuracy: 1e-9, file: file, line: line)
    }

    func testAspectFitLetterbox() {
        // 16:9 video in a 4:3 view → bars top and bottom.
        let rect = CoordinateMapper.aspectFitRect(videoSize: CGSize(width: 1920, height: 1080), in: CGRect(x: 0, y: 0, width: 1024, height: 768), scale: 2)
        XCTAssertEqual(rect, CGRect(x: 0, y: 96, width: 1024, height: 576))
    }

    func testAspectFitPillarbox() {
        // 4:3 video in a 16:10 view → bars left and right.
        let rect = CoordinateMapper.aspectFitRect(videoSize: CGSize(width: 2048, height: 1536), in: CGRect(x: 0, y: 0, width: 1280, height: 800), scale: 2)
        XCTAssertEqual(rect, CGRect(x: 107, y: 0, width: 1066.5, height: 800))
    }

    func testAspectFitExactMatchAndPixelSnapping() {
        let exact = CoordinateMapper.aspectFitRect(videoSize: CGSize(width: 2732, height: 2048), in: CGRect(x: 0, y: 0, width: 1366, height: 1024), scale: 2)
        XCTAssertEqual(exact, CGRect(x: 0, y: 0, width: 1366, height: 1024))
        let odd = CoordinateMapper.aspectFitRect(videoSize: CGSize(width: 1000, height: 333), in: CGRect(x: 0, y: 0, width: 777, height: 555), scale: 3)
        for v in [odd.minX, odd.minY, odd.width, odd.height] {
            XCTAssertEqual((v * 3).rounded(), v * 3, accuracy: 1e-9, "edges land on whole device pixels")
        }
        XCTAssertEqual(CoordinateMapper.aspectFitRect(videoSize: .zero, in: CGRect(x: 0, y: 0, width: 10, height: 10), scale: 2), .zero)
    }

    func testNormalizedMappingLetterboxed() {
        let m = CoordinateMapper(videoContentRect: CGRect(x: 0, y: 96, width: 1024, height: 576), videoSize: CGSize(width: 1920, height: 1080))
        assertPoint(m.normalized(CGPoint(x: 0, y: 96)), 0, 0)
        assertPoint(m.normalized(CGPoint(x: 512, y: 384)), 0.5, 0.5)
        assertPoint(m.normalized(CGPoint(x: 1024, y: 672)), 1, 1)
        assertPoint(m.normalized(CGPoint(x: 256, y: 240)), 0.25, 0.25)
        XCTAssertTrue(m.contains(CGPoint(x: 10, y: 100)))
        XCTAssertFalse(m.contains(CGPoint(x: 10, y: 20)))
    }

    func testNormalizedMappingPillarboxedWithOffsetOrigin() {
        let m = CoordinateMapper(videoContentRect: CGRect(x: 106.5, y: 0, width: 1066.5, height: 800), videoSize: CGSize(width: 2048, height: 1536))
        assertPoint(m.normalized(CGPoint(x: 106.5 + 1066.5 * 0.75, y: 200)), 0.75, 0.25)
    }

    func testClampingOutsidePicture() {
        let m = CoordinateMapper(videoContentRect: CGRect(x: 100, y: 50, width: 800, height: 600), videoSize: CGSize(width: 1600, height: 1200))
        assertPoint(m.normalized(CGPoint(x: 0, y: 0)), 0, 0)
        assertPoint(m.normalized(CGPoint(x: 5000, y: -20)), 1, 0)
        assertPoint(m.normalized(CGPoint(x: 500, y: 9999)), 0.5, 1)
        assertPoint(m.normalized(CGPoint(x: CGFloat.nan, y: 350)), 0, 0.5)
    }

    func testInvalidGeometryProducesNoEvents() {
        let m = CoordinateMapper(videoContentRect: .zero, videoSize: .zero)
        XCTAssertNil(m.normalized(CGPoint(x: 1, y: 1)))
        XCTAssertNil(m.videoPixelDelta(CGVector(dx: 1, dy: 1)))
    }

    func testScrollDeltaScalesToVideoPixelsWithNaturalSign() throws {
        // 2732-px-wide video shown 1366 pt wide → 2 video px per point.
        let m = CoordinateMapper(videoContentRect: CGRect(x: 0, y: 0, width: 1366, height: 1024), videoSize: CGSize(width: 2732, height: 2048))
        let d = try XCTUnwrap(m.videoPixelDelta(CGVector(dx: 10, dy: -25)))
        XCTAssertEqual(d.dx, 20, accuracy: 1e-9)
        XCTAssertEqual(d.dy, -50, accuracy: 1e-9, "fingers moving up scroll with the same sign (content follows fingers)")
        // Letterboxed 1080p in 1024 pt: 1920/1024 = 1.875 px per point.
        let l = CoordinateMapper(videoContentRect: CGRect(x: 0, y: 96, width: 1024, height: 576), videoSize: CGSize(width: 1920, height: 1080))
        let ld = try XCTUnwrap(l.videoPixelDelta(CGVector(dx: 4, dy: 8)))
        XCTAssertEqual(ld.dx, 7.5, accuracy: 1e-9)
        XCTAssertEqual(ld.dy, 15, accuracy: 1e-9)
    }

    // MARK: Input message encoding (WIRE-PROTOCOL.md §4.1)

    private func json(_ e: InputEvent) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: e.jsonData()) as? [String: Any])
    }

    func testInputEventJSON() throws {
        let touch = try json(.touch(phase: .began, x: 0.25, y: 0.75, t: 1234.5))
        XCTAssertEqual(touch["type"] as? String, "touch")
        XCTAssertEqual(touch["phase"] as? String, "began")
        XCTAssertEqual(touch["x"] as? Double, 0.25)
        XCTAssertEqual(touch["y"] as? Double, 0.75)
        XCTAssertEqual(touch["t"] as? Double, 1234.5)
        XCTAssertEqual(String(decoding: InputEvent.touch(phase: .cancelled, x: 1, y: 0, t: nil).jsonData(), as: UTF8.self),
                       #"{"type":"touch","phase":"cancelled","x":1.0,"y":0.0}"#)

        let scroll = try json(.scroll(dx: -12.5, dy: 40))
        XCTAssertEqual(scroll["type"] as? String, "scroll")
        XCTAssertEqual(scroll["dx"] as? Double, -12.5)
        XCTAssertEqual(scroll["dy"] as? Double, 40)

        let pencil = try json(.pencil(.init(phase: .move, x: 0.1, y: 0.2, pressure: 0.5, azimuth: 1.25, altitude: 0.75, rotation: 0.5, t: 99)))
        XCTAssertEqual(pencil["type"] as? String, "pencil")
        XCTAssertEqual(pencil["phase"] as? String, "move")
        XCTAssertEqual(pencil["pressure"] as? Double, 0.5)
        XCTAssertEqual(pencil["azimuth"] as? Double, 1.25)
        XCTAssertEqual(pencil["altitude"] as? Double, 0.75)
        XCTAssertEqual(pencil["rotation"] as? Double, 0.5)
        let hover = try json(.pencil(.init(phase: .hover, x: 0.3, y: 0.4)))
        XCTAssertEqual(hover["phase"] as? String, "hover")
        XCTAssertNil(hover["pressure"])

        let prox = try json(.proximity(entering: true, x: 0.5, y: 0.5))
        XCTAssertEqual(prox["type"] as? String, "proximity")
        XCTAssertEqual(prox["entering"] as? Bool, true)
        XCTAssertEqual(try json(.proximity(entering: false, x: 0, y: 0))["entering"] as? Bool, false)

        for e in [InputEvent.touch(phase: .moved, x: 0, y: 0, t: 1), .scroll(dx: 1, dy: 1), .proximity(entering: true, x: 0, y: 0)] {
            XCTAssertEqual(Demux.classify(e.jsonData()), .control)
        }
    }

    func testInputClockIsEpochMilliseconds() {
        let now = Date().timeIntervalSince1970 * 1000
        let t = InputClock.epochMilliseconds(uptime: ProcessInfo.processInfo.systemUptime - 0.1)
        XCTAssertEqual(t, now - 100, accuracy: 50)
    }
}
