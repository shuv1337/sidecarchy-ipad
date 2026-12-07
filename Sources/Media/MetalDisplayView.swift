import Metal
import QuartzCore
import SwiftUI
import UIKit

/// `CAMetalLayer`-backed view that presents the newest decoded frame from a `FrameMailbox`.
///
/// A display link pulls at most one frame per refresh; when presentation falls behind, the mailbox
/// has already replaced stale decoded frames, so latency never accumulates. The compositor cursor
/// is embedded in the video in Phase 1 (no separate cursor overlay).
///
/// Background: iPadOS terminates apps that submit GPU work while backgrounded.
/// `pauseForBackground()` (called synchronously from `sceneDidEnterBackground`, and again from
/// `UIScene.didEnterBackgroundNotification` as defense in depth) pauses the display link, gates
/// `render()`, and waits until the last committed command buffer is scheduled. Foreground
/// notifications (or `resumeFromBackground()`) resume it.
///
/// The `FrameMailbox` is shared with the session controller, which owns clearing it; this view
/// only ever takes from it.
final class MetalDisplayView: UIView {
    /// Target 120 Hz on ProMotion displays so newly decoded frames present on the next 8.3 ms
    /// vsync boundary (`tick()` is a cheap `needsRedraw` no-op between frames), while staying
    /// compatible with 60 Hz iPads.
    static let displayFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)

    override class var layerClass: AnyClass { CAMetalLayer.self }

    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    let mailbox: FrameMailbox<DecodedFrame>
    private let renderer: YCbCrRenderer?
    private var displayLink: CADisplayLink?
    /// Most recent frame, redrawn after a resize so the picture never blanks during rotation.
    private var currentFrame: DecodedFrame?
    private var needsRedraw = true
    private var presentedFrames: UInt64 = 0
    /// True while the scene is in the background: nothing is encoded or committed.
    private(set) var isBackgrounded = false
    /// The mapper last delivered to `onGeometryChange`.
    private var publishedMapper: CoordinateMapper?

    /// Aspect-fit rectangle (view points) of the video picture. Input mapping uses this exactly.
    private(set) var videoContentRect: CGRect = .zero
    /// Pixel size of the current video picture.
    private(set) var videoSize: CGSize = .zero
    /// Called whenever `videoContentRect` or `videoSize` changes (and once on assignment if a
    /// mapper has already been published).
    var onGeometryChange: ((CoordinateMapper) -> Void)? {
        didSet {
            if let publishedMapper { onGeometryChange?(publishedMapper) }
        }
    }

    var mapper: CoordinateMapper { CoordinateMapper(videoContentRect: videoContentRect, videoSize: videoSize) }
    var isRendererAvailable: Bool { renderer != nil }
    var framesPresented: UInt64 { presentedFrames }
    var isDisplayLinkPaused: Bool { displayLink?.isPaused ?? true }
    var hasDisplayLink: Bool { displayLink != nil }
    var displayLinkFrameRateRange: CAFrameRateRange? { displayLink?.preferredFrameRateRange }
    var lastCommittedCommandBuffer: MTLCommandBuffer? { renderer?.lastCommittedCommandBuffer }

    init(mailbox: FrameMailbox<DecodedFrame>, device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        self.mailbox = mailbox
        renderer = device.flatMap { YCbCrRenderer(device: $0) }
        super.init(frame: .zero)
        backgroundColor = .black
        isOpaque = true
        isUserInteractionEnabled = false
        metalLayer.device = renderer?.device
        metalLayer.pixelFormat = renderer?.colorPixelFormat ?? .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.presentsWithTransaction = false
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(sceneEnteredBackground(_:)), name: UIScene.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(sceneReturnedToForeground(_:)), name: UIScene.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(sceneReturnedToForeground(_:)), name: UIScene.didActivateNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            if window?.windowScene?.activationState == .background { isBackgrounded = true }
            startDisplayLink()
        } else {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.traitCollection.displayScale ?? traitCollection.displayScale
        contentScaleFactor = scale
        metalLayer.contentsScale = scale
        let drawable = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        if drawable.width > 0, drawable.height > 0, metalLayer.drawableSize != drawable {
            metalLayer.drawableSize = drawable
        }
        updateGeometry()
        needsRedraw = true
    }

    /// Drops this view's own held frame and texture-cache entries (e.g. when it is retired).
    /// Never clears the shared mailbox: a replacement session's first decoded IDR may already
    /// be waiting there.
    func clear() {
        currentFrame = nil
        videoSize = .zero
        updateGeometry()
        renderer?.flushTextureCache()
        needsRedraw = true
    }

    // MARK: Background

    /// Stops all GPU submission before the app is suspended. Synchronous and idempotent.
    func pauseForBackground() {
        isBackgrounded = true
        displayLink?.isPaused = true
        renderer?.drainSubmittedWork()
    }

    /// Resumes presentation after returning to the foreground.
    func resumeFromBackground() {
        guard isBackgrounded else { return }
        isBackgrounded = false
        displayLink?.isPaused = false
        needsRedraw = true
    }

    private func isForMyScene(_ note: Notification) -> Bool {
        guard let scene = note.object as? UIScene, let mine = window?.windowScene else { return true }
        return scene === mine
    }

    @objc private func sceneEnteredBackground(_ note: Notification) {
        guard isForMyScene(note) else { return }
        pauseForBackground()
    }

    @objc private func sceneReturnedToForeground(_ note: Notification) {
        guard isForMyScene(note) else { return }
        resumeFromBackground()
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = Self.displayFrameRateRange
        link.isPaused = isBackgrounded
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    /// One display-link refresh (internal for tests).
    func tick() {
        guard !isBackgrounded else { return }
        if let frame = mailbox.take() {
            currentFrame = frame
            let size = CGSize(width: frame.width, height: frame.height)
            if size != videoSize {
                videoSize = size
                updateGeometry()
            }
            needsRedraw = true
        }
        guard needsRedraw else { return }
        if render() { needsRedraw = false }
    }

    /// Compares against the last *published* mapper, so a same-aspect resolution change (same
    /// content rect, new `videoSize`) still updates scroll scaling.
    private func updateGeometry() {
        let scale = contentScaleFactor
        videoContentRect = CoordinateMapper.aspectFitRect(videoSize: videoSize, in: bounds, scale: scale)
        let next = mapper
        guard next != publishedMapper else { return }
        publishedMapper = next
        onGeometryChange?(next)
    }

    @discardableResult
    private func render() -> Bool {
        guard !isBackgrounded, let renderer,
              metalLayer.drawableSize.width > 0, metalLayer.drawableSize.height > 0,
              let drawable = metalLayer.nextDrawable(),
              let commandBuffer = renderer.commandQueue.makeCommandBuffer()
        else { return false }
        commandBuffer.label = "Sidecarchy present"
        if let frame = currentFrame, videoContentRect.width > 0, videoContentRect.height > 0 {
            let s = Double(contentScaleFactor)
            let viewport = MTLViewport(
                originX: Double(videoContentRect.minX) * s,
                originY: Double(videoContentRect.minY) * s,
                width: Double(videoContentRect.width) * s,
                height: Double(videoContentRect.height) * s,
                znear: 0,
                zfar: 1
            )
            do {
                try renderer.encode(frame.pixelBuffer, into: drawable.texture, viewport: viewport, commandBuffer: commandBuffer)
            } catch {
                renderer.encodeClear(into: drawable.texture, commandBuffer: commandBuffer)
            }
        } else {
            renderer.encodeClear(into: drawable.texture, commandBuffer: commandBuffer)
        }
        commandBuffer.present(drawable)
        renderer.commit(commandBuffer)
        presentedFrames += 1
        if presentedFrames % 600 == 0 { renderer.flushTextureCache() }
        return true
    }
}

/// Breaks the `CADisplayLink` → target retain cycle.
private final class DisplayLinkProxy: NSObject {
    weak var view: MetalDisplayView?

    init(_ view: MetalDisplayView) {
        self.view = view
    }

    @MainActor @objc func tick(_ link: CADisplayLink) {
        guard let view else {
            link.invalidate()
            return
        }
        view.tick()
    }
}

/// SwiftUI wrapper.
struct MetalDisplayRepresentable: UIViewRepresentable {
    let mailbox: FrameMailbox<DecodedFrame>
    var onGeometryChange: ((CoordinateMapper) -> Void)?

    func makeUIView(context: Context) -> MetalDisplayView {
        let view = MetalDisplayView(mailbox: mailbox)
        view.onGeometryChange = onGeometryChange
        return view
    }

    func updateUIView(_ view: MetalDisplayView, context: Context) {
        view.onGeometryChange = onGeometryChange
    }
}
