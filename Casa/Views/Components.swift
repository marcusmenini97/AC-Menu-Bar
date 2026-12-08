import AppKit
import SwiftUI

// MARK: - Paleta

/// Cores da interface. Claro no estilo da referência (branco com céu azul no topo); escuro equivalente.
enum Palette {
    static let skyTop = Color(light: 0xDCE7F8, dark: 0x18202D)
    static let skyBottom = Color(light: 0xFFFFFF, dark: 0x111316)
    static let card = Color(light: 0xF5F6F8, dark: 0x1B1D21)
    /// Botões quadrados e superfícies "elevadas" (branco puro no claro).
    static let raised = Color(light: 0xFFFFFF, dark: 0x2A2D33)
    static let hairline = Color(light: 0xE4E6EA, dark: 0x383B42)
    /// Círculos e pílulas em repouso.
    static let well = Color(light: 0xECEDF0, dark: 0x24272D)
    static let headerButton = Color(light: 0xFFFFFF, dark: 0x262A31, lightAlpha: 0.6)
    static let ink = Color(light: 0x111214, dark: 0xF3F4F6)
    static let inkSecondary = Color(light: 0x8B8E95, dark: 0x9A9EA6)
    static let tick = Color(light: 0xD3D6DC, dark: 0x3B3F48)
    /// Círculo preto das pílulas de status (invertido no escuro).
    static let badge = Color(light: 0x141516, dark: 0xF3F4F6)
    static let badgeIcon = Color(light: 0xFFFFFF, dark: 0x141516)
    /// Ventilação: azul forte o bastante para texto e marcações brancos aparecerem nos dois temas.
    static let fanFill = [Color(hex: 0x2E6BF0), Color(hex: 0x4C88F6), Color(hex: 0x76A6FA)]
    static let danger = Color(hex: 0xE5484D)
    /// Corpo do ar-condicionado desenhado no topo.
    static let unitTop = Color(light: 0xFFFFFF, dark: 0x30333A)
    static let unitBottom = Color(light: 0xEEF1F5, dark: 0x25282E)
    static let vent = Color(light: 0x2E333B, dark: 0x0B0C0E)
}

/// Cor de destaque e degradê por modo de operação (barra de temperatura, vento, ícones).
enum ModeStyle {
    static func tint(_ mode: String?) -> Color {
        gradient(mode)[0]
    }

    static func gradient(_ mode: String?) -> [Color] {
        switch mode?.lowercased() {
        case "hot", "heat", "heating": [Color(hex: 0xF0743E), Color(hex: 0xF7B267)]
        case "wet", "dry", "dehumidify", "dehumidification": [Color(hex: 0x1797A8), Color(hex: 0x62CFD8)]
        case "wind", "fan", "fan_only": [Color(hex: 0x23A47A), Color(hex: 0x7ED9B5)]
        case "auto", "smart": [Color(hex: 0x6A52F2), Color(hex: 0xA996FF)]
        default: [Color(hex: 0x2E6BF0), Color(hex: 0x62A0FF)]
        }
    }

    static let off = [Color(hex: 0xB7BBC4), Color(hex: 0xD3D6DC)]
}

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: alpha)
    }

    /// Cor que acompanha o modo claro/escuro do sistema.
    init(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: isDark ? darkAlpha : lightAlpha)
        })
    }
}

// MARK: - Interação

/// Encolhe um pouco ao pressionar: a interface "ouve" o clique no mesmo instante.
/// Soltar é rápido; nada de quique.
struct PressableStyle: ButtonStyle {
    var scale: CGFloat = 0.96

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(.easeOut(duration: configuration.isPressed ? 0.1 : 0.16), value: configuration.isPressed)
    }
}

/// Toque leve no trackpad (Force Touch) ao passar por cada valor — junto com a mudança na tela.
@MainActor
enum Haptics {
    static func tick() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
}

func formatted(_ t: Double) -> String {
    t.rounded() == t ? String(Int(t)) : String(format: "%.1f", t).replacingOccurrences(of: ".", with: ",")
}

// MARK: - Layout

/// Coloca os itens lado a lado e quebra a linha quando não cabem.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var alignment: HorizontalAlignment = .leading

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = alignment == .center ? bounds.minX + (bounds.width - row.width) / 2 : bounds.minX
            for i in row.items {
                let size = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
        }
    }

    private struct Row {
        var items: [Int] = []
        var y: CGFloat = 0
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for i in subviews.indices {
            let size = subviews[i].sizeThatFits(.unspecified)
            var row = rows[rows.count - 1]
            if !row.items.isEmpty, row.width + spacing + size.width > width {
                rows.append(Row(y: row.y + row.height + spacing))
                row = rows[rows.count - 1]
            }
            row.width += (row.items.isEmpty ? 0 : spacing) + size.width
            row.height = max(row.height, size.height)
            row.items.append(i)
            rows[rows.count - 1] = row
        }
        return rows
    }
}

// MARK: - Peças usadas pela câmera (desligada por enquanto)

struct CardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

extension View {
    func card() -> some View { modifier(CardBackground()) }
}

struct StatusDot: View {
    enum Kind { case online, connecting, offline, idle }
    var kind: Kind

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
    }

    private var color: Color {
        switch kind {
        case .online: .green
        case .connecting: .yellow
        case .offline: .red
        case .idle: .secondary
        }
    }
}

struct SetupPrompt: View {
    var symbol: String
    var title: String
    var message: String
    var action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 20))
                .foregroundStyle(Palette.inkSecondary)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(message).font(.caption).foregroundStyle(Palette.inkSecondary)
            }
            Spacer()
            Button("Configurar", action: action)
                .controlSize(.small)
        }
        .card()
    }
}
