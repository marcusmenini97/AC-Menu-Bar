import CoreMedia
import CoreVideo
import Foundation
import Network
import Synchronization
import Testing
import VideoToolbox
@testable import CasaCore

/// Teste ponta a ponta do vídeo: codifica quadros H.264 reais com o VideoToolbox, serve por um
/// servidor RTSP falso (com Digest igual ao das Tapo, STAP-A e FU-A) e confere que o cliente
/// remonta e o decodificador de hardware aceita todos os quadros.
struct RTSPClientTests {
    @Test func authenticatesDepacketizesAndDecodes() async throws {
        let encoded = try H264TestEncoder.encode(frames: 24, width: 320, height: 240)
        let server = try MockRTSPServer(encoded: encoded, user: "casa", password: "s3nh@")
        let port = try await server.start()

        let received = Mutex<[VideoAccessUnit]>([])
        let client = try RTSPClient(url: URL(string: "rtsp://127.0.0.1:\(port)/stream1")!,
                                    credentials: .init(user: "casa", password: "s3nh@")) { event in
            if case .accessUnit(let au) = event { received.withLock { $0.append(au) } }
        }
        try await client.start()
        for _ in 0..<100 where received.withLock({ $0.count }) < encoded.frames.count {
            try await Task.sleep(for: .milliseconds(50))
        }
        await client.stop()
        server.stop()

        let aus = received.withLock { $0 }
        #expect(server.sawValidDigest.withLock { $0 })
        #expect(aus.count == encoded.frames.count)
        #expect(aus.first?.isKeyframe == true)
        #expect(aus.first?.parameterSets == [encoded.sps, encoded.pps])
        for (au, original) in zip(aus, encoded.frames) {
            #expect(au.nalUnits == original.nalus)
        }

        // Decodifica tudo com o VideoToolbox usando os CMSampleBuffers que vão para a tela.
        var factory = VideoSampleFactory()
        let samples = aus.compactMap { factory.sampleBuffer(for: $0, displayImmediately: false) }
        #expect(samples.count == aus.count)
        let dims = try #require(factory.dimensions)
        #expect(dims.width == 320 && dims.height == 240)
        #expect(try H264TestEncoder.decodeCount(samples) == aus.count)
    }

    @Test func wrongPasswordIsUnauthorized() async throws {
        let encoded = try H264TestEncoder.encode(frames: 2, width: 160, height: 120)
        let server = try MockRTSPServer(encoded: encoded, user: "casa", password: "certa")
        let port = try await server.start()
        let client = try RTSPClient(url: URL(string: "rtsp://127.0.0.1:\(port)/stream1")!,
                                    credentials: .init(user: "casa", password: "errada")) { _ in }
        await #expect(throws: RTSPError.unauthorized) { try await client.start() }
        server.stop()
    }

    @Test func parsesTapoStyleSDP() {
        let sdp = SDPDescription("""
        v=0\r
        o=- 14665860 31787219 1 IN IP4 192.168.1.60\r
        s=Session streamed by "TP-LINK RTSP Server"\r
        t=0 0\r
        a=smart_encoder:virtualIFrame=1\r
        m=video 0 RTP/AVP 96\r
        c=IN IP4 0.0.0.0\r
        a=control:track1\r
        a=rtpmap:96 H264/90000\r
        a=fmtp:96 packetization-mode=1; profile-level-id=4D4029; sprop-parameter-sets=Z01AKZpkAoAt/zUBAQFAAAD6AAAw1DoYAJiQAAmJaXeXGhgATEgABMS0u8uFAA==,aO48gA==\r
        m=audio 0 RTP/AVP 8\r
        a=rtpmap:8 PCMA/8000\r
        a=control:track2\r
        """)
        let v = sdp.video
        #expect(v?.codec == "H264")
        #expect(v?.payloadType == 96)
        #expect(v?.control == "track1")
        #expect(v?.fmtp["sprop-parameter-sets"]?.hasSuffix("aO48gA==") == true)
        #expect(SDPDescription.resolve("track1", base: "rtsp://1.2.3.4:554/stream1/") == "rtsp://1.2.3.4:554/stream1/track1")
        #expect(SDPDescription.resolve(nil, base: "rtsp://1.2.3.4:554/stream1/") == "rtsp://1.2.3.4:554/stream1/")
    }

    @Test func parsesDigestChallenge() {
        var a = RTSPAuth(challenges: ["Basic realm=\"x\"", "Digest realm=\"TP-Link IP-Camera\", nonce=\"abc,123\""],
                         user: "u", password: "p")
        #expect(a?.scheme == .digest)
        #expect(a?.nonce == "abc,123")
        let h = a?.header(method: "DESCRIBE", uri: "rtsp://h/s")
        let ha1 = RTSPAuth.md5Hex("u:TP-Link IP-Camera:p")
        let ha2 = RTSPAuth.md5Hex("DESCRIBE:rtsp://h/s")
        #expect(h?.contains("response=\"\(RTSPAuth.md5Hex("\(ha1):abc,123:\(ha2)"))\"") == true)
    }
}

// MARK: - Codificador de teste

