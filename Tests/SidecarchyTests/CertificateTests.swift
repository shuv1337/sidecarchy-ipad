import Security
import XCTest
@testable import Sidecarchy

final class CertificateTests: XCTestCase {
    private func ephemeralKey() throws -> SecKey {
        var error: Unmanaged<CFError>?
        let key = SecKeyCreateRandomKey([
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
        ] as CFDictionary, &error)
        return try XCTUnwrap(key, "\(String(describing: error?.takeRetainedValue()))")
    }

    func testFreshSelfSignedCertificate() throws {
        let key = try ephemeralKey()
        let spki = try IdentityStore.spkiDER(for: key)
        XCTAssertEqual(spki.count, 91)
        XCTAssertTrue(SPKI.isP256(spki))

        let der = try SelfSignedCertificate.build(spkiDER: spki, privateKey: key)
        let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData), "Security.framework must accept our DER")
        XCTAssertEqual(SecCertificateCopySubjectSummary(cert) as String?, "sidecarchy")

        let parsed = try ParsedCertificate(der: der)
        XCTAssertEqual(parsed.notBeforeTag, DER.Tag.utcTime)
        XCTAssertEqual(parsed.notBefore, "250101000000Z")
        XCTAssertEqual(parsed.notAfterTag, DER.Tag.generalizedTime)
        XCTAssertEqual(parsed.notAfter, "99991231235959Z")
        XCTAssertTrue(SelfSignedCertificate.isValidSerial(parsed.serial))

        let extracted = try CertificateSPKI.extract(fromCertificateDER: der)
        XCTAssertEqual(extracted.count, 91)
        XCTAssertEqual(extracted, spki)
        XCTAssertEqual(try CertificateSPKI.extract(from: cert), spki)

        // Signature verifies with the certificate's own key.
        let publicKey = try XCTUnwrap(SecCertificateCopyKey(cert))
        XCTAssertTrue(SecKeyVerifySignature(publicKey, .ecdsaSignatureMessageX962SHA256, parsed.tbsDER as CFData, parsed.signatureDER as CFData, nil))

        // SAN carries the derived ID.
        let san = "\(DeviceID.derive(spkiDER: spki)).sidecarchy.local"
        XCTAssertNotNil(der.range(of: Data(san.utf8)))
    }

    func testRandomSerials() {
        var seen = Set<Data>()
        for _ in 0..<256 {
            let s = SelfSignedCertificate.randomSerial()
            XCTAssertTrue(SelfSignedCertificate.isValidSerial(s))
            seen.insert(s)
        }
        XCTAssertEqual(seen.count, 256)
        XCTAssertThrowsError(try SelfSignedCertificate.tbsCertificate(spkiDER: Data(SPKI.p256Prefix) + Data(repeating: 4, count: 65), serial: Data(repeating: 0xFF, count: 16)))
    }

    func testDERParserRejectsMalformedInput() {
        XCTAssertThrowsError(try ParsedCertificate(der: Data()))
        XCTAssertThrowsError(try ParsedCertificate(der: Data([0x30, 0x80, 0x00, 0x00])), "indefinite length")
        XCTAssertThrowsError(try ParsedCertificate(der: Data([0x30, 0x05, 0x02, 0x01])), "truncated")
        XCTAssertThrowsError(try ParsedCertificate(der: Data([0x30, 0x81, 0x01, 0x00])), "non-minimal length")
        XCTAssertThrowsError(try DER.parseExact([0x02, 0x01, 0x01, 0xFF]), "trailing data")
    }

    func testDERLongLengths() throws {
        let content = [UInt8](repeating: 0xAB, count: 300)
        let encoded = DER.octetString(content)
        XCTAssertEqual(Array(encoded.prefix(4)), [0x04, 0x82, 0x01, 0x2C])
        XCTAssertEqual(Array(try DER.parseExact(encoded).content), content)
        XCTAssertEqual(DER.oid("1.2.840.10045.4.3.2"), [0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])
    }

    /// End-to-end Keychain identity: key generation, self-signed DER certificate, `SecIdentity` binding, reload.
    func testIdentityStoreCreatesBindsAndReloads() throws {
        let store = IdentityStore(tag: "dev.shuv.sidecarchy.tests.identity.\(UUID().uuidString)")
        defer { store.delete() }
        let created = try store.loadOrCreate()
        XCTAssertEqual(created.spkiDER.count, 91)
        XCTAssertEqual(try CertificateSPKI.extract(fromCertificateDER: created.certificateDER), created.spkiDER)
        XCTAssertNotNil(created.makeSecIdentity())
        // Secure Enclave when available (recent Simulators emulate it); otherwise a recorded fallback.
        if created.backing == .secureEnclave {
            XCTAssertNil(created.secureEnclaveNote)
        } else {
            XCTAssertNotNil(created.secureEnclaveNote)
        }
        print("IdentityStore backing on this runtime: \(created.backing.rawValue) \(created.secureEnclaveNote ?? "")")

        var cert: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(created.secIdentity, &cert), errSecSuccess)
        XCTAssertEqual(cert.map { SecCertificateCopyData($0) as Data }, created.certificateDER)

        let reloaded = try store.loadOrCreate()
        XCTAssertEqual(reloaded.spkiDER, created.spkiDER, "identity must persist")
        XCTAssertEqual(reloaded.deviceID, created.deviceID)
        XCTAssertEqual(reloaded.backing, created.backing)

        let regenerated = try store.regenerate()
        XCTAssertNotEqual(regenerated.spkiDER, created.spkiDER)
    }

    /// A transient Keychain read error must surface, never delete or rotate the paired identity.
    func testTransientKeychainErrorDoesNotRotateIdentity() throws {
        let tag = "dev.shuv.sidecarchy.tests.identity.transient.\(UUID().uuidString)"
        let store = IdentityStore(tag: tag)
        defer { store.delete() }
        let original = try store.loadOrCreate()

        for transient in [errSecInteractionNotAllowed, errSecNotAvailable, errSecInternalError] {
            let flaky = IdentityStore(tag: tag, copyMatching: { _, _ in transient })
            XCTAssertThrowsError(try flaky.loadOrCreate()) { error in
                guard case KeychainError.status(_, let status) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(status, transient)
            }
        }
        // Certificate read failing transiently (key read succeeds) must not rotate either.
        let certFlaky = IdentityStore(tag: tag, copyMatching: { query, result in
            let q = query as NSDictionary
            if (q[kSecClass] as? String) == (kSecClassCertificate as String) { return errSecInteractionNotAllowed }
            return SecItemCopyMatching(query, result)
        })
        XCTAssertThrowsError(try certFlaky.loadOrCreate())

        let reloaded = try store.loadOrCreate()
        XCTAssertEqual(reloaded.spkiDER, original.spkiDER, "transient errors must never rotate the identity")
    }

    /// Key present but certificate missing: re-issue a certificate for the same key (pin unchanged).
    func testMissingCertificateReissuedForSameKey() throws {
        let tag = "dev.shuv.sidecarchy.tests.identity.reissue.\(UUID().uuidString)"
        let store = IdentityStore(tag: tag)
        defer { store.delete() }
        let original = try store.loadOrCreate(preferSecureEnclave: false)
        XCTAssertEqual(SecItemDelete([kSecClass: kSecClassCertificate, kSecAttrLabel: tag] as CFDictionary), errSecSuccess)
        let reissued = try store.loadOrCreate(preferSecureEnclave: false)
        XCTAssertEqual(reissued.spkiDER, original.spkiDER)
        XCTAssertNotEqual(reissued.certificateDER, original.certificateDER, "new serial, same key")
        XCTAssertEqual(try store.loadOrCreate().spkiDER, original.spkiDER)
    }

    func testSoftwareFallbackWhenSecureEnclaveNotRequested() throws {
        let store = IdentityStore(tag: "dev.shuv.sidecarchy.tests.identity.sw.\(UUID().uuidString)")
        defer { store.delete() }
        let identity = try store.loadOrCreate(preferSecureEnclave: false)
        XCTAssertEqual(identity.backing, .softwareKeychain)
        XCTAssertEqual(identity.secureEnclaveNote, "Secure Enclave not requested")
    }
}
