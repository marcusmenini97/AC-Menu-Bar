import Foundation

/// Liga/desliga partes do app sem apagar código.
public enum Features {
    /// Câmera Tapo (RTSP/ONVIF). Desligada por enquanto: o código continua em CasaCore/Camera.
    public static let camera = false
}

/// Constantes compartilhadas entre o app de barra de menus e a extensão da Central de Controle.
public enum CasaShared {
    /// App Group com prefixo do Team ID (no macOS não precisa registrar no portal).
    /// Vem do Info.plist (`CasaAppGroup`), que o Xcode preenche a partir de `Config/Base.xcconfig`.
    public static let appGroup = Bundle.main.object(forInfoDictionaryKey: "CasaAppGroup") as? String ?? "Casa"

    public static let defaultAPIPort: UInt16 = 47823

    public enum ControlKind {
        public static let acPower = "com.marcusmenini.Casa.control.acPower"
        public static let acTempUp = "com.marcusmenini.Casa.control.acTempUp"
        public static let acTempDown = "com.marcusmenini.Casa.control.acTempDown"
        public static let camera = "com.marcusmenini.Casa.control.camera"
    }

    enum Key {
        static let apiPort = "api.port"
        static let apiToken = "api.token"
        static let acSnapshot = "ac.snapshot"
    }

    public static var defaults: UserDefaults? { UserDefaults(suiteName: appGroup) }
}

/// Retrato do estado do ar, gravado pelo app no App Group para a Central de Controle
/// conseguir desenhar o controle instantaneamente, sem rede.
public struct ACSnapshot: Codable, Sendable, Equatable {
    public var name: String
    public var online: Bool
    public var isOn: Bool
    public var targetTemp: Double?
    public var currentTemp: Double?
    public var mode: String?
    public var modeLabel: String?
    public var fan: String?
    public var updatedAt: Date

    public init(name: String, online: Bool, isOn: Bool, targetTemp: Double?, currentTemp: Double?,
                mode: String?, modeLabel: String?, fan: String?, updatedAt: Date = .now) {
        self.name = name
        self.online = online
        self.isOn = isOn
        self.targetTemp = targetTemp
        self.currentTemp = currentTemp
        self.mode = mode
        self.modeLabel = modeLabel
        self.fan = fan
        self.updatedAt = updatedAt
    }

    public static let placeholder = ACSnapshot(name: "Ar-condicionado", online: false, isOn: false,
                                               targetTemp: 23, currentTemp: nil, mode: "cold",
                                               modeLabel: "Frio", fan: nil)

    public var targetTempText: String {
        guard let t = targetTemp else { return "--°" }
        return t.rounded() == t ? "\(Int(t))°" : String(format: "%.1f°", t)
    }
}

extension CasaShared {
    public static func loadSnapshot() -> ACSnapshot? {
        guard let data = defaults?.data(forKey: Key.acSnapshot) else { return nil }
        return try? JSONDecoder().decode(ACSnapshot.self, from: data)
    }

    public static func saveSnapshot(_ snapshot: ACSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults?.set(data, forKey: Key.acSnapshot)
    }

    public static func publishAPI(port: UInt16, token: String) {
        defaults?.set(Int(port), forKey: Key.apiPort)
        defaults?.set(token, forKey: Key.apiToken)
    }

    public static func apiEndpoint() -> (port: UInt16, token: String)? {
        guard let d = defaults, let token = d.string(forKey: Key.apiToken) else { return nil }
        let port = d.integer(forKey: Key.apiPort)
        return (port > 0 ? UInt16(port) : defaultAPIPort, token)
    }
}

/// Comando aceito pela API local (`POST /v1/ac`). Todos os campos são opcionais.
public struct ACCommand: Codable, Sendable, Equatable {
    public var power: Bool?
    public var toggle: Bool?
    public var target: Double?
    public var targetDelta: Double?
    public var mode: String?
    public var fan: String?

    public init(power: Bool? = nil, toggle: Bool? = nil, target: Double? = nil, targetDelta: Double? = nil,
                mode: String? = nil, fan: String? = nil) {
        self.power = power
        self.toggle = toggle
        self.target = target
        self.targetDelta = targetDelta
        self.mode = mode
        self.fan = fan
    }
}

public enum LocalAPIError: LocalizedError {
    case appNotRunning
    case http(Int, String)

    public var errorDescription: String? {
        switch self {
        case .appNotRunning: "O app Casa não está aberto."
        case .http(let code, let msg): "Erro \(code): \(msg)"
        }
    }
}

/// Cliente da API local que o app expõe em 127.0.0.1. Usado pela extensão da Central de Controle.
public struct LocalAPIClient: Sendable {
    public var port: UInt16
    public var token: String

    public init(port: UInt16, token: String) {
        self.port = port
        self.token = token
    }

    public static func fromAppGroup() throws -> LocalAPIClient {
        guard let ep = CasaShared.apiEndpoint() else { throw LocalAPIError.appNotRunning }
        return LocalAPIClient(port: ep.port, token: ep.token)
    }

    public func state() async throws -> ACSnapshot {
        try await request("GET", "/v1/ac", body: nil)
    }

    @discardableResult
    public func send(_ command: ACCommand) async throws -> ACSnapshot {
        try await request("POST", "/v1/ac", body: try JSONEncoder().encode(command))
    }

    private func request(_ method: String, _ path: String, body: Data?) async throws -> ACSnapshot {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        req.httpMethod = method
        req.timeoutInterval = 6
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: req)
        } catch {
            throw LocalAPIError.appNotRunning
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw LocalAPIError.http(code, String(data: data, encoding: .utf8) ?? "")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ACSnapshot.self, from: data)
    }
}
