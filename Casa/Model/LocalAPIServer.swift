import CasaShared
import Foundation
import Network
import os

/// API HTTP mínima em 127.0.0.1, usada pela extensão da Central de Controle
/// (e por scripts, Atalhos, Raycast…). Exige `Authorization: Bearer <token>`.
///
///     GET  /v1/ac           → estado (ACSnapshot)
///     POST /v1/ac           → {"power":true} {"toggle":true} {"target":23} {"targetDelta":-1} {"mode":"cold"} {"fan":"auto"}
@MainActor
final class LocalAPIServer {
    let port: UInt16
    let token: String
    private(set) var error: String?
    private var listener: NWListener?
    private let ac: ACController
    private let log = Logger(subsystem: "com.marcusmenini.Casa", category: "api")

    init(ac: ACController, port: UInt16 = CasaShared.defaultAPIPort, token: String) {
        self.ac = ac
        self.port = port
        self.token = token
    }

    func start() {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        params.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: params)
            let token = token
            l.newConnectionHandler = { [weak self] conn in
                let route: HTTPConnection.Router = { [weak self] req in
                    guard let self else { return HTTPResponse(status: 503, body: Data()) }
                    return await self.handle(req, token: token)
                }
                HTTPConnection(conn, route: route).start()
            }
            l.stateUpdateHandler = { [weak self] state in
                if case .failed(let e) = state {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.error = "Porta \(self.port) indisponível: \(e.localizedDescription)"
                    }
                }
            }
            l.start(queue: .global(qos: .userInitiated))
            listener = l
            CasaShared.publishAPI(port: port, token: token)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func handle(_ req: HTTPRequest, token: String) async -> HTTPResponse {
        // Navegadores sempre mandam Origin; recusar evita que um site qualquer comande o ar.
        if req.headers["origin"] != nil { return .json(403, ["error": "origem não permitida"]) }
        guard req.headers["authorization"] == "Bearer \(token)" else {
            return .json(401, ["error": "token inválido"])
        }
        switch (req.method, req.path) {
        case ("GET", "/v1/ac"):
            return snapshotResponse()
        case ("POST", "/v1/ac"):
            guard let cmd = try? JSONDecoder().decode(ACCommand.self, from: req.body) else {
                return .json(400, ["error": "JSON inválido"])
            }
            do {
                try await ac.apply(cmd)
                return snapshotResponse()
            } catch {
                return .json(502, ["error": error.localizedDescription])
            }
        default:
            return .json(404, ["error": "rota desconhecida"])
        }
    }

    private func snapshotResponse() -> HTTPResponse {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return HTTPResponse(status: 200, body: (try? enc.encode(ac.snapshot)) ?? Data())
    }
}

struct HTTPRequest: Sendable {
    var method: String
    var path: String
    var headers: [String: String]
    var body: Data
}

struct HTTPResponse: Sendable {
    var status: Int
    var body: Data

    static func json(_ status: Int, _ obj: [String: String]) -> HTTPResponse {
        HTTPResponse(status: status, body: (try? JSONEncoder().encode(obj)) ?? Data())
    }
}

/// Lê uma requisição HTTP/1.1, responde e fecha.
final class HTTPConnection: Sendable {
    typealias Router = @Sendable (HTTPRequest) async -> HTTPResponse

    private let conn: NWConnection
    private let route: Router

    init(_ conn: NWConnection, route: @escaping Router) {
        self.conn = conn
        self.route = route
    }

    func start() {
        conn.start(queue: .global(qos: .userInitiated))
        receive(Data())
    }

    private func receive(_ buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, done, error in
            var buf = buffer
            if let data { buf.append(data) }
            if let req = Self.parse(buf) {
                Task {
                    let resp = await route(req)
                    send(resp)
                }
            } else if done || error != nil || buf.count > 1_000_000 {
                conn.cancel()
            } else {
                receive(buf)
            }
        }
    }

    private func send(_ r: HTTPResponse) {
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
                      404: "Not Found", 502: "Bad Gateway", 503: "Service Unavailable"][r.status] ?? "OK"
        var head = "HTTP/1.1 \(r.status) \(reason)\r\nContent-Type: application/json; charset=utf-8\r\n"
        head += "Content-Length: \(r.body.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + r.body, completion: .contentProcessed { [conn] _ in conn.cancel() })
    }

    static func parse(_ buf: Data) -> HTTPRequest? {
        guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ").map(String.init)
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines {
            guard let c = l.firstIndex(of: ":") else { continue }
            headers[l[..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = buf[end.upperBound...]
        guard body.count >= length else { return nil }
        let path = first[1].split(separator: "?").first.map(String.init) ?? first[1]
        return HTTPRequest(method: first[0], path: path, headers: headers, body: Data(body.prefix(length)))
    }
}
