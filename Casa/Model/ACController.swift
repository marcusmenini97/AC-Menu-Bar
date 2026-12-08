import AppKit
import CasaCore
import CasaShared
import Foundation
import Observation
import WidgetKit

/// Estado e comandos do ar-condicionado, para a interface, a API local e os App Intents.
@MainActor
@Observable
final class ACController {
    enum Status: Equatable {
        case notConfigured
        case connecting
        case online
        case offline(String)
    }

    private(set) var settings: ACSettings
    private(set) var status: Status = .notConfigured
    private(set) var dps: [String: JSONValue] = [:]
    var lastError: String?
    /// Comandos enviados que ainda não voltaram (para o rodapé mostrar "Sincronizando…").
    private(set) var pendingCommands = 0

    var isSyncing: Bool { status == .connecting || pendingCommands > 0 }

    @ObservationIgnored private var link: (any ACLink)?
    /// Mantido entre reconexões para não refazer o login na nuvem toda vez.
    @ObservationIgnored private var auxClient: (key: String, client: AUXCloudClient)?
    @ObservationIgnored private var lastRefresh = Date.distantPast
    @ObservationIgnored private var targetPending = false
    /// Valores que o usuário acabou de mudar: seguram a tela até o aparelho confirmar,
    /// para uma leitura atrasada da nuvem não "desfazer" a mudança (o piscar).
    @ObservationIgnored private var holds: [String: (value: JSONValue, until: Date)] = [:]
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var targetTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectDelay: Double = 2
    @ObservationIgnored private var lastSnapshot: ACSnapshot?

