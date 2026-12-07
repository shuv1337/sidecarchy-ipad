# Provenance & Independent Implementation Policy

## Purpose

`shuv1337/sidecarchy-ipad` is an **independent, original MIT-licensed implementation** of the iPadOS display receiver for [Sidecarchy](https://github.com/shuv1337/sidecarchy).

## Authoritative Inputs

All Swift, Metal, UIKit, SwiftUI, and test code in this repository MUST be authored strictly from:

1. [WIRE-PROTOCOL.md](./WIRE-PROTOCOL.md) (owner-authored, facts-only protocol specification in this repository, MIT-licensed),
2. [vectors/phase0-vectors.json](./vectors/phase0-vectors.json) (shared cross-language test vectors in this repository),
3. The Sidecarchy architecture specification (`docs/ipad-app-wifi-encryption-spec.md` in `shuv1337/sidecarchy`), and
4. Official Apple public SDK documentation (`Network`, `Security`, `CryptoKit`, `VideoToolbox`, `CoreMedia`, `CoreVideo`, `Metal`, `QuartzCore`, `SwiftUI`, `UIKit`, `AVFoundation`).

## Hard Provenance Rule

Contributors and automated coding agents working on `shuv1337/sidecarchy-ipad`:

- **MUST NOT** clone, open, read, copy, translate, or adapt any source files from third-party GPL-licensed receiver implementations — specifically `peetzweg/opendisplay`'s `iOS/`, `Shared/`, `Mac/`, `MacReceiver/`, `Android/`, or `linux/` directories.
- **MUST NOT** introduce GPL/LGPL/AGPL third-party dependencies into the iPadOS targets (Phase 1 targets zero third-party Swift packages).
- **MUST** avoid references to third-party registered display-extension trademarks in app copy, UI strings, App Store metadata, and this repository's documentation.

## Provenance Log

| Date | Milestone | Basis | Notes |
|---|---|---|---|
| 2026-12-04 | Repository bootstrap & Phase 0 vectors | Owner-authored `WIRE-PROTOCOL.md` + Rev 3 architecture spec | Initial MIT repository, provenance policy, facts-only wire spec, and deterministic P-256 DER / SPKI / pairing tag / pv-3 framing vectors. |
| 2026-12-04 | Phase 0 crypto & interop spike | `WIRE-PROTOCOL.md` §1–§5, §7 + `vectors/phase0-vectors.json` + Apple SDK docs (`Network`, `Security`, `CryptoKit`) | DER/X.509 builder, Keychain identity, TLS 1.3 mTLS listener, USB loopback listener, diagnostic UI, and XCTest suite written from the spec and vectors only. No third-party receiver source consulted; zero third-party packages. |
| 2026-12-04 | Phase 1 Slice A: video, input, session lifecycle | `WIRE-PROTOCOL.md` §1–§4, §7 + `vectors/phase0-vectors.json` + Apple SDK docs (`VideoToolbox`, `CoreMedia`, `CoreVideo`, `Metal`, `QuartzCore`, `UIKit`, `SwiftUI`, `Network`) | Annex B parser, VideoToolbox H.264 decoder, 1-slot decoded-frame mailbox, zero-copy Metal YCbCr display, touch / two-finger scroll / Apple Pencil capture, session controller (multi-host policy, debounced re-`hello`, background `sleeping`), and XCTests written from the spec, vectors, and Apple documentation only. Test H.264 streams are generated in-process with VideoToolbox. No third-party receiver source consulted; zero third-party packages. |
