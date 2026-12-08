import CasaShared
import Darwin
import Foundation

/// Um aparelho Tuya que anunciou presença na rede local.
public struct DiscoveredTuyaDevice: Sendable, Hashable, Identifiable {
    public var id: String { gwId }
    public var gwId: String
    public var ip: String
    public var version: TuyaVersion?
    public var productKey: String?
}

/// Escuta os broadcasts UDP que os aparelhos Tuya mandam a cada ~5s
/// (porta 6666 para 3.1, 6667 para 3.3+ criptografado) e pede aos 3.5 que se anunciem (porta 7000).
public enum TuyaDiscovery {
    public static func scan(seconds: TimeInterval = 8) async -> [DiscoveredTuyaDevice] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: scanBlocking(seconds: seconds))
            }
        }
    }

    private static func scanBlocking(seconds: TimeInterval) -> [DiscoveredTuyaDevice] {
        let sockets = [6666, 6667, 7000].compactMap { bindUDP(port: UInt16($0)) }
        defer { sockets.forEach { close($0) } }
        guard !sockets.isEmpty else { return [] }

        var found: [String: DiscoveredTuyaDevice] = [:]
        let deadline = Date().addingTimeInterval(seconds)
        var nextBroadcast = Date()
        var buf = [UInt8](repeating: 0, count: 4096)

        while Date() < deadline {
            if Date() >= nextBroadcast {
                broadcastDevInfoRequest()
                nextBroadcast = Date().addingTimeInterval(3)
            }
            var fds = sockets.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            let ready = poll(&fds, nfds_t(fds.count), 500)
            guard ready > 0 else { continue }
            for pfd in fds where pfd.revents & Int16(POLLIN) != 0 {
                var addr = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(pfd.fd, &buf, buf.count, 0, $0, &len)
                    }
                }
                guard n > 0, let dev = parse(Data(buf[0..<n])) else { continue }
                found[dev.gwId] = dev
            }
        }
        return found.values.sorted { $0.ip < $1.ip }
    }

    static func parse(_ packet: Data) -> DiscoveredTuyaDevice? {
        guard let json = decrypt(packet),
              let v = try? JSONDecoder().decode(JSONValue.self, from: json),
              let gwId = v["gwId"]?.stringValue ?? v["devId"]?.stringValue,
              let ip = v["ip"]?.stringValue
        else { return nil }
        return DiscoveredTuyaDevice(gwId: gwId, ip: ip,
                                    version: v["version"]?.stringValue.flatMap(TuyaVersion.init(loose:)),
                                    productKey: v["productKey"]?.stringValue)
    }

    private static func decrypt(_ packet: Data) -> Data? {
        guard packet.count >= 4 else { return nil }
        let key = TuyaCrypto.udpKey
        let prefix = packet.readUInt32BE(at: 0)
        if prefix == TuyaFrameCodec.prefix6699 {
            guard var p = try? TuyaFrameCodec.decode(packet, key: key, version: .v35).payload else { return nil }
            while p.last == 0 { p.removeLast() }
            return p
        }
        if prefix == TuyaFrameCodec.prefix55AA {
            guard packet.count >= 28 else { return nil }
            let len = Int(packet.readUInt32BE(at: 12))
            guard packet.count >= 16 + len, len >= 12 else { return nil }
            let body = packet.bytes(20, len - 12) // pula retcode, tira CRC + sufixo
            if body.first == UInt8(ascii: "{") { return body }
            return try? TuyaCrypto.ecbDecrypt(body, key: key)
        }
        return try? TuyaCrypto.ecbDecrypt(packet, key: key)
    }

    private static func bindUDP(port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard ok == 0 else { close(fd); return nil }
        return fd
    }

    /// Manda `REQ_DEVINFO` para o broadcast de cada interface — aparelhos 3.5 respondem com seus dados.
    private static func broadcastDevInfoRequest() {
        for (ip, bcast) in ipv4Interfaces() {
            let body = Data(#"{"from":"app","ip":"\#(ip)"}"#.utf8)
            guard let msg = try? TuyaFrameCodec.encode6699(seq: 0, cmd: TuyaCommand.reqDevInfo, raw: body,
                                                           key: TuyaCrypto.udpKey) else { continue }
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { continue }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(7000).bigEndian
            inet_pton(AF_INET, bcast, &addr.sin_addr)
            _ = msg.withUnsafeBytes { raw in
                withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, raw.baseAddress, msg.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            close(fd)
        }
    }

    private static func ipv4Interfaces() -> [(String, String)] {
        var result: [(String, String)] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
        defer { freeifaddrs(ifap) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard let a = ifa.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET),
                  ifa.ifa_flags & UInt32(IFF_LOOPBACK) == 0, ifa.ifa_flags & UInt32(IFF_BROADCAST) != 0,
                  let b = ifa.ifa_dstaddr
            else { continue }
            result.append((ipString(a), ipString(b)))
        }
        return result
    }

    private static func ipString(_ sa: UnsafeMutablePointer<sockaddr>) -> String {
        sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
            var addr = sin.pointee.sin_addr
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
            return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }
}
