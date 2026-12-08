import CasaShared
import Foundation

/// Versões do protocolo local Tuya suportadas. (3.1 é de aparelhos antigos e não é suportado.)
public enum TuyaVersion: String, Codable, Sendable, CaseIterable, Identifiable {
    case v33 = "3.3"
    case v34 = "3.4"
    case v35 = "3.5"

    public var id: String { rawValue }

    public init?(loose: String) {
        let s = loose.trimmingCharacters(in: .whitespaces)
        if let v = TuyaVersion(rawValue: s) { self = v; return }
        if let d = Double(s) {
            switch d {
            case 3.2..<3.35: self = .v33
            case 3.35..<3.45: self = .v34
            case 3.45..<3.6: self = .v35
            default: return nil
            }
            return
        }
        return nil
    }

    var header: Data { Data(rawValue.utf8) + Data(repeating: 0, count: 12) }
    var usesSessionKey: Bool { self != .v33 }
}

/// Tipos de comando (ver `lan_protocol.h` do SDK da Tuya).
public enum TuyaCommand {
    public static let sessKeyNegStart: UInt32 = 3
    public static let sessKeyNegResp: UInt32 = 4
    public static let sessKeyNegFinish: UInt32 = 5
    public static let control: UInt32 = 7
    public static let status: UInt32 = 8
    public static let heartBeat: UInt32 = 9
    public static let dpQuery: UInt32 = 10
    public static let controlNew: UInt32 = 13
    public static let dpQueryNew: UInt32 = 16
    public static let updateDPs: UInt32 = 18
    public static let reqDevInfo: UInt32 = 0x25

    /// Comandos que vão sem o cabeçalho "3.x" + 12 zeros.
    static let noProtocolHeader: Set<UInt32> = [dpQuery, dpQueryNew, updateDPs, heartBeat,
                                                sessKeyNegStart, sessKeyNegResp, sessKeyNegFinish, 0x40]
}

public enum TuyaError: LocalizedError, Equatable {
    case notConfigured
    case badLocalKey
    case connectFailed(String)
    case timeout
    case disconnected
    case negotiationFailed(String)
    case decodeFailed(String)
    case deviceError(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured: "Ar-condicionado não configurado."
        case .badLocalKey: "A Local Key precisa ter 16 caracteres."
        case .connectFailed(let s): "Não consegui conectar: \(s)"
        case .timeout: "O aparelho não respondeu a tempo."
        case .disconnected: "Conexão com o aparelho caiu."
        case .negotiationFailed(let s): "Falha na negociação de chave (Local Key ou versão errada?): \(s)"
        case .decodeFailed(let s): "Resposta ilegível (Local Key ou versão errada?): \(s)"
        case .deviceError(let s): "O aparelho recusou o comando: \(s)"
        }
    }
}

/// Um frame já separado do fluxo TCP.
struct TuyaFrame: Equatable {
    var seq: UInt32
    var cmd: UInt32
    var retcode: UInt32?
    /// Para 55AA: bytes após o retcode (ainda criptografados). Para 6699: já decifrado pelo GCM.
    var payload: Data
    var integrityOK: Bool
}

enum TuyaFrameCodec {
    static let prefix55AA: UInt32 = 0x0000_55AA
    static let suffix55AA: UInt32 = 0x0000_AA55
    static let prefix6699: UInt32 = 0x0000_6699
    static let suffix6699: UInt32 = 0x0000_9966

    static func encode55AA(seq: UInt32, cmd: UInt32, payload: Data, hmacKey: Data?) -> Data {
        var d = Data()
        d.appendUInt32BE(prefix55AA)
        d.appendUInt32BE(seq)
        d.appendUInt32BE(cmd)
        d.appendUInt32BE(UInt32(payload.count + (hmacKey == nil ? 8 : 36)))
        d.append(payload)
        if let hmacKey {
            d.append(TuyaCrypto.hmacSHA256(d, key: hmacKey))
        } else {
            d.appendUInt32BE(TuyaCrypto.crc32(d))
        }
        d.appendUInt32BE(suffix55AA)
        return d
    }

    static func encode6699(seq: UInt32, cmd: UInt32, raw: Data, key: Data, iv: Data? = nil) throws -> Data {
        let iv = iv ?? TuyaCrypto.randomBytes(12)
        var header = Data()
        header.appendUInt32BE(prefix6699)
        header.appendUInt16BE(0)
        header.appendUInt32BE(seq)
        header.appendUInt32BE(cmd)
        header.appendUInt32BE(UInt32(12 + raw.count + 16))
        let (ct, tag) = try TuyaCrypto.gcmSeal(raw, key: key, iv: iv, aad: header.bytes(from: 4))
        return header + iv + ct + tag + { var s = Data(); s.appendUInt32BE(suffix6699); return s }()
    }

