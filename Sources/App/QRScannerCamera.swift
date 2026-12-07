import AVFoundation
import Observation
import SwiftUI
import UIKit

/// Maps `AVCaptureSession` interruption reasons to clear, actionable copy for the QR scanner overlay.
enum QRCameraInterruption {
    static func message(for reason: AVCaptureSession.InterruptionReason?) -> String {
        switch reason {
        case .videoDeviceNotAvailableWithMultipleForegroundApps:
            return "Camera is paused in Split View or Slide Over. Expand Sidecarchy to full screen or paste the pairing URI."
        case .videoDeviceInUseByAnotherClient:
            return "Camera is in use by another app. Close the other app or paste the pairing URI."
        case .videoDeviceNotAvailableDueToSystemPressure:
            return "Camera is temporarily paused due to system temperature or load. Wait a moment or paste the pairing URI."
        case .videoDeviceNotAvailableInBackground:
            return "Camera is paused while Sidecarchy is in the background."
        case .audioDeviceInUseByAnotherClient, .none:
            return "Camera is temporarily paused. Wait for it to resume or paste the pairing URI."
        default:
            return "Camera is temporarily paused. Wait for it to resume or paste the pairing URI."
        }
    }

    static func reason(from userInfo: [AnyHashable: Any]?) -> AVCaptureSession.InterruptionReason? {
        guard let rawValue = userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int else {
            return nil
        }
        return AVCaptureSession.InterruptionReason(rawValue: rawValue)
    }
}

/// Thread-safe one-shot deduplicator for QR payloads emitted by `AVCaptureMetadataOutput`.
final class QRScanGate: @unchecked Sendable {
    private let lock = NSLock()
    private var hasEmitted = false

    /// Accepts the first non-empty payload (trimmed of surrounding whitespace/newlines) in a scan cycle.
    /// Returns the trimmed payload once, then returns `nil` for subsequent calls until `reset()`.
    func accept(_ rawPayload: String?) -> String? {
        guard let trimmed = rawPayload?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return lock.withLock {
            guard !hasEmitted else { return nil }
            hasEmitted = true
            return trimmed
        }
    }

    /// Re-arms the gate for a new scan cycle (for example, after tapping "Try Another Code").
    func reset() {
        lock.withLock {
            hasEmitted = false
        }
    }
}

/// Camera permission and availability state machine for the native `AVFoundation` QR scanner.
@MainActor
@Observable
final class QRScannerAccessModel {
    enum CameraState: Equatable {
        case checking
        case needsPermission
        case ready
        case denied
        case restricted
        case unavailable(String)
    }

    nonisolated static let noCameraReason = "This device does not have an available camera. Copy the pairing URI from your Linux computer and paste it here."

    private(set) var state: CameraState = .checking
    private(set) var requestInFlight = false
    private(set) var interruptionMessage: String?

    @ObservationIgnored private let authorizationStatus: () -> AVAuthorizationStatus
    @ObservationIgnored private let requestAccess: () async -> Bool
    @ObservationIgnored private let hasVideoDevice: () -> Bool

    init(
        authorizationStatus: @escaping () -> AVAuthorizationStatus = {
            AVCaptureDevice.authorizationStatus(for: .video)
        },
        requestAccess: @escaping () async -> Bool = {
            await AVCaptureDevice.requestAccess(for: .video)
        },
        hasVideoDevice: @escaping () -> Bool = {
            QRScannerAccessModel.defaultVideoDevice() != nil
        }
    ) {
        self.authorizationStatus = authorizationStatus
        self.requestAccess = requestAccess
        self.hasVideoDevice = hasVideoDevice
    }

    nonisolated static func defaultVideoDevice() -> AVCaptureDevice? {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(for: .video)
    }

