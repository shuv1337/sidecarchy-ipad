import Security
import XCTest
@testable import Sidecarchy

/// Byte-for-byte checks against the shared Swift/Rust `vectors/phase0-vectors.json`.
final class VectorTests: XCTestCase {
    var v: Vectors!

    override func setUpWithError() throws {
        v = try Vectors.load()
    }

    func testConstants() {
        XCTAssertEqual(Hex.encode(Data(SPKI.p256Prefix)), v.prefixHex)
        XCTAssertEqual(SPKI.p256Prefix.count, 26)
        XCTAssertEqual(v.alpnStreaming, Wire.alpnStreaming)
        XCTAssertEqual(v.alpnPairing, Wire.alpnPairing)
        XCTAssertEqual(v.json["id_domain"] as? String, DeviceID.domain)
        XCTAssertEqual(v.json["pair_tag_domain"] as? String, PairTag.domain)
    }

    func testSPKIFingerprintsAndIDs() throws {
        XCTAssertEqual(v.identities.count, 3)
        for (name, id) in v.identities {
            let spki = try SPKI.der(fromSEC1Point: id.rawPublicKey)
            XCTAssertEqual(spki.count, 91, name)
            XCTAssertEqual(spki, id.spkiDER, name)
            XCTAssertEqual(try SPKI.sec1Point(fromDER: spki), id.rawPublicKey, name)

            let fp = SPKIFingerprint(spkiDER: spki)
            XCTAssertEqual(fp.hex, id.spkiSHA256Hex, name)
            XCTAssertEqual(fp.base64URL, id.spkiSHA256B64URL, name)
            XCTAssertEqual(fp.base64URL.count, 43, name)
            XCTAssertEqual(fp.short, id.shortFP, name)
            XCTAssertEqual(SPKIFingerprint(string: id.spkiSHA256B64URL), fp, name)
            XCTAssertEqual(SPKIFingerprint(string: id.spkiSHA256Hex), fp, name)

            let derived = DeviceID.derive(spkiDER: spki)
            XCTAssertEqual(derived, id.derivedID, name)
            XCTAssertEqual("\(derived).sidecarchy.local", id.sanDNS, name)
        }
    }

    func testPinSetConstantTimeMembership() throws {
        let sender = try XCTUnwrap(v.identities["sender"]).fingerprint
        let rogue = try XCTUnwrap(v.identities["rogue"]).fingerprint
        XCTAssertTrue(PinSet([rogue, sender]).authorizes(sender))
        XCTAssertFalse(PinSet([sender]).authorizes(rogue))
        XCTAssertFalse(PinSet([]).authorizes(sender), "empty pin set must fail closed")
        XCTAssertFalse(ConstantTime.equals(Data([1, 2]), Data([1, 2, 3])))
    }

    func testPairingTags() {
        XCTAssertEqual(v.pairingTags.count, 3)
        for t in v.pairingTags {
            XCTAssertEqual(PairTag.derive(tokBytes: t.tok), t.tag)
            XCTAssertEqual(Base64URL.encode(t.tok), t.tokB64URL)
            XCTAssertEqual(Base64URL.decode(t.tokB64URL), t.tok)
        }
    }

