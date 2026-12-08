import AppKit
import CasaCore
import CasaShared
import SwiftUI
import UniformTypeIdentifiers

enum SettingsTab: Hashable {
    case ac, camera, general
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.settingsTab) {
            Tab("Ar-condicionado", systemImage: "air.conditioner.horizontal", value: SettingsTab.ac) {
                ACSettingsView(ac: model.ac)
            }
            if Features.camera {
                Tab("Câmera", systemImage: "video", value: SettingsTab.camera) {
                    CameraSettingsView(camera: model.camera)
                }
            }
            Tab("Geral", systemImage: "gearshape", value: SettingsTab.general) {
                GeneralSettingsView()
            }
        }
        .frame(width: 560, height: 620)
    }
}

// MARK: - Ar-condicionado

struct ACSettingsView: View {
    let ac: ACController

    @State private var draft = ACSettings()
    @State private var localKey = ""
    @State private var auxPassword = ""
    @State private var loggingIn = false
    @State private var auxDevices: [AUXDevice] = []
    @State private var auxOnline: [String: Bool] = [:]
    @State private var showKey = false
    @State private var scanning = false
    @State private var found: [DiscoveredTuyaDevice] = []
    @State private var importChoices: [TuyaDeviceEntry] = []
    @State private var autoProfile = true
    @State private var manual = ManualProfile()
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                Picker("Tipo de conexão", selection: $draft.kind) {
                    ForEach(ACKind.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            } footer: {
                Text(draft.kind == .aux
                    ? "Para ares que usam o app Elgin Air (módulo AUX). O Casa fala com o ar pela nuvem da AUX, como o próprio app."
                    : "Para ares que usam o app Elgin Smart (módulo Tuya). O Casa fala com o ar direto pela rede local.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if draft.kind == .aux {
                auxSection
            } else {
                tuyaSections
            }

            if !ac.dps.isEmpty {
                Section(draft.kind == .aux ? "Parâmetros ao vivo" : "DPs ao vivo") {
                    ForEach(ac.dps.keys.sorted { (Int($0) ?? .max, $0) < (Int($1) ?? .max, $1) }, id: \.self) { k in
                        LabeledContent {
                            Text(ac.dps[k]?.displayString ?? "").monospaced()
                        } label: {
                            HStack(spacing: 6) {
                                Text(draft.kind == .aux ? k : "DP \(k)").monospaced()
                                if let code = draft.schema.first(where: { $0.dp == k })?.code {
                                    Text(code).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom) {
            HStack {
                statusLine
                Spacer()
                Button("Salvar e conectar", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding(12)
            .background(.bar)
        }
        .onAppear(perform: load)
        .sheet(isPresented: Binding(get: { !importChoices.isEmpty }, set: { if !$0 { importChoices = [] } })) {
            ImportPicker(entries: importChoices) { choose($0) }
        }
    }

    @ViewBuilder private var auxSection: some View {
        Section {
            TextField("Nome", text: $draft.name)
            Picker("Região do servidor", selection: $draft.auxRegion) {
                ForEach(AUXRegion.allCases) { Text($0.label).tag($0) }
            }
            TextField("E-mail ou telefone", text: $draft.auxUser)
                .textContentType(.username)
            SecureField("Senha", text: $auxPassword)
                .textContentType(.password)
            HStack {
                Spacer()
                Button(loggingIn ? "Entrando…" : "Entrar e buscar aparelhos", action: auxLogin)
                    .disabled(loggingIn || draft.auxUser.isEmpty || auxPassword.isEmpty)
            }
            ForEach(auxDevices) { d in
                Button {
                    draft.auxDeviceID = d.endpointId
                    if draft.name == ACSettings().name { draft.name = d.name }
                } label: {
                    HStack {
                        Image(systemName: d.endpointId == draft.auxDeviceID ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(d.endpointId == draft.auxDeviceID ? .green : .secondary)
                        Text(d.name)
                        Spacer()
                        if let online = auxOnline[d.endpointId] {
                            Text(online ? "online" : "offline")
                                .font(.caption)
                                .foregroundStyle(online ? .green : .secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if auxDevices.isEmpty, !draft.auxDeviceID.isEmpty {
                LabeledContent("Aparelho", value: "…" + draft.auxDeviceID.suffix(8))
            }
        } header: {
            Text("Conta do app")
        } footer: {
            Text("Use o e-mail e a senha do app Elgin Air; para o Brasil, a região é Américas. Se não entrar, instale o app AC Freedom (da AUX, fabricante do módulo Wi-Fi), adicione o ar nele e use essa conta.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var tuyaSections: some View {
        Section {
            HStack {
                Button("Importar devices.json…", systemImage: "square.and.arrow.down", action: importFile)
                Spacer()
                Link("Como obter as chaves?", destination: URL(string: "https://github.com/jasonacox/tinytuya#setup-wizard---getting-local-keys")!)
                    .font(.caption)
            }
        } footer: {
            Text("O arquivo é gerado por `python3 -m tinytuya wizard` depois de vincular sua conta do app Smart Life ao Tuya IoT Platform. Ele traz ID, Local Key, IP e o mapa de DPs.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Section("Conexão") {
            TextField("Nome", text: $draft.name)
            TextField("Device ID", text: $draft.deviceID)
            HStack {
                if showKey {
                    TextField("Local Key", text: $localKey)
                } else {
                    SecureField("Local Key", text: $localKey)
                }
                Button {
                    showKey.toggle()
                } label: {
                    Image(systemName: showKey ? "eye.slash" : "eye")
                }
                .buttonStyle(.borderless)
                .help(showKey ? "Esconder" : "Mostrar")
            }
            if !localKey.isEmpty, localKey.utf8.count != 16 {
                Text("A Local Key tem 16 caracteres (agora: \(localKey.utf8.count)).")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            HStack {
                TextField("IP", text: $draft.host, prompt: Text("192.168.0.50"))
                Button(scanning ? "Procurando…" : "Procurar na rede", action: scan)
                    .disabled(scanning)
            }
            if !found.isEmpty {
                ForEach(found) { d in
                    Button {
                        draft.host = d.ip
                        if draft.deviceID.isEmpty { draft.deviceID = d.gwId }
                        if let v = d.version { draft.version = v }
                    } label: {
                        HStack {
                            Image(systemName: d.gwId == draft.deviceID ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(d.gwId == draft.deviceID ? .green : .secondary)
                            Text(d.ip).monospaced()
                            Text(d.gwId).font(.caption.monospaced()).foregroundStyle(.secondary)
                            Spacer()
                            Text("v\(d.version?.rawValue ?? "?")").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            Picker("Versão do protocolo", selection: $draft.version) {
                ForEach(TuyaVersion.allCases) { Text($0.rawValue).tag($0) }
            }
        }

        Section {
            Toggle("Detectar automaticamente", isOn: $autoProfile)
            if !autoProfile {
                ManualProfileEditor(profile: $manual)
            }
        } header: {
            Text("Mapeamento de DPs")
        } footer: {
            Text(autoProfile
                ? (draft.schema.isEmpty
                    ? "Sem devices.json, uso o padrão Tuya de ar-condicionado: 1 = liga, 2 = temperatura, 3 = ambiente, 4 = modo, 5 = ventilação."
                    : "Usando o mapa de DPs do devices.json.")
                : "Dica: rode `casactl watch` e aperte botões no controle remoto para ver qual DP muda.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func auxLogin() {
        loggingIn = true
        message = "Entrando na nuvem AUX…"
        let region = draft.auxRegion, user = draft.auxUser, password = auxPassword
        Task {
            defer { loggingIn = false }
            let client = AUXCloudClient(region: region, baseURL: DevOverrides.aux?.baseURL)
            do {
                try await client.login(user: user, password: password)
                let list = try await client.devices()
                auxDevices = list
                auxOnline = (try? await client.onlineState(list)) ?? [:]
                if list.count == 1 {
                    draft.auxDeviceID = list[0].endpointId
                    if draft.name == ACSettings().name { draft.name = list[0].name }
                }
                message = list.isEmpty ? "Login ok, mas a conta não tem aparelhos." : "Escolha o ar e clique em Salvar."
            } catch {
                message = error.localizedDescription
            }
        }
    }

    @ViewBuilder private var statusLine: some View {
        if let message {
            Text(message).font(.caption).foregroundStyle(.secondary)
        } else {
            switch ac.status {
            case .online: Label("Conectado", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
            case .connecting: Label("Conectando…", systemImage: "ellipsis.circle").foregroundStyle(.secondary).font(.caption)
            case .offline(let r): Label(r, systemImage: "xmark.octagon.fill").foregroundStyle(.red).font(.caption).lineLimit(2)
            case .notConfigured: Text("Não configurado").foregroundStyle(.secondary).font(.caption)
            }
        }
    }

    private var canSave: Bool {
        switch draft.kind {
        case .aux: !draft.auxUser.isEmpty && !auxPassword.isEmpty && !draft.auxDeviceID.isEmpty
        case .tuya: !draft.deviceID.isEmpty && !draft.host.isEmpty && localKey.utf8.count == 16
        }
    }

    private func load() {
        draft = ac.settings
        localKey = SettingsStore.acLocalKey
        auxPassword = SettingsStore.auxPassword
        autoProfile = ac.settings.profile == nil
        manual = ManualProfile(ac.settings.profile ?? ac.profile)
    }

    private func save() {
        var s = draft
        if autoProfile {
            s.profile = s.schema.isEmpty ? nil : ACProfile.from(schema: s.schema)
        } else {
            s.profile = manual.profile
        }
        message = nil
        switch s.kind {
        case .aux: ac.update(settings: s, secret: auxPassword)
        case .tuya: ac.update(settings: s, secret: localKey.trimmingCharacters(in: .whitespaces))
        }
    }

    private func scan() {
        scanning = true
        message = "Escutando a rede por 8 segundos…"
        Task {
            let result = await TuyaDiscovery.scan(seconds: 8)
            found = result
            scanning = false
            message = result.isEmpty ? "Nenhum aparelho Tuya encontrado. O Mac está na mesma rede do ar?" : nil
            if let match = result.first(where: { $0.gwId == draft.deviceID }) {
                draft.host = match.ip
                if let v = match.version { draft.version = v }
            }
        }
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "Escolha o devices.json gerado pelo tinytuya"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let entries = try TuyaDeviceFile.parse(try Data(contentsOf: url))
            let acs = entries.filter(\.looksLikeAC)
            let candidates = acs.isEmpty ? entries : acs
            if candidates.count == 1 { choose(candidates[0]) } else { importChoices = candidates }
            if candidates.isEmpty { message = "Nenhum aparelho no arquivo." }
        } catch {
            message = "Não consegui ler o arquivo: \(error.localizedDescription)"
        }
    }

    private func choose(_ e: TuyaDeviceEntry) {
        importChoices = []
        draft.name = e.name
        draft.deviceID = e.id
        localKey = e.key
        if let ip = e.ip { draft.host = ip }
        if let v = e.version { draft.version = v }
        draft.schema = e.schema
        autoProfile = true
        manual = ManualProfile(ACProfile.from(schema: e.schema))
        message = "Importado \"\(e.name)\". Confira e clique em Salvar."
    }
}

struct ImportPicker: View {
    let entries: [TuyaDeviceEntry]
    var choose: (TuyaDeviceEntry) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Qual aparelho é o ar-condicionado?").font(.headline)
            List(entries) { e in
                Button {
                    choose(e)
                } label: {
                    VStack(alignment: .leading) {
                        Text(e.name)
                        Text("\(e.productName ?? e.category ?? "") · \(e.id)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
            .frame(minHeight: 200)
            HStack {
                Spacer()
                Button("Cancelar") { dismiss() }
            }
        }
        .padding()
        .frame(width: 420)
    }
}

/// Edição manual do mapeamento, em campos de texto.
struct ManualProfile: Equatable {
    var power = "1"
    var target = "2"
    var targetScale = 0
    var targetMin = 16.0
    var targetMax = 31.0
    var current = "3"
    var mode = "4"
    var modeValues = ACLabels.defaultModes.joined(separator: ", ")
    var fan = "5"
    var fanValues = ACLabels.defaultFans.joined(separator: ", ")

    init() {}

    init(_ p: ACProfile) {
        power = p.power ?? ""
        target = p.targetTemp?.dp ?? ""
        targetScale = p.targetTemp?.scale ?? 0
        targetMin = p.targetTemp?.min ?? 16
        targetMax = p.targetTemp?.max ?? 31
        current = p.currentTemp?.dp ?? ""
        mode = p.mode?.dp ?? ""
        modeValues = (p.mode?.values ?? ACLabels.defaultModes).joined(separator: ", ")
        fan = p.fan?.dp ?? ""
        fanValues = (p.fan?.values ?? ACLabels.defaultFans).joined(separator: ", ")
    }

    var profile: ACProfile {
        func list(_ s: String) -> [String] {
            s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        func dp(_ s: String) -> String? {
            let t = s.trimmingCharacters(in: .whitespaces)
            return t.isEmpty ? nil : t
        }
        return ACProfile(
            power: dp(power),
            targetTemp: dp(target).map { .init(dp: $0, min: targetMin, max: targetMax, step: targetScale == 0 ? 1 : 0.5, scale: targetScale) },
            currentTemp: dp(current).map { .init(dp: $0, min: -50, max: 100, step: 1, scale: targetScale) },
            mode: dp(mode).map { .init(dp: $0, values: list(modeValues)) },
            fan: dp(fan).map { .init(dp: $0, values: list(fanValues)) })
    }
}

struct ManualProfileEditor: View {
    @Binding var profile: ManualProfile

    var body: some View {
        TextField("DP liga/desliga", text: $profile.power)
        TextField("DP temperatura desejada", text: $profile.target)
        Picker("Escala da temperatura", selection: $profile.targetScale) {
            Text("24 = 24 °C").tag(0)
            Text("240 = 24,0 °C").tag(1)
        }
        HStack {
            TextField("Mínimo", value: $profile.targetMin, format: .number)
            TextField("Máximo", value: $profile.targetMax, format: .number)
        }
        TextField("DP temperatura ambiente", text: $profile.current)
        TextField("DP modo", text: $profile.mode)
        TextField("Valores do modo", text: $profile.modeValues)
            .font(.callout.monospaced())
        TextField("DP ventilação", text: $profile.fan)
        TextField("Valores da ventilação", text: $profile.fanValues)
            .font(.callout.monospaced())
    }
}

// MARK: - Câmera

struct CameraSettingsView: View {
    let camera: CameraController
    @State private var draft = CameraSettings()
    @State private var password = ""
    @State private var preview: LiveStream?

    var body: some View {
        Form {
            Section {
                TextField("Nome", text: $draft.name)
                TextField("IP", text: $draft.host, prompt: Text("192.168.0.60"))
                TextField("Usuário da conta da câmera", text: $draft.user)
                SecureField("Senha da conta da câmera", text: $password)
            } header: {
                Text("Tapo")
            } footer: {
                Text("No app Tapo: abra a câmera → ⚙︎ → Configurações avançadas → Conta da câmera. Não é o login da sua conta TP-Link. Use um IP fixo (reserva DHCP no roteador).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Vídeo") {
                Picker("No menu", selection: $draft.popoverStream) {
                    Text("Padrão (stream2, mais leve)").tag("stream2")
                    Text("Alta (stream1)").tag("stream1")
                }
                Picker("Na janela", selection: $draft.windowStream) {
                    Text("Alta (stream1)").tag("stream1")
                    Text("Padrão (stream2)").tag("stream2")
                }
                TextField("Porta RTSP", value: $draft.rtspPort, format: .number.grouping(.never))
            }

            Section("Movimento") {
                Toggle("Controlar giro (PTZ via ONVIF)", isOn: $draft.ptzEnabled)
                if draft.ptzEnabled {
                    TextField("Porta ONVIF", value: $draft.onvifPort, format: .number.grouping(.never))
                    if let ok = camera.ptzAvailable, camera.settings == draft {
                        Label(ok ? "PTZ disponível" : "Esta câmera não respondeu ao PTZ",
                              systemImage: ok ? "checkmark.circle.fill" : "minus.circle")
                            .font(.caption)
                            .foregroundStyle(ok ? .green : .secondary)
                    }
                }
            }

            if let preview {
                Section("Teste") {
                    CameraSurface(stream: preview, camera: camera, cornerRadius: 8, compact: true)
                        .frame(height: 220)
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button("Testar") {
                    camera.update(draft, password: password)
                    preview?.stop()
                    preview = camera.makeStream(highQuality: false)
                    preview?.start()
                }
                .disabled(!draft.isConfigured)
                Button("Salvar") { camera.update(draft, password: password) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!draft.isConfigured)
            }
            .padding(12)
            .background(.bar)
        }
        .onAppear {
            draft = camera.settings
            password = SettingsStore.cameraPassword
        }
        .onDisappear { preview?.stop() }
    }
}

// MARK: - Geral

struct GeneralSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var copied = false

    var body: some View {
        Form {
            Section {
                Toggle("Abrir o Casa ao iniciar a sessão", isOn: Binding(
                    get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                Picker("Aparência", selection: Binding(
                    get: { model.appearance }, set: { model.appearance = $0 })) {
                    ForEach(AppModel.Appearance.allCases) { Text($0.label).tag($0) }
                }
            }

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("1. Abra a Central de Controle na barra de menus.")
                    Text("2. Clique em **Editar controles** (no fim da lista).")
                    Text("3. Procure **Casa** e arraste *Ar-condicionado*, *Ar +1°* ou *Ar −1°*.")
                }
                .font(.callout)
                Text("Os controles também podem ficar direto na barra de menus.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Central de Controle")
            }

            Section {
                LabeledContent("Endereço", value: "http://127.0.0.1:\(model.api.port)/v1/ac")
                LabeledContent("Token") {
                    HStack {
                        Text(model.api.token.prefix(12) + "…").monospaced()
                        Button(copied ? "Copiado" : "Copiar exemplo") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(curlExample, forType: .string)
                            copied = true
                        }
                        .controlSize(.small)
                    }
                }
                if let err = model.api.error {
                    Text(err).font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("API local")
            } footer: {
                Text("Para Atalhos, Raycast, scripts ou um servidor MCP: só aceita conexões do próprio Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var curlExample: String {
        """
        curl -s -X POST http://127.0.0.1:\(model.api.port)/v1/ac \\
          -H 'Authorization: Bearer \(model.api.token)' \\
          -H 'Content-Type: application/json' \\
          -d '{"power":true,"target":23}'
        """
    }
}
