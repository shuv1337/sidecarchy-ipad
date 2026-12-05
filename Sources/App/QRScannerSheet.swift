import AVFoundation
import SwiftUI
import VisionKit

struct QRScannerSheet: View {
    let model: AppModel
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var submitted = false
    @State private var scannerAvailable = false
    @State private var cameraAccessDenied = false
    @State private var pasteEmpty = false

    var body: some View {
        NavigationStack {
            Group {
                if submitted {
                    pairingStatus
                } else if model.preparingLocalNetwork {
                    VStack(spacing: 16) {
                        Image(systemName: "network").font(.largeTitle).foregroundStyle(Color.accentColor)
                        Text("Allow local network access").font(.headline)
                        Text("This lets your Linux computer find this iPad during pairing.")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                        Button("Continue", action: model.continueToScanner).buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: 350)
                    .padding(24)
                } else {
                    scanner
                }
            }
            .navigationTitle(submitted ? "Pair Computer" : "Scan Pairing QR Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if case .paired = model.pairing.state {
                        Button("Done", action: model.endPairing)
                    } else {
                        Button("Cancel", action: model.endPairing)
                    }
                }
            }
        }
    }

    private var scanner: some View {
        VStack(spacing: 0) {
            if scannerAvailable {
                BarcodeScanner(onCode: submit, onUnavailable: { scannerAvailable = false })
                    .frame(maxHeight: .infinity)
                    .accessibilityLabel("Pairing QR code camera")
            } else if cameraAccessDenied {
                ContentUnavailableView(
                    "Camera access is off", systemImage: "camera.fill",
                    description: Text("Allow camera access in Settings to scan a code, or paste the pairing URI from your Linux computer.")
                )
            } else {
                ContentUnavailableView(
                    "Scan or paste a pairing code", systemImage: "qrcode",
                    description: Text("Open the pairing screen on your Linux computer. If a camera is unavailable, copy its pairing URI and paste it here.")
                )
            }
            VStack(spacing: 8) {
                if scannerAvailable {
                    Text("Point the camera at the QR code on your Linux computer.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if cameraAccessDenied {
                    Button("Open Settings", systemImage: "gear") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .buttonStyle(.bordered)
                }
                Button("Paste Pairing URI", systemImage: "clipboard") {
                    if let text = UIPasteboard.general.string, !text.isEmpty { submit(text) }
                    else { pasteEmpty = true }
                }
                .buttonStyle(.bordered)
                if pasteEmpty {
                    Text("Copy the pairing URI on your computer first.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding()
            .background(.regularMaterial)
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            if DataScannerViewController.isSupported,
               AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
            }
            guard !Task.isCancelled else { return }
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            cameraAccessDenied = status == .denied || status == .restricted
            scannerAvailable = status == .authorized && DataScannerViewController.isSupported
                && DataScannerViewController.isAvailable
        }
    }

    private func submit(_ text: String) {
        guard !submitted else { return }
        submitted = true
        pasteEmpty = false
        model.submitPairingCode(text)
    }

    private var pairingStatus: some View {
        Form {
            switch model.pairing.state {
            case .scanning:
                ProgressView("Starting secure pairing…")
            case .waitingForComputer(_, _, _, let iPadPin, let senderPin, _):
                Section {
                    Label("Waiting for computer…", systemImage: "wifi")
                } footer: {
                    Text("Keep the pairing screen open on your computer while it looks for this iPad.")
                }
                verification(iPadPin: iPadPin, senderPin: senderPin)
                endpoints
            case .awaitingConfirmation(let iPadPin, let senderPin):
                Section {
                    Label("Confirm on your computer…", systemImage: "checkmark.shield")
                } footer: {
                    Text("Check that the fingerprints match, then confirm on the Linux pairing screen.")
                }
                verification(iPadPin: iPadPin, senderPin: senderPin)
            case .paired(let sender):
                Section {
                    Label("Paired!", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    LabeledContent("Computer", value: sender.displayName)
                }
            case .failed(let message):
                Section {
                    Label("Pairing did not complete", systemImage: "exclamationmark.circle")
                    Text(message).foregroundStyle(.secondary)
                    Button("Try Another Code") {
                        model.pairing.cancel()
                        submitted = false
                    }
                }
            }
        }
    }

    private func verification(iPadPin: String, senderPin: String) -> some View {
        Section("Verify this connection") {
            LabeledContent(model.displayName) { Text(iPadPin).monospaced() }
            LabeledContent("Linux computer") { Text(senderPin).monospaced() }
            LabeledContent("Time remaining") {
                Text("\(model.pairing.secondsRemaining) s").monospacedDigit()
            }
        }
    }

    private var endpoints: some View {
        Section {
            if model.pairing.localEndpoints.isEmpty {
                Text("No local network addresses are available.").foregroundStyle(.secondary)
            }
            ForEach(model.pairing.localEndpoints, id: \.self) { endpoint in
                Button {
                    UIPasteboard.general.string = endpoint
                } label: {
                    Label(endpoint, systemImage: "document.on.document")
                        .font(.system(.subheadline, design: .monospaced))
                }
                .accessibilityLabel("Copy \(endpoint)")
            }
        } header: {
            Text("Manual or Tailscale address")
        } footer: {
            Text("If discovery does not work, enter one of these addresses in the manual-dial field on Linux.")
        }
    }
}

private struct BarcodeScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onUnavailable: () -> Void

    func makeUIViewController(context: Context) -> ScannerContainer {
        ScannerContainer(onCode: onCode, onUnavailable: onUnavailable)
    }

    func updateUIViewController(_ controller: ScannerContainer, context: Context) {}

    final class ScannerContainer: UIViewController, DataScannerViewControllerDelegate {
        private let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            recognizesMultipleItems: false, isHighlightingEnabled: true
        )
        private let onCode: (String) -> Void
        private let onUnavailable: () -> Void

        init(onCode: @escaping (String) -> Void, onUnavailable: @escaping () -> Void) {
            self.onCode = onCode
            self.onUnavailable = onUnavailable
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func viewDidLoad() {
            super.viewDidLoad()
            scanner.delegate = self
            addChild(scanner)
            scanner.view.frame = view.bounds
            scanner.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(scanner.view)
            scanner.didMove(toParent: self)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            do { try scanner.startScanning() }
            catch { onUnavailable() }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            scanner.stopScanning()
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            guard case .barcode(let barcode)? = addedItems.first, let text = barcode.payloadStringValue else { return }
            dataScanner.stopScanning()
            onCode(text)
        }

        func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            onUnavailable()
        }
    }
}
