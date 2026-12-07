import SwiftUI

struct HomeView: View {
    @Bindable var model: AppModel
    @State private var unpairCandidate: PairedSender?
    @State private var nameDraft = ""
    @State private var diagnosticsExpanded = false

    var body: some View {
        NavigationStack {
            List {
                connectionSection
                computersSection
                deviceSection
                diagnosticsSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Sidecarchy")
        }
        .onAppear {
            model.onAppear()
            nameDraft = model.displayName
        }
        .sheet(isPresented: $model.isPairingPresented, onDismiss: model.endPairing) {
            QRScannerSheet(model: model)
        }
        .confirmationDialog("Unpair computer?", isPresented: Binding(
            get: { unpairCandidate != nil },
            set: { if !$0 { unpairCandidate = nil } }
        ), titleVisibility: .visible, presenting: unpairCandidate) { sender in
            Button("Unpair", role: .destructive) { model.unpair(sender) }
        } message: { sender in
            Text("\(sender.displayName) will lose encrypted Wi-Fi access to this iPad.")
        }
        .alert("Sidecarchy", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private var connectionSection: some View {
        Section {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    Text(connectionTitle).font(.headline)
                    Text(connectionDetail).font(.subheadline).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: model.wifiListeningPort == nil ? "cable.connector" : "lock.shield")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
            }
            .padding(.vertical, 6)

            Button("Scan QR to Pair Computer", systemImage: "qrcode.viewfinder", action: model.openPairing)
                .font(.body.weight(.semibold))
                .disabled(model.identity == nil)

            Toggle("Encrypted Wi-Fi Receive", isOn: Binding(
                get: { model.wifiEnabled }, set: model.setWiFiEnabled
            ))
            .disabled(model.identity == nil && !model.wifiEnabled)

            if model.wifiEnabled, let identity = model.identity {
                LabeledContent("Wi-Fi port / fingerprint") {
                    Text(verbatim: Self.wifiPortFingerprintText(
                        port: model.wifiListeningPort ?? model.streamingPort,
                        fingerprintShort: identity.fingerprint.short
                    ))
                    .font(.system(.subheadline, design: .monospaced))
                }
            }
        } footer: {
            Text("Only paired computers can connect over encrypted Wi-Fi (TLS 1.3).")
        }
    }

    private var connectionTitle: String {
        if model.snapshot.phase == .handshaking { return "Connecting…" }
        if model.usbReady {
            return model.wifiListeningPort == nil ? "Ready on USB-C" : "Ready on USB-C & Encrypted Wi-Fi"
        }
        if model.wifiListeningPort != nil { return "Ready on Encrypted Wi-Fi" }
        return model.wifiEnabled ? "Preparing to receive…" : "Encrypted Wi-Fi Off"
    }

    private var connectionDetail: String {
        if model.snapshot.phase == .handshaking { return "Waiting for the computer to start the display." }
        if !model.wifiEnabled { return "Encrypted Wi-Fi is off." }
        if model.wifiListeningPort == nil { return "Encrypted Wi-Fi is not listening. See Diagnostics for details." }
        if model.pairedSenders.isEmpty { return "Pair a computer to connect over Wi-Fi." }
        return "Choose this iPad on your paired Linux computer."
    }

    private var computersSection: some View {
        Section("Paired Computers") {
            if model.pairedSendersUnavailable {
                Button("Retry loading paired computers", action: model.loadIdentity)
            } else if model.pairedSenders.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No paired computers").font(.headline)
                    Text("USB-C works automatically. To use Wi-Fi, display a pairing QR code on your Linux computer and scan it here.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
            ForEach(model.pairedSenders) { sender in
                ViewThatFits(in: .horizontal) {
                    HStack {
                        senderDetails(sender)
                        Spacer()
                        unpairButton(sender)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        senderDetails(sender)
                        unpairButton(sender)
                    }
                }
                .swipeActions(allowsFullSwipe: false) {
                    Button("Unpair", systemImage: "link.badge.minus", role: .destructive) {
                        unpairCandidate = sender
                    }
                }
            }
        }
    }

    private func senderDetails(_ sender: PairedSender) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(sender.displayName).font(.headline)
            Text(sender.spkiSHA256.short).font(.system(.subheadline, design: .monospaced))
            Text("Paired \(sender.pairedAt.formatted(.dateTime.year().month().day().hour().minute()))")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private func unpairButton(_ sender: PairedSender) -> some View {
        Button("Unpair", role: .destructive) { unpairCandidate = sender }
            .buttonStyle(.bordered)
            .accessibilityLabel("Unpair \(sender.displayName)")
    }

    private var deviceSection: some View {
        Section("This iPad") {
            LabeledContent {
                TextField("Sidecarchy", text: $nameDraft)
                    .accessibilityLabel("Display Name")
                    .multilineTextAlignment(.trailing)
                    .submitLabel(.done)
                    .onSubmit(saveName)
            } label: {
                Text("Display Name")
            }
            if nameDraft != model.displayName {
                Button("Save Display Name", action: saveName)
            }
            if let identity = model.identity {
                LabeledContent("Derived ID") {
                    Text(identity.deviceID)
                        .font(.system(.footnote, design: .monospaced))
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
                LabeledContent("Fingerprint") {
                    Text(identity.fingerprint.short).monospaced().textSelection(.enabled)
                }
                Label(identity.backing.displayName, systemImage: "lock.shield")
                    .foregroundStyle(.secondary)
            } else if model.identityUnavailable {
                Button("Retry loading this iPad’s identity", action: model.loadIdentity)
            }
        }
    }

    private func saveName() {
        model.setDisplayName(nameDraft)
        nameDraft = model.displayName
    }

    static func wifiPortFingerprintText(port: UInt16, fingerprintShort: String) -> String {
        ":\(String(port)) · \(fingerprintShort)"
    }

    private var diagnosticsSection: some View {
        Section {
            DisclosureGroup("Diagnostics", isExpanded: $diagnosticsExpanded) {
                if model.log.isEmpty {
                    Text("No recent events").foregroundStyle(.secondary)
                }
                ForEach(model.log.suffix(12).reversed()) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.date.formatted(.dateTime.hour().minute().second()))
                            .monospacedDigit().foregroundStyle(.secondary)
                        Text(entry.text).textSelection(.enabled)
                    }
                    .font(.caption)
                }
            }
        }
    }
}
