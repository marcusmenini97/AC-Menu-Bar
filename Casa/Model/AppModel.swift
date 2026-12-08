import CasaShared
import Foundation
import Observation
import AppKit
import ServiceManagement
import SwiftUI

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let ac = ACController()
    let camera = CameraController()
    @ObservationIgnored let api: LocalAPIServer

    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    var settingsTab: SettingsTab = .ac

    /// Aparência do popover. Clara por padrão (o estilo da referência); "auto" segue o sistema.
    var appearance: Appearance = Appearance(rawValue: UserDefaults.standard.string(forKey: "appearance") ?? "") ?? .light {
        didSet {
            UserDefaults.standard.set(appearance.rawValue, forKey: "appearance")
            applyAppearance()
        }
    }

    /// A janela do menu da barra não respeita `preferredColorScheme`; definir a aparência do app
    /// inteiro funciona (vale para o menu e para os Ajustes).
    func applyAppearance() {
        var name: NSAppearance.Name? = switch appearance {
        case .light: .aqua
        case .dark: .darkAqua
        case .auto: nil
        }
        #if DEBUG
        if let forced = ProcessInfo.processInfo.environment["CASA_DEV_APPEARANCE"] {
            name = forced == "dark" ? .darkAqua : .aqua
        }
        #endif
        NSApplication.shared.appearance = name.flatMap(NSAppearance.init(named:))
    }

    enum Appearance: String, CaseIterable, Identifiable {
        case light, dark, auto

        var id: String { rawValue }

        var label: String {
            switch self {
            case .light: "Clara"
            case .dark: "Escura"
            case .auto: "Automática"
            }
        }

    }

    private init() {
        api = LocalAPIServer(ac: ac, token: SettingsStore.apiToken)
        if !DevOverrides.active { api.start() }
        ac.start()
        DispatchQueue.main.async { [self] in
            applyAppearance()
            enableLaunchAtLoginOnFirstRun()
        }
    }

    /// Um app de barra de menus precisa estar sempre aberto (a Central de Controle depende dele):
    /// na primeira execução liga "Abrir ao iniciar a sessão". Se a pessoa desligar nos Ajustes, fica desligado.
    private func enableLaunchAtLoginOnFirstRun() {
        let key = "launchAtLogin.decided"
        guard !DevOverrides.active, !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        if SMAppService.mainApp.status != .enabled { setLaunchAtLogin(true) }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            ac.lastError = "Não consegui mudar \"abrir ao iniciar\": \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}
