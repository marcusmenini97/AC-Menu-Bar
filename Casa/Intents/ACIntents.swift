import AppIntents
import CasaCore
import Foundation

// Ações para o app Atalhos e para a Siri ("Ligar o ar no Casa").
// Rodam dentro do app, que já mantém a conexão com o aparelho.

struct TurnACOnIntent: AppIntent {
    static let title: LocalizedStringResource = "Ligar o ar-condicionado"
    static let description = IntentDescription("Liga o ar-condicionado.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await AppModel.shared.ac.setPower(true)
        return .result(dialog: "Ar ligado.")
    }
}

struct TurnACOffIntent: AppIntent {
    static let title: LocalizedStringResource = "Desligar o ar-condicionado"
    static let description = IntentDescription("Desliga o ar-condicionado.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await AppModel.shared.ac.setPower(false)
        return .result(dialog: "Ar desligado.")
    }
}

struct SetACTemperatureIntent: AppIntent {
    static let title: LocalizedStringResource = "Definir temperatura do ar"
    static let description = IntentDescription("Liga o ar e ajusta a temperatura desejada.")

    @Parameter(title: "Temperatura (°C)", inclusiveRange: (16, 31))
    var temperature: Double

    static var parameterSummary: some ParameterSummary {
        Summary("Ajustar o ar para \(\.$temperature) °C")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let ac = AppModel.shared.ac
        if !ac.isOn { try await ac.setPower(true) }
        try await ac.setTarget(temperature)
        return .result(dialog: "Ar em \(formatted(temperature))°.")
    }
}

struct ACShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: TurnACOnIntent(), phrases: ["Ligar o ar no \(.applicationName)"],
                    shortTitle: "Ligar o ar", systemImageName: "snowflake")
        AppShortcut(intent: TurnACOffIntent(), phrases: ["Desligar o ar no \(.applicationName)"],
                    shortTitle: "Desligar o ar", systemImageName: "power")
        AppShortcut(intent: SetACTemperatureIntent(), phrases: ["Ajustar o ar no \(.applicationName)"],
                    shortTitle: "Temperatura do ar", systemImageName: "thermometer.medium")
    }
}
