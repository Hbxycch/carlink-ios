import Foundation
import Security
import CryptoKit

// MARK: - ADB 授权密钥
//
// 有些车机/电视 ROM（例如 TCL 的定制系统）砍掉了 UsbDebuggingActivity，
// adbd 收到新公钥也不会弹「允许调试」，新设备就永远授权不了。
// 唯一能走通的路：把电脑上已经被这台机器信任的 adbkey 导进来用——
// 手机用同一把私钥签名，设备比对通过，完全不需要弹窗。
//
// 电脑端文件：~/.android/adbkey（Windows: C:\Users\<你>\.android\adbkey）
// 是 PKCS#8 PEM（BEGIN PRIVATE KEY），也可能是 PKCS#1（BEGIN RSA PRIVATE KEY）。
//
// 公钥二进制格式（AndroidPublicKey，adb 1.0.41+ / Android 9+）：
//   u32 LE  words      模数字长（32 位字数，2048 位密钥 = 64）
//   u32 LE  n0inv      -n⁻¹ mod 2³²
//   words×4 模数        u32 小端字流（word0 = 最低 32 位在前）
//   words×4 rr          R² mod n，u32 小端字流
//   u32 LE  exponent
// 该格式已与真 adb 37.0.1 生成的 adbkey.pub 逐字节比对一致。

enum AdbKeyError: LocalizedError {
    case noPem
    case badBase64
    case badDER
    case createFailed(String)

    var errorDescription: String? {
        switch self {
        case .noPem: return "没找到 PEM 内容（要以 -----BEGIN … PRIVATE KEY----- 开头）"
        case .badBase64: return "PEM 里的 base64 解不开，可能复制时漏了字符"
        case .badDER: return "私钥结构不认识（只支持 RSA PKCS#1 / PKCS#8）"
        case .createFailed(let s): return s
        }
    }
}

enum AdbKeyStore {
    static let tag = "org.zood.carlink.adb.rsa"
    private static let importedFlag = "adb.key.imported"
    static let identity = "carlink@ios"

    /// 当前用的是不是导入的电脑密钥
    static var isImported: Bool { UserDefaults.standard.bool(forKey: importedFlag) }

    private static var tagData: Data { Data(tag.utf8) }

    // MARK: Keychain

