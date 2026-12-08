import CasaCore
import CasaShared
import Foundation

// casactl — testa o ar-condicionado Tuya direto pelo Terminal.
//
//   casactl discover
//   casactl status --id ID --key KEY --ip IP [--version 3.3|3.4|3.5]
//   casactl watch  --id ID --key KEY --ip IP [--version ...]      (mostra cada DP que muda)
//   casactl set    --id ID --key KEY --ip IP [--version ...] 1=true 2=24 4=cold
//   casactl import devices.json

let usage = """
uso:
  Elgin Air / AC Freedom (nuvem AUX):
  casactl aux-devices --user EMAIL [--region usa|eu|cn|rus]
  casactl aux-status  --user EMAIL --device ENDPOINT_ID [--region usa]
  casactl aux-set     --user EMAIL --device ENDPOINT_ID [--region usa] pwr=1 temp=230 ac_mode=0
  (a senha é pedida no terminal; ac_mode: 0 frio, 1 quente, 2 seco, 3 ventilar, 4 auto; temp ×10)

  Elgin Smart (Tuya local):
  casactl discover [--seconds 8]
  casactl status --id ID --key KEY --ip IP [--version 3.3] [--port 6668]
  casactl watch  --id ID --key KEY --ip IP [--version 3.3]
  casactl set    --id ID --key KEY --ip IP [--version 3.3] DP=VALOR [DP=VALOR ...]
  casactl import devices.json
  casactl probe-camera --ip IP --user USUARIO --password SENHA [--stream stream1] [--port 554]
  casactl demo-camera [--port 8554] [--user casa] [--password demo]   (câmera RTSP simulada)

dica: rode `watch` e aperte botões no controle remoto do ar para descobrir qual DP é o quê.
"""

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
    exit(1)
}

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { fail(usage) }
args.removeFirst()

let (options, positional): ([String: String], [String]) = {
    var options: [String: String] = [:]
    var positional: [String] = []
    var i = 0
    while i < args.count {
        if args[i].hasPrefix("--"), i + 1 < args.count {
            options[String(args[i].dropFirst(2))] = args[i + 1]
            i += 2
        } else {
            positional.append(args[i])
            i += 1
        }
    }
    return (options, positional)
}()

func deviceConfig() -> TuyaDeviceConfig {
    guard let id = options["id"], let key = options["key"], let ip = options["ip"] else {
        fail("faltam --id, --key e --ip\n\n" + usage)
    }
    guard key.utf8.count == 16 else { fail("a local key precisa ter 16 caracteres") }
    let version = options["version"].flatMap(TuyaVersion.init(loose:)) ?? .v33
    let port = options["port"].flatMap(UInt16.init) ?? 6668
    return TuyaDeviceConfig(id: id, localKey: key, host: ip, version: version, port: port)
}

func parseValue(_ s: String) -> JSONValue {
    if s == "true" { return .bool(true) }
    if s == "false" { return .bool(false) }
    if let i = Int(s) { return .int(i) }
    return .string(s)
}

func printDPs(_ dps: [String: JSONValue]) {
    for k in dps.keys.sorted(by: { (Int($0) ?? 0) < (Int($1) ?? 0) }) {
        print("  DP \(k.padding(toLength: 4, withPad: " ", startingAt: 0)) = \(dps[k]!.displayString)")
    }
}

