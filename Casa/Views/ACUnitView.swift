import SwiftUI

/// O ar-condicionado desenhado no topo do popover. Ligado, a saída abre e sai um vento animado
/// na cor do modo (azul no frio, laranja no quente…), mais rápido conforme a ventilação.
struct ACUnitView: View {
    var running: Bool
    var mode: String?
    var fan: String?

    private let unitSize = CGSize(width: 236, height: 56)
    private var tint: Color { ModeStyle.tint(mode) }

    var body: some View {
        VStack(spacing: 0) {
            unit
            Airflow(running: running, tint: tint, speed: speed, ventWidth: unitSize.width - 44)
                .frame(height: 38)
                .opacity(running ? 1 : 0)
                .animation(.easeOut(duration: running ? 0.45 : 0.25), value: running)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement()
        .accessibilityLabel(running ? "Ar-condicionado ligado" : "Ar-condicionado desligado")
    }

    private var unit: some View {
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(LinearGradient(colors: [Palette.unitTop, Palette.unitBottom], startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Palette.hairline))
                .shadow(color: .black.opacity(0.08), radius: 14, y: 6)

            // Luz de status no canto, como no aparelho de verdade.
            Circle()
                .fill(running ? tint : Palette.tick)
                .frame(width: 6, height: 6)
                .shadow(color: running ? tint.opacity(0.9) : .clear, radius: 4)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.top, 13)
                .padding(.trailing, 18)

            // Saída de ar: abre quando liga.
            Capsule()
                .fill(Palette.vent.opacity(running ? 0.85 : 0.35))
                .frame(width: unitSize.width - 44, height: running ? 7 : 3)
                .padding(.bottom, 9)
        }
        .frame(width: unitSize.width, height: unitSize.height)
        .animation(.spring(response: 0.45, dampingFraction: 1), value: running)
        .animation(.easeOut(duration: 0.2), value: mode)
    }

    private var speed: Double {
        switch fan {
        case "low", "level_1", "1": 0.7
        case "high", "level_3", "3": 1.35
        case "turbo", "strong": 1.8
        case "mute", "quiet": 0.5
        default: 1.0 // auto, média
        }
    }
}

/// Fios de vento saindo da saída de ar, abrindo um pouco para os lados e sumindo ao descer.
/// Com "reduzir movimento", fica parado (ainda mostra que está ligado).
struct Airflow: View {
    var running: Bool
    var tint: Color
    var speed: Double
    var ventWidth: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !running || reduceMotion)) { timeline in
            let t = reduceMotion ? 0.35 : timeline.date.timeIntervalSinceReferenceDate
            Canvas { ctx, size in
                let streams = 7
                let x0 = (size.width - ventWidth) / 2
                for i in 0..<streams {
                    let u = (Double(i) + 0.5) / Double(streams) // 0…1 ao longo da saída
                    let baseX = x0 + ventWidth * CGFloat(u)
                    let spread = CGFloat(u - 0.5) * 40           // abre para os lados ao descer
                    for k in 0..<3 {
                        var phase = (t * speed * 0.6 + Double(k) / 3 + Double(i) * 0.137)
                            .truncatingRemainder(dividingBy: 1)
                        if phase < 0 { phase += 1 }
                        let y = CGFloat(phase) * (size.height - 12)
                        let alpha = sin(phase * .pi) * 0.6       // aparece e some
                        let sway = CGFloat(sin(t * 2.2 + Double(i) * 1.3)) * 2.5
                        let x = baseX + CGFloat(phase) * spread + sway
                        var p = Path()
                        p.move(to: CGPoint(x: x, y: y))
                        p.addQuadCurve(to: CGPoint(x: x + spread * 0.1, y: y + 12),
                                       control: CGPoint(x: x + 4, y: y + 6))
                        ctx.stroke(p, with: .color(tint.opacity(alpha)),
                                   style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    }
                }
            }
        }
        .background {
            // Névoa suave do ar saindo (degradê, sem desfoque: mais leve de desenhar).
            EllipticalGradient(colors: [tint.opacity(0.16), tint.opacity(0)], center: .top)
                .frame(width: ventWidth + 40, height: 38)
        }
        .allowsHitTesting(false)
    }
}
