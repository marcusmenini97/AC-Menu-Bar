import CryptoKit
import Foundation

public enum ONVIFError: LocalizedError {
    case http(Int)
    case fault(String)
    case noPTZ
    case noProfile

    public var errorDescription: String? {
        switch self {
        case .http(let c): "ONVIF respondeu HTTP \(c)."
        case .fault(let s): "ONVIF recusou: \(s)"
        case .noPTZ: "Esta câmera não tem movimento (PTZ)."
        case .noProfile: "Nenhum perfil de mídia ONVIF encontrado."
        }
    }
}

/// Cliente ONVIF mínimo (SOAP + WS-Security UsernameToken) só para mover a câmera.
/// Nas Tapo o serviço fica em `http://IP:2020/onvif/device_service`, com a mesma "Conta da câmera" do RTSP.
public actor ONVIFClient {
    public enum Direction: Sendable {
        case left, right, up, down

        var vector: (Double, Double) {
            switch self {
            case .left: (-1, 0)
            case .right: (1, 0)
            case .up: (0, 1)
            case .down: (0, -1)
            }
        }
    }

    private let deviceURL: URL
    private let user: String
    private let password: String
    private var ptzURL: URL?
    private var profileToken: String?
    private var relativeMoveWorks = true
    private let session: URLSession

    public init(host: String, port: Int = 2020, user: String, password: String) {
        deviceURL = URL(string: "http://\(host):\(port)/onvif/device_service")!
        self.user = user
        self.password = password
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 5
        session = URLSession(configuration: cfg)
    }

    /// Descobre os endpoints e o perfil. Lança `noPTZ` se a câmera não move.
    public func prepare() async throws {
        if ptzURL != nil, profileToken != nil { return }
        let caps = try await call(deviceURL, body: #"<GetCapabilities xmlns="http://www.onvif.org/ver10/device/wsdl"><Category>All</Category></GetCapabilities>"#)
        guard let ptz = Self.xaddr(in: caps, section: "PTZ").flatMap(URL.init(string:)) else { throw ONVIFError.noPTZ }
        let media = Self.xaddr(in: caps, section: "Media").flatMap(URL.init(string:)) ?? deviceURL
        let profiles = try await call(media, body: #"<GetProfiles xmlns="http://www.onvif.org/ver10/media/wsdl"/>"#)
        guard let token = Self.firstMatch(#"<(?:\w+:)?Profiles[^>]*\btoken="([^"]+)""#, in: profiles) else {
            throw ONVIFError.noProfile
        }
        ptzURL = ptz
        profileToken = token
    }

    /// Dá um "passo" na direção indicada.
    public func nudge(_ direction: Direction, step: Double = 0.06) async throws {
        try await prepare()
        guard let ptzURL, let profileToken else { throw ONVIFError.noPTZ }
        let (x, y) = direction.vector
        if relativeMoveWorks {
            do {
                _ = try await call(ptzURL, body: """
                <RelativeMove xmlns="http://www.onvif.org/ver20/ptz/wsdl"><ProfileToken>\(profileToken)</ProfileToken>\
                <Translation><PanTilt xmlns="http://www.onvif.org/ver10/schema" x="\(x * step)" y="\(y * step)"/></Translation>\
                </RelativeMove>
                """)
                return
            } catch ONVIFError.fault {
                relativeMoveWorks = false
            }
        }
        // Alternativa: movimento contínuo curto e parada.
        _ = try await call(ptzURL, body: """
        <ContinuousMove xmlns="http://www.onvif.org/ver20/ptz/wsdl"><ProfileToken>\(profileToken)</ProfileToken>\
        <Velocity><PanTilt xmlns="http://www.onvif.org/ver10/schema" x="\(x * 0.5)" y="\(y * 0.5)"/></Velocity>\
        </ContinuousMove>
        """)
        try await Task.sleep(for: .milliseconds(350))
        _ = try await call(ptzURL, body: """
        <Stop xmlns="http://www.onvif.org/ver20/ptz/wsdl"><ProfileToken>\(profileToken)</ProfileToken>\
        <PanTilt>true</PanTilt><Zoom>false</Zoom></Stop>
        """)
    }

    // MARK: SOAP

    private func call(_ url: URL, body: String) async throws -> String {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/soap+xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(envelope(body).utf8)
        let (data, resp) = try await session.data(for: req)
        let text = String(decoding: data, as: UTF8.self)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if text.contains("Fault>") || code == 400 || code == 500 {
            let reason = Self.firstMatch(#"<(?:\w+:)?Text[^>]*>([^<]+)<"#, in: text) ?? "erro \(code)"
            throw ONVIFError.fault(reason)
        }
        guard (200..<300).contains(code) else { throw ONVIFError.http(code) }
        return text
    }

    private func envelope(_ body: String) -> String {
        var nonce = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, nonce.count, &nonce)
        let created = ISO8601DateFormatter().string(from: Date())
        var digestInput = Data(nonce)
        digestInput.append(Data(created.utf8))
        digestInput.append(Data(password.utf8))
        let digest = Data(Insecure.SHA1.hash(data: digestInput)).base64EncodedString()
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope"><s:Header>\
        <Security s:mustUnderstand="1" xmlns="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-secext-1.0.xsd">\
        <UsernameToken><Username>\(xmlEscape(user))</Username>\
        <Password Type="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-username-token-profile-1.0#PasswordDigest">\(digest)</Password>\
        <Nonce EncodingType="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-soap-message-security-1.0#Base64Binary">\(Data(nonce).base64EncodedString())</Nonce>\
        <Created xmlns="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-utility-1.0.xsd">\(created)</Created>\
        </UsernameToken></Security></s:Header><s:Body>\(body)</s:Body></s:Envelope>
        """
    }

    private func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func xaddr(in xml: String, section: String) -> String? {
        firstMatch(#"<(?:\w+:)?\#(section)>\s*<(?:\w+:)?XAddr>([^<]+)</"#, in: xml)
    }

    static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text)
        else { return nil }
        return String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
