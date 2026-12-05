import Foundation

/// Protocol constants shared across transports.
enum Wire {
    static let protocolVersion = 3
    static let alpnStreaming = "sidecarchy-od/3"
    static let alpnPairing = "sidecarchy-pair/1"
    static let streamingPort: UInt16 = 9443
    static let usbLoopbackPort: UInt16 = 9000
    static let appName = "sidecarchy-ipad"
}

/// Receiver → Sender `hello` (WIRE-PROTOCOL.md §4.1).
///
/// Encoded with a fixed key order so the bytes are stable and diff-able against shared vectors.
/// There is intentionally no `cursorPort` field: Wi-Fi TLS sessions MUST omit it.
struct HelloMessage: Equatable, Sendable {
    var pixelsWide: UInt32
    var pixelsHigh: UInt32
    var scale: Double
    var device: String? = "iPad"
    var id: String?
    var pv: UInt32? = UInt32(Wire.protocolVersion)
    var app: String? = Wire.appName
    var codecs: [String]? = ["h264"]
    var maxFps: UInt32?

    /// The mandatory Wi-Fi TLS form (WIRE-PROTOCOL.md §4.1): `id` is the pinned receiver ID and
    /// `pv` is exactly `3`, regardless of what the caller supplied.
    func stampedForStreaming(receiverID: String) -> HelloMessage {
        var hello = self
        hello.id = receiverID
        hello.pv = UInt32(Wire.protocolVersion)
        return hello
    }

    func jsonData() -> Data {
        var fields: [String] = [
            #""type":"hello""#,
            #""pixelsWide":\#(pixelsWide)"#,
            #""pixelsHigh":\#(pixelsHigh)"#,
            #""scale":\#(JSONText.number(scale))"#,
        ]
        if let device { fields.append(#""device":\#(JSONText.string(device))"#) }
        if let id { fields.append(#""id":\#(JSONText.string(id))"#) }
        if let pv { fields.append(#""pv":\#(pv)"#) }
        if let app { fields.append(#""app":\#(JSONText.string(app))"#) }
        if let codecs { fields.append(#""codecs":[\#(codecs.map(JSONText.string).joined(separator: ","))]"#) }
        if let maxFps { fields.append(#""maxFps":\#(maxFps)"#) }
        return Data("{\(fields.joined(separator: ","))}".utf8)
    }
}

enum JSONText {
    static func string(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case let c where c.value < 0x20: out += String(format: "\\u%04x", c.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    /// Finite doubles; integral values keep a trailing `.0` (e.g. `2.0`).
    static func number(_ d: Double) -> String {
        guard d.isFinite else { return "0" }
        return "\(d)"
    }
}

/// Minimal decoded view of a control frame. Unknown types and fields are ignored.
struct ControlMessage: @unchecked Sendable {
    let type: String
    let fields: [String: Any]

    init?(payload: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let type = object["type"] as? String
        else { return nil }
        self.type = type
        fields = object
    }

    func int(_ key: String) -> Int? { (fields[key] as? NSNumber)?.intValue }
    func double(_ key: String) -> Double? { (fields[key] as? NSNumber)?.doubleValue }
    func string(_ key: String) -> String? { fields[key] as? String }

    /// A JSON integer literal in `0...UInt32.max`. Rejects booleans, any non-integer literal
    /// (`3.5`, `3.0`, `1e2`, and `2.99999999999999999`, which would round to `3` as a `Double`),
    /// and non-numbers. Integrality is decided from the parsed number type, never via `Double`.
    func strictUInt32(_ key: String) -> Int? {
        guard let n = fields[key] as? NSNumber, !(n is NSDecimalNumber),
              CFGetTypeID(n) == CFNumberGetTypeID(), !CFNumberIsFloatType(n)
        else { return nil }
        let v = n.int64Value
        guard v >= 0, v <= Int64(UInt32.max) else { return nil }
        return Int(v)
    }

    static func ping(t: Double) -> Data {
        Data(#"{"type":"ping","t":\#(JSONText.number(t))}"#.utf8)
    }

    static func simple(_ type: String) -> Data {
        Data(#"{"type":\#(JSONText.string(type))}"#.utf8)
    }
}
