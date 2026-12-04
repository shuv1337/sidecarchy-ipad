import CryptoKit
import Foundation

/// P-256 SubjectPublicKeyInfo helpers, SPKI fingerprints, and deterministic IDs
/// (WIRE-PROTOCOL.md §5.1 and §6.2).
enum SPKI {
    /// 26-byte fixed DER header for an uncompressed P-256 `SubjectPublicKeyInfo`:
    /// SEQUENCE { SEQUENCE { id-ecPublicKey, prime256v1 }, BIT STRING (0 unused bits) ... }.
    static let p256Prefix: [UInt8] = [
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
        0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
    ]

    static let derLength = 91
    static let sec1PointLength = 65

    enum Error: Swift.Error, CustomStringConvertible {
        case badPoint(Int)
        case notP256SPKI

        var description: String {
            switch self {
            case .badPoint(let n): return "expected 65-byte uncompressed SEC1 point, got \(n) bytes"
            case .notP256SPKI: return "SubjectPublicKeyInfo is not an uncompressed P-256 key"
            }
        }
    }

    /// Wraps a 65-byte uncompressed SEC1 point (`04 || X || Y`) into the exact 91-byte DER SPKI.
    static func der(fromSEC1Point point: Data) throws -> Data {
        guard point.count == sec1PointLength, point.first == 0x04 else { throw Error.badPoint(point.count) }
        return Data(p256Prefix) + point
    }

    /// Returns the 65-byte SEC1 point from a 91-byte P-256 DER SPKI.
    static func sec1Point(fromDER spki: Data) throws -> Data {
        guard isP256(spki) else { throw Error.notP256SPKI }
        return spki.suffix(sec1PointLength)
    }

    static func isP256(_ spki: Data) -> Bool {
        spki.count == derLength && spki.prefix(p256Prefix.count).elementsEqual(p256Prefix) && spki[spki.startIndex + p256Prefix.count] == 0x04
    }
}

/// `spki_sha256` fingerprint in its three canonical renderings.
struct SPKIFingerprint: Hashable, Sendable {
    /// Raw 32-byte SHA-256 of the DER SPKI.
    let bytes: Data

    init(spkiDER: Data) {
        bytes = Data(SHA256.hash(data: spkiDER))
    }

    init?(digest: Data) {
        guard digest.count == 32 else { return nil }
        bytes = digest
    }

    /// Accepts the unpadded base64url form (padding tolerated) or a 64-char hex string.
    init?(string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = Base64URL.decode(trimmed), data.count == 32 {
            bytes = data
        } else if let data = Hex.decode(trimmed.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: ":", with: "")), data.count == 32 {
            bytes = data
        } else {
            return nil
        }
    }

    var hex: String { Hex.encode(bytes) }

    /// Unpadded base64url (43 chars) — JSON/QR form.
    var base64URL: String { Base64URL.encode(bytes) }

    /// Full human form: uppercase hex in groups of 4 separated by `-`.
    var grouped: String {
        let upper = hex.uppercased()
        return stride(from: 0, to: upper.count, by: 4).map { i -> String in
            let start = upper.index(upper.startIndex, offsetBy: i)
            let end = upper.index(start, offsetBy: 4)
            return String(upper[start..<end])
        }.joined(separator: "-")
    }

    /// Short human form: first two groups, e.g. `C6A4-5F8F`.
    var short: String {
        grouped.split(separator: "-").prefix(2).joined(separator: "-")
    }

    /// Constant-time comparison over the full 32 bytes.
    func constantTimeEquals(_ other: SPKIFingerprint) -> Bool {
        ConstantTime.equals(bytes, other.bytes)
    }
}

enum ConstantTime {
    /// Length-checked, data-independent-time byte comparison.
    static func equals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }
}

enum DeviceID {
    static let domain = "sidecarchy-id-v1"

    /// `derive_id(spki_der)`: SHA-256("sidecarchy-id-v1" || spki_der)[0..16] with RFC 4122 v4/variant bits.
    static func derive(spkiDER: Data) -> String {
        var input = Data(domain.utf8)
        input.append(spkiDER)
        var b = Array(SHA256.hash(data: input).prefix(16))
        b[6] = (b[6] & 0x0F) | 0x40
        b[8] = (b[8] & 0x3F) | 0x80
        let h = b.map { String(format: "%02x", $0) }
        return "\(h[0...3].joined())-\(h[4...5].joined())-\(h[6...7].joined())-\(h[8...9].joined())-\(h[10...15].joined())"
    }
}

enum PairTag {
    static let domain = "sidecarchy-pair-tag-v1"

    /// `hex_lower(SHA-256("sidecarchy-pair-tag-v1" || tok_bytes)[0..8])`.
    static func derive(tokBytes: Data) -> String {
        var input = Data(domain.utf8)
        input.append(tokBytes)
        return Hex.encode(Data(SHA256.hash(data: input).prefix(8)))
    }
}

enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ string: String) -> Data? {
        guard !string.isEmpty,
              string.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "=") })
        else { return nil }
        var s = string.replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s.append("=") }
        return Data(base64Encoded: s)
    }
}

enum Hex {
    static func encode(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func decode(_ string: String) -> Data? {
        let chars = Array(string.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        return out
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case 0x30...0x39: return c - 0x30
        case 0x41...0x46: return c - 0x41 + 10
        case 0x61...0x66: return c - 0x61 + 10
        default: return nil
        }
    }
}
