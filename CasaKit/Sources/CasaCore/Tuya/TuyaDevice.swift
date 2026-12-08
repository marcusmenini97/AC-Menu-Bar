import CasaShared
import Foundation
import os

/// Configuração de um aparelho Tuya na rede local.
public struct TuyaDeviceConfig: Codable, Sendable, Equatable {
    public var id: String
    public var localKey: String
    public var host: String
    public var version: TuyaVersion
    public var port: UInt16 = 6668

    public init(id: String, localKey: String, host: String, version: TuyaVersion, port: UInt16 = 6668) {
        self.id = id
        self.localKey = localKey
        self.host = host
        self.version = version
        self.port = port
    }

    public var isComplete: Bool {
        !id.isEmpty && localKey.utf8.count == 16 && !host.isEmpty
    }
}

/// Conexão persistente com um aparelho Tuya (protocolo local 3.3 / 3.4 / 3.5 na porta 6668).
///
/// Mantém o socket aberto com heartbeat, de modo que mudanças feitas pelo controle remoto
/// ou por outro app chegam como eventos `.dps` em tempo real.
public actor TuyaDevice: ACLink {
    public typealias Event = ACLinkEvent
    public typealias ConnectionState = ACLinkState

    public nonisolated let events: AsyncStream<Event>
    private let eventSink: AsyncStream<Event>.Continuation

    public nonisolated let config: TuyaDeviceConfig
    public private(set) var state: ConnectionState = .disconnected
    public private(set) var dps: [String: JSONValue] = [:]

    private var connection: TCPConnection?
    private var cipher: TuyaCipherState
    private var buffer = Data()
    private var readTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var pending: [Pending] = []
    private var connectTask: Task<Void, Error>?
    /// Aparelhos 3.3 com ID de 22 caracteres às vezes exigem o comando 0x0d para consultar.
    private var device22 = false
    private let log = Logger(subsystem: "com.marcusmenini.Casa", category: "tuya")

    private final class Pending {
        let id = UUID()
        let expects: Set<UInt32>
        let requireData: Bool
        var continuation: CheckedContinuation<Response, Error>?
        var result: Result<Response, Error>?

        init(expects: Set<UInt32>, requireData: Bool) {
            self.expects = expects
            self.requireData = requireData
        }
    }

    struct Response {
        var frame: TuyaFrame
        var json: Data?
    }

    public init(config: TuyaDeviceConfig) {
        self.config = config
        self.cipher = TuyaCipherState(version: config.version, localKey: Data(config.localKey.utf8))
        (events, eventSink) = AsyncStream.makeStream(of: Event.self, bufferingPolicy: .bufferingNewest(64))
    }

    deinit {
        eventSink.finish()
    }

    // MARK: API pública

    public func connect() async throws {
        if state == .connected { return }
        if let connectTask { return try await connectTask.value }
        let task = Task { try await self.performConnect() }
        connectTask = task
        defer { connectTask = nil }
        try await task.value
    }

    public func disconnect() {
        teardown(reason: nil)
    }

    /// Lê todos os DPs atuais.
    @discardableResult
    public func status() async throws -> [String: JSONValue] {
        try await connect()
        for attempt in 0..<2 {
            let known = dps.keys.isEmpty ? ["1"] : Array(dps.keys)
            let (cmd, payload) = TuyaPayloads.query(version: config.version, devId: config.id,
                                                    device22: device22, dps: known)
            let resp: Response
            do {
                resp = try await request(cmd: cmd, payload: payload,
                                         expects: [cmd, TuyaCommand.dpQuery, TuyaCommand.dpQueryNew,
                                                   TuyaCommand.status, TuyaCommand.controlNew],
                                         requireData: true)
            } catch TuyaError.disconnected where dps.isEmpty {
                // Aparelhos 3.3 costumam derrubar a conexão quando a chave ou a versão estão erradas.
                throw TuyaError.connectFailed("o aparelho fechou a conexão — confira a Local Key e a versão do protocolo")
            }
            if let json = resp.json, String(decoding: json, as: UTF8.self).contains("data unvalid"),
               config.version == .v33, attempt == 0, !device22 {
                log.info("Aparelho é do tipo device22, refazendo consulta")
                device22 = true
                continue
            }
            break
        }
        return dps
    }

    /// Envia novos valores de DPs, por exemplo `["1": .bool(true), "2": .int(23)]`.
    public func set(_ values: [String: JSONValue]) async throws {
        try await connect()
        let (cmd, payload) = TuyaPayloads.control(version: config.version, devId: config.id, dps: values)
        let resp = try await request(cmd: cmd, payload: payload, expects: [cmd], requireData: false)
        if let rc = resp.frame.retcode, rc != 0 {
            let msg = resp.json.map { String(decoding: $0, as: UTF8.self) } ?? "código \(rc)"
            throw TuyaError.deviceError(msg)
        }
        merge(values)
    }

    // MARK: Conexão

    private func performConnect() async throws {
        guard config.isComplete else { throw TuyaError.notConfigured }
        teardown(reason: nil, emit: false)
        setState(.connecting)
        let conn = TCPConnection(host: config.host, port: config.port)
        do {
            try await conn.start()
        } catch {
            conn.cancel()
            setState(.failed(error.localizedDescription))
            throw TuyaError.connectFailed(error.localizedDescription)
        }
        connection = conn
        buffer = Data()
        cipher = TuyaCipherState(version: config.version, localKey: Data(config.localKey.utf8))
        readTask = Task { await self.readLoop(conn) }

        do {
            if config.version.usesSessionKey { try await negotiateSessionKey() }
        } catch {
            teardown(reason: error.localizedDescription)
            throw error
        }
        setState(.connected)
        heartbeatTask = Task { await self.heartbeatLoop() }
    }

    private func negotiateSessionKey() async throws {
        let localNonce = TuyaCrypto.randomBytes(16)
        let resp: Response
        do {
            resp = try await request(cmd: TuyaCommand.sessKeyNegStart, payload: localNonce,
                                     expects: [TuyaCommand.sessKeyNegResp], requireData: false, timeout: 5)
        } catch TuyaError.timeout {
            throw TuyaError.negotiationFailed("sem resposta")
        } catch TuyaError.disconnected {
            throw TuyaError.negotiationFailed("o aparelho fechou a conexão — confira a Local Key e a versão")
        }
        let r: Data
        do {
            r = try cipher.negotiationResponse(of: resp.frame)
        } catch {
            throw TuyaError.negotiationFailed("não consegui decifrar a resposta")
        }
        let remoteNonce = r.bytes(0, 16)
        guard r.bytes(16, 32) == TuyaCrypto.hmacSHA256(localNonce, key: cipher.localKey) else {
            throw TuyaError.negotiationFailed("HMAC não confere — a Local Key está errada")
        }
        let finish = try cipher.encode(cmd: TuyaCommand.sessKeyNegFinish,
                                       payload: TuyaCrypto.hmacSHA256(remoteNonce, key: cipher.localKey))
        try await connection?.send(finish)
        cipher.key = try TuyaCipherState.sessionKey(version: config.version, localKey: cipher.localKey,
                                                    localNonce: localNonce, remoteNonce: remoteNonce)
    }

    private func heartbeatLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(9))
            guard !Task.isCancelled, state == .connected else { return }
            let (cmd, payload) = TuyaPayloads.heartbeat(devId: config.id)
            do {
                _ = try await request(cmd: cmd, payload: payload, expects: [cmd], requireData: false, timeout: 6)
            } catch {
                log.info("Heartbeat falhou: \(error.localizedDescription)")
                teardown(reason: "Sem resposta do aparelho")
                return
            }
        }
    }

    private func readLoop(_ conn: TCPConnection) async {
        while !Task.isCancelled {
            do {
                let chunk = try await conn.receive()
                guard connection === conn else { return }
                handleIncoming(chunk)
            } catch {
                guard connection === conn else { return }
                teardown(reason: error.localizedDescription)
                return
            }
        }
    }

    private func teardown(reason: String?, emit: Bool = true) {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        readTask?.cancel()
        readTask = nil
        connection?.cancel()
        connection = nil
        for p in pending { resolve(p, .failure(TuyaError.disconnected)) }
        pending.removeAll()
        if emit { setState(reason.map { .failed($0) } ?? .disconnected) }
    }

    private func setState(_ s: ConnectionState) {
        guard s != state else { return }
        state = s
        eventSink.yield(.state(s))
    }

    // MARK: Requisição / resposta

    private func request(cmd: UInt32, payload: Data, expects: Set<UInt32>, requireData: Bool,
                         timeout: TimeInterval = 5) async throws -> Response {
        guard let connection else { throw TuyaError.disconnected }
        let p = Pending(expects: expects, requireData: requireData)
        pending.append(p)
        let frame = try cipher.encode(cmd: cmd, payload: payload)
        do {
            try await connection.send(frame)
        } catch {
            resolve(p, .failure(TuyaError.disconnected))
        }
        let id = p.id
        Task {
            try? await Task.sleep(for: .seconds(timeout))
            self.expire(id)
        }
        return try await withCheckedThrowingContinuation { cont in
            if let r = p.result { cont.resume(with: r) } else { p.continuation = cont }
        }
    }

    private func expire(_ id: UUID) {
        guard let p = pending.first(where: { $0.id == id }) else { return }
        resolve(p, .failure(TuyaError.timeout))
    }

    private func resolve(_ p: Pending, _ r: Result<Response, Error>) {
        pending.removeAll { $0 === p }
        if let c = p.continuation {
            p.continuation = nil
            c.resume(with: r)
        } else if p.result == nil {
            p.result = r
        }
    }

    private func handleIncoming(_ chunk: Data) {
        buffer.append(chunk)
        while true {
            let length: Int?
            do { length = try TuyaFrameCodec.frameLength(in: &buffer) } catch { buffer.removeAll(); return }
            guard let length, buffer.count >= length else { return }
            let raw = buffer.prefix(length)
            buffer.removeFirst(length)
            do {
                let frame = try cipher.decodeFrame(Data(raw))
                if !frame.integrityOK { log.debug("CRC/HMAC não confere no cmd \(frame.cmd)") }
                dispatch(frame)
            } catch {
                log.error("Frame ilegível: \(error.localizedDescription)")
                if let p = pending.first {
                    resolve(p, .failure(TuyaError.decodeFailed("verifique Local Key e versão")))
                }
            }
        }
    }

    private func dispatch(_ frame: TuyaFrame) {
        var json: Data?
        if frame.cmd != TuyaCommand.sessKeyNegResp {
            do {
                json = try cipher.plaintext(of: frame)
            } catch {
                log.error("Payload ilegível cmd \(frame.cmd): \(error.localizedDescription)")
            }
            if let json, let changed = TuyaPayloads.dps(from: json) {
                merge(changed)
            }
        }
        let resp = Response(frame: frame, json: json)
        if let p = pending.first(where: { $0.expects.contains(frame.cmd) && (!$0.requireData || json != nil) }) {
            resolve(p, .success(resp))
        }
    }

    private func merge(_ changed: [String: JSONValue]) {
        var diff: [String: JSONValue] = [:]
        for (k, v) in changed where dps[k] != v {
            dps[k] = v
            diff[k] = v
        }
        if !diff.isEmpty { eventSink.yield(.dps(diff)) }
    }
}
