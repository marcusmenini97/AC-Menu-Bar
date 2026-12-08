import CasaCore
import SwiftUI

@main
struct CasaApp: App {
    @State private var model = AppModel.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
                .environment(model)
        } label: {
            MenuBarLabel(ac: model.ac)
        }
        .menuBarExtraStyle(.window)

        Window("Câmera", id: "camera") {
            CameraWindowView()
                .environment(model)
                .onAppear { NSApp.activate() }
        }
        .defaultSize(width: 960, height: 540)
        .windowResizability(.contentMinSize)
        // Abre ao receber casa://camera (botão "Câmera" da Central de Controle).
        .handlesExternalEvents(matching: ["camera"])

        Window("Ajustes do Casa", id: "settings") {
            SettingsView()
                .environment(model)
        }
        .windowResizability(.contentSize)
        .handlesExternalEvents(matching: ["settings"])
    }
}

/// Ícone da barra de menus: floco de neve quando o ar está desligado; ícone do modo + temperatura quando ligado.
struct MenuBarLabel: View {
    let ac: ACController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if ac.isOnline, ac.isOn {
                HStack(spacing: 3) {
                    Image(systemName: ac.mode.map(ACLabels.modeSymbol) ?? "snowflake")
                    if let t = ac.targetTemp { Text("\(formatted(t))°") }
                }
            } else {
                Image(systemName: "snowflake")
            }
        }
        #if DEBUG
        .task { DevSnapshot.runIfRequested { openWindow(id: $0) } }
        #endif
    }
}
