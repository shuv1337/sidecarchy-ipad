import Foundation
import Security

/// Self-signed X.509 v3 certificate builder for the Sidecarchy profile (WIRE-PROTOCOL.md §5.2).
///
/// The builder only produces DER; signing is delegated to a closure so the same code path
/// works for Secure Enclave keys, software Keychain keys, and deterministic test keys.
enum SelfSignedCertificate {
    static let commonName = "sidecarchy"
    /// `notBefore`: ASN.1 UTCTime (RFC 5280 requires UTCTime for years before 2050).
    static let notBefore = "250101000000Z"
    /// `notAfter`: ASN.1 GeneralizedTime no-expiration sentinel.
    static let notAfter = "99991231235959Z"

    enum OID {
        static let ecdsaWithSHA256 = "1.2.840.10045.4.3.2"
        static let commonName = "2.5.4.3"
        static let basicConstraints = "2.5.29.19"
        static let keyUsage = "2.5.29.15"
        static let extendedKeyUsage = "2.5.29.37"
        static let subjectAltName = "2.5.29.17"
        static let serverAuth = "1.3.6.1.5.5.7.3.1"
        static let clientAuth = "1.3.6.1.5.5.7.3.2"
    }

    enum Error: Swift.Error, CustomStringConvertible {
        case badSerial
        case signingFailed(String)

        var description: String {
            switch self {
            case .badSerial: return "serial must be 16 bytes with MSB cleared and a non-zero leading byte"
            case .signingFailed(let why): return "certificate signing failed: \(why)"
            }
        }
    }

    /// 16 random bytes, MSB cleared, leading byte non-zero (so the DER INTEGER is exactly 16 bytes and positive).
    static func randomSerial() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        repeat {
            let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
            bytes[0] &= 0x7F
        } while bytes[0] == 0
        return Data(bytes)
    }

    static func isValidSerial(_ serial: Data) -> Bool {
        serial.count == 16 && serial[serial.startIndex] & 0x80 == 0 && serial[serial.startIndex] != 0
    }

    /// DER `TBSCertificate` for the given SPKI and serial.
    static func tbsCertificate(spkiDER: Data, serial: Data) throws -> [UInt8] {
        guard isValidSerial(serial) else { throw Error.badSerial }
        let deviceID = DeviceID.derive(spkiDER: spkiDER)
        let name = DER.sequence([
            DER.set([
                DER.sequence([DER.oid(OID.commonName), DER.utf8String(commonName)]),
            ]),
        ])
        let validity = DER.sequence([DER.utcTime(notBefore), DER.generalizedTime(notAfter)])

        let basicConstraints = DER.sequence([
            DER.oid(OID.basicConstraints),
            DER.boolean(true), // critical
            DER.octetString(DER.sequence([])), // cA DEFAULT FALSE → empty SEQUENCE
        ])
        let keyUsage = DER.sequence([
            DER.oid(OID.keyUsage),
            DER.boolean(true), // critical
            // KeyUsage BIT STRING with only bit 0 (digitalSignature) set: 7 unused bits, 0x80.
            DER.octetString(DER.bitString([0x80], unusedBits: 7)),
        ])
        let extendedKeyUsage = DER.sequence([
            DER.oid(OID.extendedKeyUsage),
            DER.octetString(DER.sequence([DER.oid(OID.serverAuth), DER.oid(OID.clientAuth)])),
        ])
        let subjectAltName = DER.sequence([
            DER.oid(OID.subjectAltName),
            DER.octetString(DER.sequence([
                // GeneralName dNSName [2] IMPLICIT IA5String
                DER.tlv(DER.Tag.contextPrimitive(2), Array("\(deviceID).sidecarchy.local".utf8)),
            ])),
        ])

        return DER.sequence([
            DER.explicit(0, DER.integer(2)), // version v3
            DER.unsignedInteger(Array(serial)),
            signatureAlgorithm,
            name, // issuer
            validity,
            name, // subject
            Array(spkiDER),
            DER.explicit(3, DER.sequence([basicConstraints, keyUsage, extendedKeyUsage, subjectAltName])),
        ])
    }

    static var signatureAlgorithm: [UInt8] {
        DER.sequence([DER.oid(OID.ecdsaWithSHA256)])
    }

    /// Builds and signs a complete DER certificate.
    ///
    /// - Parameter sign: returns an X9.62 DER `ECDSA-Sig-Value` over SHA-256 of the given TBS bytes.
    static func build(spkiDER: Data, serial: Data = randomSerial(), sign: (Data) throws -> Data) throws -> Data {
        let tbs = try tbsCertificate(spkiDER: spkiDER, serial: serial)
        let signature = try sign(Data(tbs))
        return Data(DER.sequence([tbs, signatureAlgorithm, DER.bitString(Array(signature))]))
    }

    /// Convenience signer for a `SecKey` (Secure Enclave or software).
    static func build(spkiDER: Data, privateKey: SecKey, serial: Data = randomSerial()) throws -> Data {
        try build(spkiDER: spkiDER, serial: serial) { tbs in
            var error: Unmanaged<CFError>?
            guard let sig = SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256, tbs as CFData, &error) as Data? else {
                throw Error.signingFailed(error?.takeRetainedValue().localizedDescription ?? "unknown")
            }
            return sig
        }
    }
}

