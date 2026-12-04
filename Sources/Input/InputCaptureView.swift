import UIKit

/// Transparent capture layer stacked over `MetalDisplayView`.
///
/// - One direct finger: `touch` began/moved/ended/cancelled. A second finger cancels the touch
///   stream so multi-finger gestures never click on the host.
/// - Two-finger pan: `scroll` in video pixels (natural sign).
/// - Apple Pencil contact: `pencil` down/move/up with pressure, azimuth, altitude and roll
///   (coalesced samples are forwarded for full-rate strokes).
/// - Apple Pencil hover: `proximity` enter/leave plus `pencil` hover.
/// - Four-finger tap toggles the status pill.
final class InputCaptureView: UIView, UIGestureRecognizerDelegate {
    var mapper = CoordinateMapper(videoContentRect: .zero, videoSize: .zero)
    var onEvent: ((InputEvent) -> Void)?
    var onToggleStatus: (() -> Void)?

    private var primaryTouch: UITouch?
    private var pencilTouch: UITouch?
    private var lastPanTranslation: CGPoint = .zero
    private var hoverActive = false

    private(set) lazy var scrollPan: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleScroll(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        pan.allowedScrollTypesMask = []
        pan.delegate = self
        return pan
    }()

    private(set) lazy var pencilHover: UIHoverGestureRecognizer = {
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        hover.delegate = self
        return hover
    }()

    private(set) lazy var fourFingerTap: UITapGestureRecognizer = {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleFourFingerTap(_:)))
        tap.numberOfTouchesRequired = 4
        tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        tap.delegate = self
        return tap
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isMultipleTouchEnabled = true
        addGestureRecognizer(scrollPan)
        addGestureRecognizer(pencilHover)
        addGestureRecognizer(fourFingerTap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            switch touch.type {
            case .pencil:
                guard pencilTouch == nil else { continue }
                pencilTouch = touch
                emitPencil(.down, touch)
            case .direct:
                let activeFingers = event?.allTouches?.filter {
                    $0.type == .direct && $0.phase != .ended && $0.phase != .cancelled
                }.count ?? 1
                if let primary = primaryTouch {
                    if activeFingers > 1 {
                        emitTouch(.cancelled, primary)
                        primaryTouch = nil
                    }
                } else if activeFingers == 1 {
                    primaryTouch = touch
                    emitTouch(.began, touch)
                }
            default:
                continue
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let pencil = pencilTouch, touches.contains(pencil) {
            let samples = event?.coalescedTouches(for: pencil) ?? [pencil]
            for sample in samples { emitPencil(.move, sample) }
        }
        if let primary = primaryTouch, touches.contains(primary) {
            emitTouch(.moved, primary)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish(touches, cancelled: true)
    }

    private func finish(_ touches: Set<UITouch>, cancelled: Bool) {
        if let pencil = pencilTouch, touches.contains(pencil) {
            emitPencil(.up, pencil)
            pencilTouch = nil
        }
        if let primary = primaryTouch, touches.contains(primary) {
            emitTouch(cancelled ? .cancelled : .ended, primary)
            primaryTouch = nil
        }
    }

    private func emitTouch(_ phase: InputEvent.TouchPhase, _ touch: UITouch) {
        guard let p = mapper.normalized(touch.location(in: self)) else { return }
        onEvent?(.touch(phase: phase, x: Double(p.x), y: Double(p.y), t: InputClock.epochMilliseconds(uptime: touch.timestamp)))
    }

    private func emitPencil(_ phase: InputEvent.PencilPhase, _ touch: UITouch) {
        guard let p = mapper.normalized(touch.preciseLocation(in: self)) else { return }
        let maxForce = touch.maximumPossibleForce
        var sample = InputEvent.PencilSample(
            phase: phase,
            x: Double(p.x),
            y: Double(p.y),
            pressure: phase == .up ? 0 : (maxForce > 0 ? Double(min(max(touch.force / maxForce, 0), 1)) : nil),
            azimuth: Double(touch.azimuthAngle(in: self)),
            altitude: Double(touch.altitudeAngle),
            rotation: nil,
            t: InputClock.epochMilliseconds(uptime: touch.timestamp)
        )
        if #available(iOS 17.5, *) { sample.rotation = Double(touch.rollAngle) }
        onEvent?(.pencil(sample))
    }

    // MARK: Gestures

    @objc private func handleScroll(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            lastPanTranslation = .zero
            pan.setTranslation(.zero, in: self)
        case .changed:
            let t = pan.translation(in: self)
            let delta = CGVector(dx: t.x - lastPanTranslation.x, dy: t.y - lastPanTranslation.y)
            lastPanTranslation = t
            guard delta.dx != 0 || delta.dy != 0, let v = mapper.videoPixelDelta(delta) else { return }
            onEvent?(.scroll(dx: Double(v.dx), dy: Double(v.dy)))
        default:
            lastPanTranslation = .zero
        }
    }

    @objc private func handleHover(_ hover: UIHoverGestureRecognizer) {
        guard let p = mapper.normalized(hover.location(in: self)) else { return }
        let x = Double(p.x), y = Double(p.y)
        switch hover.state {
        case .began, .changed:
            if !hoverActive {
                hoverActive = true
                onEvent?(.proximity(entering: true, x: x, y: y))
            }
            var sample = InputEvent.PencilSample(
                phase: .hover, x: x, y: y, pressure: 0,
                azimuth: Double(hover.azimuthAngle(in: self)),
                altitude: Double(hover.altitudeAngle),
                rotation: nil,
                t: Date().timeIntervalSince1970 * 1000
            )
            if #available(iOS 17.5, *) { sample.rotation = Double(hover.rollAngle) }
            onEvent?(.pencil(sample))
        case .ended, .cancelled, .failed:
            if hoverActive {
                hoverActive = false
                onEvent?(.proximity(entering: false, x: x, y: y))
            }
        default:
            break
        }
    }

    @objc private func handleFourFingerTap(_ tap: UITapGestureRecognizer) {
        if tap.state == .ended { onToggleStatus?() }
    }
}
