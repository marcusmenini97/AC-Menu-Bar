import AppKit
import CoreMedia
import CoreVideo
import CryptoKit
import Foundation
import Network
import Synchronization
import VideoToolbox

/// `casactl demo-camera`: câmera falsa para desenvolver a interface sem a Tapo.
/// Servidor RTSP (Digest, RTP intercalado em TCP, H.264) transmitindo um relógio ao vivo a 15 fps.
enum DemoCamera {
    static func run(port: UInt16, user: String, password: String) async throws -> Never {
        let server = try DemoRTSPServer(port: port, user: user, password: password)
        server.start()
        let encoder = try LiveEncoder(width: 640, height: 360) { nalus, isKey, sps, pps in
            server.broadcast(nalus: nalus, isKey: isKey, sps: sps, pps: pps)
        }
        print("Câmera simulada em rtsp://127.0.0.1:\(port)/stream1  (usuário \(user), senha \(password))")
        print("Ctrl+C para parar.")
        var frame = 0
        while true {
            encoder.encode(frame: frame)
            frame += 1
            try await Task.sleep(for: .milliseconds(66))
        }
    }
}

final class LiveEncoder: @unchecked Sendable {
    typealias Output = @Sendable ([Data], Bool, Data, Data) -> Void
    private let session: VTCompressionSession
    private let width: Int
    private let height: Int

    init(width: Int, height: Int, output: @escaping Output) throws {
        self.width = width
        self.height = height
        var s: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard status == noErr, let s else { throw NSError(domain: "vt", code: Int(status)) }
        session = s
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 30 as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: 900_000 as CFNumber)
        self.output = output
    }

    private let output: Output

    func encode(frame: Int) {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary, &pb)
        guard let pb else { return }
        draw(into: pb, frame: frame)
        let out = output
        VTCompressionSessionEncodeFrame(session, imageBuffer: pb,
                                        presentationTimeStamp: CMTime(value: Int64(frame), timescale: 15),
                                        duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { st, _, sb in
            guard st == noErr, let sb, let fmt = CMSampleBufferGetFormatDescription(sb),
                  let block = CMSampleBufferGetDataBuffer(sb) else { return }
            func param(_ i: Int) -> Data {
                var p: UnsafePointer<UInt8>?
                var n = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &p,
                                                                   parameterSetSizeOut: &n, parameterSetCountOut: nil,
                                                                   nalUnitHeaderLengthOut: nil)
                return p.map { Data(bytes: $0, count: n) } ?? Data()
            }
            var length = 0
            var ptr: UnsafeMutablePointer<CChar>?
            CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr)
            guard let ptr else { return }
            let d = Data(bytes: ptr, count: length)
            var nalus: [Data] = []
            var i = 0
            while i + 4 <= d.count {
                let n = Int(d[i]) << 24 | Int(d[i + 1]) << 16 | Int(d[i + 2]) << 8 | Int(d[i + 3])
                guard i + 4 + n <= d.count else { break }
                nalus.append(d.subdata(in: (i + 4)..<(i + 4 + n)))
                i += 4 + n
            }
            let isKey = nalus.contains { $0.first.map { $0 & 0x1F == 5 } ?? false }
            out(nalus, isKey, param(0), param(1))
        }
    }

    private func draw(into pb: CVPixelBuffer, frame: Int) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        let t = Double(frame) / 15
        let w = CGFloat(width)
        let h = CGFloat(height)
        // "Sala": fundo com gradiente e uma faixa de luz se movendo, para parecer cena real.
        let colors = [CGColor(red: 0.13, green: 0.16, blue: 0.22, alpha: 1), CGColor(red: 0.30, green: 0.27, blue: 0.24, alpha: 1)]
        ctx.drawLinearGradient(CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: [0, 1])!,
                               start: .zero, end: CGPoint(x: 0, y: h), options: [])
        let x = (sin(t * 0.6) * 0.5 + 0.5) * (w - 160)
        ctx.setFillColor(CGColor(red: 1, green: 0.85, blue: 0.55, alpha: 0.25))
        ctx.fillEllipse(in: CGRect(x: x, y: h * 0.25, width: 160, height: 160))
        ctx.setFillColor(CGColor(red: 0.2, green: 0.22, blue: 0.26, alpha: 1))
        ctx.fill(CGRect(x: w * 0.1, y: 0, width: w * 0.35, height: h * 0.28))
        ctx.fill(CGRect(x: w * 0.6, y: 0, width: w * 0.25, height: h * 0.42))

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let stamp = Date().formatted(.dateTime.day().month().year().hour().minute().second())
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 20, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        NSAttributedString(string: stamp, attributes: attrs).draw(at: CGPoint(x: 16, y: h - 36))
        NSAttributedString(string: "CÂMERA SIMULADA", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .bold), .foregroundColor: NSColor.white.withAlphaComponent(0.7),
        ]).draw(at: CGPoint(x: 16, y: 14))
        NSGraphicsContext.restoreGraphicsState()
    }
}

