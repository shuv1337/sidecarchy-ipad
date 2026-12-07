# Sidecarchy for iPad

An independent, MIT-licensed iPadOS display receiver built for [Sidecarchy](https://github.com/shuv1337/sidecarchy) on Omarchy and Hyprland.

Sidecarchy for iPad turns an iPad into a low-latency extended external monitor over **mutually authenticated TLS 1.3 Wi-Fi** (pinned P-256 device keys, zero plaintext LAN listener) or **loopback-only USB-C (`usbmuxd`)**, using native Apple system frameworks (`Network`, `Security`, `CryptoKit`, `VideoToolbox`, `Metal`, `SwiftUI`, `UIKit`, `AVFoundation`) with zero third-party Swift dependencies.

## Security Design

- **Wi-Fi (`:9443`, default off until paired):** Mandatory TLS 1.3 mutual authentication (`ALPN: sidecarchy-od/3`), exact 91-byte P-256 DER `SubjectPublicKeyInfo` (`SPKI`) pinning, disabled session resumption and 0-RTT, no system or public CA trust, and no plaintext UDP side-channel.
- **USB-C (`127.0.0.1:9000`):** Bound strictly to the loopback interface (`requiredInterfaceType = .loopback`) for `usbmuxd` tunneling, never advertised over Bonjour, and fails closed on port conflict.
- **Outbound-only Linux pairing (`ALPN: sidecarchy-pair/1`):** The Linux host displays a short-lived QR code (`sidecarchy://pair?...`), the iPad opens a 120-second ephemeral pairing listener pinning the host's SPKI from the QR code, and the Linux host dials out — zero inbound pairing or streaming TCP listeners on Linux.

## Repository Layout

- [WIRE-PROTOCOL.md](./WIRE-PROTOCOL.md) — Owner-authored, facts-only wire protocol, TLS 1.3 mTLS profile, and pairing specification.
- [PROVENANCE.md](./PROVENANCE.md) — Independent authorship record and clean implementation rules.
- [vectors/phase0-vectors.json](./vectors/phase0-vectors.json) — Shared Swift/Rust cryptographic and wire-framing test vectors.

## Status

**Phase 0 (Crypto & Interop Spike):** Keychain / Secure Enclave `SecIdentity` with a DER X.509 v3 certificate, TLS 1.3 mTLS listener with SPKI pinning, and the loopback-only USB-C listener.

**Phase 1 (iPad receiver MVP):** Live H.264 streaming over Wi-Fi (mTLS) and USB-C, VideoToolbox decode and Metal display, touch / scroll / Apple Pencil input, and QR pairing with Keychain-backed trust. USB-C works without pairing. For Wi-Fi, show a pairing QR code on Linux, tap **Scan QR to Pair Computer** on the iPad (or paste the pairing URI), and confirm the fingerprints on Linux. If discovery is blocked, enter one of the iPad’s displayed addresses in Linux’s manual-dial field.

## Building

Requirements: Xcode 16+ (Swift 6), [XcodeGen](https://github.com/yonaskolb/XcodeGen), iPadOS 17.0+.

```sh
xcodegen generate
xcodebuild test -project Sidecarchy.xcodeproj -scheme Sidecarchy \
  -destination 'platform=iOS Simulator,name=<any iPad simulator>'
```

For scripted runs, `scripts/sim-test.py` drives the same suite with a bounded
post-summary watchdog: after the top-level `All tests` summary it waits 15s for
`xcodebuild` to exit on its own, then escalates `SIGINT` -> `SIGTERM` -> `SIGKILL`.
That covers the Xcode 27.2 beta hang where the summary is printed but the process
never exits, without turning a passing suite into a failure or a hang. It fails
closed on any missing/failed summary, and writes an optional JSON summary:

```sh
./scripts/sim-test.py --udid <SIMULATOR_UDID> --jobs 6 --shutdown-sim \
  --summary-json /tmp/sim-test-summary.json
```

`Sidecarchy.xcodeproj` is generated from `project.yml` and is not checked in. Pass your own
`DEVELOPMENT_TEAM` when building for a physical device.

### Layout

- `Sources/Crypto/` — pure-Swift ASN.1 DER encoder/parser, self-signed X.509 v3 builder (§5.2), DER SPKI extraction, `spki_sha256` / `derive_id` / pairing tag, and the Keychain `IdentityStore` (Secure Enclave first, software Keychain fallback with a recorded reason).
- `Sources/Pairing/` — strict QR URI parsing, the ephemeral pairing listener, and the device-local Keychain trust store.
- `Sources/Wire/` — pv-3 framing, reassembly, demux, and the `hello` encoder.
- `Sources/Transport/` — TLS 1.3 mTLS listener on `:9443` (`sidecarchy-od/3`, SPKI pin in the verify block, post-handshake ALPN enforcement), the loopback-only `127.0.0.1:9000` USB listener, and the pv-3 `StreamSession`.
- `Sources/Media/` — Annex B parser (telemetry prefix, 3/4-byte start codes, AUD/filler stripping, AVCC packing), VideoToolbox H.264 decoder, 1-slot decoded-frame mailbox, colorimetry (BT.601 limited by default, BT.709 / full range from tags), and the `CAMetalLayer` display with its YCbCr shader.
- `Sources/Input/` — coordinate mapping (aspect-fit, normalized coordinates, scroll scaling) and the touch / scroll / Apple Pencil capture view.
- `Sources/Session/` — `DisplaySessionController`: both listeners, the one active session (busy / same-host replace), debounced re-`hello`, 1 Hz `stats`, keyframe requests, and scene lifecycle.
- `Sources/App/` — UIKit scene lifecycle, full-screen stream with the corner status pill (tap, ⌘⌥D, or a four-finger tap), and SwiftUI Home, scanner, and pairing status.
- `Tests/SidecarchyTests/` — vector conformance, certificates, Keychain identity, live loopback mTLS / USB tests, Annex B, decoder (real VideoToolbox-encoded H.264), GPU color conversion, input mapping, and end-to-end session tests.

### Lifecycle notes

- `sceneDidEnterBackground` cancels any pairing in progress and sends `sleeping` to the active streaming peer inside a short background task. Control Center, Notification Center, and Stage Manager focus changes (`sceneWillResignActive`) leave the stream running.
- On `sceneDidBecomeActive`, failed or cancelled listeners are recreated and, after a real background, the decoder is reset and a keyframe requested.

## License

MIT — see [LICENSE](./LICENSE).
