import AVFoundation
import XCTest
@testable import Sidecarchy

@MainActor
final class QRScannerTests: XCTestCase {
    func testNotDeterminedWithVideoDeviceRequestsAccessAndBecomesReadyWhenGranted() async {
        var status: AVAuthorizationStatus = .notDetermined
        var requestCount = 0
        let model = QRScannerAccessModel(
            authorizationStatus: { status },
            requestAccess: {
                requestCount += 1
                status = .authorized
                return true
            },
            hasVideoDevice: { true }
        )

        await model.prepare()

        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(model.state, .ready)
        XCTAssertFalse(model.requestInFlight)
    }

    func testNotDeterminedWithVideoDeviceBecomesDeniedWhenRefused() async {
        var status: AVAuthorizationStatus = .notDetermined
        var requestCount = 0
        let model = QRScannerAccessModel(
            authorizationStatus: { status },
            requestAccess: {
                requestCount += 1
                status = .denied
                return false
            },
            hasVideoDevice: { true }
        )

        await model.prepare()

        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(model.state, .denied)
        XCTAssertFalse(model.requestInFlight)
    }

    func testNotDeterminedWithoutVideoDeviceBecomesUnavailableWithoutRequestingAccess() async {
        var requestCount = 0
        let model = QRScannerAccessModel(
            authorizationStatus: { .notDetermined },
            requestAccess: {
                requestCount += 1
                return true
            },
            hasVideoDevice: { false }
        )

        await model.prepare()

        XCTAssertEqual(requestCount, 0)
        XCTAssertEqual(model.state, .unavailable(QRScannerAccessModel.noCameraReason))
    }

    func testDeniedAndRestrictedTransitionDirectlyWithoutRequestingAccess() async {
        var deniedRequestCount = 0
        let deniedModel = QRScannerAccessModel(
            authorizationStatus: { .denied },
            requestAccess: {
                deniedRequestCount += 1
                return true
            },
            hasVideoDevice: { true }
        )

        await deniedModel.prepare()
        XCTAssertEqual(deniedRequestCount, 0)
        XCTAssertEqual(deniedModel.state, .denied)

        var restrictedRequestCount = 0
        let restrictedModel = QRScannerAccessModel(
            authorizationStatus: { .restricted },
            requestAccess: {
                restrictedRequestCount += 1
                return true
            },
            hasVideoDevice: { true }
        )

        await restrictedModel.prepare()
        XCTAssertEqual(restrictedRequestCount, 0)
        XCTAssertEqual(restrictedModel.state, .restricted)
    }

    func testRefreshStatusReturningFromSettingsActivatesCameraWithoutReprompting() async {
        var status: AVAuthorizationStatus = .denied
        var requestCount = 0
        let model = QRScannerAccessModel(
            authorizationStatus: { status },
            requestAccess: {
                requestCount += 1
                return true
            },
            hasVideoDevice: { true }
        )

        await model.prepare()
        XCTAssertEqual(model.state, .denied)

        status = .authorized
        model.refreshStatus()

        XCTAssertEqual(requestCount, 0)
        XCTAssertEqual(model.state, .ready)
    }

    func testRefreshStatusWhenNotDeterminedShowsNeedsPermissionWithoutPrompting() {
        var requestCount = 0
        let model = QRScannerAccessModel(
            authorizationStatus: { .notDetermined },
            requestAccess: {
                requestCount += 1
                return true
            },
            hasVideoDevice: { true }
        )

        model.refreshStatus()

        XCTAssertEqual(requestCount, 0)
        XCTAssertEqual(model.state, .needsPermission)
    }

    func testConcurrentPrepareCallsDeduplicateInFlightPermissionRequest() async {
        var requestCount = 0
        var resumePrompt: CheckedContinuation<Bool, Never>?
        var promptStarted: CheckedContinuation<Void, Never>?

        let model = QRScannerAccessModel(
            authorizationStatus: { .notDetermined },
            requestAccess: {
                requestCount += 1
                return await withCheckedContinuation { continuation in
                    resumePrompt = continuation
                    promptStarted?.resume()
                    promptStarted = nil
                }
            },
            hasVideoDevice: { true }
        )

        let first = Task { await model.prepare() }
        if resumePrompt == nil {
            await withCheckedContinuation { continuation in
                promptStarted = continuation
            }
        }

        XCTAssertTrue(model.requestInFlight)
        XCTAssertEqual(model.state, .needsPermission)

        let second = Task { await model.prepare() }
        let third = Task { await model.requestPermissionIfNeeded() }
        await second.value
        await third.value

        // Returning active while the permission alert is still open must not clobber state or re-prompt.
        model.refreshStatus()
        XCTAssertEqual(requestCount, 1)
        XCTAssertTrue(model.requestInFlight)

        resumePrompt?.resume(returning: true)
        await first.value

        XCTAssertEqual(requestCount, 1)
        XCTAssertFalse(model.requestInFlight)
        XCTAssertEqual(model.state, .ready)
    }

