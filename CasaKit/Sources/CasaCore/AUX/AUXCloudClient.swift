import CasaShared
import CommonCrypto
import CryptoKit
import Foundation

/// Servidores da nuvem AUX ("SmartHomeCS", da BroadLink), usada pelos apps AC Freedom e Elgin Air.
public enum AUXRegion: String, Codable, Sendable, CaseIterable, Identifiable {
    case usa, eu, cn, rus

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .usa: "Américas"
        case .eu: "Europa"
        case .cn: "China"
        case .rus: "Rússia"
        }
    }

    var apiURL: URL {
        switch self {
        case .usa: URL(string: "https://app-service-usa-fd7cc04c.smarthomecs.com")!
        case .eu: URL(string: "https://app-service-deu-f0e9ebbb.smarthomecs.de")!
        case .cn: URL(string: "https://app-service-chn-31a93883.ibroadlink.com")!
        case .rus: URL(string: "https://app-service-rus-b8bbc3be.smarthomecs.com")!
        }
    }
}

/// Um aparelho da conta na nuvem AUX.
public struct AUXDevice: Codable, Sendable, Identifiable, Equatable {
    public var id: String { endpointId }
    public var endpointId: String
    public var productId: String
    public var mac: String
    public var devSession: String
    public var devicetypeFlag: Int
    public var cookie: String
    public var name: String
    public var familyId: String
    public var gatewayId: String
}

public enum AUXError: LocalizedError, Equatable {
    case badCredentials(Int)
    case sessionExpired
    case rateLimited
    case deviceOffline
    case deviceNotFound
    case server(Int)
    case network(String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .badCredentials:
            "Conta ou senha incorretas. Se a senha está certa, sua conta do Elgin Air pode não valer neste servidor: "
                + "instale o app AC Freedom, adicione o ar nele e use essa conta."
        case .sessionExpired: "A sessão na nuvem AUX expirou."
        case .rateLimited: "A nuvem AUX pediu para esperar um pouco (muitas requisições)."
        case .deviceOffline: "O ar está desconectado da nuvem (sem Wi-Fi ou desligado da tomada)."
        case .deviceNotFound: "O aparelho escolhido não está mais na conta."
        case .server(let code): "A nuvem AUX respondeu com o erro \(code)."
        case .network(let s): "Sem conexão com a nuvem AUX: \(s)"
        case .invalidResponse(let s): "Resposta inesperada da nuvem AUX: \(s)"
        }
    }

    static func from(code: Int) -> AUXError {
        switch code {
        case -1006, -1008, -1020, -1033, -1035, -1037: .badCredentials(code)
        case -30129, -1000, -1009, -1012, -3003, -49009, 10011: .sessionExpired
        case -2001, -1036: .rateLimited
        default: .server(code)
        }
    }
}

