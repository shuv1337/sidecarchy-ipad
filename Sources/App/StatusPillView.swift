import SwiftUI

/// Subtle corner pill shown over the stream. Collapses on its own a few seconds after it is
/// expanded; tap it (or press ⌘⌥D, or tap with four fingers) to toggle.
struct StatusPillView: View {
    @Bindable var model: Phase0Model

    static let autoHideDelay: Duration = .seconds(4)

    var body: some View {
        Group {
            if model.statusExpanded {
                expanded
            } else {
                collapsed
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.statusExpanded)
        .task(id: model.statusExpanded) {
            guard model.statusExpanded else { return }
            try? await Task.sleep(for: Self.autoHideDelay)
            if !Task.isCancelled { model.statusExpanded = false }
        }
    }

    private var snapshot: SessionSnapshot { model.snapshot }

    private var collapsed: some View {
        Button {
            model.statusExpanded = true
        } label: {
            Image(systemName: transportSymbol)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.8))
                .padding(6)
                .background(.black.opacity(0.35), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show connection status")
    }

    private var expanded: some View {
        HStack(spacing: 10) {
            Label(transportText, systemImage: transportSymbol)
                .labelStyle(.titleAndIcon)
            if let fp = snapshot.peerFingerprint {
                Text(fp).monospaced()
            }
            Text(resolutionText).monospacedDigit()
            Text(String(format: "%.0f fps", snapshot.decodeFPS)).monospacedDigit()
            if let rtt = snapshot.rttMilliseconds {
                Text(String(format: "%.0f ms", rtt)).monospacedDigit()
            }
            if let dropped = Self.droppedText(snapshot) {
                Text(dropped).monospacedDigit()
            }
            Button(role: .destructive) {
                model.disconnect()
            } label: {
                Text("Disconnect")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
            .tint(.red)
        }
        .font(.caption)
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.black.opacity(0.55), in: Capsule())
        .contentShape(Capsule())
        .onTapGesture { model.statusExpanded = false }
    }

    private var transportSymbol: String { Self.transportSymbol(snapshot) }
    private var transportText: String { Self.transportText(snapshot) }

    /// A Wi-Fi session is shown as encrypted only when the snapshot carries both the verified
    /// pinned sender fingerprint and a negotiated TLS 1.3.
    static func isEncryptedWiFi(_ snapshot: SessionSnapshot) -> Bool {
        snapshot.transport == .wifi && snapshot.peerFingerprint != nil && snapshot.tlsVersion == "TLS 1.3"
    }

    static func transportSymbol(_ snapshot: SessionSnapshot) -> String {
        switch snapshot.transport {
        case .wifi: return isEncryptedWiFi(snapshot) ? "lock.fill" : "wifi"
        case .usb: return "cable.connector"
        case nil: return "circle.dashed"
        }
    }

    static func transportText(_ snapshot: SessionSnapshot) -> String {
        let state = snapshot.phase == .streaming ? "" : " · Connecting"
        switch snapshot.transport {
        case .wifi where isEncryptedWiFi(snapshot): return "Encrypted Wi-Fi" + state
        case .wifi: return "Wi-Fi" + state
        case .usb: return "USB-C" + state
        case nil: return "Idle"
        }
    }

    /// Decoded frames the display never showed (the mailbox replaced them), when any.
    static func droppedText(_ snapshot: SessionSnapshot) -> String? {
        snapshot.droppedDecodedFrames > 0 ? "\(snapshot.droppedDecodedFrames) dropped" : nil
    }

    private var resolutionText: String {
        let g = snapshot.geometry
        return "\(g.pixelsWide)×\(g.pixelsHigh) @\(String(format: "%.0f", g.scale))x"
    }
}
