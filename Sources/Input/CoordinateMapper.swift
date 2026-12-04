import CoreGraphics
import Foundation

/// Pure geometry shared by the display and input layers.
///
/// - `videoContentRect` is the aspect-fit rectangle (in view points) the video occupies.
/// - Normalized coordinates are `[0, 1]` with a top-left origin over the video picture.
struct CoordinateMapper: Equatable, Sendable {
    var videoContentRect: CGRect
    var videoSize: CGSize

    init(videoContentRect: CGRect, videoSize: CGSize) {
        self.videoContentRect = videoContentRect
        self.videoSize = videoSize
    }

    var isValid: Bool {
        videoContentRect.width > 0 && videoContentRect.height > 0 && videoSize.width > 0 && videoSize.height > 0
    }

    /// Maps a point in view coordinates to clamped normalized video coordinates.
    /// Points in the letterbox/pillarbox bars clamp to the nearest picture edge.
    func normalized(_ point: CGPoint) -> CGPoint? {
        guard isValid else { return nil }
        let x = (point.x - videoContentRect.minX) / videoContentRect.width
        let y = (point.y - videoContentRect.minY) / videoContentRect.height
        return CGPoint(x: Self.clamp01(x), y: Self.clamp01(y))
    }

    /// Converts a scroll translation in view points to video pixels, keeping the finger's sign
    /// (natural scrolling: content follows the fingers).
    func videoPixelDelta(_ delta: CGVector) -> CGVector? {
        guard isValid else { return nil }
        return CGVector(
            dx: delta.dx * videoSize.width / videoContentRect.width,
            dy: delta.dy * videoSize.height / videoContentRect.height
        )
    }

    /// Whether a view point lies inside the picture (not in a letterbox bar).
    func contains(_ point: CGPoint) -> Bool {
        isValid && videoContentRect.contains(point)
    }

    private static func clamp01(_ v: CGFloat) -> CGFloat {
        guard v.isFinite else { return 0 }
        return min(max(v, 0), 1)
    }

    /// Aspect-fit `videoSize` inside `bounds`, snapped outward-in to whole device pixels at `scale`
    /// so a 1:1 picture lands exactly on the pixel grid.
    static func aspectFitRect(videoSize: CGSize, in bounds: CGRect, scale: CGFloat) -> CGRect {
        guard videoSize.width > 0, videoSize.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let s = scale > 0 ? scale : 1
        let fit = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
        let w = (videoSize.width * fit * s).rounded() / s
        let h = (videoSize.height * fit * s).rounded() / s
        let x = ((bounds.minX + (bounds.width - w) / 2) * s).rounded() / s
        let y = ((bounds.minY + (bounds.height - h) / 2) * s).rounded() / s
        return CGRect(x: x, y: y, width: w, height: h)
    }
}
