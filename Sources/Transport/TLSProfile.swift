import Foundation
import Network
import Security

/// Set of authorized peer `spki_sha256` pins with constant-time membership checks.
struct PinSet: Sendable {
    let pins: [SPKIFingerprint]

    init(_ pins: [SPKIFingerprint]) {
        self.pins = pins
    }

    /// Compares against every pin without early exit. An empty set authorizes nobody (fail closed).
    func authorizes(_ candidate: SPKIFingerprint) -> Bool {
        var matched = false
        for pin in pins {
            matched = pin.constantTimeEquals(candidate) || matched
        }
        return matched
    }
}

/// Result of inspecting the peer's presented certificate chain during the TLS handshake.
enum PeerVerdict: Sendable {
    case authorized(SPKIFingerprint)
    case unauthorized(SPKIFingerprint)
    case noCertificate
    /// The peer presented more than the single self-signed leaf the profile allows.
    case chainNotSingleLeaf(Int)
    /// The leaf's SPKI is not the exact 91-byte uncompressed P-256 encoding.
    case notP256SPKI(Int)
    case malformed(String)
}

/// TLS 1.3-only option builder for the Sidecarchy mTLS profile (WIRE-PROTOCOL.md §5.3).
enum TLSProfile {
    /// Evaluates the raw presented peer chain purely by SPKI pin.
    ///
    /// Profile: exactly one self-signed leaf (`chain.count == 1`), whose DER SPKI is exactly the
    /// 91-byte P-256 form (`SPKI_P256_PREFIX || 04 || X || Y`). Only then is it hashed and compared
    /// in constant time against the pins. Never calls `SecTrustEvaluate*` or
    /// `SecTrustCopyCertificateChain`, and never looks at validity dates.
    static func verdict(forChain chain: [Data], pins: PinSet) -> PeerVerdict {
        guard !chain.isEmpty else { return .noCertificate }
        guard chain.count == 1 else { return .chainNotSingleLeaf(chain.count) }
        let spki: Data
        do {
            spki = try CertificateSPKI.extract(fromCertificateDER: chain[0])
        } catch {
            return .malformed("\(error)")
        }
        guard SPKI.isP256(spki) else { return .notP256SPKI(spki.count) }
        let fp = SPKIFingerprint(spkiDER: spki)
        return pins.authorizes(fp) ? .authorized(fp) : .unauthorized(fp)
    }

    /// Raw DER of every certificate the peer presented, leaf first, read straight from the TLS
    /// metadata (`sec_protocol_metadata_access_peer_certificate_chain`). This does not build or
    /// evaluate a `SecTrust`, so no platform trust policy is consulted.
    static func presentedChain(_ metadata: sec_protocol_metadata_t) -> [Data] {
        var chain: [Data] = []
        let available = sec_protocol_metadata_access_peer_certificate_chain(metadata) { cert in
            chain.append(SecCertificateCopyData(sec_certificate_copy_ref(cert).takeRetainedValue()) as Data)
        }
        return available ? chain : []
    }

    /// Builds TLS options.
    ///
    /// - Parameters:
    ///   - identity: local identity presented to the peer.
    ///   - alpn: protocols to offer (client) or accept (server). Empty offers none.
    ///   - requirePeerCertificate: server side: demand a client certificate.
    ///   - verifyQueue: queue the verify block runs on.
    ///   - verify: decides whether the peer leaf is acceptable.
    static func options(
        identity: sec_identity_t?,
        alpn: [String],
        requirePeerCertificate: Bool,
        verifyQueue: DispatchQueue,
        verify: @escaping @Sendable (PeerVerdict) -> Bool,
        pins: @escaping @Sendable () -> PinSet
    ) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv13)
        sec_protocol_options_set_tls_resumption_enabled(sec, false)
        sec_protocol_options_set_tls_tickets_enabled(sec, false)
        sec_protocol_options_set_tls_false_start_enabled(sec, false)
        sec_protocol_options_set_tls_sct_enabled(sec, false)
        sec_protocol_options_set_tls_ocsp_enabled(sec, false)
        sec_protocol_options_set_tls_renegotiation_enabled(sec, false)
        for proto in alpn {
            sec_protocol_options_add_tls_application_protocol(sec, proto)
        }
        if let identity {
            sec_protocol_options_set_local_identity(sec, identity)
        }
        if requirePeerCertificate {
            sec_protocol_options_set_peer_authentication_required(sec, true)
        }
        // The `sec_trust_t` argument is deliberately ignored: copying its chain could trigger
        // platform trust evaluation. Only the raw presented certificates are inspected.
        sec_protocol_options_set_verify_block(sec, { metadata, _, complete in
            complete(verify(verdict(forChain: presentedChain(metadata), pins: pins())))
        }, verifyQueue)
        return tls
    }

    /// Post-handshake facts read from an established connection.
    struct HandshakeFacts: Sendable {
        let alpn: String?
        let tlsVersion: String
        let isTLS13: Bool
        let cipherSuite: String
        /// Raw presented peer chain, leaf first.
        let peerChain: [Data]
    }

    static func handshakeFacts(of connection: NWConnection) -> HandshakeFacts? {
        guard let meta = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return nil
        }
        let m = meta.securityProtocolMetadata
        let alpn = sec_protocol_metadata_get_negotiated_protocol(m).map { String(cString: $0) }
        let version = sec_protocol_metadata_get_negotiated_tls_protocol_version(m)
        let suite = sec_protocol_metadata_get_negotiated_tls_ciphersuite(m)
        return HandshakeFacts(
            alpn: alpn,
            tlsVersion: versionName(version),
            isTLS13: version == .TLSv13,
            cipherSuite: cipherName(suite),
            peerChain: presentedChain(m)
        )
    }

    static func versionName(_ v: tls_protocol_version_t) -> String {
        switch v {
        case .TLSv13: return "TLS 1.3"
        case .TLSv12: return "TLS 1.2"
        case .TLSv11: return "TLS 1.1"
        case .TLSv10: return "TLS 1.0"
        default: return String(format: "0x%04x", v.rawValue)
        }
    }

    static func cipherName(_ s: tls_ciphersuite_t) -> String {
        switch s.rawValue {
        case 0x1301: return "TLS_AES_128_GCM_SHA256"
        case 0x1302: return "TLS_AES_256_GCM_SHA384"
        case 0x1303: return "TLS_CHACHA20_POLY1305_SHA256"
        default: return String(format: "0x%04x", s.rawValue)
        }
    }
}
