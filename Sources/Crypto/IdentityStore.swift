import Foundation
import Network
import Security

enum KeyBacking: String, Sendable {
    case secureEnclave
    case softwareKeychain

    var displayName: String {
        switch self {
        case .secureEnclave: return "Secure Enclave"
        case .softwareKeychain: return "Software Keychain"
        }
    }
}

/// A Keychain-resident P-256 identity (private key + self-signed DER certificate).
struct DeviceIdentity: @unchecked Sendable {
    let secIdentity: SecIdentity
    let certificateDER: Data
    let spkiDER: Data
    let backing: KeyBacking
    /// Why the Secure Enclave path was not used (nil when backing is Secure Enclave).
    let secureEnclaveNote: String?

    var fingerprint: SPKIFingerprint { SPKIFingerprint(spkiDER: spkiDER) }
    var deviceID: String { DeviceID.derive(spkiDER: spkiDER) }

    /// Network.framework wrapper for `sec_protocol_options_set_local_identity`.
    func makeSecIdentity() -> sec_identity_t? {
        sec_identity_create(secIdentity)
    }
}

enum KeychainError: Error, CustomStringConvertible {
    case status(String, OSStatus)
    case cf(String, String)
    case identityNotFound
    case missingPublicKey

    var description: String {
        switch self {
        case .status(let op, let status):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "unknown"
            return "\(op) failed: OSStatus \(status) (\(message))"
        case .cf(let op, let message): return "\(op) failed: \(message)"
        case .identityNotFound: return "Keychain did not bind certificate and key into a SecIdentity"
        case .missingPublicKey: return "could not derive public key"
        }
    }
}

/// Owns the device's persistent mTLS identity.
///
/// Prefers a Secure Enclave P-256 key; when Secure Enclave key generation or `SecIdentity`
/// binding fails it falls back to a non-exportable software Keychain P-256 key and records why.
final class IdentityStore: @unchecked Sendable {
    /// `SecItemCopyMatching`-shaped Keychain read. Injectable so tests can simulate transient failures.
    typealias CopyMatching = @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus

    let tag: String
    private let lock = NSLock()
    private let copyMatching: CopyMatching

    init(tag: String = "dev.shuv.sidecarchy.identity.v1", copyMatching: @escaping CopyMatching = { SecItemCopyMatching($0, $1) }) {
        self.tag = tag
        self.copyMatching = copyMatching
    }

    private var tagData: Data { Data(tag.utf8) }

    /// Returns the existing identity, or creates one only when the private key is genuinely
    /// absent (`errSecItemNotFound`).
    ///
    /// Any other Keychain failure (locked device, interaction not allowed, corrupted item, …) is
    /// thrown without deleting or regenerating anything, so a transient error can never rotate a
    /// paired identity. If the key exists but its certificate is missing, a new certificate is
    /// issued for the *same* key, so the SPKI pin is unchanged.
    func loadOrCreate(preferSecureEnclave: Bool = true) throws -> DeviceIdentity {
        lock.lock()
        defer { lock.unlock() }
        if let existing = try loadLocked() { return existing }
        deleteLocked()
        return try createLocked(preferSecureEnclave: preferSecureEnclave)
    }

    /// Deletes and regenerates the identity.
    func regenerate(preferSecureEnclave: Bool = true) throws -> DeviceIdentity {
        lock.lock()
        defer { lock.unlock() }
        deleteLocked()
        return try createLocked(preferSecureEnclave: preferSecureEnclave)
    }

    func delete() {
        lock.lock()
        defer { lock.unlock() }
        deleteLocked()
    }

    // MARK: Load

