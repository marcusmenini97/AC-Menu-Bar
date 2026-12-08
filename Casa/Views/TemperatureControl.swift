import SwiftUI

/// Temperatura: "− 23° +" compacto em cima e, embaixo, a barra com preenchimento e marcações
/// (clicar ou arrastar ajusta). As referências 16° e 32° ficam pequenas, fora da barra, nos cantos.
struct TemperatureControl: View {
    var value: Double?
    var range: ClosedRange<Double>
    var step: Double
    var colors: [Color]
    var isOn: Bool
    var enabled: Bool
    /// Chamado uma vez, ao soltar a barra, com o valor escolhido.
    var onCommit: (Double) -> Void
    var onStep: (Int) -> Void

    @State private var dragging = false
    /// Valor mostrado enquanto arrasta (ainda não enviado ao aparelho).
    @State private var preview: Double?

    private var shown: Double? { preview ?? value }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 18) {
                StepButton(symbol: "minus", help: "Diminuir 1°") { onStep(-1) }
                HStack(alignment: .top, spacing: 1) {
                    Text(shown.map(formatted) ?? "--")
                        .font(.system(size: 44, weight: .semibold))
                        .tracking(-1.5)
                        .monospacedDigit()
                        // Arrastando, o número troca na hora (a animação de dígitos piscaria a cada grau).
                        .contentTransition(dragging ? .identity : .numericText(value: shown ?? 0))
                    Text("°")
                        .font(.system(size: 24, weight: .semibold))
                        .padding(.top, 5)
                }
                .frame(minWidth: 74) // os botões não "pulam" quando o número muda de largura
                .foregroundStyle(isOn ? Palette.ink : Palette.inkSecondary)
                .animation(dragging ? nil : .snappy(duration: 0.2), value: shown)
                StepButton(symbol: "plus", help: "Aumentar 1°") { onStep(1) }
            }
            VStack(spacing: 4) {
                TemperatureBar(value: value, range: range, step: step, colors: colors, enabled: enabled,
                               dragging: $dragging, preview: $preview, onCommit: onCommit)
                HStack {
                    Text("\(Int(range.lowerBound))°")
                    Spacer()
                    Text("\(Int(range.upperBound))°")
                }
                .font(.system(size: 10, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Palette.inkSecondary)
                .padding(.horizontal, 4)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Palette.hairline))
    }
}

/// Barra com preenchimento na cor do modo, uma marca por grau e uma alça no fim do preenchimento.
///
/// - A alça fica exatamente sob o cursor (a posição e o valor usam a mesma conta).
/// - Pegar a alça move a partir de onde ela estava, sem pular; clicar em outro ponto vai direto para lá.
/// - Arrastando, o preenchimento segue o cursor de forma contínua; ao soltar, encaixa no grau.
/// - Arrastar só mostra uma prévia; o valor vai para o aparelho uma vez, ao soltar.
/// - O trackpad dá um toque a cada grau.
struct TemperatureBar: View {
    var value: Double?
    var range: ClosedRange<Double>
    var step: Double
    var colors: [Color]
    var enabled: Bool
    @Binding var dragging: Bool
    @Binding var preview: Double?
    var onCommit: (Double) -> Void

    /// Posição contínua durante o arraste (0…1). Nil = mostra o valor encaixado.
    @State private var dragFraction: CGFloat?
    /// Quando o arraste começou em cima da alça: fração e x iniciais (movimento relativo).
    @State private var grabStart: CGPoint?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let height: CGFloat = 40
    /// Distância da alça até o fim do preenchimento.
    private let gripInset: CGFloat = 9
    private let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

    private var valueFraction: CGFloat {
        let v = value ?? range.lowerBound
        return CGFloat(min(1, max(0, (v - range.lowerBound) / (range.upperBound - range.lowerBound))))
    }