struct EncodedVideo: Sendable {
    struct Frame: Sendable {
        var nalus: [Data]
        var isKey: Bool
    }

    var sps: Data
    var pps: Data
    var frames: [Frame]
}

/// CMSampleBuffer não é Sendable; o callback do encoder roda em outra thread.
final class SampleCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [CMSampleBuffer] = []
    func append(_ s: CMSampleBuffer) { lock.withLock { storage.append(s) } }
    var items: [CMSampleBuffer] { lock.withLock { storage } }
}

enum H264TestEncoder {
    struct Failure: Error { var what: String }

    static func encode(frames count: Int, width: Int, height: Int) throws -> EncodedVideo {
        var session: VTCompressionSession?
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                         codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                         imageBufferAttributes: nil, compressedDataAllocator: nil,
                                         outputCallback: nil, refcon: nil, compressionSessionOut: &session) == noErr,
            let session
        else { throw Failure(what: "VTCompressionSessionCreate") }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 12 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)

        let out = SampleCollector()
        for i in 0..<count {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
            guard let pb else { throw Failure(what: "pixel buffer") }
            CVPixelBufferLockBaseAddress(pb, [])
            let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<height {
                for x in 0..<width {
                    let p = base + y * stride + x * 4
                    p[0] = UInt8((x + i * 7) & 0xFF)
                    p[1] = UInt8((y * 2 + i * 3) & 0xFF)
                    p[2] = UInt8(((x ^ y) + i * 11) & 0xFF)
                    p[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pb,
                                                         presentationTimeStamp: CMTime(value: Int64(i), timescale: 30),
                                                         duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { st, _, sb in
                if st == noErr, let sb { out.append(sb) }
            }
            guard status == noErr else { throw Failure(what: "encode \(status)") }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)

        let samples = out.items
        guard samples.count == count, let fmt = samples.first.flatMap(CMSampleBufferGetFormatDescription) else {
            throw Failure(what: "recebi \(samples.count) quadros")
        }
        func param(_ idx: Int) -> Data {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: idx, parameterSetPointerOut: &ptr,
                                                               parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                               nalUnitHeaderLengthOut: nil)
            return Data(bytes: ptr!, count: size)
        }
        let frames = samples.map { sb -> EncodedVideo.Frame in
            let block = CMSampleBufferGetDataBuffer(sb)!
            var length = 0
            var ptr: UnsafeMutablePointer<CChar>?
            CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr)
            let d = Data(bytes: ptr!, count: length)
            var nalus: [Data] = []
            var i = 0
            while i + 4 <= d.count {
                let n = Int(d.readUInt32BE(at: i))
                nalus.append(d.bytes(i + 4, n))
                i += 4 + n
            }
            // Os NALs de parâmetros, se vierem dentro do quadro, o cliente remove.
            nalus.removeAll { [7, 8, 9].contains(Int($0[0] & 0x1F)) }
            return .init(nalus: nalus, isKey: nalus.contains { $0[0] & 0x1F == 5 })
        }
        return EncodedVideo(sps: param(0), pps: param(1), frames: frames)
    }

    static func decodeCount(_ samples: [CMSampleBuffer]) throws -> Int {
        guard let fmt = samples.first.flatMap(CMSampleBufferGetFormatDescription) else { return 0 }
        var session: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: fmt, decoderSpecification: nil,
                                           imageBufferAttributes: nil, outputCallback: nil,
                                           decompressionSessionOut: &session) == noErr,
            let session
        else { throw Failure(what: "VTDecompressionSessionCreate") }
        let decoded = Mutex(0)
        for s in samples {
            VTDecompressionSessionDecodeFrame(session, sampleBuffer: s, flags: [], infoFlagsOut: nil) { st, _, img, _, _ in
                if st == noErr, img != nil { decoded.withLock { $0 += 1 } }
            }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        VTDecompressionSessionInvalidate(session)
        return decoded.withLock { $0 }
    }
}

// MARK: - Servidor RTSP falso

final class MockRTSPServer: Sendable {
    let listener: NWListener
    let encoded: EncodedVideo
    let user: String
    let password: String
    let sawValidDigest = Mutex(false)
    let queue = DispatchQueue(label: "mock.rtsp")
    let realm = "TP-Link IP-Camera"
    let nonce = "8f3a12c9e1"