/// Structural view of an X.509 certificate sufficient for pinning.
/// Never evaluates trust or validity dates.
struct ParsedCertificate {
    let tbsDER: Data
    let serial: Data
    let notBeforeTag: UInt8
    let notBefore: String
    let notAfterTag: UInt8
    let notAfter: String
    let spkiDER: Data
    let signatureDER: Data

    init(der: Data) throws {
        let cert = try DER.parseExact(Array(der))
        guard cert.tag == DER.Tag.sequence else { throw DER.ParseError("Certificate is not a SEQUENCE") }
        let top = try cert.children()
        guard top.count == 3, top[0].tag == DER.Tag.sequence, top[2].tag == DER.Tag.bitString else {
            throw DER.ParseError("Certificate must be SEQUENCE { tbs, algorithm, signature }")
        }
        tbsDER = Data(top[0].raw)
        let sigBits = top[2].content
        guard sigBits.first == 0 else { throw DER.ParseError("signature BIT STRING has unused bits") }
        signatureDER = Data(sigBits.dropFirst())

        var fields = try top[0].children()[...]
        // version [0] EXPLICIT is optional (absent = v1).
        if fields.first?.tag == DER.Tag.contextConstructed(0) { fields = fields.dropFirst() }
        guard fields.count >= 6 else { throw DER.ParseError("TBSCertificate too short") }
        let f = Array(fields)
        guard f[0].tag == DER.Tag.integer else { throw DER.ParseError("serialNumber missing") }
        serial = Data(f[0].content)
        // f[1] signature AlgorithmIdentifier, f[2] issuer
        guard f[3].tag == DER.Tag.sequence else { throw DER.ParseError("validity missing") }
        let validity = try f[3].children()
        guard validity.count == 2 else { throw DER.ParseError("validity must have two times") }
        notBeforeTag = validity[0].tag
        notBefore = String(decoding: validity[0].content, as: UTF8.self)
        notAfterTag = validity[1].tag
        notAfter = String(decoding: validity[1].content, as: UTF8.self)
        // f[4] subject, f[5] subjectPublicKeyInfo
        guard f[5].tag == DER.Tag.sequence else { throw DER.ParseError("subjectPublicKeyInfo missing") }
        spkiDER = Data(f[5].raw)
    }
}

enum CertificateSPKI {
    /// Extracts the exact DER `SubjectPublicKeyInfo` bytes from an arbitrary X.509 leaf DER.
    static func extract(fromCertificateDER der: Data) throws -> Data {
        try ParsedCertificate(der: der).spkiDER
    }

    static func extract(from certificate: SecCertificate) throws -> Data {
        try extract(fromCertificateDER: SecCertificateCopyData(certificate) as Data)
    }

    /// Extracts the DER `SubjectPublicKeyInfo` and requires the exact Sidecarchy profile:
    /// 91 bytes = 26-byte `SPKI_P256_PREFIX` + `0x04` uncompressed SEC1 point. Anything else
    /// (other curves, RSA, compressed points, trailing bytes) throws `SPKI.Error.notP256SPKI`.
    static func extractP256(fromCertificateDER der: Data) throws -> Data {
        let spki = try extract(fromCertificateDER: der)
        guard SPKI.isP256(spki) else { throw SPKI.Error.notP256SPKI }
        return spki
    }
}
