import Foundation

public enum VideoCodec: String, Sendable {
    case h264
    case h265
}

/// Um quadro completo (access unit): as NAL units sem start code, prontas para virar AVCC/HVCC.
public struct VideoAccessUnit: Sendable {
    public var codec: VideoCodec
    public var nalUnits: [Data]
    public var isKeyframe: Bool
    /// Timestamp RTP estendido (sem estouro), clock de 90 kHz.
    public var timestamp: Int64
    /// SPS/PPS (H.264) ou VPS/SPS/PPS (H.265) vigentes.
    public var parameterSets: [Data]
}

struct RTPPacket {
    var marker: Bool
    var payloadType: Int
    var sequence: UInt16
    var timestamp: UInt32
    var ssrc: UInt32
    var payload: Data

    init?(_ d: Data) {
        guard d.count >= 12, d[d.startIndex] >> 6 == 2 else { return nil }
        let b0 = d[d.startIndex]
        let b1 = d[d.startIndex + 1]
        marker = b1 & 0x80 != 0
        payloadType = Int(b1 & 0x7F)
        sequence = d.readUInt16BE(at: 2)
        timestamp = d.readUInt32BE(at: 4)
        ssrc = d.readUInt32BE(at: 8)
        var offset = 12 + Int(b0 & 0x0F) * 4
        if b0 & 0x10 != 0 { // extensão de cabeçalho
            guard d.count >= offset + 4 else { return nil }
            offset += 4 + Int(d.readUInt16BE(at: offset + 2)) * 4
        }
        var end = d.count
        if b0 & 0x20 != 0, let pad = d.last { end -= Int(pad) } // padding
        guard end > offset else { return nil }
        payload = d.bytes(offset, end - offset)
    }
}

/// Remonta NAL units a partir de pacotes RTP (RFC 6184 para H.264, RFC 7798 para H.265)
/// e agrupa em access units pelo marker bit / mudança de timestamp.
struct RTPDepacketizer {
    let codec: VideoCodec
    private(set) var parameterSets: [Int: Data] = [:]

    private var fragment: Data?
    private var lastSeq: UInt16?
    private var currentTS: UInt32?
    private var currentNALs: [Data] = []
    private var currentKey = false
    private var corrupted = false
    private var needKeyframe = false
    private var tsBase: Int64 = 0
    private var lastRawTS: UInt32?

    init(codec: VideoCodec, sprop: [Data] = []) {
        self.codec = codec
        for ps in sprop { _ = store(ps) }
    }

    /// Processa um pacote; devolve os access units que ficaram completos.
    mutating func push(_ p: RTPPacket) -> [VideoAccessUnit] {
        var out: [VideoAccessUnit] = []
        let gap = lastSeq.map { p.sequence != $0 &+ 1 } ?? false
        lastSeq = p.sequence

        if let ts = currentTS, ts != p.timestamp, let au = flush() { out.append(au) }
        currentTS = p.timestamp
        if gap {
            // Perdemos pacotes: descarta o quadro atual e espera o próximo keyframe.
            fragment = nil
            corrupted = true
            needKeyframe = true
        }

        for nal in nalUnits(from: p.payload) { add(nal) }

        if p.marker, let au = flush() { out.append(au) }
        return out
    }

    private mutating func flush() -> VideoAccessUnit? {
        defer {
            currentNALs = []
            currentKey = false
            corrupted = false
            currentTS = nil
        }
        guard !currentNALs.isEmpty, !corrupted, let ts = currentTS else { return nil }
        if needKeyframe {
            guard currentKey else { return nil }
            needKeyframe = false
        }
        let order = codec == .h264 ? [7, 8] : [32, 33, 34]
        let ps = order.compactMap { parameterSets[$0] }
        return VideoAccessUnit(codec: codec, nalUnits: currentNALs, isKeyframe: currentKey,
                               timestamp: extend(ts), parameterSets: ps)
    }

    private mutating func extend(_ ts: UInt32) -> Int64 {
        if let last = lastRawTS, ts < last, last - ts > 0x8000_0000 { tsBase += 1 << 32 }
        lastRawTS = ts
        return tsBase + Int64(ts)
    }

    private mutating func add(_ nal: Data) {
        guard let type = nalType(nal) else { return }
        if store(nal) { return } // parâmetros vão no formato, não no quadro
        switch codec {
        case .h264:
            if type == 9 { return } // access unit delimiter
            if type == 5 { currentKey = true }
        case .h265:
            if type == 35 { return } // AUD
            if (16...21).contains(type) { currentKey = true }
        }
        currentNALs.append(nal)
    }

    /// Guarda SPS/PPS/VPS. Retorna true se a NAL era um conjunto de parâmetros.
    @discardableResult
    private mutating func store(_ nal: Data) -> Bool {
        guard let type = nalType(nal) else { return false }
        let isPS = codec == .h264 ? (type == 7 || type == 8) : (32...34).contains(type)
        if isPS { parameterSets[type] = nal }
        return isPS
    }

    private func nalType(_ nal: Data) -> Int? {
        guard let b = nal.first else { return nil }
        return codec == .h264 ? Int(b & 0x1F) : Int((b >> 1) & 0x3F)
    }

    private mutating func nalUnits(from payload: Data) -> [Data] {
        switch codec {
        case .h264: h264(payload)
        case .h265: h265(payload)
        }
    }

    private mutating func h264(_ p: Data) -> [Data] {
        guard let first = p.first else { return [] }
        let type = Int(first & 0x1F)
        switch type {
        case 1...23:
            return [p]
        case 24: // STAP-A
            return aggregated(p, headerLength: 1)
        case 28: // FU-A
            guard p.count > 2 else { return [] }
            let fu = p[p.startIndex + 1]
            let start = fu & 0x80 != 0
            let end = fu & 0x40 != 0
            if start {
                fragment = Data([(first & 0xE0) | (fu & 0x1F)]) + p.bytes(from: 2)
            } else if fragment != nil {
                fragment!.append(p.bytes(from: 2))
            }
            if end, let f = fragment {
                fragment = nil
                return [f]
            }
            return []
        default:
            return []
        }
    }

    private mutating func h265(_ p: Data) -> [Data] {
        guard p.count >= 2 else { return [] }
        let type = Int((p[p.startIndex] >> 1) & 0x3F)
        switch type {
        case 0...47:
            return [p]
        case 48: // AP
            return aggregated(p, headerLength: 2)
        case 49: // FU
            guard p.count > 3 else { return [] }
            let fu = p[p.startIndex + 2]
            let start = fu & 0x80 != 0
            let end = fu & 0x40 != 0
            if start {
                let b0 = (p[p.startIndex] & 0x81) | ((fu & 0x3F) << 1)
                fragment = Data([b0, p[p.startIndex + 1]]) + p.bytes(from: 3)
            } else if fragment != nil {
                fragment!.append(p.bytes(from: 3))
            }
            if end, let f = fragment {
                fragment = nil
                return [f]
            }
            return []
        default:
            return []
        }
    }

    private func aggregated(_ p: Data, headerLength: Int) -> [Data] {
        var out: [Data] = []
        var i = headerLength
        while i + 2 <= p.count {
            let size = Int(p.readUInt16BE(at: i))
            i += 2
            guard size > 0, i + size <= p.count else { break }
            out.append(p.bytes(i, size))
            i += size
        }
        return out
    }
}
