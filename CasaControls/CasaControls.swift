import AppIntents
import CasaShared
import SwiftUI
import WidgetKit

// Controles da Central de Controle (macOS 26+). A extensão não fala com o ar direto:
// ela chama a API local do app Casa (127.0.0.1), que mantém a conexão com o aparelho.

@main
struct CasaControlsBundle: WidgetBundle {
    var body: some Widget {
        ACPowerControl()
        ACTempUpControl()
        ACTempDownControl()
        // CameraControl() — volta quando a câmera for reativada (Features.camera).
    }
}

// MARK: - Liga/desliga

struct ACPowerControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: CasaShared.ControlKind.acPower, provider: ACStateProvider()) { state in
            ControlWidgetToggle(isOn: state.isOn, action: SetACPowerIntent()) {
                Label(state.name, systemImage: "air.conditioner.horizontal")
            } valueLabel: { isOn in
                if !state.online {
                    Label("Offline", systemImage: "wifi.slash")
                } else if isOn {
                    Label("\(state.modeLabel ?? "Ligado") · \(state.targetTempText)", systemImage: symbol(state.mode))
                } else {
                    Label("Desligado", systemImage: "power")
                }
            }
            .tint(.blue)
        }
        .displayName("Ar-condicionado")
        .description("Liga e desliga o ar e mostra a temperatura.")
    }

    private func symbol(_ mode: String?) -> String {
        switch mode {
        case "hot", "heat": "sun.max.fill"
        case "wet", "dry": "drop.fill"
        case "wind", "fan": "fan.fill"
        case "auto": "a.circle.fill"
        default: "snowflake"
        }
    }
}

struct ACStateProvider: ControlValueProvider {
    var previewValue: ACSnapshot { .placeholder }

    func currentValue() async throws -> ACSnapshot {
        if let live = try? await LocalAPIClient.fromAppGroup().state() { return live }
        var cached = CasaShared.loadSnapshot() ?? .placeholder
        cached.online = false
        return cached
    }
}

struct SetACPowerIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Ligar ou desligar o ar"

    @Parameter(title: "Ligado")
    var value: Bool

    func perform() async throws -> some IntentResult {
        try await LocalAPIClient.fromAppGroup().send(ACCommand(power: value))
        return .result()
    }
}

// MARK: - Temperatura

struct AdjustACTemperatureIntent: AppIntent {
    static let title: LocalizedStringResource = "Ajustar temperatura do ar"

    @Parameter(title: "Variação (°C)")
    var delta: Double

    init() {}

    init(delta: Double) {
        self.delta = delta
    }

    func perform() async throws -> some IntentResult {
        try await LocalAPIClient.fromAppGroup().send(ACCommand(targetDelta: delta))
        ControlCenter.shared.reloadControls(ofKind: CasaShared.ControlKind.acPower)
        return .result()
    }
}

struct ACTempUpControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: CasaShared.ControlKind.acTempUp) {
            ControlWidgetButton(action: AdjustACTemperatureIntent(delta: 1)) {
                Label("Ar +1°", systemImage: "thermometer.high")
            }
        }
        .displayName("Ar +1°")
        .description("Sobe um grau.")
    }
}

struct ACTempDownControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: CasaShared.ControlKind.acTempDown) {
            ControlWidgetButton(action: AdjustACTemperatureIntent(delta: -1)) {
                Label("Ar −1°", systemImage: "thermometer.low")
            }
        }
        .displayName("Ar −1°")
        .description("Desce um grau.")
    }
}

// MARK: - Câmera

struct CameraControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: CasaShared.ControlKind.camera) {
            ControlWidgetButton(action: OpenURLIntent(URL(string: "casa://camera")!)) {
                Label("Câmera", systemImage: "video.fill")
            }
        }
        .displayName("Câmera")
        .description("Abre a câmera ao vivo.")
    }
}