    static func existingKey() -> SecKey? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tagData,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecReturnRef as String: true
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return (item as! SecKey)
    }

    static func deleteKey() {
        SecItemDelete([
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tagData
        ] as CFDictionary)
        UserDefaults.standard.removeObject(forKey: importedFlag)
    }

    /// 导入 PEM 私钥并落到 Keychain，返回指纹（SHA-256 前 16 位）
    @discardableResult
    static func importPEM(_ text: String) throws -> String {
        let m = try parsePEM(text)
        deleteKey()
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: m.bits,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tagData
            ]
        ]
        guard let key = SecKeyCreateWithData(m.pkcs1 as CFData, attrs as CFDictionary, nil) else {
            // 导入失败也要留一把能用的钥匙，App 才不会彻底连不上
            _ = generateIfNeeded()
            throw AdbKeyError.createFailed("系统不接受这把私钥（格式或长度不符）")
        }
        UserDefaults.standard.set(true, forKey: importedFlag)
        return fingerprint(key)
    }

    /// 恢复成 App 自己生成的密钥（第一次连接时会自动生成，需在车机上允许）
    static func resetToGenerated() {
        deleteKey()
    }

    /// 本机没有密钥时生成一把（与导入走同一个 Keychain tag）
    static func generateIfNeeded() -> SecKey? {
        if let k = existingKey() { return k }
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tagData
            ]
        ]
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, nil) else { return nil }
        UserDefaults.standard.set(false, forKey: importedFlag)
        return key
    }

    // MARK: 指纹 / 公钥

    static func fingerprint(_ key: SecKey?) -> String {
        guard let key, let blob = publicKeyBlob(key) else { return "—" }
        let digest = SHA256.hash(data: blob)
        return digest.map { String(format: "%02x", $0) }.joined().prefix(16).uppercased()
    }

    static func currentFingerprint() -> String {
        fingerprint(existingKey())
    }

    /// adb 公钥文本：base64(blob) + " 标识"，和电脑上的 adbkey.pub 可直接对照
    static func publicKeyText(_ key: SecKey, identity: String = "carlink@ios") -> String? {
        guard let blob = publicKeyBlob(key) else { return nil }
        return blob.base64EncodedString() + " " + identity
    }

    /// 现代 adb 公钥二进制（AndroidPublicKey）
    static func publicKeyBlob(_ key: SecKey) -> Data? {
        guard let pub = SecKeyCopyPublicKey(key),
              let der = SecKeyCopyExternalRepresentation(pub, nil) as Data? else { return nil }
        guard let (modulus, exponent) = rsaPublicParts(der) else { return nil }

        let words = (modulus.count + 3) / 4
        guard words > 0 else { return nil }

        // 左填充到 words×4 字节
        var buf = [UInt8](repeating: 0, count: words * 4)
        let pad = words * 4 - modulus.count
        for i in 0..<modulus.count { buf[pad + i] = modulus[modulus.startIndex + i] }

        // 模数 → u32 字流（word j 对应 buf[(words-1-j)*4 ...]）
        var nWords = [UInt32](repeating: 0, count: words)
        for j in 0..<words {
            let o = (words - 1 - j) * 4
            nWords[j] = (UInt32(buf[o]) << 24) | (UInt32(buf[o + 1]) << 16)
                       | (UInt32(buf[o + 2]) << 8) | UInt32(buf[o + 3])
        }

        var expValue: UInt32 = 0
        for b in exponent { expValue = (expValue << 8) | UInt32(b) }

        var blob = Data()
        blob.append(littleEndian: UInt32(words))
        blob.append(littleEndian: n0inv(nWords[0]))
        blob.append(contentsOf: leBytes(nWords))
        blob.append(contentsOf: leBytes(montgomeryRR(n: nWords, words: words)))
        blob.append(littleEndian: expValue)
        return blob
    }

    // MARK: 大数辅助

    /// n0inv = -n⁻¹ mod 2³²（牛顿迭代）
    private static func n0inv(_ a: UInt32) -> UInt32 {
        var x: UInt32 = 1
        for _ in 0..<5 {
            x = x &* (2 &- a &* x)
        }
        return 0 &- x
    }

    /// RR = R² mod n，R = 2^(32·words)；用倍增法逐次取模，避免引入大整数库
    private static func montgomeryRR(n: [UInt32], words: Int) -> [UInt32] {
        var x = [UInt32](repeating: 0, count: words)
        x[0] = 1
        for _ in 0..<(2 * 32 * words) {
            var carry: UInt32 = 0
            for i in 0..<words {
                let c = x[i] >> 31
                x[i] = (x[i] << 1) | carry
                carry = c
            }
            // carry==1 表示 2x ≥ 2^(32·words) > n，同样要减一次 n（借位忽略）
            if carry == 1 || compare(x, n) >= 0 {
                subtract(&x, n)
            }
        }
        return x
    }

    private static func compare(_ a: [UInt32], _ b: [UInt32]) -> Int {
        let n = min(a.count, b.count)
        var i = n - 1
        while i >= 0 {
            if a[i] != b[i] { return a[i] < b[i] ? -1 : 1 }
            i -= 1
        }
        return 0
    }

    /// a -= b（模 2^(32·count)，忽略最终借位）
    private static func subtract(_ a: inout [UInt32], _ b: [UInt32]) {
        var borrow: Int64 = 0
        for i in 0..<a.count {
            let d = Int64(a[i]) - Int64(b[i]) - borrow
            if d < 0 {
                a[i] = UInt32(d + (1 << 32))
                borrow = 1
            } else {
                a[i] = UInt32(d)
                borrow = 0
            }
        }
    }

    private static func leBytes(_ words: [UInt32]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(words.count * 4)
        for w in words {
            out.append(UInt8(w & 0xFF))
            out.append(UInt8((w >> 8) & 0xFF))
            out.append(UInt8((w >> 16) & 0xFF))
            out.append(UInt8((w >> 24) & 0xFF))
        }
        return out
    }

    // MARK: PEM / DER

    private struct Material {
        var pkcs1: Data
        var bits: Int
    }

    private static func parsePEM(_ text: String) throws -> Material {
        let lines = text.components(separatedBy: .newlines)
        guard let begin = lines.firstIndex(where: { $0.contains("BEGIN") && $0.contains("PRIVATE KEY") }),
              let end = lines.firstIndex(where: { $0.contains("END") && $0.contains("PRIVATE KEY") }),
              end > begin else { throw AdbKeyError.noPem }
        let isPKCS8 = lines[begin].contains("BEGIN PRIVATE KEY")
        let body = lines[(begin + 1)..<end]
            .joined()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\r", with: "")
        guard let der = Data(base64Encoded: body) else { throw AdbKeyError.badBase64 }
        let pkcs1 = isPKCS8 ? try unwrapPKCS8(der) : der
        return Material(pkcs1: pkcs1, bits: try rsaBits(pkcs1))
    }

    private static func unwrapPKCS8(_ der: Data) throws -> Data {
        var i = 0
        let seq = try readTLV(der, &i)
        guard seq.tag == 0x30 else { throw AdbKeyError.badDER }
        var j = 0
        _ = try readTLV(seq.body, &j)                  // version
        _ = try readTLV(seq.body, &j)                  // algorithmIdentifier
        let oct = try readTLV(seq.body, &j)
        guard oct.tag == 0x04 else { throw AdbKeyError.badDER }
        return oct.body
    }

    private static func rsaBits(_ pkcs1: Data) throws -> Int {
        var i = 0
        let seq = try readTLV(pkcs1, &i)
        guard seq.tag == 0x30 else { throw AdbKeyError.badDER }
        var j = 0
        _ = try readTLV(seq.body, &j)                  // version
        let mod = try readTLV(seq.body, &j)
        guard mod.tag == 0x02 else { throw AdbKeyError.badDER }
        var bytes = mod.body
        while bytes.first == 0 { bytes = bytes.dropFirst() }
        return bytes.count > 256 ? 4096 : 2048
    }

    /// 从 SubjectPublicKeyInfo DER 里取模数与指数
    private static func rsaPublicParts(_ der: Data) -> (modulus: Data, exponent: Data)? {
        var i = 0
        guard let seq = try? readTLV(der, &i), seq.tag == 0x30 else { return nil }
        var j = 0
        guard let n = try? readTLV(seq.body, &j), n.tag == 0x02,
              let e = try? readTLV(seq.body, &j), e.tag == 0x02 else { return nil }
        var modulus = n.body
        while modulus.first == 0 { modulus = modulus.dropFirst() }
        var exponent = e.body
        while exponent.first == 0 { exponent = exponent.dropFirst() }
        guard !modulus.isEmpty, !exponent.isEmpty else { return nil }
        return (Data(modulus), Data(exponent))
    }

    private static func readTLV(_ d: Data, _ i: inout Int) throws -> (tag: UInt8, body: Data) {
        guard i < d.count else { throw AdbKeyError.badDER }
        let tag = d[d.startIndex + i]
        i += 1
        guard i < d.count else { throw AdbKeyError.badDER }
        var len = Int(d[d.startIndex + i])
        i += 1
        if len & 0x80 != 0 {
            let n = len & 0x7F
            guard n > 0, n <= 4, i + n <= d.count else { throw AdbKeyError.badDER }
            len = 0
            for _ in 0..<n {
                len = (len << 8) | Int(d[d.startIndex + i])
                i += 1
            }
        }
        guard len >= 0, i + len <= d.count else { throw AdbKeyError.badDER }
        let body = d.subdata(in: (d.startIndex + i)..<(d.startIndex + i + len))
        i += len
        return (tag, body)
    }
}

private extension Data {
    mutating func append(littleEndian value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }
}
