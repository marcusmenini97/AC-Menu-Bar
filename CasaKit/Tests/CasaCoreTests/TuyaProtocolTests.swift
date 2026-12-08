import CasaShared
import Foundation
import Testing
@testable import CasaCore

/// Vetores gerados com o tinytuya 1.20 (implementação de referência em Python).
/// Ver `Tools/mock_tuya_device.py` para o aparelho simulado usado no teste ponta a ponta.
struct TuyaProtocolTests {
    let key = Data("0123456789abcdef".utf8)
    let json = Data(#"{"devId":"abc","dps":{"1":true}}"#.utf8)

    @Test func crc32MatchesZlib() {
        #expect(TuyaCrypto.crc32(Data("hello tuya".utf8)) == 3_058_755_574)
    }

    @Test func encodesV33ControlLikeTinytuya() throws {
        var c = TuyaCipherState(version: .v33, localKey: key)
        c.seq = 1
        let frame = try c.encode(cmd: TuyaCommand.control, payload: json)
        #expect(frame.hexString == "000055aa000000010000000700000047332e3300000000000000000000000023d681a3c46b76acf440f1db5dc5f259558c36737d92d3b6f3d759a7a8cab141377222e061a924c591cd9c27ea163ed4837dbb3e0000aa55")
    }

    @Test func encodesV34ControlLikeTinytuya() throws {
        var c = TuyaCipherState(version: .v34, localKey: key)
        c.seq = 2
        let frame = try c.encode(cmd: TuyaCommand.controlNew, payload: json)
        #expect(frame.hexString == "000055aa000000020000000d000000544490b05d74be9368c24a038cbaeded8eb8f31310fde5eabc54e55c317e2998c95c91b94d45d4e66e522e93cf8c4ab1fea30651b9875952415f0448712784a2f53439a93c082eedcd7aba40c5f7a46dc50000aa55")
    }

    @Test func encodesV35ControlLikeTinytuya() throws {
        var c = TuyaCipherState(version: .v35, localKey: key)
        c.seq = 3
        let frame = try c.encode(cmd: TuyaCommand.controlNew, payload: json, iv: Data("0123456789ab".utf8))
        #expect(frame.hexString == "000066990000000000030000000d0000004b303132333435363738396162516c38fb2e602d89030377e484daa388b4ec131e23df673946fe131355bef9ea8b8a8c3df8aeb8fa3a5ebad5b40ce94718d4ef25b474e4c56666906f680a3100009966")
    }

    @Test func derivesSessionKeys() throws {
        let ln = Data(0..<16)
        let rn = Data(100..<116)
        #expect(try TuyaCipherState.sessionKey(version: .v34, localKey: key, localNonce: ln, remoteNonce: rn).hexString
            == "66c0d72e3ec70800f70b18898e76c684")
        #expect(try TuyaCipherState.sessionKey(version: .v35, localKey: key, localNonce: ln, remoteNonce: rn).hexString
            == "995ba0797218575a8c42637ebce7cc51")
    }

    @Test func parsesDiscoveryBroadcasts() throws {
        let v33 = try #require(Data(hex: "000055aa00000000000000130000009c000000002a9f8305368a6a303dfe78a9cb5fc152ff6fa73c053670927194cbf5095a574a8f4af314c56146e79ce965e26a5130517662b919ca2bd59256411cc56f8e6352ddf3a9c6c20aecdcb8a601b1e3725002e008fbb77c6421ca4c447561e091d5bf1d6f181ba8051adc5bba1e564eeaee4b97b576b4b6d4dffb7e4df44d08686b87bbb351072350b4546beae8f9d5fc916a03241ef50000aa55"))
        let d = try #require(TuyaDiscovery.parse(v33))
        #expect(d.gwId == "eb1234")
        #expect(d.ip == "192.168.0.42")
        #expect(d.version == .v34)

        let v35 = try #require(Data(hex: "00006699000000000000000000130000006e6162636465666768696a6b6c1cd011bd3b17d6f42719ac95001b6fef55caecf88e17086d8b296e70001695537e7fdd68af1bcafbcc5eb32d783105b3ba1e02a4f295e717cf52d4f8ba63aa922762866f5019a687ae6a8835a564464f7b67f05f0e0dbd81f5be6ece83ae19f656e600009966"))
        let d5 = try #require(TuyaDiscovery.parse(v35))
        #expect(d5.gwId == "eb5678")
        #expect(d5.version == .v35)
    }

    @Test func frameParserResyncsAndSplits() throws {
        var c = TuyaCipherState(version: .v33, localKey: key)
        let a = try c.encode(cmd: 9, payload: Data("{}".utf8))
        let b = try c.encode(cmd: 10, payload: Data("{}".utf8))
        var buf = Data([0xDE, 0xAD]) + a + b.prefix(10)
        let l1 = try #require(try TuyaFrameCodec.frameLength(in: &buf))
        #expect(l1 == a.count)
        buf.removeFirst(l1)
        buf.append(b.dropFirst(10))
        #expect(try TuyaFrameCodec.frameLength(in: &buf) == b.count)
    }

    @Test func buildsProfileFromTinytuyaMapping() throws {
        let devicesJSON = """
        [{"name":"Ar Quarto","id":"eb11","key":"0123456789abcdef","ip":"192.168.0.9","version":"3.4","category":"kt",
          "mapping":{
            "1":{"code":"switch","type":"Boolean","values":{}},
            "2":{"code":"temp_set","type":"Integer","values":{"unit":"°C","min":160,"max":310,"scale":1,"step":5}},
            "3":{"code":"temp_current","type":"Integer","values":{"unit":"°C","min":-200,"max":1000,"scale":1,"step":1}},
            "4":{"code":"mode","type":"Enum","values":{"range":["cold","hot","wet","wind","auto"]}},
            "5":{"code":"windspeed","type":"Enum","values":"{\\"range\\":[\\"auto\\",\\"low\\",\\"mid\\",\\"high\\"]}"},
            "103":{"code":"sleep","type":"Boolean","values":{}},
            "104":{"code":"light","type":"Boolean","values":{}}
          }}]
        """
        let entries = try TuyaDeviceFile.parse(Data(devicesJSON.utf8))
        let e = try #require(entries.first)
        #expect(e.looksLikeAC)
        #expect(e.version == .v34)
        let p = ACProfile.from(schema: e.schema)
        #expect(p.power == "1")
        #expect(p.targetTemp == .init(dp: "2", min: 16, max: 31, step: 0.5, scale: 1))
        #expect(p.mode?.values.count == 5)
        #expect(p.fan?.values == ["auto", "low", "mid", "high"])
        #expect(p.toggles.map(\.code) == ["sleep", "light"])
        #expect(p.targetTemp?.raw(23.5) == .int(235))
        #expect(p.targetTemp?.raw(40) == .int(310))
        #expect(p.currentTemp?.value(in: ["3": .int(268)]) == 26.8)
    }
}