    func testMarkUnavailablePreservedAcrossActiveRefreshWhileAuthorized() {
        let model = QRScannerAccessModel(
            authorizationStatus: { .authorized },
            requestAccess: { true },
            hasVideoDevice: { true }
        )
        model.refreshStatus()
        XCTAssertEqual(model.state, .ready)

        model.handleInterruption(.videoDeviceInUseByAnotherClient)
        XCTAssertNotNil(model.interruptionMessage)

        model.markUnavailable("Camera input unavailable")
        XCTAssertEqual(model.state, .unavailable("Camera input unavailable"))
        XCTAssertNil(model.interruptionMessage)

        model.refreshStatus()
        XCTAssertEqual(model.state, .unavailable("Camera input unavailable"))
    }

    func testQRScanGateEmitsFirstNonEmptyPayloadOnceAndRearmsOnReset() {
        let gate = QRScanGate()

        XCTAssertNil(gate.accept(nil))
        XCTAssertNil(gate.accept(""))
        XCTAssertNil(gate.accept("   \n\t  "))

        XCTAssertEqual(gate.accept("  sidecarchy://pair?v=1  \n"), "sidecarchy://pair?v=1")
        XCTAssertNil(gate.accept("sidecarchy://pair?v=2"))
        XCTAssertNil(gate.accept("sidecarchy://pair?v=1"))

        gate.reset()

        XCTAssertNil(gate.accept("   "))
        XCTAssertEqual(gate.accept("sidecarchy://pair?v=3"), "sidecarchy://pair?v=3")
        XCTAssertNil(gate.accept("sidecarchy://pair?v=4"))
    }

    func testInterruptionReasonMappingAndClearingOnEnd() {
        let splitView = QRCameraInterruption.message(for: .videoDeviceNotAvailableWithMultipleForegroundApps)
        XCTAssertTrue(splitView.localizedCaseInsensitiveContains("Split View"))
        XCTAssertTrue(splitView.localizedCaseInsensitiveContains("paste"))

        let inUse = QRCameraInterruption.message(for: .videoDeviceInUseByAnotherClient)
        XCTAssertTrue(inUse.localizedCaseInsensitiveContains("another app"))
        XCTAssertTrue(inUse.localizedCaseInsensitiveContains("paste"))

        let pressure = QRCameraInterruption.message(for: .videoDeviceNotAvailableDueToSystemPressure)
        XCTAssertFalse(pressure.isEmpty)

        let background = QRCameraInterruption.message(for: .videoDeviceNotAvailableInBackground)
        XCTAssertTrue(background.localizedCaseInsensitiveContains("background"))

        let fallback = QRCameraInterruption.message(for: nil)
        XCTAssertFalse(fallback.isEmpty)

        let parsed = QRCameraInterruption.reason(from: [
            AVCaptureSessionInterruptionReasonKey: AVCaptureSession.InterruptionReason.videoDeviceNotAvailableWithMultipleForegroundApps.rawValue,
        ])
        XCTAssertEqual(parsed, .videoDeviceNotAvailableWithMultipleForegroundApps)
        XCTAssertNil(QRCameraInterruption.reason(from: nil))

        let model = QRScannerAccessModel(
            authorizationStatus: { .authorized },
            requestAccess: { true },
            hasVideoDevice: { true }
        )
        model.refreshStatus()
        XCTAssertNil(model.interruptionMessage)

        model.handleInterruption(.videoDeviceNotAvailableWithMultipleForegroundApps)
        XCTAssertEqual(model.interruptionMessage, splitView)

        model.handleInterruptionEnded()
        XCTAssertNil(model.interruptionMessage)
    }

    func testPrepareAndRefreshClearStaleInterruptionMessageWhenAuthorized() async {
        let model = QRScannerAccessModel(
            authorizationStatus: { .authorized },
            requestAccess: { true },
            hasVideoDevice: { true }
        )

        await model.prepare()
        XCTAssertEqual(model.state, .ready)

        // Simulate Split View interruption followed by returning to scanner via prepare().
        model.handleInterruption(.videoDeviceNotAvailableWithMultipleForegroundApps)
        XCTAssertNotNil(model.interruptionMessage)

        await model.prepare()
        XCTAssertEqual(model.state, .ready)
        XCTAssertNil(model.interruptionMessage)

        // Simulate interruption followed by active-scene refreshStatus().
        model.handleInterruption(.videoDeviceInUseByAnotherClient)
        XCTAssertNotNil(model.interruptionMessage)

        model.refreshStatus()
        XCTAssertEqual(model.state, .ready)
        XCTAssertNil(model.interruptionMessage)

        // Simulate interruption -> markUnavailable -> fresh prepare() recovery.
        model.handleInterruption(.videoDeviceNotAvailableWithMultipleForegroundApps)
        model.markUnavailable("Camera interrupted")
        XCTAssertNil(model.interruptionMessage)

        await model.prepare()
        XCTAssertEqual(model.state, .ready)
        XCTAssertNil(model.interruptionMessage)
    }

    func testAppBundleContainsCameraUsageDescription() throws {
        let description = try XCTUnwrap(
            Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") as? String,
            "Sidecarchy.app Info.plist must define NSCameraUsageDescription"
        )
        XCTAssertFalse(description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        let disallowedPhrase = ["apple", "side" + "car"].joined(separator: " ")
        XCTAssertFalse(
            description.localizedCaseInsensitiveContains(disallowedPhrase),
            "NSCameraUsageDescription must not reference restricted terminology"
        )
    }
}