    /// Tamanho total do próximo frame no buffer, se o cabeçalho já chegou.
    /// Descarta lixo antes do prefixo. Retorna nil se precisar de mais bytes.
    static func frameLength(in buffer: inout Data) throws -> Int? {
        // Procura o prefixo para se ressincronizar se necessário.
        while buffer.count >= 4 {
            let p = buffer.readUInt32BE(at: 0)
            if p == prefix55AA {
                guard buffer.count >= 16 else { return nil }
                let len = Int(buffer.readUInt32BE(at: 12))
                guard len <= 0x10000 else { buffer.removeFirst(4); continue }
                return 16 + len
            }
            if p == prefix6699 {
                guard buffer.count >= 18 else { return nil }
                let len = Int(buffer.readUInt32BE(at: 14))
                guard len <= 0x10000 else { buffer.removeFirst(4); continue }
                return 18 + len + 4
            }
            buffer.removeFirst(1)
        }
        return nil
    }

    static func decode(_ data: Data, key: Data, version: TuyaVersion) throws -> TuyaFrame {
        let prefix = data.readUInt32BE(at: 0)
        if prefix == prefix6699 {
            let len = Int(data.readUInt32BE(at: 14))
            guard len >= 28, data.count >= 18 + len + 4 else { throw TuyaError.decodeFailed("frame 6699 curto") }
            let iv = data.bytes(18, 12)
            let ct = data.bytes(30, len - 28)
            let tag = data.bytes(18 + len - 16, 16)
            var raw = try TuyaCrypto.gcmOpen(ct, tag: tag, key: key, iv: iv, aad: data.bytes(4, 14))
            var retcode: UInt32?
            if raw.count >= 4, !looksLikePayloadStart(raw) {
                retcode = raw.readUInt32BE(at: 0)
                raw = raw.bytes(from: 4)
            }
            return TuyaFrame(seq: data.readUInt32BE(at: 6), cmd: data.readUInt32BE(at: 10),
                             retcode: retcode, payload: raw, integrityOK: true)
        }
        guard prefix == prefix55AA else { throw TuyaError.decodeFailed("prefixo inválido") }
        let len = Int(data.readUInt32BE(at: 12))
        let useHMAC = version.usesSessionKey
        let endLen = useHMAC ? 36 : 8
        guard len >= endLen, data.count >= 16 + len else { throw TuyaError.decodeFailed("frame 55AA curto") }
        let body = data.bytes(16, len - endLen)
        let signed = data.bytes(0, 16 + len - endLen)
        let ok: Bool
        if useHMAC {
            ok = TuyaCrypto.hmacSHA256(signed, key: key) == data.bytes(16 + len - endLen, 32)
        } else {
            ok = TuyaCrypto.crc32(signed) == data.readUInt32BE(at: 16 + len - endLen)
        }
        var retcode: UInt32?
        var payload = body
        if body.count >= 4, !looksLikePayloadStart(body) {
            retcode = body.readUInt32BE(at: 0)
            payload = body.bytes(from: 4)
        }
        return TuyaFrame(seq: data.readUInt32BE(at: 4), cmd: data.readUInt32BE(at: 8),
                         retcode: retcode, payload: payload, integrityOK: ok)
    }

    /// Payload que começa com "{" ou "3.x" não tem retcode na frente.
    private static func looksLikePayloadStart(_ d: Data) -> Bool {
        let b0 = d[d.startIndex]
        if b0 == UInt8(ascii: "{") { return true }
        return d.count >= 2 && b0 == UInt8(ascii: "3") && d[d.startIndex + 1] == UInt8(ascii: ".")
    }
}

/// Estado criptográfico de uma conexão: monta e decifra mensagens conforme a versão.
struct TuyaCipherState {
    let version: TuyaVersion
    let localKey: Data
    /// Chave em uso no momento (a local key até a negociação terminar, depois a de sessão).
    var key: Data
    var seq: UInt32 = 1

    init(version: TuyaVersion, localKey: Data) {
        self.version = version
        self.localKey = localKey
        self.key = localKey
    }

    mutating func encode(cmd: UInt32, payload: Data, iv: Data? = nil) throws -> Data {
        defer { seq &+= 1 }
        let needsHeader = !TuyaCommand.noProtocolHeader.contains(cmd)
        switch version {
        case .v33:
            var enc = try TuyaCrypto.ecbEncrypt(payload, key: key)
            if needsHeader { enc = version.header + enc }
            return TuyaFrameCodec.encode55AA(seq: seq, cmd: cmd, payload: enc, hmacKey: nil)
        case .v34:
            let plain = needsHeader ? version.header + payload : payload
            let enc = try TuyaCrypto.ecbEncrypt(plain, key: key)
            return TuyaFrameCodec.encode55AA(seq: seq, cmd: cmd, payload: enc, hmacKey: key)
        case .v35:
            let plain = needsHeader ? version.header + payload : payload
            return try TuyaFrameCodec.encode6699(seq: seq, cmd: cmd, raw: plain, key: key, iv: iv)
        }
    }

