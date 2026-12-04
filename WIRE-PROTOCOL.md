# Sidecarchy Wire Protocol & Encrypted Transport Specification (MIT, Facts-Only)

> License: MIT (Copyright (c) 2026 shuv1337).  
> Authoritative facts-only protocol reference for independent implementations of Sidecarchy receivers and senders.

---

## 1. Framing (Protocol Version 3)

All messages on both streaming and pairing TCP/TLS connections use big-endian 32-bit length-prefixed frames:

```text
+-----------------------+-------------------------------+
| payload_len (u32 BE)  | payload (payload_len bytes)   |
+-----------------------+-------------------------------+
```

- **Streaming (`sidecarchy-od/3` and USB loopback):**
  - Receiver → Sender payload bounds: `1 ..= 1_048_575` bytes (`(1 << 20) - 1`).
  - Sender → Receiver payload bounds: `1 ..= 16_777_216` bytes (`16 MiB`).
- **Pairing (`sidecarchy-pair/1`):**
  - Both directions payload bounds: `1 ..= 8_192` bytes.
- Readers MUST reassemble frames across arbitrary TCP/TLS read boundaries and MUST reject `payload_len == 0` or lengths exceeding the directional bound by closing the connection.

---

## 2. Streaming Channel Demux (Protocol Version 3)

- **Receiver → Sender:** Every frame payload is UTF-8 JSON (`{"type": ...}`).
- **Sender → Receiver:** A payload is classified as **JSON control** if and only if ALL three conditions hold:
  1. `payload.len() < 32_768`
  2. `payload[0] == 0x7B` (`'{'`)
  3. `payload` contains no `0x00` (NUL) byte
- Any other Sender → Receiver payload is **video**.

---

## 3. Video Access Unit Format (H.264 Annex B)

A video payload contains one complete H.264 access unit:

1. **Optional telemetry prefix:** UTF-8 JSON object immediately preceding the first Annex B start code:
   ```json
   {"cap": 1796340000123.4, "snd": 1796340000130.2}
   ```
   Everything before the first `00 00 00 01` (or `00 00 01`) start code is the optional telemetry prefix.
2. **NAL units:** Normalized to 4-byte Annex B start codes (`00 00 00 01`), with AUD (`type 9`) and filler (`type 12`) stripped.
3. **Keyframes:** Every IDR access unit (`type 5`) is preceded by cached `SPS` (`type 7`) and `PPS` (`type 8`) NAL units in the order `SPS, PPS, IDR`.
4. **Color range / matrix default:** When VUI color metadata is absent, decoders default to **BT.601 limited range** and honor explicit VUI / `CVImageBuffer` matrix and range tags when present.

---

## 4. Control Messages (JSON, UTF-8)

Unknown `type` values and unknown fields on known objects MUST be ignored (forward compatibility).

### 4.1 Receiver → Sender