switch command {
case "discover":
    let secs = options["seconds"].flatMap(Double.init) ?? 8
    print("Procurando aparelhos Tuya por \(Int(secs))s…")
    let found = await TuyaDiscovery.scan(seconds: secs)
    if found.isEmpty { print("Nenhum aparelho respondeu. Confira se o Mac está na mesma rede (2,4 GHz) do ar.") }
    for d in found {
        print("• \(d.ip)  id=\(d.gwId)  versão=\(d.version?.rawValue ?? "?")  produto=\(d.productKey ?? "?")")
    }

case "status":
    let dev = TuyaDevice(config: deviceConfig())
    do {
        let dps = try await dev.status()
        print("Conectado. DPs atuais:")
        printDPs(dps)
        let p = ACProfile.guess(from: dps)
        print("\nPalpite de mapeamento (padrão Tuya \"kt\"): energia=\(p.power ?? "-") alvo=\(p.targetTemp?.dp ?? "-") atual=\(p.currentTemp?.dp ?? "-") modo=\(p.mode?.dp ?? "-") ventilação=\(p.fan?.dp ?? "-")")
    } catch {
        fail("Erro: \(error.localizedDescription)")
    }
    await dev.disconnect()

case "watch":
    let dev = TuyaDevice(config: deviceConfig())
    do {
        printDPs(try await dev.status())
        print("\nObservando mudanças (Ctrl+C para sair)…")
        for await event in dev.events {
            switch event {
            case .dps(let changed):
                print("[\(Date().formatted(date: .omitted, time: .standard))] mudou:")
                printDPs(changed)
            case .state(let s):
                print("estado: \(s)")
                if case .failed = s {
                    try? await Task.sleep(for: .seconds(3))
                    _ = try? await dev.status()
                }
            }
        }
    } catch {
        fail("Erro: \(error.localizedDescription)")
    }

case "set":
    var values: [String: JSONValue] = [:]
    for p in positional {
        let parts = p.split(separator: "=", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { fail("formato: DP=VALOR (ex.: 1=true 2=24 4=cold)") }
        values[parts[0]] = parseValue(parts[1])
    }
    guard !values.isEmpty else { fail("nada para enviar\n\n" + usage) }
    let dev = TuyaDevice(config: deviceConfig())
    do {
        try await dev.set(values)
        try await Task.sleep(for: .milliseconds(400))
        print("Enviado. Estado agora:")
        printDPs(try await dev.status())
    } catch {
        fail("Erro: \(error.localizedDescription)")
    }
    await dev.disconnect()

case "import":
    guard let path = positional.first else { fail("informe o caminho do devices.json") }
    do {
        let entries = try TuyaDeviceFile.parse(try Data(contentsOf: URL(fileURLWithPath: path)))
        for e in entries {
            print("• \(e.name)  id=\(e.id)  ip=\(e.ip ?? "?")  versão=\(e.version?.rawValue ?? "?")  categoria=\(e.category ?? "?")\(e.looksLikeAC ? "  ← ar-condicionado" : "")")
            for s in e.schema {
                var extra = ""
                if let r = s.range { extra = r.joined(separator: ", ") }
                if s.kind == .integer { extra = "\(s.min.map { String($0) } ?? "?")…\(s.max.map { String($0) } ?? "?") scale=\(s.scale ?? 0) \(s.unit ?? "")" }
                print("    DP \(s.dp): \(s.code) (\(s.kind.rawValue)) \(extra)")
            }
            if e.looksLikeAC {
                let p = ACProfile.from(schema: e.schema)
                print("    → energia=\(p.power ?? "-") alvo=\(p.targetTemp?.dp ?? "-") atual=\(p.currentTemp?.dp ?? "-") modo=\(p.mode?.dp ?? "-") ventilação=\(p.fan?.dp ?? "-") extras=\(p.toggles.map(\.code))")
            }
        }
    } catch {
        fail("Erro lendo devices.json: \(error.localizedDescription)")
    }

case "aux-devices", "aux-status", "aux-set":
    guard let user = options["user"] else { fail("falta --user (e-mail ou telefone da conta)") }
    let region = options["region"].flatMap(AUXRegion.init(rawValue:)) ?? .usa
    let client = AUXCloudClient(region: region, baseURL: options["url"].flatMap(URL.init(string:)))
    let password = options["password"] ?? readSecret("Senha da conta: ")
    do {
        try await client.login(user: user, password: password)
        print("Login ok (\(region.label)).")
        let devices = try await client.devices()
        if command == "aux-devices" {
            if devices.isEmpty { print("Nenhum aparelho nesta conta.") }
            let online = (try? await client.onlineState(devices)) ?? [:]
            for d in devices {
                let status = online[d.endpointId].map { $0 ? "online" : "offline" } ?? "?"
                print("• \(d.name)  device=\(d.endpointId)  \(status)  produto=\(d.productId)")
            }
            break
        }
        guard let id = options["device"], let dev = devices.first(where: { $0.endpointId == id }) else {
            fail("informe --device com um dos IDs de `casactl aux-devices`")
        }
        if command == "aux-set" {
            var values: [String: JSONValue] = [:]
            for p in positional {
                let kv = p.split(separator: "=", maxSplits: 1).map(String.init)
                guard kv.count == 2 else { fail("formato: PARAM=VALOR (ex.: pwr=1 temp=230)") }
                values[kv[0]] = parseValue(kv[1])
            }
            try await client.setParams(dev, values)
            print("Enviado.")
            try await Task.sleep(for: .seconds(1))
        }
        let params = try await client.getParams(dev)
        print("Parâmetros de \(dev.name):")
        for k in params.keys.sorted() { print("  \(k.padding(toLength: 16, withPad: " ", startingAt: 0)) = \(params[k]!.displayString)") }
    } catch {
        fail("Erro: \(error.localizedDescription)")
    }

case "probe-camera":
    guard let ip = options["ip"], let user = options["user"], let pass = options["password"] else {
        fail("faltam --ip, --user e --password (a \"Conta da câmera\" do app Tapo)")
    }
    let url = URL(string: "rtsp://\(ip):\(options["port"] ?? "554")/\(options["stream"] ?? "stream1")")!
    let stats = CameraProbeStats()
    do {
        let client = try RTSPClient(url: url, credentials: .init(user: user, password: pass)) { event in
            stats.record(event)
        }
        print("Conectando em \(url.absoluteString)…")
        try await client.start()
        try await Task.sleep(for: .seconds(5))
        await client.stop()
        print(stats.summary())
    } catch {
        fail("Erro: \(error.localizedDescription)")
    }

case "demo-camera":
    let port = options["port"].flatMap(UInt16.init) ?? 8554
    do {
        try await DemoCamera.run(port: port, user: options["user"] ?? "casa", password: options["password"] ?? "demo")
    } catch {
        fail("Erro: \(error.localizedDescription)")
    }

default:
    fail(usage)
}

final class CameraProbeStats: @unchecked Sendable {
    private let lock = NSLock()
    private var codec: VideoCodec?
    private var frames = 0
    private var keyframes = 0
    private var bytes = 0
    private var first: Int64?
    private var last: Int64?
    private var params: [Data] = []

    func record(_ e: RTSPClient.Event) {
        lock.withLock {
            switch e {
            case .playing(let c): codec = c
            case .accessUnit(let au):
                frames += 1
                if au.isKeyframe { keyframes += 1 }
                bytes += au.nalUnits.reduce(0) { $0 + $1.count }
                if first == nil { first = au.timestamp }
                last = au.timestamp
                params = au.parameterSets
            case .stopped: break
            }
        }
    }

    func summary() -> String {
        lock.withLock {
            let secs = Double((last ?? 0) - (first ?? 0)) / 90000
            let fps = secs > 0 ? Double(frames - 1) / secs : 0
            var dims = "?"
            if let codec, let f = VideoFormatProbe.dimensions(codec: codec, parameterSets: params) { dims = f }
            return """
            Codec: \(codec?.rawValue ?? "?")  Resolução: \(dims)
            Quadros em 5s: \(frames) (\(keyframes) keyframes)  ~\(String(format: "%.1f", fps)) fps  ~\(bytes * 8 / 5 / 1000) kbit/s
            \(frames > 0 ? "✅ Vídeo chegando normalmente." : "⚠️ Conectou mas nenhum quadro chegou.")
            """
        }
    }
}

/// Lê uma senha do terminal sem mostrar o que é digitado.
func readSecret(_ prompt: String) -> String {
    var buf = [CChar](repeating: 0, count: 512)
    guard let p = readpassphrase(prompt, &buf, buf.count, 0) else { fail("não consegui ler a senha") }
    return String(cString: p)
}
