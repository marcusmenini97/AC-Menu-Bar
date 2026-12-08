import Foundation
import os

public enum RTSPError: LocalizedError, Equatable {
    case badURL
    case unauthorized
    case status(Int, String)
    case noVideoTrack
    case unsupportedCodec(String)
    case connectionClosed

    public var errorDescription: String? {
        switch self {
        case .badURL: "Endereço RTSP inválido."
        case .unauthorized: "Usuário ou senha da câmera incorretos (use a \"Conta da câmera\" criada no app Tapo)."
        case .status(let c, let r): "A câmera respondeu \(c) \(r)."
        case .noVideoTrack: "A câmera não ofereceu vídeo."
        case .unsupportedCodec(let c): "Codec de vídeo não suportado: \(c)."
        case .connectionClosed: "A câmera encerrou a conexão."
        }
    }
}

/// Cliente RTSP mínimo: RTP intercalado no próprio TCP (`RTP/AVP/TCP`), só a trilha de vídeo.
///
/// Fluxo: OPTIONS → DESCRIBE (com Digest) → SETUP → PLAY → recebe `$`-frames.
/// Mantém a sessão viva com GET_PARAMETER e um RTCP Receiver Report periódico.
public actor RTSPClient {
    public enum Event: Sendable {
        case playing(VideoCodec)
        case accessUnit(VideoAccessUnit)
        case stopped(String?)
    }

    public struct Credentials: Sendable {
        public var user: String
        public var password: String

        public init(user: String, password: String) {
            self.user = user
            self.password = password
        }
    }

    private let url: String
    private let host: String
    private let port: UInt16
    private let credentials: Credentials?
    private let handler: @Sendable (Event) -> Void
    private let log = Logger(subsystem: "com.marcusmenini.Casa", category: "rtsp")

    private var connection: TCPConnection?
    private var buffer = Data()
    private var cseq = 0
    private var auth: RTSPAuth?
    private var session: String?
    private var sessionTimeout = 60
    private var aggregateURL = ""
    private var depacketizer: RTPDepacketizer?
    private var videoPayloadType = -1
    private var lastSSRC: UInt32 = 0
    private var readTask: Task<Void, Never>?
    private var keepAliveTask: Task<Void, Never>?
    private var stopped = false

    /// - Parameters:
    ///   - url: `rtsp://IP:554/stream1` (sem usuário e senha na URL).
    ///   - handler: chamado fora do ator para cada evento — inclusive para cada quadro.
    public init(url: URL, credentials: Credentials?, handler: @escaping @Sendable (Event) -> Void) throws {
        guard url.scheme?.lowercased() == "rtsp", let host = url.host() else { throw RTSPError.badURL }
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        comps.user = nil
        comps.password = nil
        self.url = comps.string ?? url.absoluteString
        self.host = host
        self.port = UInt16(url.port ?? 554)
        self.credentials = credentials
        self.handler = handler
    }

    public func start() async throws {
        let conn = TCPConnection(host: host, port: port)
        connection = conn
        do {
            try await conn.start()
            try await handshake()
        } catch {
            teardownConnection()
            throw error
        }
        readTask = Task { await self.readLoop(conn) }
        keepAliveTask = Task { await self.keepAliveLoop() }
    }

    public func stop() async {
        guard !stopped else { return }
        stopped = true
        if let connection, let session {
            // Educado com a câmera: libera a sessão (as Tapo têm limite de clientes simultâneos).
            let req = "TEARDOWN \(aggregateURL) RTSP/1.0\r\nCSeq: \(cseq + 1)\r\nSession: \(session)\r\n\r\n"
            try? await connection.send(Data(req.utf8))
        }
        teardownConnection()
        handler(.stopped(nil))
    }

    // MARK: Handshake

    private func handshake() async throws {
        _ = try? await request("OPTIONS", url)

        let describe = try await request("DESCRIBE", url, headers: ["Accept": "application/sdp"])
        let sdp = SDPDescription(String(decoding: describe.body, as: UTF8.self))
        guard let video = sdp.video else { throw RTSPError.noVideoTrack }

        let codec: VideoCodec
        var sprop: [Data] = []
        switch video.codec.uppercased() {
        case "H264":
            codec = .h264
            if let s = video.fmtp["sprop-parameter-sets"] {
                sprop = s.split(separator: ",").compactMap { Data(base64Encoded: String($0)) }
            }
        case "H265", "HEVC":
            codec = .h265
            for k in ["sprop-vps", "sprop-sps", "sprop-pps"] {
                if let v = video.fmtp[k], let d = Data(base64Encoded: v) { sprop.append(d) }
            }
        default:
            throw RTSPError.unsupportedCodec(video.codec)
        }
        depacketizer = RTPDepacketizer(codec: codec, sprop: sprop)
        videoPayloadType = video.payloadType

        let base = describe.header("Content-Base") ?? describe.header("Content-Location") ?? url
        aggregateURL = SDPDescription.resolve(sdp.sessionControl, base: base)
        let trackURL = SDPDescription.resolve(video.control, base: base)

        let setup = try await request("SETUP", trackURL, headers: ["Transport": "RTP/AVP/TCP;unicast;interleaved=0-1"])
        guard let sessionHeader = setup.header("Session") else { throw RTSPError.status(setup.status, "sem Session") }
        let parts = sessionHeader.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        session = parts.first
        if let t = parts.first(where: { $0.lowercased().hasPrefix("timeout=") }), let v = Int(t.dropFirst(8)) {
            sessionTimeout = max(10, v)
        }

        _ = try await request("PLAY", aggregateURL, headers: ["Range": "npt=0.000-"])
        handler(.playing(codec))
    }

    @discardableResult
    private func request(_ method: String, _ uri: String, headers: [String: String] = [:]) async throws -> RTSPResponse {
        for attempt in 0..<2 {
            cseq += 1
            var text = "\(method) \(uri) RTSP/1.0\r\nCSeq: \(cseq)\r\nUser-Agent: Casa/1.0\r\n"
            if auth != nil, let h = auth?.header(method: method, uri: uri) { text += "Authorization: \(h)\r\n" }
            if let session { text += "Session: \(session)\r\n" }
            for (k, v) in headers { text += "\(k): \(v)\r\n" }
            text += "\r\n"
            guard let connection else { throw RTSPError.connectionClosed }
            try await connection.send(Data(text.utf8))
            let resp = try await readResponse()
            if resp.status == 401, attempt == 0, let creds = credentials,
               let challenges = resp.headers["www-authenticate"],
               let a = RTSPAuth(challenges: challenges, user: creds.user, password: creds.password) {
                auth = a
                continue
            }
            if resp.status == 401 { throw RTSPError.unauthorized }
            guard (200..<300).contains(resp.status) else { throw RTSPError.status(resp.status, resp.reason) }
            return resp
        }
        throw RTSPError.unauthorized
    }

    private func readResponse() async throws -> RTSPResponse {
        guard let connection else { throw RTSPError.connectionClosed }
        while true {
            skipInterleaved()
            if let r = RTSPResponse.parse(&buffer) { return r }
            let chunk = try await withTimeout(8) { try await connection.receive() }
            buffer.append(chunk)
        }
    }

    /// Durante o handshake pode chegar RTP antes da resposta; processa e remove.
    private func skipInterleaved() {
        while buffer.first == 0x24, buffer.count >= 4 {
            let len = Int(buffer.readUInt16BE(at: 2))
            guard buffer.count >= 4 + len else { return }
            handleInterleaved(channel: buffer[buffer.startIndex + 1], buffer.bytes(4, len))
            buffer.removeFirst(4 + len)
        }
    }

    // MARK: Streaming

    private func readLoop(_ conn: TCPConnection) async {
        while !Task.isCancelled {
            do {
                buffer.append(try await conn.receive())
                drain()
            } catch {
                guard !stopped else { return }
                log.info("RTSP caiu: \(error.localizedDescription)")
                teardownConnection()
                handler(.stopped(RTSPError.connectionClosed.localizedDescription))
                return
            }
        }
    }

    private func drain() {
        while !buffer.isEmpty {
            if buffer.first == 0x24 { // '$' — pacote intercalado
                guard buffer.count >= 4 else { return }
                let len = Int(buffer.readUInt16BE(at: 2))
                guard buffer.count >= 4 + len else { return }
                handleInterleaved(channel: buffer[buffer.startIndex + 1], buffer.bytes(4, len))
                buffer.removeFirst(4 + len)
            } else if buffer.starts(with: Data("RTSP/".utf8)) {
                // Resposta de keep-alive.
                guard RTSPResponse.parse(&buffer) != nil else { return }
            } else {
                let rtsp = Data("RTSP/".utf8)
                if buffer.count < rtsp.count, rtsp.starts(with: buffer) { return } // talvez o início de "RTSP/"
                // Lixo no fluxo: avança até o próximo '$' ou 'R' para se ressincronizar.
                let after = buffer.index(after: buffer.startIndex)
                let next = buffer[after...].firstIndex { $0 == 0x24 || $0 == UInt8(ascii: "R") } ?? buffer.endIndex
                buffer.removeSubrange(buffer.startIndex..<next)
            }
        }
    }

    private func handleInterleaved(channel: UInt8, _ data: Data) {
        guard channel == 0, let pkt = RTPPacket(data), var d = depacketizer else { return }
        if videoPayloadType >= 0, pkt.payloadType != videoPayloadType { return }
        lastSSRC = pkt.ssrc
        let units = d.push(pkt)
        depacketizer = d
        for au in units { handler(.accessUnit(au)) }
    }

    private func keepAliveLoop() async {
        var elapsed = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let connection, let session else { return }
            elapsed += 5
            // RTCP Receiver Report vazio no canal 1 (algumas câmeras exigem).
            var rr = Data([0x24, 0x01, 0x00, 0x08, 0x80, 0xC9, 0x00, 0x01])
            rr.appendUInt32BE(0x4341_5341) // "CASA"
            try? await connection.send(rr)
            if elapsed >= sessionTimeout / 2 {
                elapsed = 0
                cseq += 1
                var text = "GET_PARAMETER \(aggregateURL) RTSP/1.0\r\nCSeq: \(cseq)\r\nSession: \(session)\r\n"
                if auth != nil, let h = auth?.header(method: "GET_PARAMETER", uri: aggregateURL) {
                    text += "Authorization: \(h)\r\n"
                }
                text += "\r\n"
                try? await connection.send(Data(text.utf8))
            }
        }
    }

    private func teardownConnection() {
        readTask?.cancel()
        readTask = nil
        keepAliveTask?.cancel()
        keepAliveTask = nil
        connection?.cancel()
        connection = nil
    }
}
