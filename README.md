# Sidecarchy for iPad

An independent, MIT-licensed iPadOS display receiver built for [Sidecarchy](https://github.com/shuv1337/sidecarchy) on Omarchy and Hyprland.

Sidecarchy for iPad turns an iPad into a low-latency extended external monitor over **mutually authenticated TLS 1.3 Wi-Fi** (pinned P-256 device keys, zero plaintext LAN listener) or **loopback-only USB-C (`usbmuxd`)**, using native Apple system frameworks (`Network`, `Security`, `CryptoKit`, `VideoToolbox`, `Metal`, `SwiftUI`, `UIKit`, `VisionKit`) with zero third-party Swift dependencies.

## Security Design

- **Wi-Fi (`:9443`, default off until paired):** Mandatory TLS 1.3 mutual authentication (`ALPN: sidecarchy-od/3`), exact 91-byte P-256 DER `SubjectPublicKeyInfo` (`SPKI`) pinning, disabled session resumption and 0-RTT, no system or public CA trust, and no plaintext UDP side-channel.
- **USB-C (`127.0.0.1:9000`):** Bound strictly to the loopback interface (`requiredInterfaceType = .loopback`) for `usbmuxd` tunneling, never advertised over Bonjour, and fails closed on port conflict.
- **Outbound-only Linux pairing (`ALPN: sidecarchy-pair/1`):** The Linux host displays a short-lived QR code (`sidecarchy://pair?...`), the iPad opens a 120-second ephemeral pairing listener pinning the host's SPKI from the QR code, and the Linux host dials out — zero inbound pairing or streaming TCP listeners on Linux.

## Repository Layout

- [WIRE-PROTOCOL.md](./WIRE-PROTOCOL.md) — Owner-authored, facts-only wire protocol, TLS 1.3 mTLS profile, and pairing specification.
- [PROVENANCE.md](./PROVENANCE.md) — Independent authorship record and clean implementation rules.
- [vectors/phase0-vectors.json](./vectors/phase0-vectors.json) — Shared Swift/Rust cryptographic and wire-framing test vectors.

## Status

**Phase 0 (Crypto & Interop Spike):** Verifying real-iPad Secure Enclave / Keychain `SecIdentity` DER X.509 v3 generation, live TLS 1.3 mTLS handshake and negative rejection tests against `opendisplay-hypr`, and loopback-only USB-C bind isolation before Phase 1 video/UI implementation.

## Building (Phase 0)

Requirements: Xcode 16+ (Swift 6), [XcodeGen](https://github.com/yonaskolb/XcodeGen), iPadOS 17.0+.

```sh
xcodegen generate
xcodebuild test -project Sidecarchy.xcodeproj -scheme Sidecarchy \
  -destination 'platform=iOS Simulator,name=<any iPad simulator>'
```

`Sidecarchy.xcodeproj` is generated from `project.yml` and is not checked in. Pass your own
`DEVELOPMENT_TEAM` when building for a physical device.

### Phase 0 layout

- `Sources/Crypto/` — pure-Swift ASN.1 DER encoder/parser, self-signed X.509 v3 builder (§5.2), DER SPKI extraction, `spki_sha256` / `derive_id` / pairing tag, and the Keychain `IdentityStore` (Secure Enclave first, software Keychain fallback with a recorded reason).
- `Sources/Wire/` — pv-3 framing, reassembly, demux, Annex B inspection, and the `hello` encoder.
- `Sources/Transport/` — TLS 1.3 mTLS listener on `:9443` (`sidecarchy-od/3`, SPKI pin in the verify block, post-handshake ALPN enforcement) and the loopback-only `127.0.0.1:9000` USB listener.
- `Sources/App/` — Phase 0 diagnostic screen (identity, addresses, sender pin, listener toggle, probe command, handshake log).
- `Tests/SidecarchyTests/` — vector conformance, certificate, Keychain identity, and live loopback mTLS / USB bind tests.

## License

MIT — see [LICENSE](./LICENSE).
