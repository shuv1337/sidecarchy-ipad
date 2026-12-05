import Foundation

/// H.264 NAL unit types used by the receiver (ITU-T H.264 Table 7-1).
enum NALType {
    static let slice: UInt8 = 1
    static let idr: UInt8 = 5
    static let sei: UInt8 = 6
    static let sps: UInt8 = 7
    static let pps: UInt8 = 8
    static let accessUnitDelimiter: UInt8 = 9
    static let filler: UInt8 = 12
}

/// One NAL unit without its start code.
struct NALUnit: Equatable, Sendable {
    let bytes: Data

    init(_ bytes: Data) {
        self.bytes = bytes
    }

    var type: UInt8 { bytes.first.map { $0 & 0x1F } ?? 0 }
}

/// Sender-side capture/send timestamps carried in the optional video prefix (WIRE-PROTOCOL.md §3).
struct VideoTelemetry: Equatable, Sendable {
    var cap: Double?
    var snd: Double?

    init?(json: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return nil }
        cap = (object["cap"] as? NSNumber)?.doubleValue
        snd = (object["snd"] as? NSNumber)?.doubleValue
    }
}

/// One H.264 access unit from a single sender video payload, split into the parts the decoder needs.
struct H264AccessUnit: Sendable {
    /// Raw bytes preceding the first start code, if any.
    let telemetryPrefix: Data?
    /// Last SPS / PPS carried in this access unit.
    let sps: Data?
    let pps: Data?
    /// Every NAL that belongs in the compressed sample, in stream order: SEI and slice NALs.
    /// Parameter sets, AUD and filler are excluded.
    let sampleNALUs: [NALUnit]
    /// Types of every NAL in the payload (before filtering), in stream order.
    let allTypes: [UInt8]

    var telemetry: VideoTelemetry? { telemetryPrefix.flatMap(VideoTelemetry.init(json:)) }
    var isIDR: Bool { sampleNALUs.contains { $0.type == NALType.idr } }
    var hasSlices: Bool { sampleNALUs.contains { (1...5).contains($0.type) } }
    var hasParameterSets: Bool { sps != nil && pps != nil }

    /// The sample payload in AVCC form (4-byte big-endian length prefix per NAL).
    var avccSample: Data { AVCC.lengthPrefixed(sampleNALUs) }
}

/// Annex B byte-stream parsing (WIRE-PROTOCOL.md §3).
enum AnnexBParser {
    /// Largest telemetry prefix accepted before the first start code.
    static let maxTelemetryPrefixBytes = 64 * 1024
    /// Most NAL units accepted in one access unit (multi-slice 4K pictures stay far below this).
    static let maxNALUnitsPerAccessUnit = 256

    enum ParseError: Error, Equatable, CustomStringConvertible {
        case telemetryPrefixTooLarge(Int)
        case tooManyNALUnits(limit: Int)

        var description: String {
            switch self {
            case .telemetryPrefixTooLarge(let n): return "telemetry prefix of \(n)+ bytes exceeds \(AnnexBParser.maxTelemetryPrefixBytes)"
            case .tooManyNALUnits(let limit): return "more than \(limit) NAL units in one access unit"
            }
        }
    }

