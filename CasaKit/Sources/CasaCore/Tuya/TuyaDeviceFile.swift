import CasaShared
import Foundation

/// Descrição de um DP vinda da nuvem Tuya (campo `mapping` do `devices.json` do tinytuya).
public struct DPSchema: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case boolean, integer, enumeration, string, json, raw, bitmap, unknown
    }

    public var dp: String
    public var code: String
    public var kind: Kind
    public var min: Double?
    public var max: Double?
    public var step: Double?
    public var scale: Int?
    public var unit: String?
    public var range: [String]?

    public init(dp: String, code: String, kind: Kind, min: Double? = nil, max: Double? = nil, step: Double? = nil,
                scale: Int? = nil, unit: String? = nil, range: [String]? = nil) {
        self.dp = dp
        self.code = code
        self.kind = kind
        self.min = min
        self.max = max
        self.step = step
        self.scale = scale
        self.unit = unit
        self.range = range
    }
}

/// Um aparelho do `devices.json` gerado por `python -m tinytuya wizard`.
public struct TuyaDeviceEntry: Sendable, Identifiable, Equatable {
    public var id: String
    public var name: String
    public var key: String
    public var ip: String?
    public var version: TuyaVersion?
    public var category: String?
    public var productName: String?
    public var schema: [DPSchema]

    /// "kt" = ar-condicionado na taxonomia da Tuya.
    public var looksLikeAC: Bool {
        category == "kt" || category == "ktkzq" || schema.contains { ["temp_set", "mode"].contains($0.code) }
    }
}

public enum TuyaDeviceFile {
    public static func parse(_ data: Data) throws -> [TuyaDeviceEntry] {
        let root = try JSONDecoder().decode(JSONValue.self, from: data)
        guard case .array(let items) = root else {
            throw TuyaError.decodeFailed("devices.json deveria ser uma lista")
        }
        return items.compactMap(entry)
    }

    private static func entry(_ v: JSONValue) -> TuyaDeviceEntry? {
        guard let id = v["id"]?.stringValue, let key = v["key"]?.stringValue else { return nil }
        var schema: [DPSchema] = []
        if case .object(let mapping)? = v["mapping"] {
            for (dp, m) in mapping {
                guard let code = m["code"]?.stringValue else { continue }
                schema.append(dpSchema(dp: dp, code: code, type: m["type"]?.stringValue ?? "", values: m["values"]))
            }
        }
        schema.sort { (Int($0.dp) ?? 0) < (Int($1.dp) ?? 0) }
        let ip = v["ip"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        return TuyaDeviceEntry(id: id, name: v["name"]?.stringValue ?? id, key: key, ip: ip,
                               version: v["version"]?.stringValue.flatMap(TuyaVersion.init(loose:)),
                               category: v["category"]?.stringValue, productName: v["product_name"]?.stringValue,
                               schema: schema)
    }

    static func dpSchema(dp: String, code: String, type: String, values raw: JSONValue?) -> DPSchema {
        // `values` às vezes vem como string JSON, às vezes como objeto.
        var values = raw
        if case .string(let s)? = raw, let d = s.data(using: .utf8),
           let parsed = try? JSONDecoder().decode(JSONValue.self, from: d) {
            values = parsed
        }
        let kind: DPSchema.Kind = switch type.lowercased() {
        case "boolean", "bool": .boolean
        case "integer", "value": .integer
        case "enum": .enumeration
        case "string": .string
        case "json": .json
        case "raw": .raw
        case "bitmap": .bitmap
        default: .unknown
        }
        var range: [String]?
        if case .array(let r)? = values?["range"] { range = r.compactMap(\.stringValue) }
        return DPSchema(dp: dp, code: code, kind: kind,
                        min: values?["min"]?.doubleValue, max: values?["max"]?.doubleValue,
                        step: values?["step"]?.doubleValue, scale: values?["scale"]?.intValue,
                        unit: values?["unit"]?.stringValue, range: range)
    }
}