| `type` | Fields | Notes |
|---|---|---|
| `hello` | `pixelsWide: u32`, `pixelsHigh: u32`, `scale: f64`, `device?: string`, `id?: string`, `pv?: u32`, `maxEncodeWide?: u32`, `maxEncodeHigh?: u32`, `app?: string`, `appVersion?: string`, `codecs?: string[]`, `maxFps?: u32` | Sent immediately after connect and on debounced (`300 ms`) resize/rotation. On Wi-Fi TLS sessions: MUST be the first frame (within `5 s`), `id` is mandatory and MUST equal the pinned receiver ID, `pv` MUST equal `3`, and `cursorPort` MUST be omitted. |
| `ping` | `t: f64` | Receiver monotonic/epoch timestamp echoed in `pong`. |
| `touch` | `phase: "began" \| "moved" \| "ended" \| "cancelled"`, `x: f64`, `y: f64`, `t?: f64` | Normalized `[0..1]` video coordinates, top-left origin. |
| `scroll` | `dx: f64`, `dy: f64` | Scroll deltas in video pixels (natural-scrolling sign). |
| `pencil` | `phase: "down" \| "move" \| "up" \| "hover"`, `x: f64`, `y: f64`, `pressure?: f64`, `azimuth?: f64`, `altitude?: f64`, `rotation?: f64`, `t?: f64` | Normalized `[0..1]` coordinates. |
| `proximity` | `entering: bool`, `x: f64`, `y: f64` | Stylus proximity enter/leave. |
| `kf` | _(none)_ | Requests immediate IDR keyframe. |
| `stats` | freeform telemetry object (e.g. `fps: f64`) | Periodic receiver telemetry (~1 Hz). |
| `sleeping` | _(none)_ | Sent on app background (`sceneDidEnterBackground`) so sender parks workspaces and tears down virtual display. |
| `closing` | _(none)_ | Sent on intentional user disconnect. |
| `busy` | `activeHost?: string` | Sent when a second paired sender dials while another paired sender is actively streaming. |
| `cursorAck` | _(none)_ | Phase 2 acknowledgement for `cursorImg`. |

### 4.2 Sender → Receiver

| `type` | Fields | Notes |
|---|---|---|
| `welcome` | `pv: u32`, `min: u32`, `codec?: string`, `senderId?: string` | Sent after accepting `hello`. |
| `updateRequired` | `target: string`, `store: string`, `message: string` | Sent if peer `pv` is below minimum supported floor. |
| `pong` | `t: f64`, `mt: f64` | Reply to receiver `ping`. |
| `ping` | `drops?: u64`, `encDrops?: u64`, `netDrops?: u64`, `pending?: u64`, `inp50?: f64`, `inp95?: f64`, `capFps?: u32` | Sent every `2 s`; watchdog timeout is `5 s`. |
| `cursor` | `x?: f64`, `y?: f64`, `v: u8`, `s?: u64` | Phase 2 hardware cursor coordinates (omitted in Phase 1 embedded-cursor mode). |
| `cursorImg` | `nw: f64`, `nh: f64`, `ax: f64`, `ay: f64`, `png: string` | Phase 2 cursor sprite (< 32,768 bytes total JSON payload). |

---

## 5. Cryptographic Identity & TLS 1.3 mTLS Profile

### 5.1 Keypair, SPKI Fingerprint, and Deterministic Device ID

- **Key algorithm:** ECDSA P-256 (`secp256r1` / `prime256v1`).
- **DER `SubjectPublicKeyInfo` (`spki_der`):** Exactly **91 bytes** for uncompressed P-256 public keys:
  - 26-byte fixed ASN.1 header (hex): `3059301306072a8648ce3d020106082a8648ce3d030107034200`
  - 65-byte uncompressed SEC1 point: `0x04 || X(32) || Y(32)`
- **SPKI fingerprint (`spki_sha256`):** `SHA-256(spki_der)` (32 bytes). Serialized as unpadded `base64url` (43 chars) in JSON/QR, and displayed to humans as uppercase hex groups of 4 (`XXXX-XXXX-...`).
- **Deterministic device ID (`derive_id(spki_der)`):**
  ```text
  digest = SHA-256(ASCII("sidecarchy-id-v1") || spki_der)
  id     = lowercase UUID formatting of digest[0..16] with RFC 4122 v4/variant bits:
           bytes[6] = (bytes[6] & 0x0f) | 0x40
           bytes[8] = (bytes[8] & 0x3f) | 0x80
           format "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x"
  ```

### 5.2 Self-Signed X.509 v3 Certificate Profile

- `version`: v3 (`2`)
- `serialNumber`: 16-byte positive random integer (MSB cleared, non-zero)
- `signatureAlgorithm`: `ecdsa-with-SHA256` (`1.2.840.10045.4.3.2`)
- `issuer` == `subject`: `CN=sidecarchy`
- `validity`:
  - `notBefore`: `250101000000Z` (**ASN.1 UTCTime**, per RFC 5280 for years < 2050)
  - `notAfter`: `99991231235959Z` (**ASN.1 GeneralizedTime** no-expiration sentinel)
