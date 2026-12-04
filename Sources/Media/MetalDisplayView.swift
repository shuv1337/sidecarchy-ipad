import Metal
import QuartzCore
import SwiftUI
import UIKit

/// `CAMetalLayer`-backed view that presents the newest decoded frame from a `FrameMailbox`.
///
/// A display link pulls at most one frame per refresh; when presentation falls behind, the mailbox
/// has already replaced stale decoded frames, so latency never accumulates. The compositor cursor
/// is embedded in the video in Phase 1 (no separate cursor overlay).
final class MetalDisplayView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    let mailbox: FrameMailbox<DecodedFrame>
    private let renderer: YCbCrRenderer?
    private var displayLink: CADisplayLink?
    /// Most recent frame, redrawn after a resize so the picture never blanks during rotation.
    private var currentFrame: DecodedFrame?
    private var needsRedraw = true
    private var presentedFrames: UInt64 = 0

    /// Aspect-fit rectangle (view points) of the video picture. Input mapping uses this exactly.
    private(set) var videoContentRect: CGRect = .zero
    /// Pixel size of the current video picture.
    private(set) var videoSize: CGSize = .zero
    /// Called whenever `videoContentRect` or `videoSize` changes.
    var onGeometryChange: ((CoordinateMapper) -> Void)?

    var mapper: CoordinateMapper { CoordinateMapper(videoContentRect: videoContentRect, videoSize: videoSize) }
    var isRendererAvailable: Bool { renderer != nil }
    var framesPresented: UInt64 { presentedFrames }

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
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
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

    /// Drops the held frame (e.g. when a session ends).
    func clear() {
        currentFrame = nil
        mailbox.clear()
        videoSize = .zero
        updateGeometry()
        needsRedraw = true
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    fileprivate func tick() {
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

    private func updateGeometry() {
        let scale = contentScaleFactor
        let previous = mapper
        videoContentRect = CoordinateMapper.aspectFitRect(videoSize: videoSize, in: bounds, scale: scale)
        if mapper != previous { onGeometryChange?(mapper) }
    }

    @discardableResult
    private func render() -> Bool {
        guard let renderer, metalLayer.drawableSize.width > 0, let drawable = metalLayer.nextDrawable(),
              let commandBuffer = renderer.commandQueue.makeCommandBuffer()
        else { return false }
        commandBuffer.label = "Sidecarchy present"
        if let frame = currentFrame, videoContentRect.width > 0 {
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
        commandBuffer.commit()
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
