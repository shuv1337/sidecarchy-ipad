import Metal
import UIKit
import XCTest
@testable import Sidecarchy

@MainActor
final class MetalDisplayViewTests: XCTestCase {
    private var windows: [UIWindow] = []

    private func frame(_ width: Int, _ height: Int) throws -> DecodedFrame {
        DecodedFrame(pixelBuffer: try H264TestStream.makeNV12(width: width, height: height), telemetry: nil, decodedAt: 0)
    }

    /// A view hosted in a real window of the test host's scene, so drawables are available.
    private func hostedView(mailbox: FrameMailbox<DecodedFrame>) throws -> MetalDisplayView {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("no window scene in the test host")
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 240)
        let view = MetalDisplayView(mailbox: mailbox)
        view.frame = window.bounds
        window.addSubview(view)
        window.isHidden = false
        windows.append(window)
        view.layoutIfNeeded()
        guard view.isRendererAvailable else { throw XCTSkip("Metal renderer unavailable") }
        return view
    }

    override func tearDown() async throws {
        await MainActor.run {
            windows.forEach { $0.isHidden = true }
            windows.removeAll()
        }
    }

    // MARK: Display-link frame rate

    func testDisplayFrameRateRangeTargets120HzProMotion() throws {
        let range = MetalDisplayView.displayFrameRateRange
        XCTAssertEqual(range.minimum, 30)
        XCTAssertEqual(range.maximum, 120)
        XCTAssertEqual(range.preferred, 120)

        let view = try hostedView(mailbox: FrameMailbox())
        let linkRange = try XCTUnwrap(view.displayLinkFrameRateRange)
        XCTAssertEqual(linkRange.minimum, 30)
        XCTAssertEqual(linkRange.maximum, 120)
        XCTAssertEqual(linkRange.preferred, 120)
    }

    // MARK: Shared mailbox ownership

    func testRetiringViewNeverClearsSharedMailbox() throws {
        let mailbox = FrameMailbox<DecodedFrame>()
        let retiring = MetalDisplayView(mailbox: mailbox)
        // A replacement session's first decoded IDR is already waiting.
        mailbox.deposit(try frame(64, 48))
        retiring.clear()
        XCTAssertFalse(mailbox.isEmpty, "a retiring view must not wipe the shared mailbox")
        XCTAssertEqual(mailbox.take()?.width, 64)
    }

    // MARK: Geometry publication

    func testSameAspectResolutionChangeRepublishesMapper() throws {
        let mailbox = FrameMailbox<DecodedFrame>()
        let view = MetalDisplayView(mailbox: mailbox)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        view.layoutIfNeeded()
        var published: [CoordinateMapper] = []
        view.onGeometryChange = { published.append($0) }
        published.removeAll()

        mailbox.deposit(try frame(320, 240))
        view.tick()
        XCTAssertEqual(published.last?.videoSize, CGSize(width: 320, height: 240))
        let rect = try XCTUnwrap(published.last?.videoContentRect)

        // Same 4:3 aspect: identical content rect, but scroll scaling must change.
        mailbox.deposit(try frame(640, 480))
        view.tick()
        XCTAssertEqual(published.last?.videoSize, CGSize(width: 640, height: 480), "same-aspect resolution change must be published")
        XCTAssertEqual(published.last?.videoContentRect, rect)
        let count = published.count
        view.tick()
        XCTAssertEqual(published.count, count, "no duplicate publication without a change")
    }

    func testZeroSizedViewNeverRenders() throws {
        let mailbox = FrameMailbox<DecodedFrame>()
        let view = MetalDisplayView(mailbox: mailbox)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 0)
        view.layoutIfNeeded()
        mailbox.deposit(try frame(64, 48))
        view.tick()
        XCTAssertEqual(view.framesPresented, 0)
    }

    // MARK: P0: no GPU submission in the background

    func testPauseForBackgroundStopsSubmissionAndDrainsLastCommandBuffer() throws {
        let mailbox = FrameMailbox<DecodedFrame>()
        let view = try hostedView(mailbox: mailbox)
        XCTAssertTrue(view.hasDisplayLink)
        mailbox.deposit(try frame(320, 240))
        view.tick()
        guard view.framesPresented > 0, let committed = view.lastCommittedCommandBuffer else {
            throw XCTSkip("no drawable available in this environment")
        }

        view.pauseForBackground()
        XCTAssertTrue(view.isBackgrounded)
        XCTAssertTrue(view.isDisplayLinkPaused, "display link must be paused synchronously")
        XCTAssertGreaterThanOrEqual(committed.status.rawValue, MTLCommandBufferStatus.scheduled.rawValue,
                                    "the last committed command buffer must be scheduled before pause returns")

        let presented = view.framesPresented
        mailbox.deposit(try frame(320, 240))
        view.tick()
        _ = waitUntil(timeout: 0.2) { false } // let the (paused) display link run
        XCTAssertEqual(view.framesPresented, presented, "nothing may be encoded or committed while backgrounded")
        XCTAssertTrue(view.lastCommittedCommandBuffer === committed)
        XCTAssertFalse(mailbox.isEmpty, "frames are left for the foreground")

        view.resumeFromBackground()
        XCTAssertFalse(view.isBackgrounded)
        XCTAssertFalse(view.isDisplayLinkPaused)
        view.tick()
        XCTAssertGreaterThan(view.framesPresented, presented)
    }

    func testSceneNotificationsPauseAndResumeAsDefenseInDepth() throws {
        let view = MetalDisplayView(mailbox: FrameMailbox())
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: nil)
        XCTAssertTrue(view.isBackgrounded)
        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: nil)
        XCTAssertFalse(view.isBackgrounded)
    }

    func testRootViewControllerPausesStreamingViewCreatedWhileBackgrounded() {
        let model = AppModel()
        let root = RootViewController(model: model)
        root.loadViewIfNeeded()
        root.setRenderingPaused(true)
        model.onPhaseChange?(.streaming)
        let streaming = root.streamingViewController
        XCTAssertNotNil(streaming)
        XCTAssertEqual(streaming?.displayView.isBackgrounded, true)
        root.setRenderingPaused(false)
        XCTAssertEqual(streaming?.displayView.isBackgrounded, false)
        root.setRenderingPaused(true)
        XCTAssertEqual(streaming?.displayView.isBackgrounded, true)
        model.onPhaseChange?(.idle)
        XCTAssertNil(root.streamingViewController)
        root.setRenderingPaused(false)
    }
}