final class DemoRTSPServer: Sendable {
    private let listener: NWListener
    private let user: String
    private let password: String
    private let realm = "TP-Link IP-Camera"
    private let nonce = String(UUID().uuidString.prefix(8)).lowercased()
    private let queue = DispatchQueue(label: "demo.rtsp")
    private let clients = Mutex<[ObjectIdentifier: Client]>([:])
    private let params = Mutex<(Data, Data)?>(nil)
    private let seqTS = Mutex<(UInt16, UInt32)>((1, 0))

    struct Client: Sendable {
        var conn: NWConnection
        var playing: Bool
        var gotKeyframe: Bool
    }

    init(port: UInt16, user: String, password: String) throws {
        let p = NWParameters.tcp
        p.allowLocalEndpointReuse = true
        listener = try NWListener(using: p, on: NWEndpoint.Port(rawValue: port)!)
        self.user = user
        self.password = password
    }

    func start() {
        listener.newConnectionHandler = { [self] conn in
            clients.withLock { $0[ObjectIdentifier(conn)] = Client(conn: conn, playing: false, gotKeyframe: false) }
            conn.stateUpdateHandler = { [self] st in
                if case .cancelled = st { clients.withLock { _ = $0.removeValue(forKey: ObjectIdentifier(conn)) } }
                if case .failed = st { clients.withLock { _ = $0.removeValue(forKey: ObjectIdentifier(conn)) } }
            }
            conn.start(queue: queue)
            receive(conn, Data())
        }
        listener.start(queue: queue)
    }