    /// Resolves current camera authorization and unconditionally requests access if `.notDetermined`
    /// and a video capture device exists. Concurrent calls while a request is in flight are ignored.
    func prepare() async {
        guard !requestInFlight else { return }
        guard hasVideoDevice() else {
            interruptionMessage = nil
            state = .unavailable(Self.noCameraReason)
            return
        }

        switch authorizationStatus() {
        case .authorized:
            interruptionMessage = nil
            state = .ready
        case .denied:
            interruptionMessage = nil
            state = .denied
        case .restricted:
            interruptionMessage = nil
            state = .restricted
        case .notDetermined:
            await performPermissionRequest()
        @unknown default:
            interruptionMessage = nil
            state = .denied
        }
    }

    /// Explicit entry point for the "Allow Camera Access" button when in `.needsPermission`.
    func requestPermissionIfNeeded() async {
        await prepare()
    }

    /// Re-reads current authorization status without triggering a new system prompt
    /// (for example, when returning from Settings on `scenePhase == .active`).
    func refreshStatus() {
        guard !requestInFlight else { return }
        guard hasVideoDevice() else {
            interruptionMessage = nil
            state = .unavailable(Self.noCameraReason)
            return
        }

        switch authorizationStatus() {
        case .authorized:
            if case .unavailable = state {
                return
            }
            interruptionMessage = nil
            state = .ready
        case .denied:
            interruptionMessage = nil
            state = .denied
        case .restricted:
            interruptionMessage = nil
            state = .restricted
        case .notDetermined:
            interruptionMessage = nil
            state = .needsPermission
        @unknown default:
            interruptionMessage = nil
            state = .denied
        }
    }

    func markUnavailable(_ reason: String) {
        interruptionMessage = nil
        state = .unavailable(reason)
    }

    func handleInterruption(_ reason: AVCaptureSession.InterruptionReason?) {
        interruptionMessage = QRCameraInterruption.message(for: reason)
    }

    func handleInterruptionEnded() {
        interruptionMessage = nil
    }

    private func performPermissionRequest() async {
        interruptionMessage = nil
        state = .needsPermission
        requestInFlight = true
        let granted = await requestAccess()
        requestInFlight = false

        guard hasVideoDevice() else {
            state = .unavailable(Self.noCameraReason)
            return
        }

        if granted {
            state = .ready
            return
        }

        switch authorizationStatus() {
        case .authorized:
            state = .ready
        case .restricted:
            state = .restricted
        case .denied, .notDetermined:
            state = .denied
        @unknown default:
            state = .denied
        }
    }
}

/// SwiftUI bridge for the native `AVFoundation` QR code camera preview.
struct QRCameraPreviewView: UIViewControllerRepresentable {
    let scanGate: QRScanGate
    let onCode: @MainActor (String) -> Void
    let onUnavailable: @MainActor (String) -> Void
    let onInterruption: @MainActor (AVCaptureSession.InterruptionReason?) -> Void
    let onInterruptionEnded: @MainActor () -> Void

    func makeUIViewController(context: Context) -> QRCameraViewController {
        QRCameraViewController(
            scanGate: scanGate,
            onCode: onCode,
            onUnavailable: onUnavailable,
            onInterruption: onInterruption,
            onInterruptionEnded: onInterruptionEnded
        )
    }

    func updateUIViewController(_ controller: QRCameraViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: QRCameraViewController, coordinator: ()) {
        controller.tearDown()
    }
}

/// Hosts an `AVCaptureVideoPreviewLayer` and coordinates rotation, lifecycle, and interruptions.
@MainActor
final class QRCameraViewController: UIViewController {
    private let worker: CaptureSessionWorker
    private let observers = ObserverBag()
    private let onCode: @MainActor (String) -> Void
    private let onInterruption: @MainActor (AVCaptureSession.InterruptionReason?) -> Void
    private let onInterruptionEnded: @MainActor () -> Void
    private let onUnavailable: @MainActor (String) -> Void

    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var isVisible = false
    private var isTornDown = false