    func testCertificateSPKIExtraction() throws {
        for (name, id) in v.identities {
            let spki = try CertificateSPKI.extract(fromCertificateDER: id.certDER)
            XCTAssertEqual(spki, id.spkiDER, name)
            let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, id.certDER as CFData), name)
            XCTAssertEqual(try CertificateSPKI.extract(from: cert), id.spkiDER, name)
        }
    }

    /// Our TBS builder reproduces the vector certificates' TBSCertificate exactly; the
    /// vector signatures verify over our bytes (ECDSA signatures themselves are randomized).
    func testTBSCertificateMatchesVectorsByteForByte() throws {
        for (name, id) in v.identities {
            let parsed = try ParsedCertificate(der: id.certDER)
            let ours = try SelfSignedCertificate.tbsCertificate(spkiDER: id.spkiDER, serial: id.serial)
            XCTAssertEqual(Data(ours), parsed.tbsDER, name)
            XCTAssertEqual(parsed.serial, id.serial, name)

            let publicKey = try XCTUnwrap(SecKeyCreateWithData(id.rawPublicKey as CFData, [
                kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeyClass: kSecAttrKeyClassPublic,
            ] as CFDictionary, nil))
            XCTAssertTrue(SecKeyVerifySignature(publicKey, .ecdsaSignatureMessageX962SHA256, Data(ours) as CFData, parsed.signatureDER as CFData, nil), name)
        }
    }

    func testPKCS8VectorKeysMatchPublicKeys() throws {
        for (name, id) in v.identities {
            let key = try XCTUnwrap(SecKeyCreateWithData(try id.x963PrivateKey() as CFData, [
                kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            ] as CFDictionary, nil), name)
            XCTAssertEqual(try IdentityStore.spkiDER(for: key), id.spkiDER, name)
        }
    }

    // MARK: Wire pv3

    private func wireEntry(_ key: String) throws -> [String: Any] {
        try XCTUnwrap(v.wire[key] as? [String: Any])
    }

    func testWelcomeFraming() throws {
        let w = try wireEntry("welcome")
        let payload = Data((w["payload_utf8"] as! String).utf8)
        XCTAssertEqual(Hex.encode(try Framing.frame(payload, maxLength: Framing.senderToReceiverMax)), w["framed_hex"] as? String)
        XCTAssertEqual(Demux.classify(payload).rawValue, w["expected_channel"] as? String)
        var reader = FrameReader()
        XCTAssertEqual(try reader.push(Hex.decode(w["framed_hex"] as! String)!), [payload])
        let msg = try XCTUnwrap(ControlMessage(payload: payload))
        XCTAssertEqual(msg.type, "welcome")
        XCTAssertEqual(msg.int("pv"), 3)
        XCTAssertEqual(msg.int("min"), 1)
    }

    func testHelloFramingAndEncoderMatchVectorBytes() throws {
        let h = try wireEntry("hello")
        let payload = Data((h["payload_utf8"] as! String).utf8)
        XCTAssertEqual(Hex.encode(try Framing.frame(payload)), h["framed_hex"] as? String)
        XCTAssertEqual(Demux.classify(payload).rawValue, h["expected_channel"] as? String)

        let receiver = try XCTUnwrap(v.identities["receiver"])
        let hello = HelloMessage(pixelsWide: 2732, pixelsHigh: 2048, scale: 2.0, device: "iPad", id: receiver.derivedID, pv: 3, app: nil, codecs: nil)
        XCTAssertEqual(hello.jsonData(), payload, "fixed-order hello encoder must reproduce the vector bytes")

        let full = HelloMessage(pixelsWide: 2732, pixelsHigh: 2048, scale: 2.0, id: receiver.derivedID)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: full.jsonData()) as? [String: Any])
        XCTAssertEqual(parsed["type"] as? String, "hello")
        XCTAssertEqual(parsed["device"] as? String, "iPad")
        XCTAssertEqual(parsed["id"] as? String, receiver.derivedID)
        XCTAssertEqual(parsed["pv"] as? Int, 3)
        XCTAssertEqual(parsed["app"] as? String, "sidecarchy-ipad")
        XCTAssertEqual(parsed["codecs"] as? [String], ["h264"])
    }

    func testVideoKeyframeVector() throws {
        let k = try wireEntry("video_keyframe")
        let payload = Hex.decode(k["payload_hex"] as! String)!
        XCTAssertEqual(payload, Data((k["telemetry_utf8"] as! String).utf8) + Hex.decode(k["annexb_hex"] as! String)!)
        XCTAssertEqual(Hex.encode(try Framing.frame(payload, maxLength: Framing.senderToReceiverMax)), k["framed_hex"] as? String)
        XCTAssertEqual(Demux.classify(payload).rawValue, k["expected_channel"] as? String)
        let au = AnnexB.parse(payload)
        XCTAssertEqual(au.nalTypes.map(Int.init), k["expected_nal_types"] as? [Int])
        XCTAssertEqual(au.telemetry.map { String(decoding: $0, as: UTF8.self) }, k["telemetry_utf8"] as? String)
    }

    func testDemuxEdgeCases() throws {
        let cases = try XCTUnwrap(v.wire["demux_edge_cases"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 2)
        for c in cases {
            let payload: Data
            if let hex = c["payload_hex"] as? String {
                payload = Hex.decode(hex)!
            } else {
                let length = c["payload_len"] as! Int
                let first = Hex.decode(c["first_byte_hex"] as! String)!
                XCTAssertEqual(c["contains_nul"] as? Bool, false)
                payload = first + Data(repeating: 0x20, count: length - 1)
            }
            XCTAssertEqual(Demux.classify(payload).rawValue, c["expected_channel"] as? String, c["name"] as? String ?? "")
        }
        // Boundary just under the limit is still control.
        XCTAssertEqual(Demux.classify(Data([0x7B]) + Data(repeating: 0x20, count: 32_766)), .control)
        XCTAssertEqual(Demux.classify(Data([0x00, 0x00, 0x00, 0x01, 0x65])), .video)
    }

    func testFrameReaderReassemblyAndBounds() throws {
        let a = Data("{\"type\":\"a\"}".utf8), b = Data(repeating: 0x42, count: 70_000)
        let stream = try Framing.frame(a, maxLength: Framing.senderToReceiverMax) + Framing.frame(b, maxLength: Framing.senderToReceiverMax)
        // Byte-at-a-time and odd chunking must both reassemble.
        for chunk in [1, 3, 4096] {
            var reader = FrameReader()
            var out: [Data] = []
            var i = 0
            while i < stream.count {
                out += try reader.push(stream.subdata(in: i..<min(i + chunk, stream.count)))
                i += chunk
            }
            XCTAssertEqual(out, [a, b], "chunk \(chunk)")
            XCTAssertEqual(reader.bufferedByteCount, 0)
        }
        var zero = FrameReader()
        XCTAssertThrowsError(try zero.push(Data([0, 0, 0, 0]))) { XCTAssertEqual($0 as? Framing.Error, .zeroLength) }
        var big = FrameReader(maxLength: Framing.pairingMax)
        XCTAssertThrowsError(try big.push(Data([0, 0, 0x20, 0x01])))
        XCTAssertThrowsError(try Framing.frame(Data(repeating: 1, count: Framing.receiverToSenderMax + 1)))
        XCTAssertThrowsError(try Framing.frame(Data()))
        XCTAssertEqual(Framing.receiverToSenderMax, 1_048_575)
        XCTAssertEqual(Framing.senderToReceiverMax, 16_777_216)
    }
}
