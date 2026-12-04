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

/// Result of inspecting a peer leaf certificate during the TLS handshake.
enum PeerVerdict: Sendable {
    case authorized(SPKIFingerprint)
    case unauthorized(SPKIFingerprint)
    case noCertificate
    case malformed(String)
}

/// TLS 1.3-only option builder for the Sidecarchy mTLS profile (WIRE-PROTOCOL.md §5.3).
enum TLSProfile {
    /// Evaluates the leaf of a peer chain purely by SPKI pin. Never calls `SecTrustEvaluate*`
    /// and never looks at validity dates.
    static func verdict(forLeafDER leaf: Data?, pins: PinSet) -> PeerVerdict {
        guard let leaf else { return .noCertificate }
        do {
            let spki = try CertificateSPKI.extract(fromCertificateDER: leaf)
            let fp = SPKIFingerprint(spkiDER: spki)
            return pins.authorizes(fp) ? .authorized(fp) : .unauthorized(fp)
        } catch {
            return .malformed("\(error)")
        }
    }

    static func leafDER(from trust: sec_trust_t) -> Data? {
        let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
        guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate], let leaf = chain.first else {
            return nil
        }
        return SecCertificateCopyData(leaf) as Data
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
        pins: PinSet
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
        sec_protocol_options_set_verify_block(sec, { _, trust, complete in
            complete(verify(verdict(forLeafDER: leafDER(from: trust), pins: pins)))
        }, verifyQueue)
        return tls
    }

    /// Post-handshake facts read from an established connection.
    struct HandshakeFacts: Sendable {
        let alpn: String?
        let tlsVersion: String
        let isTLS13: Bool
        let cipherSuite: String
        let peerLeafDER: Data?
    }

    static func handshakeFacts(of connection: NWConnection) -> HandshakeFacts? {
        guard let meta = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return nil
        }
        let m = meta.securityProtocolMetadata
        let alpn = sec_protocol_metadata_get_negotiated_protocol(m).map { String(cString: $0) }
        let version = sec_protocol_metadata_get_negotiated_tls_protocol_version(m)
        let suite = sec_protocol_metadata_get_negotiated_tls_ciphersuite(m)
        var leaf: Data?
        _ = sec_protocol_metadata_access_peer_certificate_chain(m) { cert in
            if leaf == nil {
                leaf = SecCertificateCopyData(sec_certificate_copy_ref(cert).takeRetainedValue()) as Data
            }
        }
        return HandshakeFacts(
            alpn: alpn,
            tlsVersion: versionName(version),
            isTLS13: version == .TLSv13,
            cipherSuite: cipherName(suite),
            peerLeafDER: leaf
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
