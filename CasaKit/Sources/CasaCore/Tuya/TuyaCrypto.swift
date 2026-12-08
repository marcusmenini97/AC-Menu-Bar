import CommonCrypto
import CryptoKit
import Foundation

enum TuyaCryptoError: Error {
    case badKeyLength(Int)
    case cryptFailed(Int32)
    case badPadding
    case gcmAuthFailed
}

/// Primitivas usadas pelo protocolo local da Tuya.
/// - 3.3: AES-128-ECB + CRC32
/// - 3.4: AES-128-ECB + HMAC-SHA256 com chave de sessão
/// - 3.5: AES-128-GCM com chave de sessão
enum TuyaCrypto {
    // MARK: AES-ECB (CommonCrypto — CryptoKit não oferece ECB)

    static func ecbEncrypt(_ data: Data, key: Data, pad: Bool = true) throws -> Data {
        let input = pad ? pkcs7Pad(data) : data
        return try ecb(CCOperation(kCCEncrypt), input, key: key)
    }

    static func ecbDecrypt(_ data: Data, key: Data, unpad: Bool = true) throws -> Data {
        let out = try ecb(CCOperation(kCCDecrypt), data, key: key)
        return unpad ? try pkcs7Unpad(out) : out
    }

    private static func ecb(_ op: CCOperation, _ data: Data, key: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128 else { throw TuyaCryptoError.badKeyLength(key.count) }
        var out = Data(count: data.count + kCCBlockSizeAES128)
        let outCapacity = out.count
        var moved = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    CCCrypt(op, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                            keyPtr.baseAddress, key.count, nil,
                            inPtr.baseAddress, data.count,
                            outPtr.baseAddress, outCapacity, &moved)
                }
            }
        }
        guard status == kCCSuccess else { throw TuyaCryptoError.cryptFailed(status) }
        return out.prefix(moved)
    }

    static func pkcs7Pad(_ data: Data) -> Data {
        let n = 16 - data.count % 16
        return data + Data(repeating: UInt8(n), count: n)
    }

    static func pkcs7Unpad(_ data: Data) throws -> Data {
        guard let last = data.last, last >= 1, last <= 16, Int(last) <= data.count else {
            throw TuyaCryptoError.badPadding
        }
        return data.prefix(data.count - Int(last))
    }

    // MARK: AES-GCM

    /// Retorna (ciphertext, tag).
    static func gcmSeal(_ data: Data, key: Data, iv: Data, aad: Data? = nil) throws -> (Data, Data) {
        let box: AES.GCM.SealedBox
        if let aad {
            box = try AES.GCM.seal(data, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: iv), authenticating: aad)
        } else {
            box = try AES.GCM.seal(data, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: iv))
        }
        return (box.ciphertext, box.tag)
    }

    static func gcmOpen(_ ciphertext: Data, tag: Data, key: Data, iv: Data, aad: Data) throws -> Data {
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: ciphertext, tag: tag)
            return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
        } catch {
            throw TuyaCryptoError.gcmAuthFailed
        }
    }

    // MARK: Hashes

    static func hmacSHA256(_ data: Data, key: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    static func md5(_ data: Data) -> Data {
        Data(Insecure.MD5.hash(data: data))
    }

    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in data { crc = crcTable[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }

    /// Chave usada pelos broadcasts UDP de descoberta (pública, igual em todos os aparelhos).
    static let udpKey = md5(Data("yGAdlopoPVldABfn".utf8))
}

extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }

    init?(hex: String) {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let b = UInt8(String(decoding: chars[i...i + 1], as: UTF8.self), radix: 16) else { return nil }
            out.append(b)
            i += 2
        }
        self = out
    }

    func readUInt32BE(at offset: Int) -> UInt32 {
        let s = startIndex + offset
        return UInt32(self[s]) << 24 | UInt32(self[s + 1]) << 16 | UInt32(self[s + 2]) << 8 | UInt32(self[s + 3])
    }

    func readUInt16BE(at offset: Int) -> UInt16 {
        let s = startIndex + offset
        return UInt16(self[s]) << 8 | UInt16(self[s + 1])
    }

    mutating func appendUInt32BE(_ v: UInt32) {
        append(contentsOf: [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)])
    }

    mutating func appendUInt16BE(_ v: UInt16) {
        append(contentsOf: [UInt8(v >> 8), UInt8(v & 0xFF)])
    }

    /// Sub-intervalo com índices relativos (Data fatiado mantém os índices originais).
    func bytes(_ from: Int, _ count: Int) -> Data {
        Data(self[(startIndex + from)..<(startIndex + from + count)])
    }

    func bytes(from: Int) -> Data {
        Data(self[(startIndex + from)...])
    }
}
