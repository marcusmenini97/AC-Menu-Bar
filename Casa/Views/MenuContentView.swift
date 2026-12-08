import CasaCore
import CasaShared
import SwiftUI

/// Conteúdo do popover da barra de menus.
struct MenuContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 10) {
            header
            ACPanel(ac: model.ac, openSettings: { openSettings(.ac) })
            if Features.camera {
                CameraPanel(camera: model.camera, openSettings: { openSettings(.camera) }, openWindow: {
                    openWindow(id: "camera")
                    NSApp.activate()
                })
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 16)
        .frame(width: 372)
        .background {
            LinearGradient(colors: [Palette.skyTop, Palette.skyBottom], startPoint: .top,
                           endPoint: UnitPoint(x: 0.5, y: 0.42))
        }
    }

    private var title: String {
        let name = model.ac.settings.name
        return name == ACSettings().name ? "Casa" : name
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)
                if model.ac.status != .notConfigured {
                    ACStatusLine(ac: model.ac)
                }
            }
            .padding(.leading, 4)
            Spacer()
            if model.ac.status != .notConfigured {
                PowerButton(isOn: model.ac.isOn) { model.ac.setPowerNow(!model.ac.isOn) }
                    .disabled(!model.ac.isOnline)
            }
            Menu {
                Button("Atualizar agora") { model.ac.reconnectNow() }
                Button("Ajustes…") { openSettings(.general) }
                Divider()
                Button("Sair do Casa") { NSApp.terminate(nil) }
            } label: {
                CircleButton.label(symbol: "ellipsis")
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .fixedSize()
            .help("Mais")
        }
    }

    private func openSettings(_ tab: SettingsTab) {
        model.settingsTab = tab
        openWindow(id: "settings")
        NSApp.activate()
    }
}

/// Botão redondo translúcido do cabeçalho.
struct CircleButton: View {
    var symbol: String
    var help: String
    var action: () -> Void

    var body: some View {
        Button(action: action) { Self.label(symbol: symbol) }
            .buttonStyle(PressableStyle())
            .help(help)
    }

    static func label(symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Palette.ink.opacity(0.75))
            .frame(width: 34, height: 34)
            .background(Palette.headerButton, in: Circle())
            .contentShape(Circle())
    }
}
