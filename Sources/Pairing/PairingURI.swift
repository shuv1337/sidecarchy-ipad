import Foundation

/// The exact URI emitted by the Linux pairing helper. Parse the raw query so escapes, padding
/// and duplicate keys cannot be normalized into otherwise valid fields.
struct PairingURI {
    let sid: String
    let sfp: SPKIFingerprint
    private(set) var tokBytes: Data
    var tok: String { Base64URL.encode(tokBytes) }
    var pairTag: String { PairTag.derive(tokBytes: tokBytes) }

    init?(_ text: String) {
        let prefix = "sidecarchy://pair?"
        guard text.utf8.count <= 256, text.hasPrefix(prefix) else { return nil }
        var fields: [Substring: Substring] = [:]
        for field in text.dropFirst(prefix.count).split(separator: "&", omittingEmptySubsequences: false) {
            let parts = field.split(separator: "=", omittingEmptySubsequences: false)
            guard parts.count == 2, fields.updateValue(parts[1], forKey: parts[0]) == nil else { return nil }
        }
        guard fields.count == 4, fields["v"] == "1",
              let id = fields["sid"], Self.validSenderID(id),
              let fingerprint = fields["sfp"], let token = fields["tok"],
              let digest = Self.decode(fingerprint.hasPrefix("sha256:") ? fingerprint.dropFirst(7) : fingerprint, length: 43),
              let sfp = SPKIFingerprint(digest: digest),
              let bytes = Self.decode(token, length: 22), bytes.count == 16
        else { return nil }
        sid = String(id)
        self.sfp = sfp
        tokBytes = bytes
    }

    mutating func clearToken() {
        tokBytes.resetBytes(in: tokBytes.indices)
        tokBytes.removeAll()
    }

    static func validSenderID(_ id: some StringProtocol) -> Bool {
        !id.isEmpty && id.utf8.count <= 128 && id.utf8.allSatisfy {
            switch $0 {
            case 45, 46, 48...57, 65...90, 95, 97...122: true
            default: false
            }
        }
    }

    private static func decode(_ field: Substring, length: Int) -> Data? {
        guard field.utf8.count == length, let bytes = Base64URL.decode(String(field)),
              Base64URL.encode(bytes) == field else { return nil }
        return bytes
    }
}

enum PairingNames {
    static let defaultDevice = "Sidecarchy"

    static func device(_ value: String) -> String {
        var result = ""
        var byteCount = 0
        // Bonjour service instance names are limited to 63 UTF-8 bytes.
        // Linux discovery rejects service names containing the Unicode replacement character.
        for character in clean(value.replacingOccurrences(of: "\u{FFFD}", with: "")) {
            byteCount += character.utf8.count
            guard byteCount <= 63 else { break }
            result.append(character)
        }
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? defaultDevice : result
    }

    static func sender(_ value: String) -> String {
        let result = String(clean(value).prefix(256)).trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? "Linux" : result
    }

    private static func clean(_ value: String) -> String {
        String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