    private func receive(_ conn: NWConnection, _ buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, done, err in
            var buf = buffer + (data ?? Data())
            // Descarta RTCP vindo do cliente.
            while buf.first == 0x24, buf.count >= 4 {
                let n = Int(buf[buf.startIndex + 2]) << 8 | Int(buf[buf.startIndex + 3])
                guard buf.count >= 4 + n else { break }
                buf.removeFirst(4 + n)
            }
            while let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                let req = String(decoding: buf[buf.startIndex..<end.lowerBound], as: UTF8.self)
                buf.removeSubrange(buf.startIndex..<end.upperBound)
                handle(req, conn)
            }
            if done || err != nil { conn.cancel() } else { receive(conn, buf) }
        }
    }

    private func md5(_ s: String) -> String { Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }

    private func handle(_ req: String, _ conn: NWConnection) {
        let lines = req.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ").map(String.init)
        guard parts.count >= 2 else { return }
        let method = parts[0], uri = parts[1]
        let cseq = lines.first { $0.lowercased().hasPrefix("cseq:") }?.dropFirst(5).trimmingCharacters(in: .whitespaces) ?? "0"
        func reply(_ status: String, _ headers: [String] = [], body: String = "") {
            var t = "RTSP/1.0 \(status)\r\nCSeq: \(cseq)\r\n"
            headers.forEach { t += $0 + "\r\n" }
            if !body.isEmpty { t += "Content-Length: \(body.utf8.count)\r\n" }
            conn.send(content: Data((t + "\r\n" + body).utf8), completion: .idempotent)
        }
        if method == "OPTIONS" { return reply("200 OK", ["Public: OPTIONS, DESCRIBE, SETUP, PLAY, GET_PARAMETER, TEARDOWN"]) }
        let auth = lines.first { $0.lowercased().hasPrefix("authorization: digest") }.map { String($0.dropFirst("authorization: digest".count)) }
        let p = auth.map(parseParams) ?? [:]
        let expected = md5("\(md5("\(user):\(realm):\(password)")):\(nonce):\(md5("\(method):\(p["uri"] ?? "")"))")
        guard p["username"] == user, p["response"] == expected else {
            return reply("401 Unauthorized", ["WWW-Authenticate: Digest realm=\"\(realm)\", nonce=\"\(nonce)\""])
        }
        switch method {
        case "DESCRIBE":
            var fmtp = "packetization-mode=1"
            if let (sps, pps) = params.withLock({ $0 }) {
                fmtp += "; sprop-parameter-sets=\(sps.base64EncodedString()),\(pps.base64EncodedString())"
            }
            let sdp = "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=Casa Demo\r\nt=0 0\r\nm=video 0 RTP/AVP 96\r\n"
                + "a=control:track1\r\na=rtpmap:96 H264/90000\r\na=fmtp:96 \(fmtp)\r\n"
            reply("200 OK", ["Content-Type: application/sdp", "Content-Base: \(uri)/"], body: sdp)
        case "SETUP":
            reply("200 OK", ["Session: 4242;timeout=60", "Transport: RTP/AVP/TCP;unicast;interleaved=0-1"])
        case "PLAY":
            reply("200 OK", ["Session: 4242"])
            clients.withLock { $0[ObjectIdentifier(conn)]?.playing = true }
        case "TEARDOWN":
            reply("200 OK")
            conn.cancel()
        default:
            reply("200 OK")
        }
    }

    private func parseParams(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        for part in s.split(separator: ",") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            out[kv[0].trimmingCharacters(in: .whitespaces)] = kv[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        return out
    }

    func broadcast(nalus: [Data], isKey: Bool, sps: Data, pps: Data) {
        if !sps.isEmpty { params.withLock { $0 = (sps, pps) } }
        let ts = seqTS.withLock { s -> UInt32 in s.1 &+= 6000; return s.1 }
        var packets: [Data] = []
        func packet(_ payload: Data, marker: Bool) {
            let seq = seqTS.withLock { s -> UInt16 in s.0 &+= 1; return s.0 }
            var rtp = Data([0x80, (marker ? 0x80 : 0) | 96, UInt8(seq >> 8), UInt8(seq & 0xFF)])
            rtp.append(contentsOf: [UInt8(ts >> 24), UInt8(ts >> 16 & 0xFF), UInt8(ts >> 8 & 0xFF), UInt8(ts & 0xFF), 0xCA, 0x5A, 0, 1])
            rtp.append(payload)
            packets.append(Data([0x24, 0, UInt8(rtp.count >> 8), UInt8(rtp.count & 0xFF)]) + rtp)
        }
        if isKey {
            for ps in [sps, pps] { packet(ps, marker: false) }
        }
        for (i, nal) in nalus.enumerated() {
            let last = i == nalus.count - 1
            if nal.count <= 1400 { packet(nal, marker: last); continue }
            let header = nal[nal.startIndex]
            var off = nal.startIndex + 1
            while off < nal.endIndex {
                let end = min(off + 1400, nal.endIndex)
                var fu = Data([(header & 0xE0) | 28, (header & 0x1F) | (off == nal.startIndex + 1 ? 0x80 : 0) | (end == nal.endIndex ? 0x40 : 0)])
                fu.append(nal[off..<end])
                packet(fu, marker: last && end == nal.endIndex)
                off = end
            }
        }
        let stream = packets.reduce(Data(), +)
        let targets = clients.withLock { all -> [NWConnection] in
            var out: [NWConnection] = []
            for (k, var c) in all where c.playing {
                if !c.gotKeyframe {
                    guard isKey else { continue }
                    c.gotKeyframe = true
                    all[k] = c
                }
                out.append(c.conn)
            }
            return out
        }
        for c in targets { c.send(content: stream, completion: .idempotent) }
    }
}