    /// Faixa por onde o centro da alça anda.
    private func gripRange(_ width: CGFloat) -> ClosedRange<CGFloat> {
        (height - gripInset)...(width - gripInset)
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let r = gripRange(w)
            let f = dragFraction ?? valueFraction
            let gripX = r.lowerBound + (r.upperBound - r.lowerBound) * f
            let fill = gripX + gripInset
            ZStack(alignment: .leading) {
                shape.fill(Palette.well)
                shape
                    .fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
                    .frame(width: fill)
                ticks(width: w, fill: fill)
                Image(systemName: "thermometer.medium")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: height)
                // Alça: mostra que dá para arrastar e fica embaixo do cursor.
                Capsule()
                    .fill(.white.opacity(0.95))
                    .frame(width: dragging ? 4 : 3, height: dragging ? 22 : 16)
                    .shadow(color: .black.opacity(0.15), radius: 1)
                    .offset(x: gripX - (dragging ? 2 : 1.5))
                    .opacity(f > 0.02 ? 1 : 0)
            }
            .animation(dragFraction != nil || reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 1),
                       value: f)
            .animation(.easeOut(duration: 0.12), value: dragging)
            .animation(.easeOut(duration: 0.2), value: colors)
            .clipShape(shape)
            .contentShape(shape)
            .gesture(drag(range: r))
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityLabel("Temperatura")
        .accessibilityValue(value.map { "\(formatted($0)) graus" } ?? "")
        .accessibilityAdjustableAction { dir in
            guard let v = value else { return }
            onCommit(min(range.upperBound, max(range.lowerBound, dir == .increment ? v + step : v - step)))
        }
    }

    private func drag(range r: ClosedRange<CGFloat>) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { g in
                guard enabled else { return }
                let span = max(1, r.upperBound - r.lowerBound)
                if !dragging {
                    dragging = true
                    let gripX = r.lowerBound + span * valueFraction
                    // Pegou a alça (com folga de 14 pt): move relativo, sem pular.
                    grabStart = abs(g.startLocation.x - gripX) <= 14
                        ? CGPoint(x: valueFraction, y: g.startLocation.x) : nil
                }
                let raw: CGFloat = if let grabStart {
                    grabStart.x + (g.location.x - grabStart.y) / span
                } else {
                    (g.location.x - r.lowerBound) / span
                }
                let f = min(1, max(0, raw))
                dragFraction = f
                // Só prévia: nada vai para o aparelho enquanto arrasta.
                let v = snapped(f)
                if v != (preview ?? value) {
                    Haptics.tick()
                    preview = v
                }
            }
            .onEnded { _ in
                // Soltou: um comando só, com o valor escolhido.
                if let p = preview, p != value { onCommit(p) }
                preview = nil
                grabStart = nil
                dragFraction = nil // o preenchimento encaixa no grau com uma mola curta
                dragging = false
            }
    }

    private func snapped(_ f: CGFloat) -> Double {
        let raw = range.lowerBound + Double(f) * (range.upperBound - range.lowerBound)
        return min(range.upperBound, max(range.lowerBound, (raw / step).rounded() * step))
    }

    /// Uma marca por grau, alinhada com as posições da alça; as de 4 em 4 são mais altas.
    private func ticks(width: CGFloat, fill: CGFloat) -> some View {
        Canvas { ctx, size in
            let count = Int((range.upperBound - range.lowerBound).rounded())
            let r = gripRange(width)
            guard count > 0 else { return }
            for i in 1..<count {
                let x = r.lowerBound + (r.upperBound - r.lowerBound) * CGFloat(i) / CGFloat(count)
                let h: CGFloat = i % 4 == 0 ? 14 : 8
                var p = Path()
                p.move(to: CGPoint(x: x, y: size.height / 2 - h / 2))
                p.addLine(to: CGPoint(x: x, y: size.height / 2 + h / 2))
                let onFill = x < fill - gripInset - 4
                ctx.stroke(p, with: .color(onFill ? .white.opacity(0.5) : Palette.tick),
                           style: StrokeStyle(lineWidth: 1, lineCap: .round))
            }
        }
        .allowsHitTesting(false)
    }
}
