import CasaShared
import Foundation

/// Diz qual DP do aparelho corresponde a cada função do ar-condicionado.
/// Montado automaticamente a partir do `mapping` da nuvem Tuya, ou adivinhado pelos DPs ao vivo.
public struct ACProfile: Codable, Sendable, Equatable {
    public struct NumberDP: Codable, Sendable, Equatable {
        public var dp: String
        public var min: Double
        public var max: Double
        public var step: Double
        /// O valor bruto é `graus × 10^scale` (ex.: scale 1 → 240 = 24,0 °C).
        public var scale: Int

        public init(dp: String, min: Double = 16, max: Double = 31, step: Double = 1, scale: Int = 0) {
            self.dp = dp
            self.min = min
            self.max = max
            self.step = step
            self.scale = scale
        }

        var factor: Double { pow(10, Double(scale)) }

        public func value(in dps: [String: JSONValue]) -> Double? {
            dps[dp]?.doubleValue.map { $0 / factor }
        }

        public func raw(_ value: Double) -> JSONValue {
            let clamped = Swift.min(max, Swift.max(min, (value / step).rounded() * step))
            return .int(Int((clamped * factor).rounded()))
        }
    }

    public struct EnumDP: Codable, Sendable, Equatable {
        public var dp: String
        public var values: [String]

        public init(dp: String, values: [String]) {
            self.dp = dp
            self.values = values
        }
    }

    public struct ToggleDP: Codable, Sendable, Equatable, Identifiable {
        public var id: String { dp }
        public var dp: String
        public var code: String

        public init(dp: String, code: String) {
            self.dp = dp
            self.code = code
        }

        public var label: String { ACLabels.toggle(code).0 }
        public var symbol: String { ACLabels.toggle(code).1 }
    }

    public var power: String?
    public var targetTemp: NumberDP?
    public var currentTemp: NumberDP?
    public var mode: EnumDP?
    public var fan: EnumDP?
    public var toggles: [ToggleDP] = []

    public init(power: String? = nil, targetTemp: NumberDP? = nil, currentTemp: NumberDP? = nil,
                mode: EnumDP? = nil, fan: EnumDP? = nil, toggles: [ToggleDP] = []) {
        self.power = power
        self.targetTemp = targetTemp
        self.currentTemp = currentTemp
        self.mode = mode
        self.fan = fan
        self.toggles = toggles
    }

    // MARK: Construção

    static let powerCodes = ["switch", "power", "switch_1", "Power"]
    static let targetCodes = ["temp_set", "set_temp", "temperature_set", "temp_value", "TempSet"]
    static let currentCodes = ["temp_current", "temp_indoor", "indoor_temp", "current_temp", "temperature", "TempCurrent"]
    static let modeCodes = ["mode", "work_mode", "Mode"]
    static let fanCodes = ["windspeed", "fan_speed_enum", "fan_speed", "wind_speed", "fan_level", "level", "fan"]

    /// Monta o perfil a partir do esquema de DPs da nuvem (`devices.json`).
    public static func from(schema: [DPSchema]) -> ACProfile {
        func first(_ codes: [String], _ kinds: Set<DPSchema.Kind>) -> DPSchema? {
            for c in codes {
                if let s = schema.first(where: { $0.code == c && kinds.contains($0.kind) }) { return s }
            }
            return nil
        }
        var p = ACProfile()
        p.power = first(powerCodes, [.boolean])?.dp
        if let t = first(targetCodes, [.integer]) {
            let scale = t.scale ?? 0
            let f = pow(10, Double(scale))
            p.targetTemp = NumberDP(dp: t.dp, min: (t.min ?? 16 * f) / f, max: (t.max ?? 31 * f) / f,
                                    step: Swift.max(scale == 0 ? 1 : 0.5, (t.step ?? 1) / f), scale: scale)
        }
        if let c = first(currentCodes, [.integer]) {
            p.currentTemp = NumberDP(dp: c.dp, min: -50, max: 100, step: 1, scale: c.scale ?? 0)
        }
        if let m = first(modeCodes, [.enumeration]) {
            p.mode = EnumDP(dp: m.dp, values: m.range ?? ACLabels.defaultModes)
        }
        if let f = first(fanCodes, [.enumeration]) {
            p.fan = EnumDP(dp: f.dp, values: f.range ?? ACLabels.defaultFans)
        }
        let used = Set([p.power, p.targetTemp?.dp, p.currentTemp?.dp, p.mode?.dp, p.fan?.dp].compactMap { $0 })
        p.toggles = schema
            .filter { $0.kind == .boolean && !used.contains($0.dp) && ACLabels.knownToggle($0.code) }
            .map { ToggleDP(dp: $0.dp, code: $0.code) }
        return p
    }

