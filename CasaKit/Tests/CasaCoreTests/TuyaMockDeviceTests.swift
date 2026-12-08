import CasaShared
import Foundation
import Testing
@testable import CasaCore

/// Teste ponta a ponta contra `Tools/mock_tuya_device.py` (que usa o próprio tinytuya).
/// Só roda se a variável CASA_MOCK_PYTHON apontar para um Python com tinytuya instalado.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CASA_MOCK_PYTHON"] != nil))
struct TuyaMockDeviceTests {
    static let toolsDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Tools")

    func withMock(version: TuyaVersion, port: UInt16, _ body: (TuyaDevice) async throws -> Void) async throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CASA_MOCK_PYTHON"]!)
        p.arguments = ["-I", Self.toolsDir.appendingPathComponent("mock_tuya_device.py").path,
                       "--version", version.rawValue, "--port", String(port)]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        defer { p.terminate() }
        try await Task.sleep(for: .milliseconds(900))
        let dev = TuyaDevice(config: .init(id: "eb0123456789abcdefgh", localKey: "0123456789abcdef",
                                           host: "127.0.0.1", version: version, port: port))
        try await body(dev)
        await dev.disconnect()
    }

    @Test(arguments: [(TuyaVersion.v33, UInt16(26633)), (.v34, 26634), (.v35, 26635)])
    func statusSetAndPush(version: TuyaVersion, port: UInt16) async throws {
        try await withMock(version: version, port: port) { dev in
            let dps = try await dev.status()
            #expect(dps["1"] == .bool(false))
            #expect(dps["2"] == .int(23))
            #expect(dps["4"] == .string("cold"))

            // O mock responde ao comando com um ACK vazio e depois um push (cmd 8): esse push
            // tem que chegar como evento.
            let pushed = Task {
                for await e in dev.events {
                    if case .dps(let d) = e, d["2"] == .int(19) { return true }
                }
                return false
            }
            try await dev.set(["1": .bool(true), "2": .int(19)])
            let s = try await dev.status()
            #expect(s["1"] == .bool(true))
            #expect(s["2"] == .int(19))
            #expect(await pushed.value)
        }
    }

    @Test func wrongKeyIsReported() async throws {
        try await withMock(version: .v34, port: 26644) { _ in
            let bad = TuyaDevice(config: .init(id: "eb0123456789abcdefgh", localKey: "XXXXXXXXXXXXXXXX",
                                               host: "127.0.0.1", version: .v34, port: 26644))
            await #expect(throws: TuyaError.self) { try await bad.status() }
        }
    }
}
