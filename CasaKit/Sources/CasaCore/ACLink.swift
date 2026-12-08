import CasaShared
import Foundation

public enum ACLinkState: Sendable, Equatable {
    case disconnected
    case connecting
    case connected
    case failed(String)
}

public enum ACLinkEvent: Sendable {
    case state(ACLinkState)
    /// Valores que mudaram (atualização parcial).
    case dps([String: JSONValue])
}

/// Ligação com um ar-condicionado, seja local (Tuya) ou pela nuvem (AUX / Elgin Air).
/// Os valores são um dicionário chave → valor; o `ACProfile` diz qual chave é o quê.
public protocol ACLink: Actor {
    nonisolated var events: AsyncStream<ACLinkEvent> { get }
    /// Lê todos os valores atuais.
    func status() async throws -> [String: JSONValue]
    /// Envia novos valores.
    func set(_ values: [String: JSONValue]) async throws
    func disconnect() async
}
