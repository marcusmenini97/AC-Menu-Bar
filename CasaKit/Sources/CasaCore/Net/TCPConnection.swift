import Foundation
import Network
import Synchronization

/// Embrulho async/await mínimo em cima de `NWConnection` (TCP).
final class TCPConnection: Sendable {
    let host: String
    let port: UInt16
    private let connection: NWConnection
    private let queue: DispatchQueue

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 6
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 20
        let params = NWParameters(tls: nil, tcp: tcp)
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params)
        queue = DispatchQueue(label: "casa.tcp.\(host):\(port)")
    }

    func start(timeout: TimeInterval = 6) async throws {
        let once = Once()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        once.run { cont.resume() }
                    case .failed(let error), .waiting(let error):
                        once.run { cont.resume(throwing: error) }
                    case .cancelled:
                        once.run { cont.resume(throwing: CancellationError()) }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    once.run { cont.resume(throwing: TCPError.timeout) }
                }
            }
        } onCancel: {
            connection.cancel()
        }
        // Depois de pronto, só nos interessa saber se caiu.
        connection.stateUpdateHandler = nil
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    /// Recebe o que estiver disponível (até 64 KB). Lança erro quando a conexão fecha.
    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let error {
                    cont.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    cont.resume(returning: data)
                } else if isComplete {
                    cont.resume(throwing: TCPError.closed)
                } else {
                    cont.resume(returning: Data())
                }
            }
        }
    }

    func cancel() {
        connection.cancel()
    }
}

enum TCPError: LocalizedError {
    case timeout
    case closed

    var errorDescription: String? {
        switch self {
        case .timeout: "Tempo esgotado ao conectar."
        case .closed: "Conexão fechada pelo aparelho."
        }
    }
}

/// Garante que um bloco rode uma única vez (para continuations disparadas por vários callbacks).
final class Once: Sendable {
    private let done = Mutex(false)

    func run(_ body: () -> Void) {
        let first = done.withLock { d -> Bool in
            if d { return false }
            d = true
            return true
        }
        if first { body() }
    }
}

/// Executa `body` com limite de tempo.
func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw TuyaError.timeout
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