    init(encoded: EncodedVideo, user: String, password: String) throws {
        listener = try NWListener(using: .tcp, on: .any)
        self.encoded = encoded
        self.user = user
        self.password = password
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] conn in
            conn.start(queue: queue)
            receive(conn, buffer: Data())
        }
        return try await withCheckedThrowingContinuation { cont in
            let once = Once()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: once.run { cont.resume(returning: listener.port!.rawValue) }
                case .failed(let e): once.run { cont.resume(throwing: e) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, done, err in
            var buf = buffer + (data ?? Data())
            while let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                let req = String(decoding: buf[buf.startIndex..<end.lowerBound], as: UTF8.self)
                buf.removeSubrange(buf.startIndex..<end.upperBound)
                handle(req, conn)
            }
            if !done, err == nil { receive(conn, buffer: buf) }
        }
    }

    private func handle(_ req: String, _ conn: NWConnection) {
        let lines = req.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ").map(String.init)
        let method = parts[0]
        let uri = parts[1]
        let cseq = lines.first { $0.lowercased().hasPrefix("cseq:") }?.dropFirst(5).trimmingCharacters(in: .whitespaces) ?? "0"
        let auth = lines.first { $0.lowercased().hasPrefix("authorization:") }
        func reply(_ status: String, _ headers: [String] = [], body: String = "") {
            var t = "RTSP/1.0 \(status)\r\nCSeq: \(cseq)\r\n"
            for h in headers { t += h + "\r\n" }
            if !body.isEmpty { t += "Content-Length: \(body.utf8.count)\r\n" }
            t += "\r\n" + body
            conn.send(content: Data(t.utf8), completion: .idempotent)
        }
        if method == "OPTIONS" {
            reply("200 OK", ["Public: OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN, GET_PARAMETER"])
            return
        }
        // Tudo além de OPTIONS exige Digest válido.
        guard let auth, validDigest(auth, method: method, uri: uri) else {
            reply("401 Unauthorized", ["WWW-Authenticate: Digest realm=\"\(realm)\", nonce=\"\(nonce)\""])
            return
        }
        sawValidDigest.withLock { $0 = true }
        switch method {
        case "DESCRIBE":
            let sprop = encoded.sps.base64EncodedString() + "," + encoded.pps.base64EncodedString()
            let sdp = "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=Mock\r\nt=0 0\r\nm=video 0 RTP/AVP 96\r\na=control:track1\r\n"
                + "a=rtpmap:96 H264/90000\r\na=fmtp:96 packetization-mode=1; sprop-parameter-sets=\(sprop)\r\n"
                + "m=audio 0 RTP/AVP 8\r\na=rtpmap:8 PCMA/8000\r\na=control:track2\r\n"
            reply("200 OK", ["Content-Type: application/sdp", "Content-Base: \(uri)/"], body: sdp)
        case "SETUP":
            reply("200 OK", ["Session: 7731;timeout=60", "Transport: RTP/AVP/TCP;unicast;interleaved=0-1"])
        case "PLAY":
            reply("200 OK", ["Session: 7731"])
            conn.send(content: rtpStream(), completion: .idempotent)
        default:
            reply("200 OK")
        }
    }

    private func validDigest(_ header: String, method: String, uri: String) -> Bool {
        let p = RTSPAuth.params(String(header.split(separator: ":", maxSplits: 1)[1]).trimmingCharacters(in: .whitespaces).dropFirst(6).description)
        let ha1 = RTSPAuth.md5Hex("\(user):\(realm):\(password)")
        let ha2 = RTSPAuth.md5Hex("\(method):\(p["uri"] ?? "")")
        return p["username"] == user && p["nonce"] == nonce && p["uri"] == uri
            && p["response"] == RTSPAuth.md5Hex("\(ha1):\(nonce):\(ha2)")
    }

    /// Empacota os quadros em RTP intercalado: SPS+PPS em STAP-A antes de keyframes, NALs grandes em FU-A.
    private func rtpStream() -> Data {
        var out = Data()
        var seq: UInt16 = 4000
        func packet(_ payload: Data, ts: UInt32, marker: Bool) {
            var rtp = Data([0x80, (marker ? 0x80 : 0) | 96])
            rtp.appendUInt16BE(seq)
            rtp.appendUInt32BE(ts)
            rtp.appendUInt32BE(0x1234_5678)
            rtp.append(payload)
            seq &+= 1
            out.append(contentsOf: [0x24, 0x00])
            out.appendUInt16BE(UInt16(rtp.count))
            out.append(rtp)
        }
        // Um pacote de áudio no canal 2 para garantir que é ignorado.
        out.append(contentsOf: [0x24, 0x02, 0x00, 0x04, 1, 2, 3, 4])
        for (i, f) in encoded.frames.enumerated() {
            let ts = UInt32(1_000_000 + i * 3000)
            if f.isKey {
                var stap = Data([0x78]) // STAP-A, NRI 3
                for ps in [encoded.sps, encoded.pps] {
                    stap.appendUInt16BE(UInt16(ps.count))
                    stap.append(ps)
                }
                packet(stap, ts: ts, marker: false)
            }
            for (n, nal) in f.nalus.enumerated() {
                let last = n == f.nalus.count - 1
                if nal.count <= 1000 {
                    packet(nal, ts: ts, marker: last)
                    continue
                }
                let header = nal[nal.startIndex]
                let body = nal.dropFirst()
                var offset = body.startIndex
                while offset < body.endIndex {
                    let end = min(offset + 900, body.endIndex)
                    var fu = Data([(header & 0xE0) | 28])
                    var fuHeader = header & 0x1F
                    if offset == body.startIndex { fuHeader |= 0x80 }
                    if end == body.endIndex { fuHeader |= 0x40 }
                    fu.append(fuHeader)
                    fu.append(body[offset..<end])
                    packet(fu, ts: ts, marker: last && end == body.endIndex)
                    offset = end
                }
            }
        }
        return out
    }
}
