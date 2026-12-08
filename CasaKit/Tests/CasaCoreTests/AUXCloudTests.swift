import CasaShared
import Foundation
import Testing
@testable import CasaCore

/// Nuvem AUX (Elgin Air / AC Freedom).
struct AUXCloudTests {
    /// Vetor gerado com a lógica de login do `ha-aux-cloud` (Python) e timestamp fixo.
    @Test func loginRequestMatchesReference() throws {
        let (body, token, _) = try AUXCloudClient.loginRequest(user: "casa@example.com", password: "segredo",
                                                               tenant: .acFreedom, timestamp: "1791818636.123456")
        #expect(token == "83e4b3fb15f19ff87c1f17f7fa4136a0")
        #expect(body.hexString == "61888fb9262a792b0331964e72e059378397ba249ce0f6ac325f47573b84bb50b1fb3843c2c900ac396ac00693194426d4dfc775a0ac6182256709873c9152d49dac99b0a7af708d5258f1aa7b710ba8dc6dc76283d020e352c2410a93fbad2dcfbed4925017829a5100f0d722044d2646ab1ac774a0f31795e7d9f73b659bb77bc6df0e00b45f3170a87ba5122ed50df8248dc494bf15f0ad501b753145ade09810215013a5cb8084d2f02d5e67bf0c")
    }

    @Test func mapsAUXValuesBothWays() {
        let raw: [String: JSONValue] = ["pwr": .int(1), "temp": .int(235), "ac_mode": .int(1), "ac_mark": .int(4),
                                        "ac_vdir": .int(0), "err_flag": .int(0)]
        let n = AUXMapping.normalize(raw)
        #expect(n["pwr"] == .bool(true))
        #expect(n["ac_mode"] == .string("hot"))
        #expect(n["ac_mark"] == .string("turbo"))
        #expect(n["ac_vdir"] == .bool(false))
        #expect(n["temp"] == .int(235))
        #expect(AUXMapping.denormalize(n) == raw)

        let p = ACProfile.aux(available: n.keys)
        #expect(p.targetTemp?.value(in: n) == 23.5)
        #expect(p.targetTemp?.raw(24) == .int(240))
        #expect(p.toggles.map(\.dp) == ["ac_vdir"])
    }

    @Test func parsesControlResponseAndErrors() {
        let data = JSONValue.string(#"{"params":["pwr","temp"],"vals":[[{"val":1,"idx":1}],[{"val":250,"idx":1}]]}"#)
        #expect(AUXCloudClient.parseStdData(data) == ["pwr": .int(1), "temp": .int(250)])
        #expect(AUXCloudClient.errorCode(.object(["status": .int(0)])) == nil)
        #expect(AUXCloudClient.errorCode(.object(["status": .int(-30129)])) == -30129)
        #expect(AUXCloudClient.errorCode(.object(["event": .object(["payload": .object(["status": .int(-3)])])])) == -3)
        #expect(AUXError.from(code: -1006) == .badCredentials(-1006))
        #expect(AUXCloudClient.percentEncode("a+b/c=") == "a%2Bb%2Fc%3D")
    }
}

/// Ponta a ponta contra `Tools/mock_aux_cloud.py` (precisa de CASA_MOCK_PYTHON com `cryptography`).
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CASA_MOCK_PYTHON"] != nil))
struct AUXMockCloudTests {
    func withMock(port: Int, args: [String] = [], _ body: (URL) async throws -> Void) async throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CASA_MOCK_PYTHON"]!)
        p.arguments = ["-I", TuyaMockDeviceTests.toolsDir.appendingPathComponent("mock_aux_cloud.py").path,
                       "--port", String(port)] + args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        defer { p.terminate() }
        try await Task.sleep(for: .milliseconds(900))
        try await body(URL(string: "http://127.0.0.1:\(port)")!)
    }

    @Test func loginListReadAndWrite() async throws {
        try await withMock(port: 28080) { url in
            let client = AUXCloudClient(region: .usa, baseURL: url)
            try await client.login(user: "casa@example.com", password: "segredo")
            let devices = try await client.devices()
            #expect(devices.map(\.name) == ["Ar da sala"])
            let dev = try #require(devices.first)
            #expect(try await client.onlineState(devices)[dev.endpointId] == true)

            let ac = AUXAirConditioner(client: client, endpointId: dev.endpointId, user: "casa@example.com",
                                       password: "segredo")
            let v = try await ac.status()
            #expect(v["pwr"] == .bool(false))
            #expect(v["temp"] == .int(240))
            #expect(v["ac_mode"] == .string("cold"))
            // A temperatura ambiente vem da consulta especial de `mode`, não da geral.
            #expect(try await client.getParams(dev)["envtemp"] == nil)
            #expect(v["envtemp"] == .int(268))
            #expect(ACProfile.aux(available: v.keys).currentTemp?.value(in: v) == 26.8)

            try await ac.set(["pwr": .bool(true), "temp": .int(220), "ac_mode": .string("hot")])
            let raw = try await client.getParams(dev)
            #expect(raw["pwr"] == .int(1))
            #expect(raw["temp"] == .int(220))
            #expect(raw["ac_mode"] == .int(1))
            await ac.disconnect()
        }
    }

    @Test func wrongPasswordIsReported() async throws {
        try await withMock(port: 28081) { url in
            let client = AUXCloudClient(region: .usa, baseURL: url)
            await #expect(throws: AUXError.badCredentials(-1006)) {
                try await client.login(user: "casa@example.com", password: "errada")
            }
        }
    }

    @Test func expiredSessionLogsInAgain() async throws {
        // O mock derruba a sessão a cada 2ª requisição: o cliente tem que entrar de novo sozinho e repetir.
        try await withMock(port: 28082, args: ["--expire-after", "1"]) { url in
            let client = AUXCloudClient(region: .usa, baseURL: url)
            try await client.login(user: "casa@example.com", password: "segredo")
            let dev = try #require(try await client.devices().first)
            let raw = try await client.getParams(dev)
            #expect(raw["temp"] == .int(240))
        }
    }
}
