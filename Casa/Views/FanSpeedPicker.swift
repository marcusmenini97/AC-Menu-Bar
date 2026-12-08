import CasaCore
import SwiftUI

/// Velocidade da ventilação em botões de clicar (Auto, Baixa, Média, Alta, Turbo).
/// O destaque azul desliza até o botão escolhido.
struct FanSpeedPicker: View {
    var values: [String]
    var selected: String?
    var running: Bool
    var onSelect: (String) -> Void

    @Namespace private var highlight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            FanIcon(running: running, speed: selected)
                .frame(width: 32)
            ForEach(values, id: \.self) { v in
                let isSelected = v == selected
                Button {
                    onSelect(v)
                } label: {
                    Text(ACLabels.fan(v))
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(Palette.ink.opacity(0.7)))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(LinearGradient(colors: running ? Palette.fanFill : ModeStyle.off,
                                                         startPoint: .leading, endPoint: .trailing))
                                    .matchedGeometryEffect(id: "selected", in: highlight)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle(scale: 0.95))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(4)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.3, dampingFraction: 1), value: selected)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Ventilação")
    }
}

/// Ventilador que gira conforme a velocidade enquanto o ar está ligado (parado com "reduzir movimento").
struct FanIcon: View {
    var running: Bool
    var speed: String?

    @State private var spinner = Spinner()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !running || reduceMotion)) { ctx in
            Image(systemName: "fan")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(running ? Palette.fanFill[0] : Palette.inkSecondary)
                .rotationEffect(.degrees(spinner.angle(at: ctx.date, speed: running ? degreesPerSecond : 0)))
        }
        .frame(width: 22, height: 22)
        .help("Ventilação")
    }

    private var degreesPerSecond: Double {
        switch speed {
        case "low", "level_1", "1": 140
        case "mid", "middle", "medium", "level_2", "2": 240
        case "high", "level_3", "3": 360
        case "turbo", "strong": 520
        default: 180 // auto
        }
    }
}

/// Acumula o ângulo para a rotação continuar suave quando a velocidade muda (sem pular).
final class Spinner {
    private var angle: Double = 0
    private var last: Date?

    func angle(at date: Date, speed: Double) -> Double {
        if let last { angle = (angle + date.timeIntervalSince(last) * speed).truncatingRemainder(dividingBy: 360) }
        last = date
        return angle
    }
}