    /// Splits a payload into its optional telemetry prefix and NAL units.
    ///
    /// Accepts 3-byte (`00 00 01`) and 4-byte (`00 00 00 01`) start codes, and any run of extra
    /// leading zero bytes (`zero_byte` / `trailing_zero_8bits`), which belong to neither the
    /// prefix nor the previous NAL. Emulation-prevention sequences (`00 00 03`) inside a NAL are
    /// left untouched.
    ///
    /// Working memory is bounded before anything is materialized: the scan stops with an error
    /// once the prefix exceeds `maxTelemetryPrefixBytes` or the start-code count exceeds
    /// `maxNALUnitsPerAccessUnit`.
    static func split(_ payload: Data) throws(ParseError) -> (prefix: Data?, nalus: [NALUnit]) {
        let base = payload.startIndex
        let count = payload.count
        var starts: [(codeStart: Int, nalStart: Int)] = []
        var failure: ParseError?
        payload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var i = 0
            // Before the first start code, the prefix ends at the last non-zero byte (trailing
            // zeros are start-code padding), so it only exceeds the bound once a non-zero byte
            // appears at an index >= maxTelemetryPrefixBytes. Every such byte is seen below.
            while i + 3 <= count {
                if p[i + 2] > 1 {
                    if starts.isEmpty, i + 2 >= maxTelemetryPrefixBytes {
                        failure = .telemetryPrefixTooLarge(i + 3)
                        return
                    }
                    i += 3
                    continue
                }
                if p[i] == 0, p[i + 1] == 0, p[i + 2] == 1 {
                    // Absorb every preceding zero byte, but never past the previous NAL's first byte.
                    let floor = starts.last?.nalStart ?? 0
                    var codeStart = i
                    while codeStart > floor, p[codeStart - 1] == 0 { codeStart -= 1 }
                    if starts.isEmpty, codeStart > maxTelemetryPrefixBytes {
                        failure = .telemetryPrefixTooLarge(codeStart)
                        return
                    }
                    guard starts.count < maxNALUnitsPerAccessUnit else {
                        failure = .tooManyNALUnits(limit: maxNALUnitsPerAccessUnit)
                        return
                    }
                    starts.append((codeStart, i + 3))
                    i += 3
                    continue
                }
                if starts.isEmpty, p[i] != 0, i >= maxTelemetryPrefixBytes {
                    failure = .telemetryPrefixTooLarge(i + 1)
                    return
                }
                i += 1
            }
        }
        if let failure { throw failure }
        guard !starts.isEmpty else {
            if count > maxTelemetryPrefixBytes { throw ParseError.telemetryPrefixTooLarge(count) }
            return (nil, [])
        }
        let prefix: Data? = starts[0].codeStart > 0 ? payload.subdata(in: base..<(base + starts[0].codeStart)) : nil
        var nalus: [NALUnit] = []
        nalus.reserveCapacity(starts.count)
        for (k, s) in starts.enumerated() {
            let end = k + 1 < starts.count ? starts[k + 1].codeStart : count
            guard end > s.nalStart else { continue }
            nalus.append(NALUnit(payload.subdata(in: (base + s.nalStart)..<(base + end))))
        }
        return (prefix, nalus)
    }

    /// Parses one sender video payload into a decoder-ready access unit.
    static func accessUnit(_ payload: Data) throws(ParseError) -> H264AccessUnit {
        let (prefix, nalus) = try split(payload)
        var sps: Data?
        var pps: Data?
        var sample: [NALUnit] = []
        for nal in nalus {
            switch nal.type {
            case NALType.sps: sps = nal.bytes
            case NALType.pps: pps = nal.bytes
            case NALType.accessUnitDelimiter, NALType.filler: continue
            default: sample.append(nal)
            }
        }
        return H264AccessUnit(telemetryPrefix: prefix, sps: sps, pps: pps, sampleNALUs: sample, allTypes: nalus.map(\.type))
    }
}

/// AVCC (ISO/IEC 14496-15) length-prefixed NAL packing.
enum AVCC {
    static let lengthSize = 4

    static func lengthPrefixed(_ nalus: [NALUnit]) -> Data {
        var out = Data(capacity: nalus.reduce(0) { $0 + $1.bytes.count + lengthSize })
        for nal in nalus {
            let n = UInt32(nal.bytes.count)
            out.append(contentsOf: [UInt8(n >> 24 & 0xFF), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)])
            out.append(nal.bytes)
        }
        return out
    }

    /// Inverse of `lengthPrefixed`; returns nil on a truncated or malformed buffer.
    static func split(_ data: Data) -> [NALUnit]? {
        var out: [NALUnit] = []
        var i = data.startIndex
        while i < data.endIndex {
            guard data.endIndex - i >= lengthSize else { return nil }
            let n = Int(data[i]) << 24 | Int(data[i + 1]) << 16 | Int(data[i + 2]) << 8 | Int(data[i + 3])
            i += lengthSize
            guard n > 0, data.endIndex - i >= n else { return nil }
            out.append(NALUnit(data.subdata(in: i..<(i + n))))
            i += n
        }
        return out
    }
}