/// Cliente HTTP da nuvem AUX (API não documentada, a mesma usada pelo app AC Freedom).
///
/// Baseado nas integrações abertas `ha-aux-cloud` (maeek) e `ac_freedom` (azadaydinli).
/// O login vai cifrado com AES-CBC; o resto é JSON com cabeçalhos de sessão.
public actor AUXCloudClient {
    /// Identidade do app perante a nuvem (constantes do app AC Freedom para Android).
    public struct Tenant: Sendable {
        public var companyId: String
        public var licenseId: String
        public var license: String
        public var appVersion: String
        public var userAgent: String

        public static let acFreedom = Tenant(
            companyId: "48eb1b36cf0202ab2ef07b880ecda60d",
            licenseId: "3c015b249dd66ef0f11f9bef59ecd737",
            license: "PAFbJJ3WbvDxH5vvWezXN5BujETtH/iuTtIIW5CE/SeHN7oNKqnEajgljTcL0fBQQWM0XAAAAAAnBhJyhMi7zIQMsUcwR/PEwGA3uB5HLOnr+xRrci+FwHMkUtK7v4yo0ZHa+jPvb6djelPP893k7SagmffZmOkLSOsbNs8CAqsu8HuIDs2mDQAAAAA=",
            appVersion: "2.2.10.456537160",
            userAgent: "Dalvik/2.1.0 (Linux; U; Android 12; SM-G991B Build/SP1A.210812.016)")
    }

    static let timestampKey = "kdixkdqp54545^#*"
    static let passwordSalt = "4969fj#k23#"
    static let bodyKey = "xgx3d*fe3478$ukx"
    static let loginIV = Data([-22, -86, -86, 58, -69, 88, 98, -94, 25, 24, -75, 119, 29, 22, 21, -86]
        .map { UInt8(bitPattern: Int8($0)) })

    public let baseURL: URL
    public let tenant: Tenant
    private var loginsession: String?
    private var userid: String?
    private var credentials: (user: String, password: String)?
    private let http: URLSession

    public init(region: AUXRegion, tenant: Tenant = .acFreedom, baseURL: URL? = nil) {
        self.baseURL = baseURL ?? region.apiURL
        self.tenant = tenant
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.httpCookieStorage = nil
        http = URLSession(configuration: cfg)
    }

    public var isLoggedIn: Bool { loginsession != nil }

    // MARK: Login

    /// Entra com e-mail (ou telefone, se não tiver "@") e senha da conta do app.
    public func login(user: String, password: String) async throws {
        let (body, token, timestamp) = try Self.loginRequest(user: user, password: password, tenant: tenant,
                                                             timestamp: String(Date().timeIntervalSince1970))
        let resp = try await post("account/login", extraHeaders: ["timestamp": timestamp, "token": token],
                                  body: body, recoverSession: false)
        guard let session = resp["loginsession"]?.stringValue, let uid = resp["userid"]?.stringValue else {
            throw AUXError.invalidResponse("login sem sessão")
        }
        loginsession = session
        userid = uid
        credentials = (user, password)
    }

    /// Monta o corpo cifrado do login. Exposto para testes com vetores conhecidos.
    static func loginRequest(user: String, password: String, tenant: Tenant,
                             timestamp: String) throws -> (body: Data, token: String, timestamp: String) {
        let hashed = Insecure.SHA1.hash(data: Data((password + passwordSalt).utf8)).hex
        let field = user.contains("@") ? "email" : "phone"
        // Ordem dos campos igual à do app (o token é o MD5 deste texto exato).
        let json = "{\"\(field)\":\(jsonString(user)),\"password\":\"\(hashed)\",\"companyid\":\"\(tenant.companyId)\",\"lid\":\"\(tenant.licenseId)\"}"
        let token = Insecure.MD5.hash(data: Data((json + bodyKey).utf8)).hex
        let key = Data(Insecure.MD5.hash(data: Data((timestamp + timestampKey).utf8)))
        var plain = Data(json.utf8)
        plain.append(Data(repeating: 0, count: 16 - plain.count % 16)) // "zero padding" do app
        let body = try aesCBC(plain, key: key, iv: loginIV)
        return (body, token, timestamp)
    }

    // MARK: Aparelhos

    public func families() async throws -> [(id: String, name: String)] {
        let resp = try await post("appsync/group/member/getfamilylist")
        guard case .array(let list)? = resp["data"]?["familyList"] else {
            throw AUXError.invalidResponse("lista de famílias")
        }
        return list.compactMap { f in
            guard let id = f["familyid"]?.stringValue else { return nil }
            return (id, f["name"]?.stringValue ?? "Casa")
        }
    }

    /// Todos os aparelhos da conta (próprios e compartilhados), sem duplicatas.
    public func devices() async throws -> [AUXDevice] {
        var out: [AUXDevice] = []
        for family in try await families() {
            let own = try await post("appsync/group/dev/query?action=select", extraHeaders: ["familyid": family.id],
                                     body: Data(#"{"pids":[]}"#.utf8))
            if case .array(let eps)? = own["data"]?["endpoints"] {
                out += eps.compactMap { Self.device(from: $0, familyId: family.id) }
            }
            if let shared = try? await post("appsync/group/sharedev/querylist?querytype=shared",
                                            extraHeaders: ["familyid": family.id],
                                            body: Data(#"{"endpointId":""}"#.utf8)),
               case .array(let items)? = shared["data"]?["shareFromOther"] {
                out += items.compactMap { $0["devinfo"].flatMap { Self.device(from: $0, familyId: family.id) } }
            }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.endpointId).inserted }
    }

    static func device(from v: JSONValue, familyId: String) -> AUXDevice? {
        guard let ep = v["endpointId"]?.stringValue, let cookie = v["cookie"]?.stringValue else { return nil }
        return AUXDevice(endpointId: ep, productId: v["productId"]?.stringValue ?? "",
                         mac: v["mac"]?.stringValue ?? "", devSession: v["devSession"]?.stringValue ?? "",
                         devicetypeFlag: v["devicetypeFlag"]?.intValue ?? 0, cookie: cookie,
                         name: v["friendlyName"]?.stringValue ?? "Ar-condicionado", familyId: familyId,
                         gatewayId: v["gatewayId"]?.stringValue ?? "")
    }

    /// Online/offline de cada aparelho (endpointId → online).
    public func onlineState(_ devices: [AUXDevice]) async throws -> [String: Bool] {
        let ts = Int(Date().timeIntervalSince1970)
        let directive: JSONValue = .object([
            "directive": .object([
                "header": header(namespace: "DNA.QueryState", name: "queryState", prefix: userid ?? "", ts: ts,
                                 extra: ["messageType": .string("controlgw.batch")]),
                "payload": .object([
                    "studata": .array(devices.map { .object(["did": .string($0.endpointId), "devSession": .string($0.devSession)]) }),
                    "msgtype": .string("batch"),
                ]),
            ]),
        ])
        let resp = try await post("device/control/v2/querystate", body: try JSONEncoder.compact.encode(directive))
        guard case .array(let list)? = resp["event"]?["payload"]?["data"] else { return [:] }
        var out: [String: Bool] = [:]
        for item in list {
            if let did = item["did"]?.stringValue { out[did] = item["state"]?.intValue == 1 }
        }
        return out
    }

    // MARK: Parâmetros

    /// Lê parâmetros (lista vazia = todos).
    public func getParams(_ device: AUXDevice, _ params: [String] = []) async throws -> [String: JSONValue] {
        try await control(device, act: "get", params: params, vals: [])
    }

    /// Grava parâmetros, por exemplo `["pwr": .int(1), "temp": .int(240)]`.
    @discardableResult
    public func setParams(_ device: AUXDevice, _ values: [String: JSONValue]) async throws -> [String: JSONValue] {
        let keys = values.keys.sorted()
        let vals: [JSONValue] = keys.map { .array([.object(["idx": .int(1), "val": values[$0]!])]) }
        return try await control(device, act: "set", params: keys, vals: vals)
    }

    private func control(_ device: AUXDevice, act: String, params: [String], vals: [JSONValue]) async throws -> [String: JSONValue] {
        let body = try JSONEncoder.compact.encode(Self.controlDirective(device, act: act, params: params, vals: vals))
        let resp = try await post("device/control/v2/sdkcontrol", query: [("license", tenant.license)], body: body)
        guard let event = resp["event"] else { throw AUXError.invalidResponse("controle sem evento") }
        guard event["header"]?["name"]?.stringValue == "Response" else {
            throw AUXError.invalidResponse("controle sem resposta")
        }
        return Self.parseStdData(event["payload"]?["data"])
    }

    static func controlDirective(_ device: AUXDevice, act: String, params: [String], vals: [JSONValue]) throws -> JSONValue {
        guard let cookie = decodeCookie(device.cookie),
              let terminal = cookie["terminalid"], let aesKey = cookie["aeskey"]?.stringValue
        else { throw AUXError.invalidResponse("cookie do aparelho sem chaves") }
        let mapped: JSONValue = .object(["device": .object([
            "id": terminal, "key": .string(aesKey), "devSession": .string(device.devSession), "aeskey": .string(aesKey),
            "did": .string(device.endpointId), "pid": .string(device.productId), "mac": .string(device.mac),
        ])])
        let mappedCookie = try JSONEncoder.compact.encode(mapped).base64EncodedString()
        let ts = Int(Date().timeIntervalSince1970)
        var vals = vals
        if params.count == 1, act == "get" { vals = [.array([.object(["val": .int(0), "idx": .int(1)])])] }
        return .object(["directive": .object([
            "header": .object([
                "namespace": .string("DNA.KeyValueControl"), "name": .string("KeyValueControl"),
                "interfaceVersion": .string("2"), "senderId": .string("sdk"),
                "messageId": .string("\(device.endpointId)-\(ts)"), "timstamp": .string("\(ts)"),
            ]),
            "endpoint": .object([
                "devicePairedInfo": .object([
                    "did": .string(device.endpointId), "pid": .string(device.productId), "mac": .string(device.mac),
                    "devicetypeflag": .int(device.devicetypeFlag), "cookie": .string(mappedCookie),
                ]),
                "endpointId": .string(device.endpointId),
                "cookie": .object([:]),
                "devSession": .string(device.devSession),
            ]),
            "payload": .object([
                "act": .string(act), "params": .array(params.map { .string($0) }), "vals": .array(vals),
                "did": .string(device.endpointId),
            ]),
        ])])
    }

    static func decodeCookie(_ s: String) -> JSONValue? {
        var b64 = s.trimmingCharacters(in: .whitespaces)
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let d = Data(base64Encoded: b64) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: d)
    }

    /// `{"params":["pwr",...],"vals":[[{"val":1,"idx":1}],...]}` → `["pwr": 1, ...]`.
    static func parseStdData(_ data: JSONValue?) -> [String: JSONValue] {
        var obj = data
        if case .string(let s)? = data, let d = s.data(using: .utf8) {
            obj = try? JSONDecoder().decode(JSONValue.self, from: d)
        }
        guard case .array(let params)? = obj?["params"], case .array(let vals)? = obj?["vals"] else { return [:] }
        var out: [String: JSONValue] = [:]
        for (i, p) in params.enumerated() where i < vals.count {
            if let key = p.stringValue, case .array(let entry) = vals[i], let v = entry.first?["val"] { out[key] = v }
        }
        return out
    }

    private func header(namespace: String, name: String, prefix: String, ts: Int, extra: [String: JSONValue] = [:]) -> JSONValue {
        var h: [String: JSONValue] = [
            "namespace": .string(namespace), "name": .string(name), "interfaceVersion": .string("2"),
            "senderId": .string("sdk"), "messageId": .string("\(prefix)-\(ts)"), "timstamp": .string("\(ts)"),
        ]
        h.merge(extra) { $1 }
        return .object(h)
    }

    // MARK: HTTP

    private func headers(_ extra: [String: String]) -> [String: String] {
        var h = [
            "Content-Type": "application/x-java-serialized-object",
            "licenseId": tenant.licenseId,
            "lid": tenant.licenseId,
            "language": "en",
            "appVersion": tenant.appVersion,
            "User-Agent": tenant.userAgent,
            "system": "android",
            "appPlatform": "android",
            "loginsession": loginsession ?? "",
            "userid": userid ?? "",
        ]
        h.merge(extra) { $1 }
        return h
    }

    private func post(_ endpoint: String, extraHeaders: [String: String] = [:], query: [(String, String)] = [],
                      body: Data? = nil, recoverSession: Bool = true) async throws -> JSONValue {
        do {
            return try await postOnce(endpoint, extraHeaders: extraHeaders, query: query, body: body)
        } catch AUXError.sessionExpired where recoverSession {
            // Sessão venceu: entra de novo com as credenciais guardadas e repete uma vez.
            guard let c = credentials else { throw AUXError.sessionExpired }
            loginsession = nil
            userid = nil
            try await login(user: c.user, password: c.password)
            return try await postOnce(endpoint, extraHeaders: extraHeaders, query: query, body: body)
        }
    }

    private func postOnce(_ endpoint: String, extraHeaders: [String: String], query: [(String, String)],
                          body: Data?) async throws -> JSONValue {
        var urlString = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/" + endpoint
        if !query.isEmpty {
            urlString += (endpoint.contains("?") ? "&" : "?")
                + query.map { "\($0.0)=\(Self.percentEncode($0.1))" }.joined(separator: "&")
        }
        guard let url = URL(string: urlString) else { throw AUXError.invalidResponse("URL inválida") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        for (k, v) in headers(extraHeaders) { req.setValue(v, forHTTPHeaderField: k) }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await http.data(for: req)
        } catch {
            throw AUXError.network(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 { throw AUXError.sessionExpired }
        if status == 429 { throw AUXError.rateLimited }
        guard (200..<300).contains(status) else { throw AUXError.server(status) }
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw AUXError.invalidResponse("JSON inválido")
        }
        if let code = Self.errorCode(json) { throw AUXError.from(code: code) }
        return json
    }

    /// Primeiro código de erro não-zero em `status`, `code`, `error`… (como as integrações de referência).
    static func errorCode(_ v: JSONValue) -> Int? {
        for path in [["status"], ["code"], ["error"], ["errorCode"], ["errcode"],
                     ["payload", "status"], ["payload", "code"], ["payload", "error"],
                     ["event", "payload", "status"], ["event", "payload", "code"], ["event", "payload", "error"]] {
            var cur: JSONValue? = v
            for k in path { cur = cur?[k] }
            guard let cur else { continue }
            if case .bool = cur { continue }
            if let n = cur.intValue, n != 0 { return n }
        }
        return nil
    }

    static func percentEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    static func jsonString(_ s: String) -> String {
        (try? String(data: JSONEncoder.compact.encode(s), encoding: .utf8)) ?? "\"\(s)\""
    }

    static func aesCBC(_ data: Data, key: Data, iv: Data) throws -> Data {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        let capacity = out.count
        var moved = 0
        let status = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { i in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { v in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), 0, k.baseAddress, key.count,
                                v.baseAddress, i.baseAddress, data.count, o.baseAddress, capacity, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw AUXError.invalidResponse("falha ao cifrar login") }
        return out.prefix(moved)
    }
}

extension Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
