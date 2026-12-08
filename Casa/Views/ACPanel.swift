import CasaCore
import CasaShared
import SwiftUI

/// Controle do ar no popover: o aparelho com o vento animado, a temperatura, a ventilação,
/// os blocos de menu (modo, sono, direção do ar, funções) e o rodapé.
struct ACPanel: View {
    let ac: ACController
    var openSettings: () -> Void

    var body: some View {
        if ac.status == .notConfigured {
            EmptyACState(openSettings: openSettings)
        } else {
            VStack(spacing: 12) {
                ACUnitView(running: ac.isOnline && ac.isOn, mode: ac.mode, fan: ac.fan)
                    .padding(.top, 8)
                Group {
                    if ac.profile.targetTemp != nil {
                        TemperatureControl(value: ac.targetTemp, range: target.min...target.max, step: target.step,
                                           colors: ac.isOn ? ModeStyle.gradient(ac.mode) : ModeStyle.off,
                                           isOn: ac.isOn, enabled: ac.isOnline,
                                           onCommit: { ac.commitTarget($0) },
                                           onStep: { ac.nudgeTarget(by: $0) })
                    }
                    if let fan = ac.profile.fan {
                        FanSpeedPicker(values: fan.values, selected: ac.fan, running: ac.isOn) { ac.setFanNow($0) }
                            .disabled(!ac.isOn)
                    }
                    tiles
                }
                .disabled(!ac.isOnline)
                .opacity(ac.isOnline ? 1 : 0.55)
                footer
            }
            .onAppear { ac.refreshIfStale() }
        }
    }

    private var target: ACProfile.NumberDP {
        ac.profile.targetTemp ?? .init(dp: "", min: 16, max: 32, step: 1, scale: 0)
    }

    // MARK: Blocos de menu

    private static let verticalCodes: Set = ["ac_vdir", "switch_vertical", "swing_vertical", "swing", "windshake", "shake"]
    private static let horizontalCodes: Set = ["ac_hdir", "switch_horizontal", "swing_horizontal"]
    private static let sleepCodes: Set = ["ac_slp", "sleep"]

    private var sleepToggle: ACProfile.ToggleDP? { ac.profile.toggles.first { Self.sleepCodes.contains($0.code) } }
    private var verticalToggle: ACProfile.ToggleDP? { ac.profile.toggles.first { Self.verticalCodes.contains($0.code) } }
    private var horizontalToggle: ACProfile.ToggleDP? { ac.profile.toggles.first { Self.horizontalCodes.contains($0.code) } }

    private var functionToggles: [ACProfile.ToggleDP] {
        let used = Set([sleepToggle?.dp, verticalToggle?.dp, horizontalToggle?.dp].compactMap { $0 })
        return ac.profile.toggles.filter { !used.contains($0.dp) }
    }

    private var tiles: some View {
        HStack(spacing: 8) {
            if let mode = ac.profile.mode { modeTile(mode) }
            if let sleep = sleepToggle { sleepTile(sleep) }
            if verticalToggle != nil || horizontalToggle != nil { airflowTile }
            if !functionToggles.isEmpty { functionsTile }
        }
    }

