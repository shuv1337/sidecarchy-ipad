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
        XCTAssertTrue(store.list().isEmpty)
        try store.upsert(sender)

        XCTAssertEqual(reopened.list(), [sender])
        XCTAssertEqual(reopened.find(senderID: sender.senderID), sender)
        XCTAssertEqual(reopened.find(fingerprint: sender.spkiSHA256), sender)
        XCTAssertNil(isolated.find(senderID: sender.senderID))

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
        XCTAssertTrue(store.list().isEmpty)
    }

    func testSamePinRepairsMetadataWithoutCreatingDuplicate() throws {
        let store = PairedSendersStore(service: "dev.shuv.sidecarchy.tests.\(UUID())")
        let original = try makeSender()
        defer { _ = try? store.remove(senderID: original.senderID) }
        try store.upsert(original)
        let updated = PairedSender(senderID: original.senderID, spkiSHA256: original.spkiSHA256,
                                   displayName: "New Linux name", pairedAt: original.pairedAt.addingTimeInterval(10))
        XCTAssertFalse(store.checkPinConflict(senderID: original.senderID, fingerprint: original.spkiSHA256))
        try store.upsert(updated)
        XCTAssertEqual(store.list(), [updated])
    }

    func testDifferentPinCannotOverwriteExistingRecord() throws {
        let store = PairedSendersStore(service: "dev.shuv.sidecarchy.tests.\(UUID())")
        let original = try makeSender()
        defer { _ = try? store.remove(senderID: original.senderID) }
        try store.upsert(original)
        let other = SPKIFingerprint(spkiDER: Data([1, 2, 3]))
        let conflict = PairedSender(senderID: original.senderID, spkiSHA256: other,
                                    displayName: "Another Linux", pairedAt: Date())
        XCTAssertTrue(store.checkPinConflict(senderID: original.senderID, fingerprint: other))
        XCTAssertThrowsError(try store.upsert(conflict)) { error in
            XCTAssertEqual((error as? PairedSendersStore.StoreError)?.rawValue, "id_pin_conflict")
        }
        XCTAssertEqual(store.find(senderID: original.senderID), original)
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
        XCTAssertTrue(store.list().isEmpty)
    }

    private func makeSender() throws -> PairedSender {
        let vector = try XCTUnwrap(Vectors.load().identities["sender"])
        return PairedSender(senderID: vector.derivedID, spkiSHA256: vector.fingerprint,
                            displayName: "Linux", pairedAt: Date(timeIntervalSince1970: 1_750_000_000))
    }
}
