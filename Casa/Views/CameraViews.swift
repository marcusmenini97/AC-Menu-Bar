import AppKit
import CasaCore
import SwiftUI

/// Cartão da câmera no popover (stream leve).
struct CameraPanel: View {
    let camera: CameraController
    var openSettings: () -> Void
    var openWindow: () -> Void
    @State private var stream: LiveStream?

    var body: some View {
        if !camera.isConfigured {
            SetupPrompt(symbol: "video", title: "Câmera",
                        message: "Informe o IP e a conta da câmera Tapo.", action: openSettings)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    StatusDot(kind: stream.map(dotKind) ?? .idle)
                    Text(camera.settings.name).font(.subheadline.weight(.semibold))
                    Spacer()
                    Button(action: openWindow) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Abrir em janela")
                }
                if let stream {
                    CameraSurface(stream: stream, camera: camera, cornerRadius: 10, compact: true)
                        .onTapGesture(count: 2, perform: openWindow)
                }
            }
            .card()
            .task(id: camera.settings) {
                stream?.stop()
                stream = camera.makeStream(highQuality: false)
            }
        }
    }

    private func dotKind(_ s: LiveStream) -> StatusDot.Kind {
        switch s.state {
        case .playing: .online
        case .connecting: .connecting
        case .failed: .offline
        case .idle: .idle
        }
    }
}

/// Janela grande da câmera (stream em alta qualidade).
struct CameraWindowView: View {
    @Environment(AppModel.self) private var model
    @State private var stream: LiveStream?

    var body: some View {
        Group {
            if let stream {
                CameraSurface(stream: stream, camera: model.camera, cornerRadius: 0, compact: false)
            } else {
                ContentUnavailableView("Câmera não configurada", systemImage: "video.slash",
                                       description: Text("Configure a câmera nos Ajustes do Casa."))
            }
        }
        .frame(minWidth: 480, minHeight: 270)
        .background(.black)
        .navigationTitle(model.camera.settings.name)
        .task(id: model.camera.settings) {
            stream?.stop()
            stream = model.camera.makeStream(highQuality: true)
        }
        .onDisappear {
            stream?.stop()
        }
    }
}

/// Vídeo + sobreposições (carregando, erro, setas de PTZ).
struct CameraSurface: View {
    let stream: LiveStream
    let camera: CameraController
    var cornerRadius: CGFloat
    var compact: Bool
    @State private var hovering = false

    var body: some View {
        ZStack {
            LiveVideoView(stream: stream)
            overlay
            if camera.ptzAvailable == true, hovering || !compact {
                PTZPad(compact: compact) { camera.move($0) }
                    .transition(.opacity)
            }
        }
        .aspectRatio(stream.aspectRatio, contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hovering = h } }
    }

    @ViewBuilder private var overlay: some View {
        switch stream.state {
        case .connecting, .idle:
            ProgressView().controlSize(.small).tint(.white)
        case .failed(let reason):
            VStack(spacing: 6) {
                Image(systemName: "video.slash.fill").font(.title3)
                Text(reason)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                Text("Tentando de novo…").font(.caption2).opacity(0.7)
            }
            .foregroundStyle(.white)
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black.opacity(0.55))
        case .playing:
            EmptyView()
        }
    }
}

/// Setas para mover a câmera (ONVIF RelativeMove).
struct PTZPad: View {
    var compact: Bool
    var move: (ONVIFClient.Direction) -> Void

    var body: some View {
        let size: CGFloat = compact ? 26 : 38
        ZStack {
            arrow("chevron.up", .up, size).frame(maxHeight: .infinity, alignment: .top)
            arrow("chevron.down", .down, size).frame(maxHeight: .infinity, alignment: .bottom)
            arrow("chevron.left", .left, size).frame(maxWidth: .infinity, alignment: .leading)
            arrow("chevron.right", .right, size).frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(compact ? 6 : 14)
    }

    private func arrow(_ symbol: String, _ dir: ONVIFClient.Direction, _ size: CGFloat) -> some View {
        Button { move(dir) } label: {
            Image(systemName: symbol)
                .font(.system(size: size * 0.45, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(.black.opacity(0.45), in: Circle())
        }
        .buttonStyle(PressableStyle())
        .buttonRepeatBehavior(.enabled)
    }
}

// MARK: - Vídeo (AVSampleBufferDisplayLayer)

/// Hospeda a camada de vídeo e liga/desliga o stream conforme a janela fica visível,
/// para não gastar rede com o popover fechado.
struct LiveVideoView: NSViewRepresentable {
    let stream: LiveStream

    func makeNSView(context: Context) -> VideoHostView {
        let v = VideoHostView(layer: stream.sink.layer)
        let coordinator = context.coordinator
        v.onVisibilityChange = { [weak stream] visible in
            guard let stream else { return }
            coordinator.visibilityChanged(visible, stream: stream)
        }
        return v
    }

    func updateNSView(_ nsView: VideoHostView, context: Context) {}

    static func dismantleNSView(_ nsView: VideoHostView, coordinator: Coordinator) {
        coordinator.stopTask?.cancel()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        var stopTask: Task<Void, Never>?

        func visibilityChanged(_ visible: Bool, stream: LiveStream) {
            stopTask?.cancel()
            if visible {
                stream.start()
            } else {
                // Pequena folga: reabrir o popover logo em seguida não reconecta.
                stopTask = Task { [weak stream] in
                    try? await Task.sleep(for: .seconds(15))
                    guard !Task.isCancelled else { return }
                    stream?.stop()
                }
            }
        }
    }
}

final class VideoHostView: NSView {
    private let videoLayer: CALayer
    var onVisibilityChange: ((Bool) -> Void)?
    private var lastVisible: Bool?

    init(layer videoLayer: CALayer) {
        self.videoLayer = videoLayer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(videoLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window else {
            report(false)
            return
        }
        NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose),
                                               name: NSWindow.willCloseNotification, object: window)
        report(isOnScreen)
    }

    @objc private func occlusionChanged() { report(isOnScreen) }
    @objc private func windowWillClose() { report(false) }

    private var isOnScreen: Bool {
        guard let window else { return false }
        #if DEBUG
        if ProcessInfo.processInfo.environment["CASA_DEV_SNAPSHOT"] != nil { return true }
        #endif
        return window.occlusionState.contains(.visible) && window.isVisible
    }

    private func report(_ visible: Bool) {
        guard visible != lastVisible else { return }
        lastVisible = visible
        onVisibilityChange?(visible)
    }
}