    init(
        scanGate: QRScanGate,
        onCode: @escaping @MainActor (String) -> Void,
        onUnavailable: @escaping @MainActor (String) -> Void,
        onInterruption: @escaping @MainActor (AVCaptureSession.InterruptionReason?) -> Void,
        onInterruptionEnded: @escaping @MainActor () -> Void
    ) {
        self.onCode = onCode
        self.onUnavailable = onUnavailable
        self.onInterruption = onInterruption
        self.onInterruptionEnded = onInterruptionEnded
        self.worker = CaptureSessionWorker(scanGate: scanGate)
        super.init(nibName: nil, bundle: nil)
        self.worker.setHandlers(
            onCode: { [weak self] payload in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.onCode(payload)
                }
            },
            onUnavailable: { [weak self] reason in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.onUnavailable(reason)
                }
            }
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        observers.removeAll()
        worker.clearHandlers()
        worker.stop()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let layer = AVCaptureVideoPreviewLayer(session: worker.session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer

        installObservers()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer?.frame = view.bounds
        CATransaction.commit()
        if let coordinator = rotationCoordinator {
            applyPreviewRotationAngle(coordinator.videoRotationAngleForHorizonLevelPreview)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !isTornDown else { return }
        isVisible = true
        worker.start { [weak self] deviceBox in
            Task { @MainActor [weak self] in
                self?.attachRotationCoordinator(for: deviceBox.value)
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isVisible = false
        worker.stop()
    }

    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        isVisible = false
        rotationObservation?.invalidate()
        rotationObservation = nil
        rotationCoordinator = nil
        observers.removeAll()
        worker.clearHandlers()
        worker.stop()
    }

    private func attachRotationCoordinator(for device: AVCaptureDevice) {
        guard !isTornDown, let previewLayer else { return }
        rotationObservation?.invalidate()
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotationCoordinator = coordinator
        applyPreviewRotationAngle(coordinator.videoRotationAngleForHorizonLevelPreview)
        rotationObservation = coordinator.observe(
            \.videoRotationAngleForHorizonLevelPreview,
            options: [.initial, .new]
        ) { [weak self] observed, _ in
            let angle = observed.videoRotationAngleForHorizonLevelPreview
            Task { @MainActor [weak self] in
                self?.applyPreviewRotationAngle(angle)
            }
        }
    }

    private func applyPreviewRotationAngle(_ angle: CGFloat) {
        guard let connection = previewLayer?.connection,
              connection.isVideoRotationAngleSupported(angle) else {
            return
        }
        connection.videoRotationAngle = angle
    }

    private func installObservers() {
        let center = NotificationCenter.default
        let session = worker.session

        observers.add(center.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let reason = QRCameraInterruption.reason(from: notification.userInfo)
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                self.onInterruption(reason)
            }
        })

        observers.add(center.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                self.onInterruptionEnded()
            }
        })

        observers.add(center.addObserver(
            forName: AVCaptureSession.didStartRunningNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                self.onInterruptionEnded()
            }
        })

        observers.add(center.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let errorCode = (notification.userInfo?[AVCaptureSessionErrorKey] as? AVError)?.code
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                if errorCode == .mediaServicesWereReset {
                    if self.isVisible {
                        self.worker.restartIfConfigured()
                    }
                } else {
                    self.worker.stop()
                    self.onUnavailable("The camera stopped unexpectedly. Try reopening the scanner or paste the pairing URI.")
                }
            }
        })

        observers.add(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.worker.stop()
            }
        })

        observers.add(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isVisible, !self.isTornDown else { return }
                self.worker.restartIfConfigured()
            }
        })
    }
}

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

private final class SessionHandle: @unchecked Sendable {
    let session = AVCaptureSession()
}

private final class ObserverBag: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [NSObjectProtocol] = []

    deinit {
        removeAll()
    }

    func add(_ token: NSObjectProtocol) {
        lock.withLock {
            tokens.append(token)
        }
    }

    func removeAll() {
        let removed = lock.withLock { () -> [NSObjectProtocol] in
            let current = tokens
            tokens.removeAll()
            return current
        }
        let center = NotificationCenter.default
        for token in removed {
            center.removeObserver(token)
        }
    }
}