    /// `nil` only when the private key is definitively absent. Throws on every other failure.
    private func loadLocked() throws -> DeviceIdentity? {
        let keyQuery: [CFString: Any] = [
            kSecClass: kSecClassKey,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrApplicationTag: tagData,
            kSecReturnRef: true,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var keyResult: CFTypeRef?
        let keyStatus = copyMatching(keyQuery as CFDictionary, &keyResult)
        if keyStatus == errSecItemNotFound { return nil }
        guard keyStatus == errSecSuccess else {
            throw KeychainError.status("load private key", keyStatus)
        }
        guard let attrs = keyResult as? [CFString: Any], let keyRef = attrs[kSecValueRef],
              CFGetTypeID(keyRef as CFTypeRef) == SecKeyGetTypeID()
        else {
            throw KeychainError.cf("load private key", "unexpected Keychain result")
        }
        let privateKey = keyRef as! SecKey // swiftlint:disable:this force_cast
        let tokenID = attrs[kSecAttrTokenID] as? String
        let backing: KeyBacking = tokenID == (kSecAttrTokenIDSecureEnclave as String) ? .secureEnclave : .softwareKeychain
        let note = backing == .secureEnclave ? nil : UserDefaults.standard.string(forKey: noteDefaultsKey)

        let certQuery: [CFString: Any] = [
            kSecClass: kSecClassCertificate,
            kSecAttrLabel: tag,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var certResult: CFTypeRef?
        let certStatus = copyMatching(certQuery as CFDictionary, &certResult)
        if certStatus == errSecItemNotFound {
            // Key survives, certificate is gone: re-issue for the same key (pin unchanged).
            return try bind(privateKey: privateKey, backing: backing, note: note)
        }
        guard certStatus == errSecSuccess, let certDER = certResult as? Data else {
            throw KeychainError.status("load certificate", certStatus)
        }
        let spki = try Self.spkiDER(for: privateKey)
        guard try CertificateSPKI.extractP256(fromCertificateDER: certDER) == spki else {
            throw KeychainError.cf("load", "stored certificate does not match stored key")
        }
        let identity = try Self.findIdentity(certificateDER: certDER, tag: tagData)
        return DeviceIdentity(secIdentity: identity, certificateDER: certDER, spkiDER: spki, backing: backing, secureEnclaveNote: note)
    }

    private var noteDefaultsKey: String { "\(tag).secureEnclaveNote" }

    // MARK: Create

    private func createLocked(preferSecureEnclave: Bool) throws -> DeviceIdentity {
        var seNote: String
        if preferSecureEnclave {
            do {
                let key = try Self.generateKey(secureEnclave: true, tag: tagData)
                let identity = try bind(privateKey: key, backing: .secureEnclave, note: nil)
                UserDefaults.standard.removeObject(forKey: noteDefaultsKey)
                return identity
            } catch {
                seNote = "Secure Enclave unavailable: \(error)"
                deleteLocked()
            }
        } else {
            seNote = "Secure Enclave not requested"
        }
        let key = try Self.generateKey(secureEnclave: false, tag: tagData)
        let identity = try bind(privateKey: key, backing: .softwareKeychain, note: seNote)
        UserDefaults.standard.set(seNote, forKey: noteDefaultsKey)
        return identity
    }

    private func bind(privateKey: SecKey, backing: KeyBacking, note: String?) throws -> DeviceIdentity {
        let spki = try Self.spkiDER(for: privateKey)
        let certDER = try SelfSignedCertificate.build(spkiDER: spki, privateKey: privateKey)
        let identity = try Self.storeCertificateAndBind(certificateDER: certDER, label: tag, keyTag: tagData)
        return DeviceIdentity(secIdentity: identity, certificateDER: certDER, spkiDER: spki, backing: backing, secureEnclaveNote: note)
    }

    private func deleteLocked() {
        SecItemDelete([kSecClass: kSecClassKey, kSecAttrApplicationTag: tagData] as CFDictionary)
        SecItemDelete([kSecClass: kSecClassCertificate, kSecAttrLabel: tag] as CFDictionary)
    }

    // MARK: Keychain primitives (shared with tests)

    static func generateKey(secureEnclave: Bool, tag: Data) throws -> SecKey {
        var privateAttrs: [CFString: Any] = [
            kSecAttrIsPermanent: true,
            kSecAttrApplicationTag: tag,
        ]
        var attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
        ]
        if secureEnclave {
            var acError: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(
                kCFAllocatorDefault, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, &acError
            ) else {
                throw KeychainError.cf("SecAccessControlCreateWithFlags", acError?.takeRetainedValue().localizedDescription ?? "unknown")
            }
            attrs[kSecAttrTokenID] = kSecAttrTokenIDSecureEnclave
            privateAttrs[kSecAttrAccessControl] = access
        } else {
            privateAttrs[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            privateAttrs[kSecAttrIsExtractable] = false
        }
        attrs[kSecPrivateKeyAttrs] = privateAttrs
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &error) else {
            let message = error?.takeRetainedValue().localizedDescription ?? "unknown"
            throw KeychainError.cf(secureEnclave ? "Secure Enclave key generation" : "software key generation", message)
        }
        return key
    }

    static func spkiDER(for privateKey: SecKey) throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else { throw KeychainError.missingPublicKey }
        var error: Unmanaged<CFError>?
        guard let point = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw KeychainError.cf("export public key", error?.takeRetainedValue().localizedDescription ?? "unknown")
        }
        return try SPKI.der(fromSEC1Point: point)
    }

    /// Adds the certificate to the Keychain and resolves the `kSecClassIdentity` that pairs it with its key.
    static func storeCertificateAndBind(certificateDER: Data, label: String, keyTag: Data) throws -> SecIdentity {
        guard let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData) else {
            throw KeychainError.cf("SecCertificateCreateWithData", "certificate DER rejected")
        }
        let add: [CFString: Any] = [
            kSecClass: kSecClassCertificate,
            kSecValueRef: certificate,
            kSecAttrLabel: label,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            throw KeychainError.status("store certificate", status)
        }
        return try findIdentity(certificateDER: certificateDER, tag: keyTag)
    }

    static func findIdentity(certificateDER: Data, tag: Data) throws -> SecIdentity {
        let query: [CFString: Any] = [
            kSecClass: kSecClassIdentity,
            kSecReturnRef: true,
            kSecMatchLimit: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [SecIdentity] else {
            if status == errSecItemNotFound { throw KeychainError.identityNotFound }
            throw KeychainError.status("find identity", status)
        }
        for identity in items {
            var cert: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert else { continue }
            if SecCertificateCopyData(cert) as Data == certificateDER { return identity }
        }
        throw KeychainError.identityNotFound
    }

    /// Imports a raw software private key + certificate as a Keychain identity (used by tests and tooling).
    static func importSoftwareIdentity(x963PrivateKey: Data, certificateDER: Data, tag: String) throws -> DeviceIdentity {
        let tagData = Data(tag.utf8)
        SecItemDelete([kSecClass: kSecClassKey, kSecAttrApplicationTag: tagData] as CFDictionary)
        SecItemDelete([kSecClass: kSecClassCertificate, kSecAttrLabel: tag] as CFDictionary)
        var error: Unmanaged<CFError>?
        let keyAttrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits: 256,
        ]
        guard let key = SecKeyCreateWithData(x963PrivateKey as CFData, keyAttrs as CFDictionary, &error) else {
            throw KeychainError.cf("SecKeyCreateWithData", error?.takeRetainedValue().localizedDescription ?? "unknown")
        }
        let add: [CFString: Any] = [
            kSecClass: kSecClassKey,
            kSecValueRef: key,
            kSecAttrApplicationTag: tagData,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            throw KeychainError.status("store private key", status)
        }
        let identity = try storeCertificateAndBind(certificateDER: certificateDER, label: tag, keyTag: tagData)
        let spki = try CertificateSPKI.extract(fromCertificateDER: certificateDER)
        return DeviceIdentity(secIdentity: identity, certificateDER: certificateDER, spkiDER: spki, backing: .softwareKeychain, secureEnclaveNote: "imported test identity")
    }

    static func deleteImported(tag: String) {
        SecItemDelete([kSecClass: kSecClassKey, kSecAttrApplicationTag: Data(tag.utf8)] as CFDictionary)
        SecItemDelete([kSecClass: kSecClassCertificate, kSecAttrLabel: tag] as CFDictionary)
    }
}
