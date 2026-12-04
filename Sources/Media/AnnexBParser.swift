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
    /// Splits a payload into its optional telemetry prefix and NAL units.
    ///
    /// Accepts both 3-byte (`00 00 01`) and 4-byte (`00 00 00 01`) start codes. Emulation-prevention
    /// sequences (`00 00 03`) inside a NAL are left untouched.
    static func split(_ payload: Data) -> (prefix: Data?, nalus: [NALUnit]) {
        let base = payload.startIndex
        let count = payload.count
        var starts: [(codeStart: Int, nalStart: Int)] = []
        payload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var i = 0
            while i + 3 <= count {
                if p[i + 2] > 1 {
                    i += 3
                    continue
                }
                if p[i] == 0, p[i + 1] == 0, p[i + 2] == 1 {
                    let codeStart = (i > 0 && p[i - 1] == 0) ? i - 1 : i
                    starts.append((codeStart, i + 3))
                    i += 3
                    continue
                }
                i += 1
            }
        }
        guard !starts.isEmpty else { return (nil, []) }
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
    static func accessUnit(_ payload: Data) -> H264AccessUnit {
        let (prefix, nalus) = split(payload)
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
