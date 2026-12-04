import Foundation

/// Minimal ASN.1 DER encoder and parser covering exactly what the Sidecarchy
/// certificate profile (WIRE-PROTOCOL.md §5.2) needs. Written from X.690 / RFC 5280.
enum DER {
    // MARK: Tags

    enum Tag {
        static let boolean: UInt8 = 0x01
        static let integer: UInt8 = 0x02
        static let bitString: UInt8 = 0x03
        static let octetString: UInt8 = 0x04
        static let null: UInt8 = 0x05
        static let objectIdentifier: UInt8 = 0x06
        static let utf8String: UInt8 = 0x0C
        static let utcTime: UInt8 = 0x17
        static let generalizedTime: UInt8 = 0x18
        static let sequence: UInt8 = 0x30
        static let set: UInt8 = 0x31

        /// Context-specific, constructed `[n]` (EXPLICIT tagging).
        static func contextConstructed(_ n: UInt8) -> UInt8 { 0xA0 | n }
        /// Context-specific, primitive `[n]` (IMPLICIT tagging of a primitive).
        static func contextPrimitive(_ n: UInt8) -> UInt8 { 0x80 | n }
    }

    // MARK: Encoding

    static func encodeLength(_ length: Int) -> [UInt8] {
        precondition(length >= 0)
        if length < 0x80 { return [UInt8(length)] }
        var bytes: [UInt8] = []
        var value = length
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    static func tlv(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        [tag] + encodeLength(content.count) + content
    }

    static func sequence(_ children: [[UInt8]]) -> [UInt8] {
        tlv(Tag.sequence, children.flatMap { $0 })
    }

    static func set(_ children: [[UInt8]]) -> [UInt8] {
        tlv(Tag.set, children.flatMap { $0 })
    }

    static func explicit(_ n: UInt8, _ child: [UInt8]) -> [UInt8] {
        tlv(Tag.contextConstructed(n), child)
    }

    static func boolean(_ value: Bool) -> [UInt8] {
        tlv(Tag.boolean, [value ? 0xFF : 0x00])
    }

    static func integer(_ value: Int) -> [UInt8] {
        precondition(value >= 0, "only non-negative integers are needed")
        var bytes: [UInt8] = []
        var v = value
        repeat {
            bytes.insert(UInt8(v & 0xFF), at: 0)
            v >>= 8
        } while v > 0
        return unsignedInteger(bytes)
    }

    /// Encodes an unsigned big-endian magnitude as a minimal, positive DER INTEGER.
    static func unsignedInteger(_ magnitude: [UInt8]) -> [UInt8] {
        var bytes = Array(magnitude.drop(while: { $0 == 0 }))
        if bytes.isEmpty { bytes = [0] }
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return tlv(Tag.integer, bytes)
    }

    static func octetString(_ bytes: [UInt8]) -> [UInt8] {
        tlv(Tag.octetString, bytes)
    }

    static func bitString(_ bytes: [UInt8], unusedBits: UInt8 = 0) -> [UInt8] {
        tlv(Tag.bitString, [unusedBits] + bytes)
    }

    static func utf8String(_ string: String) -> [UInt8] {
        tlv(Tag.utf8String, Array(string.utf8))
    }

    static func utcTime(_ string: String) -> [UInt8] {
        tlv(Tag.utcTime, Array(string.utf8))
    }

    static func generalizedTime(_ string: String) -> [UInt8] {
        tlv(Tag.generalizedTime, Array(string.utf8))
    }

    /// Encodes a dotted OID string (e.g. `"1.2.840.10045.4.3.2"`).
    static func oid(_ dotted: String) -> [UInt8] {
        let arcs = dotted.split(separator: ".").map { UInt64($0)! }
        precondition(arcs.count >= 2)
        var body: [UInt8] = [UInt8(arcs[0] * 40 + arcs[1])]
        for arc in arcs.dropFirst(2) {
            var chunk: [UInt8] = [UInt8(arc & 0x7F)]
            var v = arc >> 7
            while v > 0 {
                chunk.insert(UInt8(v & 0x7F) | 0x80, at: 0)
                v >>= 7
            }
            body.append(contentsOf: chunk)
        }
        return tlv(Tag.objectIdentifier, body)
    }

    // MARK: Parsing

    struct ParseError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// A parsed TLV that references the exact encoded bytes it came from.
    struct Element {
        let tag: UInt8
        /// Full TLV encoding (tag + length + content), exactly as it appeared in the input.
        let raw: ArraySlice<UInt8>
        /// Content octets only.
        let content: ArraySlice<UInt8>

        var isConstructed: Bool { tag & 0x20 != 0 }

        func children() throws -> [Element] {
            try DER.parseAll(content)
        }
    }

    /// Parses one TLV starting at the beginning of `bytes`.
    static func parseOne(_ bytes: ArraySlice<UInt8>) throws -> Element {
        var i = bytes.startIndex
        guard i < bytes.endIndex else { throw ParseError("unexpected end of input (tag)") }
        let tag = bytes[i]
        guard tag & 0x1F != 0x1F else { throw ParseError("high-tag-number form unsupported") }
        i += 1
        guard i < bytes.endIndex else { throw ParseError("unexpected end of input (length)") }
        let first = bytes[i]
        i += 1
        var length = 0
        if first < 0x80 {
            length = Int(first)
        } else {
            let count = Int(first & 0x7F)
            guard count > 0 else { throw ParseError("indefinite length is not DER") }
            guard count <= 4 else { throw ParseError("length too large") }
            guard bytes.endIndex - i >= count else { throw ParseError("truncated length") }
            for _ in 0..<count {
                length = (length << 8) | Int(bytes[i])
                i += 1
            }
            guard length >= 0x80 else { throw ParseError("non-minimal length encoding") }
        }
        guard bytes.endIndex - i >= length else { throw ParseError("truncated content") }
        let contentEnd = i + length
        return Element(tag: tag, raw: bytes[bytes.startIndex..<contentEnd], content: bytes[i..<contentEnd])
    }

    /// Parses a concatenation of TLVs that must exactly fill `bytes`.
    static func parseAll(_ bytes: ArraySlice<UInt8>) throws -> [Element] {
        var out: [Element] = []
        var rest = bytes
        while !rest.isEmpty {
            let element = try parseOne(rest)
            out.append(element)
            rest = rest[element.raw.endIndex...]
        }
        return out
    }

    /// Parses a single top-level TLV that must exactly fill `bytes`.
    static func parseExact(_ bytes: [UInt8]) throws -> Element {
        let element = try parseOne(bytes[...])
        guard element.raw.endIndex == bytes.endIndex else { throw ParseError("trailing data after top-level element") }
        return element
    }
}
