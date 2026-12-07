import SwiftUI

struct QRScannerSheet: View {
    let model: AppModel
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var submitted = false
    @State private var pasteEmpty = false
    @State private var accessModel = QRScannerAccessModel()
    @State private var scanGate = QRScanGate()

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
            scannerContent
            VStack(spacing: 8) {
                if accessModel.state == .ready {
                    Text("Point the camera at the QR code on your Linux computer.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if accessModel.state == .needsPermission {
                    Button("Allow Camera Access", systemImage: "camera") {
                        Task { await accessModel.requestPermissionIfNeeded() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(accessModel.requestInFlight)
                }
                if accessModel.state == .denied {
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
        .onAppear {
            scanGate.reset()
            accessModel.handleInterruptionEnded()
            Task { await accessModel.prepare() }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                accessModel.refreshStatus()
            }
        }
    }

    @ViewBuilder
    private var scannerContent: some View {
        switch accessModel.state {
        case .checking:
            ProgressView("Checking camera access…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready:
            ZStack {
                QRCameraPreviewView(
                    scanGate: scanGate,
                    onCode: submit,
                    onUnavailable: { accessModel.markUnavailable($0) },
                    onInterruption: { accessModel.handleInterruption($0) },
                    onInterruptionEnded: { accessModel.handleInterruptionEnded() }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel("Pairing QR code camera")

                if let interruptionMessage = accessModel.interruptionMessage {
                    ContentUnavailableView(
                        "Camera paused",
                        systemImage: "exclamationmark.triangle",
                        description: Text(interruptionMessage)
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.ultraThinMaterial)
                }
            }
        case .needsPermission:
            ContentUnavailableView(
                "Allow camera access",
                systemImage: "camera.viewfinder",
                description: Text("Allow Sidecarchy to use the camera to scan the pairing QR code on your Linux computer, or paste the pairing URI below.")
            )
        case .denied:
            ContentUnavailableView(
                "Camera access is off",
                systemImage: "camera.fill",
                description: Text("Allow camera access in Settings to scan a code, or paste the pairing URI from your Linux computer.")
            )
        case .restricted:
            ContentUnavailableView(
                "Camera access is restricted",
                systemImage: "lock.shield",
                description: Text("Camera access is restricted by Screen Time or a device profile. Copy the pairing URI from your Linux computer and paste it here.")
            )
        case .unavailable(let reason):
            ContentUnavailableView(
                "Camera unavailable",
                systemImage: "qrcode",
                description: Text(reason)
            )
        }
    }

    private func submit(_ text: String) {
        guard !submitted, model.isPairingPresented else { return }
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
                        scanGate.reset()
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