    private func modeTile(_ mode: ACProfile.EnumDP) -> some View {
        Menu {
            Picker("Modo", selection: Binding(get: { ac.isOn ? (ac.mode ?? "") : "" },
                                              set: { ac.setModeNow($0) })) {
                ForEach(mode.values, id: \.self) { v in
                    Label(ACLabels.mode(v), systemImage: modeSymbol(v)).tag(v)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            TileFace(symbol: modeSymbol(ac.mode), title: "Modo",
                     value: ac.mode.map(ACLabels.mode) ?? "—", accessory: .chevron,
                     tint: ac.isOn ? ModeStyle.tint(ac.mode) : nil)
        }
        .tileMenuStyle()
        .help("Modo de operação")
    }

    private func sleepTile(_ sleep: ACProfile.ToggleDP) -> some View {
        let on = ac.toggleValue(sleep)
        return Button {
            ac.setToggleNow(sleep, !on)
        } label: {
            TileFace(symbol: on ? "moon.fill" : "moon", title: "Sono", value: on ? "Ligado" : "Desligado",
                     accessory: .dot(on), tint: on ? Color(hex: 0x6A52F2) : nil)
        }
        .buttonStyle(PressableStyle(scale: 0.97))
        .disabled(!ac.isOn)
        .help(on ? "Desligar o modo sono" : "Ligar o modo sono")
    }

    private enum Airflow: String, CaseIterable {
        case fixed = "Fixo", vertical = "Vertical", horizontal = "Horizontal", both = "Ambos"
    }

    private var airflowOptions: [Airflow] {
        switch (verticalToggle != nil, horizontalToggle != nil) {
        case (true, true): Airflow.allCases
        case (true, false): [.fixed, .vertical]
        default: [.fixed, .horizontal]
        }
    }

    private var airflow: Airflow {
        let v = verticalToggle.map(ac.toggleValue) ?? false
        let h = horizontalToggle.map(ac.toggleValue) ?? false
        switch (v, h) {
        case (true, true): return .both
        case (true, false): return .vertical
        case (false, true): return .horizontal
        default: return .fixed
        }
    }

    private func setAirflow(_ a: Airflow) {
        var change: [String: JSONValue] = [:]
        if let v = verticalToggle { change[v.dp] = .bool(a == .vertical || a == .both) }
        if let h = horizontalToggle { change[h.dp] = .bool(a == .horizontal || a == .both) }
        ac.perform(change)
    }

    private var airflowTile: some View {
        Menu {
            Picker("Direção do ar", selection: Binding(get: { airflow }, set: { setAirflow($0) })) {
                ForEach(airflowOptions, id: \.self) { a in
                    Text(a == .vertical && horizontalToggle == nil ? "Oscilar" : a.rawValue).tag(a)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            TileFace(symbol: "wind", title: "Direção",
                     value: airflow == .vertical && horizontalToggle == nil ? "Oscilar" : airflow.rawValue,
                     accessory: .chevron, tint: airflow == .fixed ? nil : ModeStyle.tint(ac.mode))
        }
        .tileMenuStyle()
        .disabled(!ac.isOn)
        .help("Direção do ar (oscilação das aletas)")
    }

    private var functionsSummary: String {
        let on = functionToggles.filter(ac.toggleValue)
        switch on.count {
        case 0: return "Nenhuma"
        case 1: return on[0].label
        default: return "\(on.count) ativas"
        }
    }

    private var functionsTile: some View {
        Menu {
            ForEach(functionToggles) { t in
                Toggle(isOn: Binding(get: { ac.toggleValue(t) }, set: { ac.setToggleNow(t, $0) })) {
                    Label(t.label, systemImage: t.symbol)
                }
            }
        } label: {
            TileFace(symbol: "square.grid.2x2", title: "Funções", value: functionsSummary, accessory: .chevron,
                     tint: functionToggles.contains(where: ac.toggleValue) ? ModeStyle.tint(ac.mode) : nil)
        }
        .tileMenuStyle()
        .disabled(!ac.isOn)
        .help("Eco, display, ionizador, autolimpeza…")
    }

    // MARK: Rodapé

    private var footer: some View {
        HStack(spacing: 6) {
            switch ac.status {
            case .offline(let reason):
                Button {
                    ac.reconnectNow()
                } label: {
                    Label("Sem conexão · tentar de novo", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Palette.danger)
                }
                .buttonStyle(.plain)
                .help(reason)
            default:
                if ac.isSyncing {
                    ProgressView().controlSize(.mini)
                    Text("Sincronizando…")
                } else if let err = ac.lastError {
                    Label(err, systemImage: "exclamationmark.circle.fill")
                        .foregroundStyle(Palette.danger)
                        .lineLimit(1)
                        .help(err)
                } else {
                    Label("Sincronizado", systemImage: "checkmark.circle")
                }
            }
            Spacer()
            Button(action: openSettings) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 28, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle(scale: 0.9))
            .help("Ajustes do ar-condicionado")
        }
        .font(.system(size: 12))
        .foregroundStyle(Palette.inkSecondary)
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }
}

/// Ícones dos modos (versões em traço, que leem bem pequenas).
func modeSymbol(_ mode: String?) -> String {
    switch mode?.lowercased() {
    case "auto", "smart": "arrow.triangle.2.circlepath"
    case "wind", "fan", "fan_only": "fan"
    case "hot", "heat", "heating": "sun.max"
    case "wet", "dry", "dehumidify", "dehumidification": "drop"
    default: ACLabels.modeSymbol(mode ?? "")
    }
}

// MARK: - Peças

/// Bloco de menu no estilo do print: ícone fino em cima, rótulo pequeno, valor em negrito,
/// e no canto uma setinha (abre menu) ou um ponto (liga/desliga).
struct TileFace: View {
    enum Accessory { case chevron, dot(Bool) }

    var symbol: String
    var title: String
    var value: String
    var accessory: Accessory
    /// Cor do ponto quando a função está ligada.
    var tint: Color?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                Image(systemName: symbol)
                    .font(.system(size: 19, weight: .light))
                    .foregroundStyle(Palette.ink)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(height: 22)
                Spacer(minLength: 2)
                switch accessory {
                case .chevron:
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Palette.inkSecondary)
                        .padding(.top, 3)
                case .dot(let on):
                    Circle()
                        .fill(on ? (tint ?? Palette.ink) : Palette.tick)
                        .frame(width: 6, height: 6)
                        .padding(.top, 5)
                }
            }
            Spacer(minLength: 10)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Palette.inkSecondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Palette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .contentTransition(.opacity)
        }
        .padding(9)
        .frame(maxWidth: .infinity, minHeight: 84, alignment: .leading)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.hairline))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .animation(.easeOut(duration: 0.18), value: value)
    }
}