    func decodeFrame(_ data: Data) throws -> TuyaFrame {
        try TuyaFrameCodec.decode(data, key: key, version: version)
    }

    /// Decifra o payload de um frame recebido. Retorna nil se for um ACK vazio.
    func plaintext(of frame: TuyaFrame) throws -> Data? {
        var p = frame.payload
        if p.isEmpty { return nil }
        switch version {
        case .v33:
            if p.starts(with: version.header.prefix(3)) { p = p.bytes(from: 15) }
            if p.first == UInt8(ascii: "{") { return p }
            if p.isEmpty { return nil }
            guard p.count % 16 == 0 else { throw TuyaError.decodeFailed("tamanho \(p.count) não é múltiplo de 16") }
            return try TuyaCrypto.ecbDecrypt(p, key: key)
        case .v34:
            guard p.count % 16 == 0 else { throw TuyaError.decodeFailed("tamanho \(p.count) não é múltiplo de 16") }
            p = try TuyaCrypto.ecbDecrypt(p, key: key)
            if p.starts(with: version.header.prefix(3)) { p = p.bytes(from: min(15, p.count)) }
            return p.isEmpty ? nil : p
        case .v35:
            if p.starts(with: version.header.prefix(3)) { p = p.bytes(from: min(15, p.count)) }
            return p.isEmpty ? nil : p
        }
    }

    // MARK: Negociação de chave de sessão (3.4 / 3.5)

    /// Payload bruto do passo 2 (cmd 4): remote nonce (16) + HMAC(localKey, localNonce) (32).
    func negotiationResponse(of frame: TuyaFrame) throws -> Data {
        var p = frame.payload
        if version == .v34 { p = try TuyaCrypto.ecbDecrypt(p, key: localKey) }
        guard p.count >= 48 else { throw TuyaError.negotiationFailed("resposta curta (\(p.count) bytes)") }
        return p.prefix(48)
    }

    static func sessionKey(version: TuyaVersion, localKey: Data, localNonce: Data, remoteNonce: Data) throws -> Data {
        let xored = Data(zip(localNonce, remoteNonce).map { $0 ^ $1 })
        switch version {
        case .v33: return localKey
        case .v34: return try TuyaCrypto.ecbEncrypt(xored, key: localKey, pad: false)
        case .v35: return try TuyaCrypto.gcmSeal(xored, key: localKey, iv: localNonce.prefix(12)).0
        }
    }
}

/// Monta os JSONs de comando conforme a versão (equivalente ao `payload_dict` do tinytuya).
enum TuyaPayloads {
    static func timestamp() -> Int { Int(Date().timeIntervalSince1970) }

    static func encodeJSON(_ value: [String: JSONValue]) -> Data {
        (try? JSONEncoder.compact.encode(value)) ?? Data("{}".utf8)
    }

    static func query(version: TuyaVersion, devId: String, device22: Bool, dps: [String]) -> (UInt32, Data) {
        switch version {
        case .v33:
            if device22 {
                let d = Dictionary(uniqueKeysWithValues: dps.map { ($0, JSONValue.null) })
                return (TuyaCommand.controlNew, encodeJSON(["devId": .string(devId), "uid": .string(devId),
                                                            "t": .string(String(timestamp())), "dps": .object(d)]))
            }
            return (TuyaCommand.dpQuery, encodeJSON(["gwId": .string(devId), "devId": .string(devId),
                                                     "uid": .string(devId), "t": .string(String(timestamp()))]))
        case .v34, .v35:
            return (TuyaCommand.dpQueryNew, Data("{}".utf8))
        }
    }

    static func control(version: TuyaVersion, devId: String, dps: [String: JSONValue]) -> (UInt32, Data) {
        switch version {
        case .v33:
            return (TuyaCommand.control, encodeJSON(["devId": .string(devId), "uid": .string(devId),
                                                     "t": .string(String(timestamp())), "dps": .object(dps)]))
        case .v34, .v35:
            return (TuyaCommand.controlNew, encodeJSON(["protocol": .int(5), "t": .int(timestamp()),
                                                        "data": .object(["dps": .object(dps)])]))
        }
    }

    static func heartbeat(devId: String) -> (UInt32, Data) {
        (TuyaCommand.heartBeat, encodeJSON(["gwId": .string(devId), "devId": .string(devId)]))
    }

    /// Extrai os DPs de uma resposta: `{"dps":{...}}` ou `{"data":{"dps":{...}}}` (3.4+).
    static func dps(from json: Data) -> [String: JSONValue]? {
        guard let v = try? JSONDecoder().decode(JSONValue.self, from: json) else { return nil }
        if case .object(let d)? = v["dps"] { return d }
        if case .object(let d)? = v["data"]?["dps"] { return d }
        return nil
    }
}
