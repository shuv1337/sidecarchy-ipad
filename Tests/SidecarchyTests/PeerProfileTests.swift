import Security
import XCTest
@testable import Sidecarchy

/// Pure (no network) checks of the peer-certificate profile: single leaf, exact 91-byte P-256 SPKI,
/// constant-time pin match.
final class PeerProfileTests: XCTestCase {
    var v: Vectors!

    override func setUpWithError() throws {
        v = try Vectors.load()
    }

    private func p384Certificate() throws -> (cert: Data, spki: Data) {
        var error: Unmanaged<CFError>?
        let key = try XCTUnwrap(SecKeyCreateRandomKey([
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 384,
        ] as CFDictionary, &error))
        let point = try XCTUnwrap(SecKeyCopyExternalRepresentation(try XCTUnwrap(SecKeyCopyPublicKey(key)), nil) as Data?)
        let spki = Data(OffProfileIdentity.p384Prefix) + point
        return (try SelfSignedCertificate.build(spkiDER: spki, privateKey: key), spki)
    }

    func testSingleP256LeafAuthorized() {
        let sender = v.identities["sender"]!
        guard case .authorized(let fp) = TLSProfile.verdict(forChain: [sender.certDER], pins: PinSet([sender.fingerprint])) else {
            return XCTFail("pinned single P-256 leaf must be authorized")
        }
        XCTAssertEqual(fp.hex, sender.spkiSHA256Hex)
    }

    func testUnpinnedLeafUnauthorized() {
        let r = TLSProfile.verdict(forChain: [v.identities["rogue"]!.certDER], pins: PinSet([v.identities["sender"]!.fingerprint]))
        guard case .unauthorized = r else { return XCTFail("\(r)") }
    }

    func testEmptyChainRejected() {
        guard case .noCertificate = TLSProfile.verdict(forChain: [], pins: PinSet([v.identities["sender"]!.fingerprint])) else {
            return XCTFail()
        }
    }

    func testMultiCertificateChainRejectedEvenIfLeafPinned() {
        let sender = v.identities["sender"]!
        let chain = [sender.certDER, v.identities["receiver"]!.certDER]
        guard case .chainNotSingleLeaf(2) = TLSProfile.verdict(forChain: chain, pins: PinSet([sender.fingerprint])) else {
            return XCTFail("chain.count > 1 must be rejected")
        }
    }

    func testP384LeafRejectedBeforeHashing() throws {
        let (cert, spki) = try p384Certificate()
        XCTAssertEqual(spki.count, 120)
        // Even if a pin equal to SHA-256 of this SPKI were configured, the profile check wins.
        let r = TLSProfile.verdict(forChain: [cert], pins: PinSet([SPKIFingerprint(spkiDER: spki)]))
        guard case .notP256SPKI(120) = r else { return XCTFail("\(r)") }
        XCTAssertThrowsError(try CertificateSPKI.extractP256(fromCertificateDER: cert))
    }

    func testCompressedPointLengthPreservingSPKIRejected() throws {
        // 91 bytes with the P-256 prefix but a non-0x04 (non-uncompressed) point marker.
        let sender = v.identities["sender"]!
        var spki = sender.spkiDER
        spki[spki.startIndex + SPKI.p256Prefix.count] = 0x02
        XCTAssertEqual(spki.count, 91)
        XCTAssertFalse(SPKI.isP256(spki))
        let cert = try SelfSignedCertificate.build(spkiDER: spki) { _ in Data([0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x01]) }
        let r = TLSProfile.verdict(forChain: [cert], pins: PinSet([SPKIFingerprint(spkiDER: spki)]))
        guard case .notP256SPKI(91) = r else { return XCTFail("\(r)") }
    }

    func testMalformedLeafRejected() {
        guard case .malformed = TLSProfile.verdict(forChain: [Data([0x30, 0x03, 0x02, 0x01, 0x01])], pins: PinSet([v.identities["sender"]!.fingerprint])) else {
            return XCTFail()
        }
    }
}
