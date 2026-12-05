import Security
import XCTest
@testable import Sidecarchy

final class PairedSendersStoreTests: XCTestCase {
    func testCRUDPersistsInDeviceLocalKeychainAndIsolatesServices() throws {
        let store = PairedSendersStore(service: "dev.shuv.sidecarchy.tests.\(UUID())")
        let reopened = PairedSendersStore(service: store.service)
        let isolated = PairedSendersStore(service: "\(store.service).isolated")
        let sender = try makeSender()
        defer { _ = try? store.remove(senderID: sender.senderID) }
        XCTAssertTrue(try store.loadAll().isEmpty)
        try store.upsert(sender)

        XCTAssertEqual(try reopened.loadAll(), [sender])
        XCTAssertEqual(try reopened.find(senderID: sender.senderID), sender)
        XCTAssertEqual(try reopened.find(fingerprint: sender.spkiSHA256), sender)
        XCTAssertNil(try isolated.find(senderID: sender.senderID))

        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: store.service,
            kSecAttrAccount: sender.senderID,
            kSecReturnAttributes: true,
        ]
        var result: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        let attributes = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)

        XCTAssertEqual(try reopened.remove(senderID: sender.senderID), sender)
        XCTAssertNil(try store.remove(senderID: sender.senderID))
        XCTAssertTrue(try store.loadAll().isEmpty)
    }

    func testKeychainReadFailureThrowsInsteadOfTreatingStoreAsEmpty() throws {
        let store = PairedSendersStore(copyMatching: { _, _ in errSecInteractionNotAllowed })
        let sender = try makeSender()
        XCTAssertThrowsError(try store.loadAll()) { error in
            guard case KeychainError.status(_, let status) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(status, errSecInteractionNotAllowed)
        }
        XCTAssertThrowsError(try store.validatePin(senderID: sender.senderID, fingerprint: sender.spkiSHA256)) { error in
            guard case KeychainError.status(_, let status) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(status, errSecInteractionNotAllowed)
        }
    }

    func testSamePinRepairsMetadataWithoutCreatingDuplicate() throws {
        let store = PairedSendersStore(service: "dev.shuv.sidecarchy.tests.\(UUID())")
        let original = try makeSender()
        defer { _ = try? store.remove(senderID: original.senderID) }
        try store.upsert(original)
        let updated = PairedSender(senderID: original.senderID, spkiSHA256: original.spkiSHA256,
                                   displayName: "New Linux name", pairedAt: original.pairedAt.addingTimeInterval(10))
        XCTAssertFalse(try store.checkPinConflict(senderID: original.senderID, fingerprint: original.spkiSHA256))
        try store.upsert(updated)
        XCTAssertEqual(try store.loadAll(), [updated])
    }

    func testDifferentPinCannotOverwriteExistingRecord() throws {
        let store = PairedSendersStore(service: "dev.shuv.sidecarchy.tests.\(UUID())")
        let original = try makeSender()
        defer { _ = try? store.remove(senderID: original.senderID) }
        try store.upsert(original)
        let other = SPKIFingerprint(spkiDER: Data([1, 2, 3]))
        let conflict = PairedSender(senderID: original.senderID, spkiSHA256: other,
                                    displayName: "Another Linux", pairedAt: Date())
        XCTAssertTrue(try store.checkPinConflict(senderID: original.senderID, fingerprint: other))
        XCTAssertThrowsError(try store.upsert(conflict)) { error in
            XCTAssertEqual((error as? PairedSendersStore.StoreError)?.rawValue, "id_pin_conflict")
        }
        XCTAssertEqual(try store.find(senderID: original.senderID), original)
    }

    func testRejectsInvalidRecordFields() throws {
        let store = PairedSendersStore(service: "dev.shuv.sidecarchy.tests.\(UUID())")
        let sender = try makeSender()
        for (id, name) in [("", "Linux"), ("has space", "Linux"), ("linux", ""), ("linux", "bad\u{0000}"),
                           ("linux", String(repeating: "a", count: 257))] {
            let bad = PairedSender(senderID: id, spkiSHA256: sender.spkiSHA256,
                                   displayName: name, pairedAt: sender.pairedAt)
            XCTAssertThrowsError(try store.upsert(bad))
        }
        XCTAssertTrue(try store.loadAll().isEmpty)
    }

    private func makeSender() throws -> PairedSender {
        let vector = try XCTUnwrap(Vectors.load().identities["sender"])
        return PairedSender(senderID: vector.derivedID, spkiSHA256: vector.fingerprint,
                            displayName: "Linux", pairedAt: Date(timeIntervalSince1970: 1_750_000_000))
    }
}
