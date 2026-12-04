import Foundation

/// Receiver → Sender input messages (WIRE-PROTOCOL.md §4.1). Coordinates are normalized `[0, 1]`,
/// top-left origin; scroll deltas are video pixels; `t` is epoch milliseconds.
enum InputEvent: Equatable, Sendable {
    enum TouchPhase: String, Sendable { case began, moved, ended, cancelled }
    enum PencilPhase: String, Sendable { case down, move, up, hover }

    struct PencilSample: Equatable, Sendable {
        var phase: PencilPhase
        var x: Double
        var y: Double
        var pressure: Double?
        var azimuth: Double?
        var altitude: Double?
        var rotation: Double?
        var t: Double?
    }

    case touch(phase: TouchPhase, x: Double, y: Double, t: Double?)
    case scroll(dx: Double, dy: Double)
    case pencil(PencilSample)
    case proximity(entering: Bool, x: Double, y: Double)

    var type: String {
        switch self {
        case .touch: return "touch"
        case .scroll: return "scroll"
        case .pencil: return "pencil"
        case .proximity: return "proximity"
        }
    }

    func jsonData() -> Data {
        var fields = [#""type":\#(JSONText.string(type))"#]
        func num(_ key: String, _ value: Double?) {
            if let value { fields.append(#""\#(key)":\#(JSONText.number(value))"#) }
        }
        switch self {
        case .touch(let phase, let x, let y, let t):
            fields.append(#""phase":\#(JSONText.string(phase.rawValue))"#)
            num("x", x); num("y", y); num("t", t)
        case .scroll(let dx, let dy):
            num("dx", dx); num("dy", dy)
        case .pencil(let s):
            fields.append(#""phase":\#(JSONText.string(s.phase.rawValue))"#)
            num("x", s.x); num("y", s.y)
            num("pressure", s.pressure); num("azimuth", s.azimuth); num("altitude", s.altitude); num("rotation", s.rotation)
            num("t", s.t)
        case .proximity(let entering, let x, let y):
            fields.append(#""entering":\#(entering ? "true" : "false")"#)
            num("x", x); num("y", y)
        }
        return Data("{\(fields.joined(separator: ","))}".utf8)
    }
}

/// Converts `UITouch.timestamp`-style uptime seconds to epoch milliseconds.
enum InputClock {
    static func epochMilliseconds(uptime: TimeInterval) -> Double {
        let now = Date().timeIntervalSince1970
        let age = ProcessInfo.processInfo.systemUptime - uptime
        return (now - max(age, 0)) * 1000
    }
}