- Extensions:
  - `BasicConstraints` (critical): `CA = FALSE`
  - `KeyUsage` (critical): `digitalSignature`
  - `ExtendedKeyUsage`: `serverAuth`, `clientAuth`
  - `SubjectAltName`: `DNS:<device_id>.sidecarchy.local`
- Neither endpoint calls `SecTrustEvaluate*`, loads system/public CAs, or enforces certificate validity dates; authentication is strictly constant-time leaf `spki_sha256` equality plus TLS 1.3 `CertificateVerify` signature verification.

### 5.3 Mandatory TLS 1.3 Session Rules

- **Version:** TLS 1.3 ONLY (TLS 1.2 and below MUST fail closed).
- **Signature scheme:** `ECDSA_NISTP256_SHA256` (`0x0403`) ONLY.
- **SNI:** Disabled on client (`enable_sni = false`).
- **ALPN:**
  - Streaming: `sidecarchy-od/3`
  - Pairing: `sidecarchy-pair/1`
  - Both client AND server MUST verify the negotiated ALPN post-handshake; absent or mismatched ALPN MUST close the connection immediately.
- **Mutual authentication:** Server MUST require a client certificate (`peer_authentication_required(true)`); client MUST verify post-handshake that the server requested a client certificate (via custom `ResolvesClientCert` tracker).
- **Resumption / 0-RTT:** Disabled on both endpoints (`Resumption::disabled()`, `tls_resumption_enabled(false)`, `tls_tickets_enabled(false)`).

---

## 6. Outbound-Only Linux QR Pairing (`sidecarchy-pair/1`)

### 6.1 QR URI Format

```text
sidecarchy://pair?v=1&sid=<sender_id>&sfp=<base64url_32B_sender_spki_sha256>&tok=<base64url_16B_tok_bytes>
```

### 6.2 Ephemeral Bonjour Discovery Tag

- Service type: `_sidecarchy-pair._tcp`
- TXT keys:
  - `v=1`
  - `pair = hex_lower(SHA-256(ASCII("sidecarchy-pair-tag-v1") || tok_bytes)[0..8])` (16 lowercase hex characters derived from the raw 16-byte `tok_bytes`).

### 6.3 Pairing Messages (Inside Verified TLS 1.3 on `sidecarchy-pair/1`)

1. **iPad → Linux (`pairCommit`):**
   ```json
   {"type":"pairCommit","tok":"<base64url_16B>","receiver_id":"<uuid>","name":"Sidecarchy","stream_port":9443}
   ```
   - Linux verifies `tok` (constant-time), `receiver_id == derive_id(verified_leaf_SPKI)`, and single-use reservation, then awaits explicit user confirmation bound to `(tx_id, verified_leaf_SPKI, receiver_id, sender_id)`.
2. **Linux → iPad (`pairAck`):**
   ```json
   {"type":"pairAck","status":"ok","sender_id":"<uuid>","host_name":"<display_name>"}
   ```
   - Sent immediately after Linux's durable `paired.json` write + `fsync` (under `paired.lock`).
   - iPad verifies `pairAck.sender_id == QR.sid` and `verified_peer_SPKI == QR.sfp` before persisting to Keychain and closing the ephemeral listener.

---

## 7. Transport Ports & Discovery

- **Wi-Fi streaming:** TCP `9443` (default), advertised via `_sidecarchy._tcp` with TXT `v=1`, `pv=3`, `tls=1`, `id=<receiver_id>`. Default-off on iPad until paired and enabled.
- **USB-C streaming:** TCP `127.0.0.1:9000` bound strictly to `.loopback` (never advertised via Bonjour, never reachable from LAN/Wi-Fi).
