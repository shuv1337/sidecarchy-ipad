import UIKit

/// The parts of a `UITouch` the capture layer uses, as a value (so the touch logic is testable).
struct TouchSample: Equatable {
    /// Stable for the lifetime of one touch.
    var id: Int
    var type: UITouch.TouchType
    var location: CGPoint
    var preciseLocation: CGPoint
    /// `UITouch.timestamp` (system uptime seconds).
    var timestamp: TimeInterval
    var force: CGFloat = 0
    var maximumPossibleForce: CGFloat = 0
    var azimuth: CGFloat = 0
    var altitude: CGFloat = .pi / 2
    var roll: CGFloat?

    init(
        id: Int, type: UITouch.TouchType, location: CGPoint, preciseLocation: CGPoint? = nil, timestamp: TimeInterval,
        force: CGFloat = 0, maximumPossibleForce: CGFloat = 0, azimuth: CGFloat = 0, altitude: CGFloat = .pi / 2, roll: CGFloat? = nil
    ) {
        self.id = id
        self.type = type
        self.location = location
        self.preciseLocation = preciseLocation ?? location
        self.timestamp = timestamp
        self.force = force
        self.maximumPossibleForce = maximumPossibleForce
        self.azimuth = azimuth
        self.altitude = altitude
        self.roll = roll
    }

    @MainActor
    init(_ touch: UITouch, in view: UIView) {
        self.init(
            id: Int(bitPattern: ObjectIdentifier(touch)),
            type: touch.type,
            location: touch.location(in: view),
            preciseLocation: touch.preciseLocation(in: view),
            timestamp: touch.timestamp,
            force: touch.force,
            maximumPossibleForce: touch.maximumPossibleForce,
            azimuth: touch.type == .pencil ? touch.azimuthAngle(in: view) : 0,
            altitude: touch.altitudeAngle
        )
        if #available(iOS 17.5, *), touch.type == .pencil { roll = touch.rollAngle }
    }
}

/// Transparent capture layer stacked over `MetalDisplayView`.
///
/// - One direct finger: `touch` began/moved/ended/cancelled. Because a second finger (two-finger
///   scroll) or four fingers (status gesture) may land a few milliseconds after the first, a
///   finger's `began` is held back for `holdInterval` (50 ms) or until it moves beyond
///   `dragSlop` (6 pt) or lifts (a tap flushes `began` + `ended`). If another finger lands while
///   `began` is still held, the contact is dropped locally and nothing reaches the wire, so
///   multi-finger gestures never click on the host. A second finger after `began` was sent
///   cancels the touch stream (`cancelled`).
/// - Two-finger pan: `scroll` in video pixels (natural sign).
/// - Apple Pencil contact: `pencil` down/move/up with pressure, azimuth, altitude and roll
///   (coalesced samples are forwarded for full-rate strokes). Pencil has no multi-finger
///   ambiguity, so `down` is sent immediately.
/// - Apple Pencil hover: `proximity` enter/leave plus `pencil` hover.
/// - Four-finger tap toggles the status pill.
final class InputCaptureView: UIView, UIGestureRecognizerDelegate {
    typealias HoldScheduler = @MainActor (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void

    static let holdInterval: TimeInterval = 0.05
    static let dragSlop: CGFloat = 6

    var mapper = CoordinateMapper(videoContentRect: .zero, videoSize: .zero)
    var onEvent: ((InputEvent) -> Void)?
    var onToggleStatus: (() -> Void)?
    /// Runs the `began` hold timer (replaceable in tests).
    var scheduleHold: HoldScheduler = { delay, block in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            MainActor.assumeIsolated { block() }
        }
    }

    private enum FingerState {
        case idle
        /// `began` not yet sent; `start` is the touch-down sample.
        case pending(id: Int, start: TouchSample, latest: TouchSample, token: UInt64)
        /// `began` sent.
        case tracking(id: Int, latest: TouchSample)
        /// A multi-finger gesture: ignore direct touches until every finger has lifted.
        case suppressed
    }

    private var fingerState = FingerState.idle
    private var holdToken: UInt64 = 0
    private var pencilID: Int?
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

    // MARK: UIResponder touches

    /// Live direct fingers on *this* view (touches on the status pill or elsewhere don't count).
    private func activeFingerCount(_ event: UIEvent?) -> Int {
        event?.touches(for: self)?.filter {
            $0.type == .direct && $0.phase != .ended && $0.phase != .cancelled
        }.count ?? 0
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let samples = touches.map { TouchSample($0, in: self) }
        let fingers = max(activeFingerCount(event), samples.filter { $0.type == .direct }.count)
        handleBegan(samples, activeFingers: fingers)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        var samples: [TouchSample] = []
        for touch in touches {
            if touch.type == .pencil {
                let coalesced = event?.coalescedTouches(for: touch) ?? [touch]
                samples += Self.stamp(coalesced.map { TouchSample($0, in: self) }, parent: touch)
            } else {
                samples.append(TouchSample(touch, in: self))
            }
        }
        handleMoved(samples)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        handleEnded(touches.map { TouchSample($0, in: self) }, cancelled: false, remainingFingers: activeFingerCount(event))
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        handleEnded(touches.map { TouchSample($0, in: self) }, cancelled: true, remainingFingers: activeFingerCount(event))
    }

    /// Coalesced samples are distinct `UITouch` copies (distinct `ObjectIdentifier`s); give each
    /// one the id of the live touch it was expanded from so the stroke keeps a single identity.
    static func stamp(_ samples: [TouchSample], parentID: Int) -> [TouchSample] {
        samples.map { var s = $0; s.id = parentID; return s }
    }

