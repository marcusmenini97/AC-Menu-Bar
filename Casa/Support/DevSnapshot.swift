#if DEBUG
import AppKit
import AVFoundation
import CasaShared
import CoreImage
import SwiftUI

/// Só em Debug: `CASA_DEV_SNAPSHOT=/pasta` abre o popover sozinho e salva PNGs das janelas do app
/// (e do quadro de vídeo exibido) — para revisar a interface sem permissão de gravação de tela.
@MainActor
enum DevSnapshot {
    /// `CASA_DEV_WINDOW=1`: o conteúdo do popover numa janela comum que fica aberta (para testar arrastes).
    private static var testWindow: NSWindow?

    static func openTestWindowIfRequested() {
        guard ProcessInfo.processInfo.environment["CASA_DEV_WINDOW"] != nil, testWindow == nil else { return }
        // App "normal" (com Dock) para ferramentas de automação enxergarem a janela de teste.
        NSApp.setActivationPolicy(.regular)
        let host = NSHostingView(rootView: MenuContentView().environment(AppModel.shared))
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Casa (teste com simulador)"
        w.contentView = host
        w.center()
        w.isReleasedWhenClosed = false
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
        testWindow = w
        Task {
            // Acompanha a altura do conteúdo.
            while let win = testWindow {
                try? await Task.sleep(for: .seconds(1))
                if win.contentView?.fittingSize != win.contentLayoutRect.size, let size = win.contentView?.fittingSize {
                    win.setContentSize(size)
                }
            }
        }
    }

    /// `CASA_DEV_SELFTEST=1`: muda a temperatura para 25° e registra o que a tela mostraria a cada 100 ms,
    /// para conferir que uma leitura atrasada da nuvem não faz o valor "voltar" (o piscar).
    static func runSelfTestIfRequested() {
        guard ProcessInfo.processInfo.environment["CASA_DEV_SELFTEST"] != nil else { return }
        let ac = AppModel.shared.ac
        Task {
            while ac.status != .online { try? await Task.sleep(for: .milliseconds(200)) }
            try? await Task.sleep(for: .seconds(1))
            print("antes:", ac.targetTemp.map(formatted) ?? "nil")
            ac.commitTarget(25) // como soltar a barra em 25 (o arraste em si só mostra prévia)
            var seen: [String] = []
            for _ in 0..<100 {
                let v = ac.targetTemp.map(formatted) ?? "nil"
                if seen.last != v { seen.append(v) }
                try? await Task.sleep(for: .milliseconds(100))
            }
            print("valores mostrados em 10 s:", seen.joined(separator: " → "))
            print(seen == ["25"] ? "SEM PISCAR" : "PISCOU")
            exit(0)
        }
    }

    static func runIfRequested(openWindow: @escaping (String) -> Void) {
        openTestWindowIfRequested()
        runSelfTestIfRequested()
        guard let dir = ProcessInfo.processInfo.environment["CASA_DEV_SNAPSHOT"] else { return }
        let url = URL(fileURLWithPath: dir)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        Task {
            try? await Task.sleep(for: .seconds(2))
            // O conteúdo do popover numa janela comum (clicar no item da barra exige acessibilidade).
            let host = NSHostingView(rootView: MenuContentView().environment(AppModel.shared))
            let panel = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                 styleMask: [.titled], backing: .buffered, defer: false)
            panel.contentView = host
            if let scheme = ProcessInfo.processInfo.environment["CASA_DEV_APPEARANCE"] {
                panel.appearance = NSAppearance(named: scheme == "dark" ? .darkAqua : .aqua)
            }
            panel.setFrameOrigin(NSPoint(x: 80, y: 120))
            panel.orderFrontRegardless()
            try? await Task.sleep(for: .seconds(7))
            panel.setContentSize(host.fittingSize)
            try? await Task.sleep(for: .seconds(1))
            capture(to: url, prefix: "popover")
            panel.close()
            for id in Features.camera ? ["settings", "camera"] : ["settings"] {
                openWindow(id)
                try? await Task.sleep(for: .seconds(5))
                capture(to: url, prefix: id)
            }
            print("snapshots ok")
        }
    }

    private static func capture(to dir: URL, prefix: String) {
        for (i, w) in NSApp.windows.enumerated() where w.isVisible {
            guard let view = w.contentView, view.bounds.width > 80, view.bounds.height > 80,
                  !String(describing: type(of: w)).contains("StatusBar") else { continue }
            let scale = w.backingScaleFactor
            let size = view.bounds.size
            guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let layer = view.layer else { continue }
            ctx.translateBy(x: 0, y: size.height * scale)
            ctx.scaleBy(x: scale, y: -scale)
            let isDark = w.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ctx.setFillColor(isDark ? CGColor(gray: 0.16, alpha: 1) : CGColor(gray: 0.94, alpha: 1))
            ctx.fill(CGRect(origin: .zero, size: size))
            layer.render(in: ctx)
            pasteVideoFrames(in: view, into: ctx, root: view)
            guard let img = ctx.makeImage() else { continue }
            let rep = NSBitmapImageRep(cgImage: img)
            try? rep.representation(using: .png, properties: [:])?
                .write(to: dir.appendingPathComponent("\(prefix)-\(i).png"))
        }
    }

    /// `render(in:)` não desenha o conteúdo do AVSampleBufferDisplayLayer; copia o quadro exibido por cima.
    private static func pasteVideoFrames(in view: NSView, into ctx: CGContext, root: NSView) {
        for sub in view.subviews { pasteVideoFrames(in: sub, into: ctx, root: root) }
        for layer in view.layer?.sublayers ?? [] {
            guard let video = layer as? AVSampleBufferDisplayLayer,
                  let pb = video.sampleBufferRenderer.displayedPixelBuffer() else { continue }
            let ci = CIImage(cvPixelBuffer: pb)
            guard let cg = CIContext().createCGImage(ci, from: ci.extent) else { continue }
            // O contexto está invertido (coordenadas de NSView); desinverte só para desenhar a imagem.
            let frame = view.convert(view.bounds, to: root)
            let r = AVMakeRect(aspectRatio: ci.extent.size, insideRect: frame)
            ctx.saveGState()
            ctx.translateBy(x: 0, y: r.midY * 2)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(cg, in: r)
            ctx.restoreGState()
        }
    }
}
#endif
