import CasaCore
import CoreMedia
import Foundation
import Observation

/// Configuração da câmera + movimento (PTZ via ONVIF).
@MainActor
@Observable
final class CameraController {
    private(set) var settings: CameraSettings
    private(set) var ptzAvailable: Bool?
    var ptzError: String?

    @ObservationIgnored private var onvif: ONVIFClient?

    init() {
        settings = SettingsStore.loadCamera()
        rebuildONVIF()
    }

    var isConfigured: Bool { settings.isConfigured }

    var credentials: RTSPClient.Credentials {
        .init(user: settings.user, password: SettingsStore.cameraPassword)
    }

    func update(_ new: CameraSettings, password: String) {
        settings = new
        SettingsStore.saveCamera(new)
        SettingsStore.cameraPassword = password
        rebuildONVIF()
    }

    private func rebuildONVIF() {
        ptzAvailable = nil
        guard settings.isConfigured, settings.ptzEnabled else {
            onvif = nil
            return
        }
        let client = ONVIFClient(host: settings.host, port: settings.onvifPort, user: settings.user,
                                 password: SettingsStore.cameraPassword)
        onvif = client
        Task {
            do {
                try await client.prepare()
                if onvif === client { ptzAvailable = true }
            } catch {
                if onvif === client { ptzAvailable = false }
            }
        }
    }

    func move(_ direction: ONVIFClient.Direction) {
        guard let onvif else { return }
        Task {
            do {
                try await onvif.nudge(direction)
                ptzError = nil
            } catch {
                ptzError = error.localizedDescription
            }
        }
    }

    func makeStream(highQuality: Bool) -> LiveStream? {
        guard isConfigured,
              let url = settings.url(stream: highQuality ? settings.windowStream : settings.popoverStream)
        else { return nil }
        return LiveStream(url: url, credentials: credentials)
    }
}

/// Uma sessão de vídeo ao vivo ligada a uma `VideoRenderSink`. Reconecta sozinha se cair.
@MainActor
@Observable
final class LiveStream {
    enum State: Equatable {
        case idle
        case connecting
        case playing
        case failed(String)
    }

    private(set) var state: State = .idle
    private(set) var aspectRatio: CGFloat = 16 / 9
    @ObservationIgnored let sink = VideoRenderSink()
    @ObservationIgnored private let url: URL
    @ObservationIgnored private let credentials: RTSPClient.Credentials
    @ObservationIgnored private var client: RTSPClient?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var wanted = false
    @ObservationIgnored private var generation = 0

    init(url: URL, credentials: RTSPClient.Credentials) {
        self.url = url
        self.credentials = credentials
        sink.onFirstFrame = { [weak self] dims in
            guard let self, dims.height > 0 else { return }
            aspectRatio = CGFloat(dims.width) / CGFloat(dims.height)
            state = .playing
        }
    }

    func start() {
        wanted = true
        guard client == nil else { return }
        connect()
    }

    func stop() {
        wanted = false
        retryTask?.cancel()
        generation += 1
        let c = client
        client = nil
        Task { await c?.stop() }
        sink.reset()
        state = .idle
    }

    private func connect() {
        generation += 1
        let gen = generation
        state = .connecting
        let sink = sink
        do {
            let c = try RTSPClient(url: url, credentials: credentials) { [weak self] event in
                switch event {
                case .accessUnit(let au):
                    sink.enqueue(au)
                case .stopped(let reason):
                    if let reason { Task { @MainActor in self?.dropped(reason, gen: gen) } }
                case .playing:
                    break
                }
            }
            client = c
            Task {
                do {
                    try await c.start()
                } catch {
                    dropped(error.localizedDescription, gen: gen)
                }
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func dropped(_ reason: String, gen: Int) {
        guard gen == generation, wanted else { return }
        client = nil
        state = .failed(reason)
        sink.rearm()
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, self.wanted, self.client == nil else { return }
            self.connect()
        }
    }
}