/// Owns all `AVCaptureSession` mutations on a dedicated serial queue so the main thread never blocks.
private final class CaptureSessionWorker: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    private let sessionHandle = SessionHandle()
    private let sessionQueue = DispatchQueue(label: "dev.shuv.sidecarchy.qr-camera")
    private let metadataQueue = DispatchQueue(label: "dev.shuv.sidecarchy.qr-metadata")
    private let scanGate: QRScanGate
    private let handlerLock = NSLock()
    private var onCode: (@Sendable (String) -> Void)?
    private var onUnavailable: (@Sendable (String) -> Void)?

    // Accessed strictly on `sessionQueue`.
    private var isConfigured = false
    private var configurationFailed = false
    private var shouldRun = false

    var session: AVCaptureSession { sessionHandle.session }

    init(scanGate: QRScanGate) {
        self.scanGate = scanGate
        super.init()
    }

    func setHandlers(
        onCode: @escaping @Sendable (String) -> Void,
        onUnavailable: @escaping @Sendable (String) -> Void
    ) {
        handlerLock.withLock {
            self.onCode = onCode
            self.onUnavailable = onUnavailable
        }
    }

    func clearHandlers() {
        handlerLock.withLock {
            onCode = nil
            onUnavailable = nil
        }
    }

    deinit {
        let handle = sessionHandle
        sessionQueue.async {
            if handle.session.isRunning {
                handle.session.stopRunning()
            }
        }
    }

    func start(onDeviceConfigured: @escaping @Sendable (UncheckedSendableBox<AVCaptureDevice>) -> Void) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.shouldRun = true
            guard !self.configurationFailed else { return }
            if !self.isConfigured {
                guard let device = self.configureSession() else { return }
                self.isConfigured = true
                onDeviceConfigured(UncheckedSendableBox(value: device))
            }
            guard self.shouldRun, !self.session.isRunning else { return }
            self.session.startRunning()
        }
    }

    func restartIfConfigured() {
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, !self.configurationFailed else { return }
            self.shouldRun = true
            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    func stop() {
        let handle = sessionHandle
        sessionQueue.async { [weak self] in
            self?.shouldRun = false
            if handle.session.isRunning {
                handle.session.stopRunning()
            }
        }
    }

    private func configureSession() -> AVCaptureDevice? {
        guard let device = QRScannerAccessModel.defaultVideoDevice() else {
            failConfiguration(QRScannerAccessModel.noCameraReason)
            return nil
        }

        configureAutofocus(on: device)

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            failConfiguration("Could not access the camera for QR scanning. Copy the pairing URI from your Linux computer and paste it here.")
            return nil
        }

        let session = self.session
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        guard session.canAddInput(input) else {
            failConfiguration("Could not configure the camera input. Copy the pairing URI from your Linux computer and paste it here.")
            return nil
        }
        session.addInput(input)

        let metadataOutput = AVCaptureMetadataOutput()
        guard session.canAddOutput(metadataOutput) else {
            failConfiguration("Could not configure QR code detection. Copy the pairing URI from your Linux computer and paste it here.")
            return nil
        }
        session.addOutput(metadataOutput)

        guard metadataOutput.availableMetadataObjectTypes.contains(.qr) else {
            failConfiguration("This camera does not support QR code scanning. Copy the pairing URI from your Linux computer and paste it here.")
            return nil
        }
        metadataOutput.metadataObjectTypes = [.qr]
        metadataOutput.setMetadataObjectsDelegate(self, queue: metadataQueue)

        if session.isMultitaskingCameraAccessSupported {
            session.isMultitaskingCameraAccessEnabled = true
        }

        return device
    }

    private func configureAutofocus(on device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isAutoFocusRangeRestrictionSupported {
                device.autoFocusRangeRestriction = .near
            }
        } catch {
            // Non-fatal: continue scanning with the device's default focus settings.
        }
    }

    private func failConfiguration(_ reason: String) {
        configurationFailed = true
        let handler = handlerLock.withLock { onUnavailable }
        handler?(reason)
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        for object in metadataObjects {
            guard let readable = object as? AVMetadataMachineReadableCodeObject,
                  readable.type == .qr,
                  let payload = scanGate.accept(readable.stringValue) else {
                continue
            }
            stop()
            let handler = handlerLock.withLock { onCode }
            handler?(payload)
            return
        }
    }
}
