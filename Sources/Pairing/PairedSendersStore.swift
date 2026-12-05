import Foundation
import Security

struct PairedSender: Equatable, Identifiable, Sendable {
    let senderID: String
    let spkiSHA256: SPKIFingerprint
    let displayName: String
    let pairedAt: Date

    var id: String { senderID }

    static func newestFirst(_ lhs: Self, _ rhs: Self) -> Bool {
        (lhs.pairedAt, lhs.senderID) > (rhs.pairedAt, rhs.senderID)
    }
}

/// One device-local Keychain item per sender. The account is the sender ID.
struct PairedSendersStore: Sendable {
    enum StoreError: String, Swift.Error {
        case pinConflict = "id_pin_conflict"
        case invalidRecord
    }

    private struct Record: Codable {
        let spkiSHA256: Data
        let displayName: String
        let pairedAt: Date

        func sender(id: String) throws -> PairedSender {
            guard PairingURI.validSenderID(id), displayName == PairingNames.sender(displayName),
                  let fingerprint = SPKIFingerprint(digest: spkiSHA256) else { throw StoreError.invalidRecord }
            return PairedSender(senderID: id, spkiSHA256: fingerprint, displayName: displayName, pairedAt: pairedAt)
        }
    }

    // Serialize read/check/write even when different store values share a service.
    private static let lock = NSLock()
    let service: String
    private let copyMatching: IdentityStore.CopyMatching

    init(
        service: String = "dev.shuv.sidecarchy.paired-senders",
        copyMatching: @escaping IdentityStore.CopyMatching = { SecItemCopyMatching($0, $1) }
    ) {
        self.service = service
        self.copyMatching = copyMatching
    }

    func loadAll() throws -> [PairedSender] {
        var query = itemQuery()
        query[kSecMatchLimit] = kSecMatchLimitAll
        query[kSecReturnAttributes] = true
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = copyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw KeychainError.status("read paired computers", status) }
        guard let rows = result as? [[String: Any]], !rows.isEmpty else { throw StoreError.invalidRecord }
        return try rows.map { row in
            guard let id = row[kSecAttrAccount as String] as? String,
                  let data = row[kSecValueData as String] as? Data else { throw StoreError.invalidRecord }
            return try decode(data, id: id)
        }.sorted(by: PairedSender.newestFirst)
    }

    func find(senderID: String) throws -> PairedSender? { try read(senderID) }

    func find(fingerprint: SPKIFingerprint) throws -> PairedSender? {
        try loadAll().first { $0.spkiSHA256 == fingerprint }
    }

    func checkPinConflict(senderID: String, fingerprint: SPKIFingerprint) throws -> Bool {
        if let sender = try read(senderID) { return sender.spkiSHA256 != fingerprint }
        return false
    }

    /// Pairing preflight also propagates a failed Keychain read before any commit goes out.
    func validatePin(senderID: String, fingerprint: SPKIFingerprint) throws {
        if try checkPinConflict(senderID: senderID, fingerprint: fingerprint) {
            throw StoreError.pinConflict
        }
    }

    func upsert(_ sender: PairedSender) throws {
        guard PairingURI.validSenderID(sender.senderID),
              sender.displayName == PairingNames.sender(sender.displayName) else { throw StoreError.invalidRecord }
        let record = Record(spkiSHA256: sender.spkiSHA256.bytes, displayName: sender.displayName, pairedAt: sender.pairedAt)
        let data = try JSONEncoder().encode(record)
        try Self.lock.withLock {
            let existing = try read(sender.senderID)
            if let existing, existing.spkiSHA256 != sender.spkiSHA256 { throw StoreError.pinConflict }
            var query = itemQuery(sender.senderID)
            let status: OSStatus
            if existing != nil {
                status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
            } else {
                query[kSecValueData] = data
                query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                status = SecItemAdd(query as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw KeychainError.status("save paired computer", status) }
        }
    }

    func remove(senderID: String) throws -> PairedSender? {
        try Self.lock.withLock {
            guard let sender = try read(senderID) else { return nil }
            let status = SecItemDelete(itemQuery(senderID) as CFDictionary)
            guard status == errSecSuccess else { throw KeychainError.status("unpair computer", status) }
            return sender
        }
    }

    private func read(_ senderID: String) throws -> PairedSender? {
        var query = itemQuery(senderID)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = copyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.status("read paired computer", status) }
        guard let data = result as? Data else { throw StoreError.invalidRecord }
        return try decode(data, id: senderID)
    }

    private func decode(_ data: Data, id: String) throws -> PairedSender {
        try JSONDecoder().decode(Record.self, from: data).sender(id: id)
    }

    private func itemQuery(_ senderID: String? = nil) -> [CFString: Any] {
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
        query[kSecAttrAccount] = senderID
        return query
    }
}
