import XCTest
@testable import Sidecarchy

final class PairingURITests: XCTestCase {
    func testParsesLinuxURIAndCrossChecksAllPairTagVectors() throws {
        let vectors = try Vectors.load()
        let sender = try XCTUnwrap(vectors.identities["sender"])
        for vector in vectors.pairingTags {
            let uri = try XCTUnwrap(PairingURI(code(sid: sender.derivedID, fp: sender.spkiSHA256B64URL, tok: vector.tokB64URL)))
            XCTAssertEqual(uri.sid, sender.derivedID)
            XCTAssertEqual(uri.sfp, sender.fingerprint)
            XCTAssertEqual(uri.tok, vector.tokB64URL)
            XCTAssertEqual(uri.tokBytes, vector.tok)
            XCTAssertEqual(uri.pairTag, vector.tag)
        }
    }

    func testAcceptsPrefixedFingerprintAndCanonicalIDCharacters() throws {
        let id = "aZ9._-" + String(repeating: "0", count: 122)
        let uri = try XCTUnwrap(PairingURI(code(sid: id, fp: "sha256:\(fingerprint)")))
        XCTAssertEqual(uri.sid, id)
        XCTAssertEqual(uri.sfp.base64URL, fingerprint)
    }

    func testRejectsWrongSchemeHostQueryShapeVersionAndID() {
        let valid = code()
        for invalid in [
            valid.replacingOccurrences(of: "sidecarchy://", with: "https://"),
            valid.replacingOccurrences(of: "://pair?", with: "://other?"),
            valid.replacingOccurrences(of: "://pair?", with: "://pair/?"),
            valid.replacingOccurrences(of: "://pair?", with: "://pair:80?"),
            valid.replacingOccurrences(of: "v=1", with: "v=2"),
            valid.replacingOccurrences(of: "v=1&", with: ""),
            valid.replacingOccurrences(of: "v=1", with: "%76=1"),
            valid + "#fragment", valid + "&v=1", valid + "&sid=other", valid + "&other=1", valid + "&",
            code(sid: ""), code(sid: "é"), code(sid: "a%2Eb"), code(sid: "a+b"), code(sid: "a/b"),
            code(sid: String(repeating: "x", count: 129)),
        ] {
            XCTAssertNil(PairingURI(invalid))
        }
    }

    func testRejectsNoncanonicalBase64URLAndWrongDigestOrTokenLengths() {
        for invalid in [
            code(fp: fingerprint + "="), code(fp: String(fingerprint.dropLast())),
            code(fp: "+" + fingerprint.dropFirst()), code(fp: String(fingerprint.dropLast()) + "B"),
            code(fp: "%41" + fingerprint.dropFirst()), code(tok: token + "="),
            code(tok: token + "A"), code(tok: String(token.dropLast())),
            code(tok: "/" + token.dropFirst()), code(tok: String(token.dropLast()) + "B"),
            code(tok: "%41" + token.dropFirst()),
        ] {
            XCTAssertNil(PairingURI(invalid))
        }
    }

    private let fingerprint = String(repeating: "A", count: 43)
    private let token = String(repeating: "A", count: 22)

    private func code(sid: String = "linux", fp: String? = nil, tok: String? = nil) -> String {
        "sidecarchy://pair?v=1&sid=\(sid)&sfp=\(fp ?? fingerprint)&tok=\(tok ?? token)"
    }
}