extension View {
    /// Menu cujo rótulo é um `TileFace` inteiro, sem a setinha padrão do sistema.
    func tileMenuStyle() -> some View {
        menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(PressableStyle(scale: 0.97))
            .frame(maxWidth: .infinity)
    }
}

/// Linha do cabeçalho: modo (ou desligado / sem conexão) e temperatura ambiente.
struct ACStatusLine: View {
    let ac: ACController

    var body: some View {
        HStack(spacing: 6) {
            switch ac.status {
            case .online:
                Label(ac.isOn ? (ac.mode.map(ACLabels.mode) ?? "Ligado") : "Desligado",
                      systemImage: ac.isOn ? modeSymbol(ac.mode) : "power")
                    .foregroundStyle(ac.isOn ? ModeStyle.tint(ac.mode) : Palette.inkSecondary)
                    .fontWeight(.semibold)
            case .offline:
                Text("Sem conexão").foregroundStyle(Palette.danger).fontWeight(.semibold)
            default:
                Text("Conectando…").foregroundStyle(Palette.inkSecondary)
            }
            if let ambient = ac.currentTemp {
                Text("·").foregroundStyle(Palette.inkSecondary)
                Label("Ambiente \(formatted(ambient))°", systemImage: "thermometer.medium")
                    .foregroundStyle(Palette.inkSecondary)
                    .help("Temperatura do ambiente")
            }
        }
        .font(.system(size: 12))
        .labelStyle(TightLabelStyle())
        .animation(.easeOut(duration: 0.2), value: ac.mode)
    }
}

/// Ícone e texto mais juntos que o padrão.
struct TightLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
            configuration.title
        }
    }
}

/// Liga/desliga no cabeçalho.
struct PowerButton: View {
    var isOn: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "power")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isOn ? Palette.danger : Palette.inkSecondary)
                .frame(width: 38, height: 38)
                .background(Palette.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.hairline))
                .shadow(color: .black.opacity(0.05), radius: 4, y: 1)
        }
        .buttonStyle(PressableStyle())
        .help(isOn ? "Desligar" : "Ligar")
        .accessibilityLabel(isOn ? "Desligar ar-condicionado" : "Ligar ar-condicionado")
    }
}

/// − e + dos lados da temperatura. Segurar repete.
struct StepButton: View {
    var symbol: String
    var help: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Palette.ink)
                .frame(width: 40, height: 40)
                .background(Palette.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.hairline))
                .shadow(color: .black.opacity(0.05), radius: 3, y: 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle(scale: 0.93))
        .buttonRepeatBehavior(.enabled)
        .help(help)
    }
}

/// Antes de configurar: um convite simples, no mesmo estilo.
struct EmptyACState: View {
    var openSettings: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "air.conditioner.horizontal")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(ModeStyle.tint("cold"))
                .frame(width: 88, height: 88)
                .background(Palette.raised, in: Circle())
                .shadow(color: .black.opacity(0.06), radius: 10, y: 4)
            VStack(spacing: 4) {
                Text("Conecte seu ar")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                Text("Entre com a conta do Elgin Air\npara controlar o ar daqui.")
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.inkSecondary)
                    .multilineTextAlignment(.center)
            }
            Button(action: openSettings) {
                Text("Configurar")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Palette.badgeIcon)
                    .padding(.horizontal, 24)
                    .frame(height: 38)
                    .background(Palette.badge, in: Capsule())
            }
            .buttonStyle(PressableStyle())
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }
}
