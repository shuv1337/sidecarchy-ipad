import SwiftUI

/// Phase 0 diagnostic screen: identity, addresses, listener controls, and a live handshake log.
struct Phase0View: View {
    @Bindable var model: Phase0Model

    var body: some View {
        NavigationStack {
            Form {
                sessionSection
                identitySection
                networkSection
                senderSection
                logSection
            }
            .navigationTitle("Sidecarchy")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Refresh", systemImage: "arrow.clockwise") { model.refreshAddresses() }
                }
            }
        }
        .onAppear { model.onAppear() }
    }

    // MARK: Sections

    private var sessionSection: some View {
        Section {
            LabeledContent("State") {
                Text(sessionStateText).foregroundStyle(model.snapshot.isActive ? .green : .secondary)
            }
            LabeledContent("Display") {
                let g = model.snapshot.geometry
                Text("\(g.pixelsWide)×\(g.pixelsHigh) @\(String(format: "%.0f", g.scale))x").monospacedDigit()
            }
            if model.snapshot.isActive {
                Button("Disconnect", role: .destructive) { model.disconnect() }
            }
        } header: {
            Text("Display session")
        } footer: {
            Text("Pin a Linux sender below and start the Wi-Fi listener, or connect over USB-C. The stream opens full screen once the sender welcomes this iPad.")
        }
    }

    private var sessionStateText: String {
        let s = model.snapshot
        let transport: String
        switch s.transport {
        case .wifi: transport = "Wi-Fi · \(s.tlsVersion ?? "TLS 1.3")\(s.peerFingerprint.map { " · \($0)" } ?? "")"
        case .usb: transport = "USB-C"
        case nil: transport = ""
        }
        switch s.phase {
        case .idle: return "Waiting for a sender"
        case .handshaking: return "Handshaking (\(transport))"
        case .streaming: return "Streaming (\(transport))"
        }
    }

    private var identitySection: some View {
        Section("Identity") {
            if let id = model.identity {
                LabeledContent("Key backing") {
                    Label(id.backing.displayName, systemImage: id.backing == .secureEnclave ? "lock.shield.fill" : "key.fill")
                        .foregroundStyle(id.backing == .secureEnclave ? .green : .orange)
                }
                if let note = id.secureEnclaveNote {
                    Text(note).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                }
                copyRow("receiver_id", id.deviceID)
                copyRow("spki_sha256", id.fingerprint.base64URL)
                LabeledContent("Short fingerprint") {
                    Text(id.fingerprint.short).font(.system(.title3, design: .monospaced)).bold()
                }
                Button("Regenerate identity", role: .destructive) { model.regenerateIdentity() }
            } else if let error = model.identityError {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
                Button("Retry") { model.loadIdentity() }
            } else {
                ProgressView()
            }
        }
    }

    private var networkSection: some View {
        Section("Network") {
            if model.addresses.isEmpty {
                Text("No IPv4 addresses (Wi-Fi off?)").foregroundStyle(.secondary)
            }
            ForEach(model.addresses) { addr in
                Button {
                    model.selectedAddress = addr.address
                } label: {
                    HStack {
                        Image(systemName: model.probeHost == addr.address ? "largecircle.fill.circle" : "circle")
                        Text("\(addr.kind.rawValue) · \(addr.interface)").foregroundStyle(.secondary)
                        Spacer()
                        Text("\(addr.address):\(String(Wire.streamingPort))").font(.system(.body, design: .monospaced))
                    }
                }
                .buttonStyle(.plain)
            }
            LabeledContent("USB loopback :\(String(Wire.usbLoopbackPort))") {
                Text(model.usbStatus)
                    .foregroundStyle(model.usbListening ? .green : (model.usbStatus.hasPrefix("Failed") ? .red : .secondary))
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    private var senderSection: some View {
        Section {
            HStack {
                TextField("Linux sender_fp (base64url)", text: $model.senderFingerprintText)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Paste", systemImage: "doc.on.clipboard") { model.pasteSenderFingerprint() }
                    .buttonStyle(.bordered)
            }
            if !model.senderFingerprintText.isEmpty {
                if let pin = model.parsedSenderPin {
                    Label("Valid pin \(pin.short)", systemImage: "checkmark.seal").foregroundStyle(.green)
                } else {
                    Label("Not a 32-byte base64url fingerprint", systemImage: "xmark.octagon").foregroundStyle(.red)
                }
            }
            Toggle(isOn: Binding(get: { model.mtlsRunning }, set: { _ in model.toggleMTLS() })) {
                Text(model.mtlsRunning ? "Stop :\(String(Wire.streamingPort)) mTLS Listener" : "Start :\(String(Wire.streamingPort)) mTLS Listener")
            }
            .disabled(model.identity == nil || (!model.mtlsRunning && model.parsedSenderPin == nil))
            LabeledContent("Status") {
                Text(model.mtlsStatus).multilineTextAlignment(.trailing).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(model.probeCommand)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                Button("Copy Probe Command", systemImage: "terminal") { model.copyProbeCommand() }
                    .buttonStyle(.borderedProminent)
            }
        } header: {
            Text("Linux sender")
        }
    }

    private var logSection: some View {
        Section {
            if model.log.isEmpty {
                Text("No events yet").foregroundStyle(.secondary)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(model.log) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(entry.date, format: .dateTime.hour().minute().second())
                                    .foregroundStyle(.secondary)
                                Text(entry.text).foregroundStyle(color(entry.severity))
                            }
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .id(entry.id)
                        }
                    }
                }
                .frame(minHeight: 240, maxHeight: 420)
                .onChange(of: model.log.count) {
                    if let last = model.log.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        } header: {
            HStack {
                Text("Handshake log")
                Spacer()
                Button("Clear") { model.clearLog() }.font(.caption)
            }
        }
    }

    // MARK: Helpers

    private func copyRow(_ label: String, _ value: String) -> some View {
        LabeledContent(label) {
            HStack {
                Text(value).font(.system(.callout, design: .monospaced)).textSelection(.enabled).lineLimit(1).minimumScaleFactor(0.6)
                Button { model.copy(value) } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.borderless)
            }
        }
    }

    private func color(_ s: TransportEvent.Severity) -> Color {
        switch s {
        case .info: return .primary
        case .success: return .green
        case .warning: return .orange
        case .failure: return .red
        }
    }
}