    init() {
        settings = SettingsStore.loadAC()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconnectNow() }
        }
    }

    // MARK: Leitura

    var isConfigured: Bool {
        switch settings.kind {
        case .aux: !settings.auxUser.isEmpty && !settings.auxDeviceID.isEmpty && !SettingsStore.auxPassword.isEmpty
        case .tuya: deviceConfig.isComplete
        }
    }

    var deviceConfig: TuyaDeviceConfig {
        TuyaDeviceConfig(id: settings.deviceID, localKey: SettingsStore.acLocalKey, host: settings.host,
                         version: settings.version, port: DevOverrides.ac?.port ?? 6668)
    }

    /// Nuvem AUX: perfil fixo. Tuya: perfil salvo ou, sem ele, o palpite pelo padrão "kt".
    var profile: ACProfile {
        if settings.kind == .aux { return .aux(available: dps.keys) }
        if let p = settings.profile, !p.isEmpty { return p }
        return ACProfile.guess(from: dps)
    }

    var isOnline: Bool { status == .online }
    var isOn: Bool { profile.power.flatMap { dps[$0]?.boolValue } ?? false }
    var targetTemp: Double? { profile.targetTemp?.value(in: dps) }
    var currentTemp: Double? { profile.currentTemp?.value(in: dps) }
    var mode: String? { profile.mode.flatMap { dps[$0.dp]?.stringValue } }
    var fan: String? { profile.fan.flatMap { dps[$0.dp]?.stringValue } }

    func toggleValue(_ t: ACProfile.ToggleDP) -> Bool { dps[t.dp]?.boolValue ?? false }

    var snapshot: ACSnapshot {
        ACSnapshot(name: settings.name, online: isOnline, isOn: isOn, targetTemp: targetTemp, currentTemp: currentTemp,
                   mode: mode, modeLabel: mode.map(ACLabels.mode), fan: fan)
    }

    // MARK: Ciclo de vida

    func start() {
        guard isConfigured else {
            status = .notConfigured
            publish()
            return
        }
        connect()
    }

    /// - Parameter secret: Local Key (Tuya) ou senha da conta (nuvem AUX).
    func update(settings new: ACSettings, secret: String) {
        let oldKey = connectionKey
        switch new.kind {
        case .aux: SettingsStore.auxPassword = secret
        case .tuya: SettingsStore.acLocalKey = secret
        }
        settings = new
        SettingsStore.saveAC(new)
        if connectionKey != oldKey || status != .online {
            dps = [:]
            start()
        }
        publish()
    }

    /// Muda quando algo que exige reconectar muda.
    private var connectionKey: String {
        switch settings.kind {
        case .aux: "aux|\(settings.auxRegion)|\(settings.auxUser)|\(settings.auxDeviceID)|\(SettingsStore.auxPassword.hashValue)"
        case .tuya: "tuya|\(settings.deviceID)|\(settings.host)|\(settings.version)|\(SettingsStore.acLocalKey.hashValue)"
        }
    }

    /// Atualiza o estado ao abrir o popover (a nuvem AUX só é consultada de tempos em tempos).
    func refreshIfStale() {
        guard status == .online, let link, Date().timeIntervalSince(lastRefresh) > 8 else { return }
        lastRefresh = Date()
        Task {
            guard let fresh = try? await link.status(), self.link === link else { return }
            mergeIncoming(fresh)
            publish()
        }
    }

    func reconnectNow() {
        guard isConfigured else { return }
        reconnectDelay = 2
        connect()
    }

    private func connect() {
        reconnectTask?.cancel()
        eventsTask?.cancel()
        let old = link
        Task { await old?.disconnect() }

        let dev = makeLink()
        link = dev
        status = .connecting
        eventsTask = Task { [weak self] in
            for await event in dev.events {
                guard let self, self.link === dev else { return }
                self.handle(event)
            }
        }
        Task {
            do {
                let current = try await dev.status()
                guard link === dev else { return }
                dps = current
                reapplyHolds()
                status = .online
                lastError = nil
                lastRefresh = Date()
                reconnectDelay = 2
                publish()
            } catch {
                guard link === dev else { return }
                fail(error)
            }
        }
    }

    private func makeLink() -> any ACLink {
        switch settings.kind {
        case .tuya:
            return TuyaDevice(config: deviceConfig)
        case .aux:
            let key = "\(settings.auxRegion)|\(settings.auxUser)"
            let client: AUXCloudClient
            if let cached = auxClient, cached.key == key {
                client = cached.client
            } else {
                client = AUXCloudClient(region: settings.auxRegion, baseURL: DevOverrides.aux?.baseURL)
                auxClient = (key, client)
            }
            return AUXAirConditioner(client: client, endpointId: settings.auxDeviceID, user: settings.auxUser,
                                     password: SettingsStore.auxPassword, pollInterval: .seconds(45))
        }
    }

    private func handle(_ event: ACLinkEvent) {
        switch event {
        case .dps(let changed):
            mergeIncoming(changed)
            publish()
        case .state(.connected):
            status = .online
            publish()
        case .state(.failed(let reason)):
            status = .offline(reason)
            publish()
            scheduleReconnect()
        case .state(.disconnected), .state(.connecting):
            break
        }
    }

    private func fail(_ error: Error) {
        status = .offline(error.localizedDescription)
        publish()
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        reconnectTask?.cancel()
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, 60)
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }

    // MARK: Comandos

    func setPower(_ on: Bool) async throws {
        guard let dp = profile.power else { throw TuyaError.notConfigured }
        try await send([dp: .bool(on)])
    }

    func toggle() async throws { try await setPower(!isOn) }

    func setMode(_ value: String) async throws {
        guard let dp = profile.mode?.dp else { throw TuyaError.notConfigured }
        // Mudar de modo com o ar desligado também liga, como no controle remoto.
        var change: [String: JSONValue] = [dp: .string(value)]
        if let p = profile.power, !isOn { change[p] = .bool(true) }
        try await send(change)
    }

    func setFan(_ value: String) async throws {
        guard let dp = profile.fan?.dp else { throw TuyaError.notConfigured }
        try await send([dp: .string(value)])
    }

    func setToggle(_ t: ACProfile.ToggleDP, _ on: Bool) async throws {
        try await send([t.dp: .bool(on)])
    }

    func setTarget(_ celsius: Double) async throws {
        guard let t = profile.targetTemp else { throw TuyaError.notConfigured }
        try await send([t.dp: t.raw(celsius)])
    }

    // MARK: Comandos da interface (respondem no mesmo frame)

    /// Atualiza a tela no mesmo frame do clique e envia ao aparelho em segundo plano.
    /// Se o envio falhar, volta só os campos que ainda estão com o valor otimista.
    func perform(_ change: [String: JSONValue]) {
        guard let link, !change.isEmpty else { return }
        let previous = change.keys.reduce(into: [String: JSONValue]()) { $0[$1] = dps[$1] }
        dps.merge(change) { $1 }
        hold(change)
        publish()
        pendingCommands += 1
        Task {
            defer { pendingCommands -= 1 }
            do {
                try await link.set(change)
                hold(change) // conta a espera a partir da confirmação do envio
                lastError = nil
            } catch {
                release(change)
                for (k, v) in change where dps[k] == v { dps[k] = previous[k] }
                lastError = error.localizedDescription
                publish()
                if case TuyaError.disconnected = error { reconnectNow() }
            }
        }
    }

    func setPowerNow(_ on: Bool) {
        if let dp = profile.power { perform([dp: .bool(on)]) }
    }

    func setModeNow(_ value: String) {
        guard let dp = profile.mode?.dp else { return }
        var change: [String: JSONValue] = [dp: .string(value)]
        if let p = profile.power, !isOn { change[p] = .bool(true) }
        perform(change)
    }

    func setFanNow(_ value: String) {
        if let dp = profile.fan?.dp { perform([dp: .string(value)]) }
    }

    func setToggleNow(_ t: ACProfile.ToggleDP, _ on: Bool) {
        perform([t.dp: .bool(on)])
    }

    /// Para o arco e os botões +/−: mostra na hora e só envia depois de uma pausa,
    /// assim vários ajustes seguidos viram um comando só.
    func setTargetDebounced(_ celsius: Double) {
        guard let t = profile.targetTemp else { return }
        let raw = t.raw(celsius)
        guard dps[t.dp] != raw else { return }
        dps[t.dp] = raw
        hold([t.dp: raw])
        publish()
        if !targetPending {
            targetPending = true
            pendingCommands += 1
        }
        targetTask?.cancel()
        targetTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, let self else { return }
            defer {
                self.targetPending = false
                self.pendingCommands -= 1
            }
            do { try await self.send([t.dp: raw]) } catch { self.lastError = error.localizedDescription }
        }
    }

    /// Ao soltar a barra: um comando só, na hora (cancela um envio pendente dos botões − e +).
    func commitTarget(_ celsius: Double) {
        guard let t = profile.targetTemp else { return }
        targetTask?.cancel()
        targetTask = nil
        if targetPending {
            targetPending = false
            pendingCommands -= 1
        }
        let raw = t.raw(celsius)
        guard dps[t.dp] != raw else { return }
        perform([t.dp: raw])
    }

    func nudgeTarget(by steps: Int) {
        guard let t = profile.targetTemp else { return }
        setTargetDebounced((targetTemp ?? 24) + Double(steps) * t.step)
    }

    /// Aplica um comando da API local / Central de Controle.
    func apply(_ c: ACCommand) async throws {
        var change: [String: JSONValue] = [:]
        let p = profile
        if let power = c.power, let dp = p.power { change[dp] = .bool(power) }
        if c.toggle == true, let dp = p.power { change[dp] = .bool(!isOn) }
        if let t = p.targetTemp {
            if let target = c.target { change[t.dp] = t.raw(target) }
            if let d = c.targetDelta { change[t.dp] = t.raw((targetTemp ?? 24) + d) }
        }
        if let m = c.mode, let dp = p.mode?.dp { change[dp] = .string(m) }
        if let f = c.fan, let dp = p.fan?.dp { change[dp] = .string(f) }
        guard !change.isEmpty else { return }
        try await send(change)
    }

    private func send(_ change: [String: JSONValue]) async throws {
        guard let link else { throw TuyaError.notConfigured }
        let previous = dps
        dps.merge(change) { $1 } // otimista: a interface responde na hora
        hold(change)
        publish()
        do {
            try await link.set(change)
            hold(change)
            lastError = nil
        } catch {
            release(change)
            dps = previous
            lastError = error.localizedDescription
            publish()
            if case TuyaError.disconnected = error { reconnectNow() }
            throw error
        }
    }

    // MARK: Valores segurados

    private func hold(_ change: [String: JSONValue], seconds: TimeInterval = 8) {
        let until = Date().addingTimeInterval(seconds)
        for (k, v) in change { holds[k] = (v, until) }
    }

    private func release(_ change: [String: JSONValue]) {
        for k in change.keys { holds[k] = nil }
    }

    /// Aplica valores vindos do aparelho sem desfazer o que o usuário acabou de mudar:
    /// um valor diferente do segurado é ignorado até o prazo acabar.
    private func mergeIncoming(_ incoming: [String: JSONValue]) {
        let now = Date()
        for (k, v) in incoming {
            if let h = holds[k] {
                // Só o prazo solta a trava: um valor igual pode ser só o eco do próprio comando,
                // e logo depois ainda pode chegar uma leitura atrasada da nuvem.
                if now > h.until {
                    holds[k] = nil
                } else if v != h.value {
                    continue
                }
            }
            dps[k] = v
        }
    }

    private func reapplyHolds() {
        let now = Date()
        for (k, h) in holds where now <= h.until { dps[k] = h.value }
    }

    // MARK: Central de Controle

    /// Grava o estado no App Group e pede para a Central de Controle redesenhar os controles.
    private func publish() {
        // Com os simuladores (Debug), não mexe no estado que a Central de Controle do app instalado usa.
        if DevOverrides.active { return }
        let s = snapshot
        guard s.isOn != lastSnapshot?.isOn || s.online != lastSnapshot?.online
            || s.targetTemp != lastSnapshot?.targetTemp || s.mode != lastSnapshot?.mode
            || s.name != lastSnapshot?.name
        else { return }
        lastSnapshot = s
        CasaShared.saveSnapshot(s)
        ControlCenter.shared.reloadControls(ofKind: CasaShared.ControlKind.acPower)
    }
}
