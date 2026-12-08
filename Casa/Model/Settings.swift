import CasaCore
import Foundation

/// Como o Casa fala com o ar.
enum ACKind: String, Codable, CaseIterable, Identifiable {
    /// Elgin Air / AC Freedom: módulo AUX, controle pela nuvem.
    case aux
    /// Elgin Smart: módulo Tuya, controle local na rede.
    case tuya

    var id: String { rawValue }

    var label: String {
        switch self {
        case .aux: "Elgin Air (nuvem)"
        case .tuya: "Elgin Smart (local)"
        }
    }
}

/// Configuração do ar-condicionado (o que não é segredo vai no UserDefaults; senha e Local Key vão no Keychain).
struct ACSettings: Codable, Equatable {
    var kind: ACKind = .aux
    var name = "Ar-condicionado"

    // Elgin Air / AC Freedom (nuvem AUX)
    var auxRegion: AUXRegion = .usa
    var auxUser = ""
    var auxDeviceID = ""

    // Elgin Smart (Tuya local)
    var deviceID = ""
    var host = ""
    var version: TuyaVersion = .v33
    /// Perfil de DPs. Nil = adivinhar pelo padrão Tuya a partir dos DPs ao vivo.
    var profile: ACProfile?
    /// Esquema vindo do devices.json (para mostrar nomes dos DPs na tela de diagnóstico).
    var schema: [DPSchema] = []
}

struct CameraSettings: Codable, Equatable {
    var name = "Câmera"
    var host = ""
    var user = ""
    var rtspPort = 554
    var onvifPort = 2020
    /// stream1 = alta qualidade, stream2 = qualidade padrão (mais leve para o popover).
    var popoverStream = "stream2"
    var windowStream = "stream1"
    var ptzEnabled = true

    var isConfigured: Bool { !host.isEmpty && !user.isEmpty }

    func url(stream: String) -> URL? {
        URL(string: "rtsp://\(host):\(rtspPort)/\(stream)")
    }
}

enum SettingsStore {
    private static let acKey = "settings.ac"
    private static let cameraKey = "settings.camera"
    private static let tokenKey = "api.token"

    static func loadAC() -> ACSettings {
        if let dev = DevOverrides.aux { return dev.settings }
        if let dev = DevOverrides.ac { return dev.settings }
        return load(acKey) ?? ACSettings()
    }

    static func saveAC(_ s: ACSettings) { save(s, acKey) }

    static func loadCamera() -> CameraSettings {
        if let dev = DevOverrides.camera { return dev.settings }
        return load(cameraKey) ?? CameraSettings()
    }

    static func saveCamera(_ s: CameraSettings) { save(s, cameraKey) }

    static var acLocalKey: String {
        get { DevOverrides.ac?.key ?? Keychain.get("ac.localKey") ?? "" }
        set { if DevOverrides.ac == nil { Keychain.set(newValue, for: "ac.localKey") } }
    }

    static var auxPassword: String {
        get { DevOverrides.aux?.password ?? Keychain.get("aux.password") ?? "" }
        set { if DevOverrides.aux == nil { Keychain.set(newValue, for: "aux.password") } }
    }

    static var cameraPassword: String {
        get { DevOverrides.camera?.password ?? Keychain.get("camera.password") ?? "" }
        set { if DevOverrides.camera == nil { Keychain.set(newValue, for: "camera.password") } }
    }

    /// Token da API local (gerado na primeira execução).
    static var apiToken: String {
        if let t = UserDefaults.standard.string(forKey: tokenKey) { return t }
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let t = bytes.map { String(format: "%02x", $0) }.joined()
        UserDefaults.standard.set(t, forKey: tokenKey)
        return t
    }

    private static func load<T: Decodable>(_ key: String) -> T? {
        guard let d = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }

    private static func save<T: Encodable>(_ v: T, _ key: String) {
        if DevOverrides.active { return }
        if let d = try? JSONEncoder().encode(v) { UserDefaults.standard.set(d, forKey: key) }
    }
}

/// Só em Debug: configuração por variáveis de ambiente, para testar com os simuladores
/// (`Tools/mock_tuya_device.py` e `casactl demo-camera`) sem mexer no Keychain.
///
///     CASA_DEV_AUX="URL,USUARIO,SENHA,DEVICE_ID"      (Tools/mock_aux_cloud.py)
///     CASA_DEV_AC="ID,LOCALKEY,HOST,VERSAO[,PORTA]"    (Tools/mock_tuya_device.py)
///     CASA_DEV_CAMERA="HOST,USUARIO,SENHA[,PORTA_RTSP]"
enum DevOverrides {
    struct AUX { var settings: ACSettings; var password: String; var baseURL: URL? }
    struct AC { var settings: ACSettings; var key: String; var port: UInt16 }
    struct Camera { var settings: CameraSettings; var password: String }

    static var active: Bool { aux != nil || ac != nil || camera != nil }

    static let aux: AUX? = {
        #if DEBUG
        guard let raw = ProcessInfo.processInfo.environment["CASA_DEV_AUX"] else { return nil }
        let p = raw.split(separator: ",").map(String.init)
        guard p.count >= 4 else { return nil }
        var s = ACSettings()
        s.kind = .aux
        s.name = "Ar (nuvem simulada)"
        s.auxUser = p[1]
        s.auxDeviceID = p[3]
        return AUX(settings: s, password: p[2], baseURL: URL(string: p[0]))
        #else
        return nil
        #endif
    }()

    static let ac: AC? = {
        #if DEBUG
        guard let raw = ProcessInfo.processInfo.environment["CASA_DEV_AC"] else { return nil }
        let p = raw.split(separator: ",").map(String.init)
        guard p.count >= 4 else { return nil }
        var s = ACSettings()
        s.kind = .tuya
        s.name = "Ar (simulado)"
        s.deviceID = p[0]
        s.host = p[2]
        s.version = TuyaVersion(loose: p[3]) ?? .v33
        return AC(settings: s, key: p[1], port: p.count > 4 ? UInt16(p[4]) ?? 6668 : 6668)
        #else
        return nil
        #endif
    }()

    static let camera: Camera? = {
        #if DEBUG
        guard let raw = ProcessInfo.processInfo.environment["CASA_DEV_CAMERA"] else { return nil }
        let p = raw.split(separator: ",").map(String.init)
        guard p.count >= 3 else { return nil }
        var s = CameraSettings()
        s.name = "Câmera (simulada)"
        s.host = p[0]
        s.user = p[1]
        s.ptzEnabled = false
        if p.count > 3, let port = Int(p[3]) { s.rtspPort = port }
        return Camera(settings: s, password: p[2])
        #else
        return nil
        #endif
    }()
}
