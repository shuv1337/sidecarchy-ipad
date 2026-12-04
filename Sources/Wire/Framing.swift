import Foundation

/// `[u32 BE payload_len][payload]` framing (WIRE-PROTOCOL.md §1).
enum Framing {
    /// Big-endian `UInt32` length before every payload.
    static let headerLength = 4
    /// Receiver → Sender streaming bound: `(1 << 20) - 1`.
    static let receiverToSenderMax = (1 << 20) - 1
    /// Sender → Receiver streaming bound: 16 MiB.
    static let senderToReceiverMax = 16 * 1024 * 1024
    /// Pairing bound (both directions).
    static let pairingMax = 8192

    enum Error: Swift.Error, Equatable, CustomStringConvertible {
        case zeroLength
        case tooLarge(Int, max: Int)

        var description: String {
            switch self {
            case .zeroLength: return "zero-length frame"
            case .tooLarge(let n, let max): return "frame length \(n) exceeds bound \(max)"
            }
        }
    }

    static func frame(_ payload: Data, maxLength: Int = receiverToSenderMax) throws -> Data {
        guard !payload.isEmpty else { throw Error.zeroLength }
        guard payload.count <= maxLength else { throw Error.tooLarge(payload.count, max: maxLength) }
        let n = UInt32(payload.count)
        var out = Data([UInt8(n >> 24 & 0xFF), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)])
        out.append(payload)
        return out
    }
}

/// Incremental frame reassembler tolerant of arbitrary read boundaries.
struct FrameReader {
    let maxLength: Int
    private var buffer: [UInt8] = []
    private var offset = 0

    init(maxLength: Int = Framing.senderToReceiverMax) {
        self.maxLength = maxLength
    }

    var bufferedByteCount: Int { buffer.count - offset }

    /// Appends bytes and returns every complete payload. Throws (and the caller MUST close) on a bad length.
    mutating func push(_ data: Data) throws -> [Data] {
        buffer.append(contentsOf: data)
        var frames: [Data] = []
        while buffer.count - offset >= 4 {
            let n = Int(buffer[offset]) << 24 | Int(buffer[offset + 1]) << 16 | Int(buffer[offset + 2]) << 8 | Int(buffer[offset + 3])
            guard n != 0 else { throw Framing.Error.zeroLength }
            guard n <= maxLength else { throw Framing.Error.tooLarge(n, max: maxLength) }
            guard buffer.count - offset - 4 >= n else { break }
            frames.append(Data(buffer[(offset + 4)..<(offset + 4 + n)]))
            offset += 4 + n
        }
        if offset > 0 && (offset == buffer.count || offset > 64 * 1024) {
            buffer.removeFirst(offset)
            offset = 0
        }
        return frames
    }
}

enum Channel: String, Sendable {
    case control
    case video
}

/// Sender → Receiver payload classification (WIRE-PROTOCOL.md §2).
enum Demux {
    static let controlMaxExclusive = 32_768

    static func classify(_ payload: Data) -> Channel {
        guard payload.count < controlMaxExclusive,
              payload.first == 0x7B,
              !payload.contains(0x00)
        else { return .video }
        return .control
    }
}

/// H.264 Annex B access-unit inspection (WIRE-PROTOCOL.md §3).
enum AnnexB {
    struct AccessUnit {
        /// Optional UTF-8 JSON telemetry prefix preceding the first start code.
        let telemetry: Data?
        let nalTypes: [UInt8]
    }

    static func parse(_ payload: Data) -> AccessUnit {
        let bytes = [UInt8](payload)
        var starts: [(codeStart: Int, nalStart: Int)] = []
        var i = 0
        while i + 3 <= bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    starts.append((i, i + 3))
                    i += 3
                    continue
                }
                if i + 4 <= bytes.count, bytes[i + 2] == 0, bytes[i + 3] == 1 {
                    starts.append((i, i + 4))
                    i += 4
                    continue
                }
            }
            i += 1
        }
        let telemetry: Data? = {
            guard let first = starts.first, first.codeStart > 0 else { return nil }
            return Data(bytes[0..<first.codeStart])
        }()
        let types = starts.compactMap { s -> UInt8? in
            s.nalStart < bytes.count ? bytes[s.nalStart] & 0x1F : nil
        }
        return AccessUnit(telemetry: telemetry, nalTypes: types)
    }
}
