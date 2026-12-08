import CryptoKit
import Foundation

/// Resposta RTSP já separada do fluxo.
struct RTSPResponse {
    var status: Int
    var reason: String
    /// Cabeçalhos com nome em minúsculas; nomes repetidos (ex.: WWW-Authenticate) viram vários valores.
    var headers: [String: [String]]
    var body: Data

    func header(_ name: String) -> String? { headers[name.lowercased()]?.first }

    /// Tenta extrair uma resposta completa do início do buffer.
    static func parse(_ buffer: inout Data) -> RTSPResponse? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headText = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
        var lines = headText.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let statusLine = lines.removeFirst().split(separator: " ", maxSplits: 2).map(String.init)
        guard statusLine.count >= 2, statusLine[0].hasPrefix("RTSP/"), let status = Int(statusLine[1]) else {
            return nil
        }
        var headers: [String: [String]] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name, default: []].append(value)
        }
        let bodyLength = Int(headers["content-length"]?.first ?? "0") ?? 0
        let bodyStart = end.upperBound
        guard buffer.distance(from: bodyStart, to: buffer.endIndex) >= bodyLength else { return nil }
        let bodyEnd = buffer.index(bodyStart, offsetBy: bodyLength)
        let body = Data(buffer[bodyStart..<bodyEnd])
        buffer.removeSubrange(buffer.startIndex..<bodyEnd)
        return RTSPResponse(status: status, reason: statusLine.count > 2 ? statusLine[2] : "", headers: headers, body: body)
    }
}

/// Autenticação RTSP (Basic ou Digest). As câmeras Tapo usam Digest sem `qop`.
struct RTSPAuth {
    enum Scheme { case basic, digest }

    var scheme: Scheme
    var user: String
    var password: String
    var realm = ""
    var nonce = ""
    var opaque: String?
    var qop: String?
    var nc = 0

    /// Escolhe o melhor desafio entre os cabeçalhos `WWW-Authenticate` (prefere Digest).
    init?(challenges: [String], user: String, password: String) {
        self.user = user
        self.password = password
        if let digest = challenges.first(where: { $0.lowercased().hasPrefix("digest") }) {
            scheme = .digest
            let params = Self.params(String(digest.dropFirst(6)))
            realm = params["realm"] ?? ""
            nonce = params["nonce"] ?? ""
            opaque = params["opaque"]
            qop = params["qop"].flatMap { q in q.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.first { $0 == "auth" } }
        } else if challenges.contains(where: { $0.lowercased().hasPrefix("basic") }) {
            scheme = .basic
        } else {
            return nil
        }
    }

    mutating func header(method: String, uri: String) -> String {
        switch scheme {
        case .basic:
            return "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
        case .digest:
            let ha1 = Self.md5Hex("\(user):\(realm):\(password)")
            let ha2 = Self.md5Hex("\(method):\(uri)")
            var parts = ["username=\"\(user)\"", "realm=\"\(realm)\"", "nonce=\"\(nonce)\"", "uri=\"\(uri)\""]
            if let qop {
                nc += 1
                let ncs = String(format: "%08x", nc)
                let cnonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
                let response = Self.md5Hex("\(ha1):\(nonce):\(ncs):\(cnonce):\(qop):\(ha2)")
                parts += ["response=\"\(response)\"", "qop=\(qop)", "nc=\(ncs)", "cnonce=\"\(cnonce)\""]
            } else {
                parts.append("response=\"\(Self.md5Hex("\(ha1):\(nonce):\(ha2)"))\"")
            }
            if let opaque { parts.append("opaque=\"\(opaque)\"") }
            return "Digest " + parts.joined(separator: ", ")
        }
    }

    static func md5Hex(_ s: String) -> String {
        Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Faz o parse de `chave="valor", chave2=valor2`.
    static func params(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        var key = ""
        var value = ""
        var inKey = true
        var inQuotes = false
        func commit() {
            let k = key.trimmingCharacters(in: .whitespaces).lowercased()
            if !k.isEmpty { out[k] = value }
            key = ""
            value = ""
            inKey = true
        }
        for ch in s {
            if inKey {
                if ch == "=" { inKey = false } else if ch == "," { commit() } else { key.append(ch) }
            } else if ch == "\"" {
                inQuotes.toggle()
            } else if ch == ",", !inQuotes {
                commit()
            } else if inQuotes || ch != " " {
                value.append(ch)
            }
        }
        commit()
        return out
    }
}

/// Descrição de sessão (SDP) — só o que precisamos para o vídeo.
struct SDPDescription {
    struct Media {
        var type: String
        var payloadType: Int
        var codec: String = ""
        var clockRate: Int = 90000
        var control: String?
        var fmtp: [String: String] = [:]
    }

    var sessionControl: String?
    var media: [Media] = []

    var video: Media? {
        media.first { $0.type == "video" && ["H264", "H265", "HEVC"].contains($0.codec.uppercased()) }
    }

    init(_ text: String) {
        var current: Media?
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("m=") {
                if let current { media.append(current) }
                let parts = line.dropFirst(2).split(separator: " ")
                current = Media(type: parts.first.map(String.init) ?? "",
                                payloadType: parts.count > 3 ? Int(parts[3]) ?? -1 : -1)
            } else if line.hasPrefix("a=control:") {
                let c = String(line.dropFirst(10))
                if current != nil { current?.control = c } else { sessionControl = c }
            } else if line.hasPrefix("a=rtpmap:"), current != nil {
                // a=rtpmap:96 H264/90000
                let parts = line.dropFirst(9).split(separator: " ", maxSplits: 1)
                if parts.count == 2, Int(parts[0]) == current?.payloadType {
                    let enc = parts[1].split(separator: "/")
                    current?.codec = enc.first.map(String.init) ?? ""
                    if enc.count > 1, let r = Int(enc[1]) { current?.clockRate = r }
                }
            } else if line.hasPrefix("a=fmtp:"), current != nil {
                let parts = line.dropFirst(7).split(separator: " ", maxSplits: 1)
                guard parts.count == 2 else { continue }
                for kv in parts[1].split(separator: ";") {
                    let pair = kv.split(separator: "=", maxSplits: 1)
                    if pair.count == 2 {
                        current?.fmtp[pair[0].trimmingCharacters(in: .whitespaces).lowercased()] =
                            pair[1].trimmingCharacters(in: .whitespaces)
                    }
                }
            }
        }
        if let current { media.append(current) }
    }

    /// Resolve um `a=control` relativo contra a URL base.
    static func resolve(_ control: String?, base: String) -> String {
        guard let c = control, !c.isEmpty, c != "*" else { return base }
        if c.lowercased().hasPrefix("rtsp://") || c.lowercased().hasPrefix("rtsps://") { return c }
        return base.hasSuffix("/") ? base + c : base + "/" + c
    }
}
