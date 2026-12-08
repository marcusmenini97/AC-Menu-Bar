import CasaShared
import Foundation
import os

/// Converte os parâmetros numéricos da nuvem AUX para os mesmos tipos que a interface usa no Tuya
/// (liga/desliga como bool, modo e ventilação como texto) — e de volta.
public enum AUXMapping {
    static let boolKeys: Set<String> = ["pwr", "ac_slp", "scrdisp", "ac_health", "ac_clean", "mldprf", "comfwind",
                                        "ac_vdir", "ac_hdir", "childlock", "ecomode", "ac_astheat"]
    static let modes: [Int: String] = [0: "cold", 1: "hot", 2: "wet", 3: "wind", 4: "auto"]
    static let fans: [Int: String] = [0: "auto", 1: "low", 2: "mid", 3: "high", 4: "turbo", 5: "mute",
                                      6: "low_mid", 7: "mid_high"]

    public static func normalize(_ raw: [String: JSONValue]) -> [String: JSONValue] {
        var out = raw
        for (k, v) in raw {
            if boolKeys.contains(k), let i = v.intValue { out[k] = .bool(i != 0) }
            if k == "ac_mode", let i = v.intValue { out[k] = .string(modes[i] ?? String(i)) }
            if k == "ac_mark", let i = v.intValue { out[k] = .string(fans[i] ?? String(i)) }
        }
        return out
    }

    public static func denormalize(_ values: [String: JSONValue]) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for (k, v) in values {
            switch v {
            case .bool(let b) where boolKeys.contains(k):
                out[k] = .int(b ? 1 : 0)
            case .string(let s) where k == "ac_mode":
                out[k] = modes.first { $0.value == s }.map { .int($0.key) } ?? v
            case .string(let s) where k == "ac_mark":
                out[k] = fans.first { $0.value == s }.map { .int($0.key) } ?? v
            default:
                out[k] = v
            }
        }
        return out
    }
}

extension ACProfile {
    /// Perfil fixo dos ares AUX (Elgin Air / AC Freedom). Os extras aparecem só se o aparelho os informa.
    public static func aux(available keys: some Collection<String>) -> ACProfile {
        let extras = ["ac_vdir", "ac_hdir", "ac_slp", "ecomode", "scrdisp", "ac_health", "ac_clean", "mldprf"]
        let present = Set(keys)
        return ACProfile(
            power: "pwr",
            targetTemp: .init(dp: "temp", min: 16, max: 32, step: 1, scale: 1),
            currentTemp: .init(dp: "envtemp", min: -50, max: 100, step: 1, scale: 1),
            mode: .init(dp: "ac_mode", values: ["cold", "hot", "wet", "wind", "auto"]),
            fan: .init(dp: "ac_mark", values: ["auto", "low", "mid", "high", "turbo"]),
            toggles: extras.filter { present.contains($0) }.map { ToggleDP(dp: $0, code: $0) })
    }
}

/// Ar-condicionado AUX controlado pela nuvem. Como a nuvem não avisa mudanças por HTTP,
/// consulta o estado periodicamente (e logo depois de cada comando).
public actor AUXAirConditioner: ACLink {
    public nonisolated let events: AsyncStream<ACLinkEvent>
    private let sink: AsyncStream<ACLinkEvent>.Continuation

    private let client: AUXCloudClient
    private let endpointId: String
    private let user: String
    private let password: String
    private let pollInterval: Duration
    private var device: AUXDevice?
    private var values: [String: JSONValue] = [:]
    private var pollTask: Task<Void, Never>?
    private var state: ACLinkState = .disconnected
    private let log = Logger(subsystem: "com.marcusmenini.Casa", category: "aux")

    public init(client: AUXCloudClient, endpointId: String, user: String, password: String,
                pollInterval: Duration = .seconds(30)) {
        self.client = client
        self.endpointId = endpointId
        self.user = user
        self.password = password
        self.pollInterval = pollInterval
        (events, sink) = AsyncStream.makeStream(of: ACLinkEvent.self, bufferingPolicy: .bufferingNewest(64))
    }

    deinit {
        pollTask?.cancel()
        sink.finish()
    }

    public func status() async throws -> [String: JSONValue] {
        if state != .connected { setState(.connecting) }
        do {
            let dev = try await readyDevice()
            if let online = try? await client.onlineState([dev])[endpointId], !online {
                throw AUXError.deviceOffline
            }
            merge(AUXMapping.normalize(try await fetchAll(dev)))
            setState(.connected)
            startPolling()
            return values
        } catch {
            setState(.failed(error.localizedDescription))
            throw error
        }
    }

    public func set(_ change: [String: JSONValue]) async throws {
        let dev = try await readyDevice()
        try await client.setParams(dev, AUXMapping.denormalize(change))
        merge(change)
        // O aparelho pode ajustar outros campos (ex.: ligar ao mudar de modo): confere logo em seguida.
        Task {
            try? await Task.sleep(for: .seconds(2))
            await self.pollOnce()
        }
    }

    public func disconnect() {
        pollTask?.cancel()
        pollTask = nil
        setState(.disconnected)
    }

    /// Consulta geral + temperatura ambiente. Nos ares AUX o `envtemp` não vem na consulta geral:
    /// só na consulta "especial" do parâmetro `mode` (como fazem ha-aux-cloud, ac_freedom e broadlinkac2mqtt).
    private func fetchAll(_ dev: AUXDevice) async throws -> [String: JSONValue] {
        var raw = try await client.getParams(dev)
        if raw["envtemp"] == nil, let special = try? await client.getParams(dev, ["mode"]),
           let ambient = special["envtemp"] {
            raw["envtemp"] = ambient
        }
        return raw
    }

    private func readyDevice() async throws -> AUXDevice {
        if let device { return device }
        if !(await client.isLoggedIn) { try await client.login(user: user, password: password) }
        guard let d = try await client.devices().first(where: { $0.endpointId == endpointId }) else {
            throw AUXError.deviceNotFound
        }
        device = d
        return d
    }

    private func startPolling() {
        guard pollTask == nil else { return }
        let interval = pollInterval
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                await self?.pollOnce()
            }
        }
    }

    private func pollOnce() async {
        guard let device else { return }
        do {
            merge(AUXMapping.normalize(try await fetchAll(device)))
            setState(.connected)
        } catch {
            log.info("Consulta AUX falhou: \(error.localizedDescription)")
            pollTask?.cancel()
            pollTask = nil
            setState(.failed(error.localizedDescription))
        }
    }

    private func merge(_ changed: [String: JSONValue]) {
        var diff: [String: JSONValue] = [:]
        for (k, v) in changed where values[k] != v {
            values[k] = v
            diff[k] = v
        }
        if !diff.isEmpty { sink.yield(.dps(diff)) }
    }

    private func setState(_ s: ACLinkState) {
        guard s != state else { return }
        state = s
        sink.yield(.state(s))
    }
}