    private static func stamp(_ samples: [TouchSample], parent touch: UITouch) -> [TouchSample] {
        stamp(samples, parentID: Int(bitPattern: ObjectIdentifier(touch)))
    }

    // MARK: Touch logic (internal for tests)

    /// `activeFingers` counts every live direct finger on this view, including `samples`.
    func handleBegan(_ samples: [TouchSample], activeFingers: Int) {
        for sample in samples {
            switch sample.type {
            case .pencil:
                guard pencilID == nil else { continue }
                pencilID = sample.id
                emitPencil(.down, sample)
            case .direct:
                fingerBegan(sample, activeFingers: activeFingers)
            default:
                continue
            }
        }
    }

    func handleMoved(_ samples: [TouchSample]) {
        for sample in samples {
            switch sample.type {
            case .pencil:
                if sample.id == pencilID { emitPencil(.move, sample) }
            case .direct:
                fingerMoved(sample)
            default:
                continue
            }
        }
    }

    /// `remainingFingers` counts live direct fingers on this view after these ended.
    func handleEnded(_ samples: [TouchSample], cancelled: Bool, remainingFingers: Int) {
        for sample in samples {
            switch sample.type {
            case .pencil:
                guard sample.id == pencilID else { continue }
                emitPencil(.up, sample)
                pencilID = nil
            case .direct:
                fingerEnded(sample, cancelled: cancelled)
            default:
                continue
            }
        }
        if remainingFingers <= 0 {
            if case .suppressed = fingerState { fingerState = .idle }
        } else if case .idle = fingerState {
            fingerState = .suppressed
        }
    }

    /// A multi-finger gesture recognizer started: never let the first finger click.
    func suppressFingerTouch() {
        switch fingerState {
        case .pending:
            fingerState = .suppressed
        case .tracking(_, let latest):
            emitTouch(.cancelled, latest)
            fingerState = .suppressed
        case .idle, .suppressed:
            fingerState = .suppressed
        }
    }

    private func fingerBegan(_ sample: TouchSample, activeFingers: Int) {
        switch fingerState {
        case .idle:
            guard activeFingers <= 1 else {
                fingerState = .suppressed
                return
            }
            holdToken &+= 1
            let token = holdToken
            fingerState = .pending(id: sample.id, start: sample, latest: sample, token: token)
            scheduleHold(Self.holdInterval) { [weak self] in self?.holdElapsed(token: token) }
        case .pending:
            // Another finger within the hold window: a scroll or system gesture, not a click.
            fingerState = .suppressed
        case .tracking(_, let latest):
            emitTouch(.cancelled, latest)
            fingerState = .suppressed
        case .suppressed:
            break
        }
    }

    private func fingerMoved(_ sample: TouchSample) {
        switch fingerState {
        case .pending(let id, let start, _, let token) where id == sample.id:
            if hypot(sample.location.x - start.location.x, sample.location.y - start.location.y) > Self.dragSlop {
                emitTouch(.began, start)
                emitTouch(.moved, sample)
                fingerState = .tracking(id: id, latest: sample)
            } else {
                fingerState = .pending(id: id, start: start, latest: sample, token: token)
            }
        case .tracking(let id, _) where id == sample.id:
            emitTouch(.moved, sample)
            fingerState = .tracking(id: id, latest: sample)
        default:
            break
        }
    }

    private func fingerEnded(_ sample: TouchSample, cancelled: Bool) {
        switch fingerState {
        case .pending(let id, let start, _, _) where id == sample.id:
            if !cancelled {
                // A tap: flush the held `began`, then `ended`.
                emitTouch(.began, start)
                emitTouch(.ended, sample)
            }
            fingerState = .idle
        case .tracking(let id, _) where id == sample.id:
            emitTouch(cancelled ? .cancelled : .ended, sample)
            fingerState = .idle
        default:
            break
        }
    }

    private func holdElapsed(token: UInt64) {
        guard case .pending(let id, let start, let latest, let pendingToken) = fingerState, pendingToken == token else { return }
        emitTouch(.began, start)
        if latest.location != start.location { emitTouch(.moved, latest) }
        fingerState = .tracking(id: id, latest: latest)
    }

    private func emitTouch(_ phase: InputEvent.TouchPhase, _ sample: TouchSample) {
        guard let p = mapper.normalized(sample.location) else { return }
        onEvent?(.touch(phase: phase, x: Double(p.x), y: Double(p.y), t: InputClock.epochMilliseconds(uptime: sample.timestamp)))
    }

    private func emitPencil(_ phase: InputEvent.PencilPhase, _ sample: TouchSample) {
        guard let p = mapper.normalized(sample.preciseLocation) else { return }
        let maxForce = sample.maximumPossibleForce
        let pencil = InputEvent.PencilSample(
            phase: phase,
            x: Double(p.x),
            y: Double(p.y),
            pressure: phase == .up ? 0 : (maxForce > 0 ? Double(min(max(sample.force / maxForce, 0), 1)) : nil),
            azimuth: Double(sample.azimuth),
            altitude: Double(sample.altitude),
            rotation: sample.roll.map(Double.init),
            t: InputClock.epochMilliseconds(uptime: sample.timestamp)
        )
        onEvent?(.pencil(pencil))
    }

    // MARK: Gestures

    @objc private func handleScroll(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            suppressFingerTouch()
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