    /// Chute baseado no padrão "kt" da Tuya quando não temos o esquema (configuração manual).
    public static func guess(from dps: [String: JSONValue]) -> ACProfile {
        var p = ACProfile()
        if case .bool? = dps["1"] { p.power = "1" }
        if let t = dps["2"]?.intValue {
            let scale = t > 60 ? 1 : 0
            p.targetTemp = NumberDP(dp: "2", min: 16, max: 31, step: scale == 1 ? 0.5 : 1, scale: scale)
        }
        if let c = dps["3"]?.intValue {
            p.currentTemp = NumberDP(dp: "3", min: -50, max: 100, step: 1, scale: c > 60 ? 1 : 0)
        }
        if case .string(let m)? = dps["4"] {
            p.mode = EnumDP(dp: "4", values: ACLabels.defaultModes.contains(m) ? ACLabels.defaultModes : ACLabels.defaultModes + [m])
        }
        if case .string(let f)? = dps["5"] {
            p.fan = EnumDP(dp: "5", values: ACLabels.defaultFans.contains(f) ? ACLabels.defaultFans : ACLabels.defaultFans + [f])
        }
        return p
    }

    public var isEmpty: Bool { power == nil && targetTemp == nil && mode == nil }
}

/// Rótulos em português e ícones (SF Symbols) para os valores mais comuns dos DPs de ar-condicionado.
public enum ACLabels {
    public static let defaultModes = ["cold", "hot", "wet", "wind", "auto"]
    public static let defaultFans = ["auto", "low", "mid", "high"]

    public static func mode(_ v: String) -> String {
        switch v.lowercased() {
        case "cold", "cool", "cooling", "1": "Frio"
        case "hot", "heat", "heating": "Quente"
        case "wet", "dry", "dehumidify", "dehumidification": "Seco"
        case "wind", "fan", "fan_only", "ventilation": "Ventilar"
        case "auto", "smart": "Auto"
        case "eco", "energy": "Eco"
        case "sleep": "Sono"
        default: v.capitalized
        }
    }

    public static func modeSymbol(_ v: String) -> String {
        switch v.lowercased() {
        case "cold", "cool", "cooling": "snowflake"
        case "hot", "heat", "heating": "sun.max.fill"
        case "wet", "dry", "dehumidify", "dehumidification": "drop.fill"
        case "wind", "fan", "fan_only", "ventilation": "fan.fill"
        case "auto", "smart": "a.circle.fill"
        case "eco", "energy": "leaf.fill"
        case "sleep": "moon.zzz.fill"
        default: "circle.dashed"
        }
    }

    public static func fan(_ v: String) -> String {
        switch v.lowercased() {
        case "auto": "Auto"
        case "low", "level_1", "1": "Baixa"
        case "low_mid", "mid_low": "Média-baixa"
        case "mid", "middle", "medium", "level_2", "2": "Média"
        case "mid_high", "high_mid": "Média-alta"
        case "high", "level_3", "3": "Alta"
        case "strong", "turbo", "super": "Turbo"
        case "mute", "quiet", "silent": "Silencioso"
        default: v.capitalized
        }
    }

    static let toggles: [String: (String, String)] = [
        "swing": ("Oscilar", "arrow.up.and.down"),
        "switch_vertical": ("Oscilar", "arrow.up.and.down"),
        "swing_vertical": ("Oscilar", "arrow.up.and.down"),
        "windshake": ("Oscilar", "arrow.up.and.down"),
        "shake": ("Oscilar", "arrow.up.and.down"),
        "switch_horizontal": ("Oscilar horiz.", "arrow.left.and.right"),
        "swing_horizontal": ("Oscilar horiz.", "arrow.left.and.right"),
        "sleep": ("Sono", "moon.zzz.fill"),
        "eco": ("Eco", "leaf.fill"),
        "light": ("Display", "lightbulb.fill"),
        "lamp": ("Display", "lightbulb.fill"),
        "screen": ("Display", "lightbulb.fill"),
        "display": ("Display", "lightbulb.fill"),
        "health": ("Ionizador", "sparkles"),
        "anion": ("Ionizador", "sparkles"),
        "drying": ("Secagem", "wind"),
        "turbo": ("Turbo", "bolt.fill"),
        "strong": ("Turbo", "bolt.fill"),
        "heat": ("Aquec. aux.", "flame.fill"),
        "lock": ("Trava", "lock.fill"),
        "child_lock": ("Trava", "lock.fill"),
        "beep": ("Bipe", "speaker.wave.2.fill"),
        "buzzer": ("Bipe", "speaker.wave.2.fill"),
        "clean": ("Autolimpeza", "sparkles"),
        "self_clean": ("Autolimpeza", "sparkles"),
        "mute": ("Silencioso", "speaker.slash.fill"),
        // Nomes usados pela nuvem AUX (Elgin Air / AC Freedom).
        "ac_vdir": ("Oscilar", "arrow.up.and.down"),
        "ac_hdir": ("Oscilar horiz.", "arrow.left.and.right"),
        "ac_slp": ("Sono", "moon.zzz.fill"),
        "ecomode": ("Eco", "leaf.fill"),
        "scrdisp": ("Display", "lightbulb.fill"),
        "ac_health": ("Ionizador", "sparkles"),
        "ac_clean": ("Autolimpeza", "bubbles.and.sparkles.fill"),
        "mldprf": ("Antimofo", "humidity.fill"),
        "comfwind": ("Vento suave", "wind"),
        "ac_astheat": ("Aquec. aux.", "flame.fill"),
        "childlock": ("Trava", "lock.fill"),
    ]

    static func knownToggle(_ code: String) -> Bool { toggles[code] != nil }

    public static func toggle(_ code: String) -> (String, String) {
        toggles[code] ?? (code.replacingOccurrences(of: "_", with: " ").capitalized, "switch.2")
    }
}
