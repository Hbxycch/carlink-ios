import Foundation
import Network
import CryptoKit
import Security

// MARK: - ADB 协议客户端
//
// 独立于 CarLink 车机端 HTTP 服务：手机直连车机 adbd（无线调试 5555 / 9876）。
// 只实现工具需要的三类能力：
//   1) CNXN 握手 + AUTH 签名/公钥（首次连接车机点「允许」）
//   2) shell:<cmd> 通道（命令、安装、截图、重启）
//   3) shell:cat > <path> 通道（把本机 APK 推到车机）
//
// 不依赖 sync: 协议——截图走 screencap | base64，安装走 cat 重定向 + pm install，
// 这样只需要一套 OPEN/WRTE/OKAY/CLSE 帧处理，减少出错面。

enum AdbState: Equatable {
    case idle
    case connecting
    case connected
    case failed(String)

    var text: String {
        switch self {
        case .idle: return "未连接"
        case .connecting: return "连接中"
        case .connected: return "ADB 在线"
        case .failed: return "连接失败"
        }
    }
}

enum AdbError: LocalizedError {
    case invalidAddress
    case notConnected
    case closed
    case timeout
    case auth(String)
    case transport(String)
    case proto(String)

    var errorDescription: String? {
        switch self {
        case .invalidAddress: return "请输入设备地址，如 192.168.6.42:5555"
        case .notConnected: return "ADB 未连接"
        case .closed: return "ADB 连接已断开"
        case .timeout: return "ADB 操作超时"
        case .auth(let s): return "ADB 授权失败：\(s)"
        case .transport(let s): return "ADB 连接错误：\(s)"
        case .proto(let s): return "ADB 协议错误：\(s)"
        }
    }
}

struct AdbDeviceInfo {
    var model = ""
    var brand = ""
    var android = ""
    var sdk = ""
    var serial = ""
    var resolution = ""
    var uptime = ""
    var secure = ""

    var displayName: String {
        if brand.isEmpty { return model.isEmpty ? "Android 设备" : model }
        return "\(brand) \(model)"
    }
}

struct AdbAppInfo: Identifiable, Hashable {
    let package: String
    var name: String
    var isSystem: Bool
    var id: String { package }
}

private struct AdbFrame {
    let command: UInt32
    let arg0: UInt32
    let arg1: UInt32
    let data: Data
}

private struct FrameWaiter {
    let id = UUID()
    let continuation: CheckedContinuation<AdbFrame, Error>
}

final class AdbClient: ObservableObject {
    @Published private(set) var state: AdbState = .idle
    @Published private(set) var host: String = ""
    @Published private(set) var port: Int = 5555
    @Published private(set) var lastError: String?
    @Published private(set) var deviceInfo: AdbDeviceInfo?

    private static let cmdCNXN: UInt32 = 0x4E584E43
    private static let cmdOPEN: UInt32 = 0x4E45504F
    private static let cmdOKAY: UInt32 = 0x59414B4F
    private static let cmdWRTE: UInt32 = 0x45545257
    private static let cmdCLSE: UInt32 = 0x45536C43
    private static let cmdAUTH: UInt32 = 0x48545541

    private var connection: NWConnection?
    private var readTask: Task<Void, Never>?
    private var nextLocalId: UInt32 = 1
    private var maxPayload = 64 * 1024
    private var didSendPublicKey = false
    private var privateKey: SecKey?
    private var terminalError: Error?
    private var didNotifyAuthPrompt = false
    /// 主动断开时忽略 NWConnection 的 cancelled 回调，避免误报连接失败
    private var manualDisconnect = false

    private let lock = NSLock()
    private var inbox: [AdbFrame] = []
    private var frameWaiter: FrameWaiter?

    deinit {
        readTask?.cancel()
        connection?.cancel()
    }

    // MARK: - 生命周期

    var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    func connect(host: String, port: Int = 5555) async throws {
        disconnect()
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AdbError.invalidAddress }
        let p = port > 0 && port <= 65535 ? port : 5555
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(p)) else { throw AdbError.invalidAddress }

        manualDisconnect = false
        setState(.connecting)
        setError(nil)
        didSendPublicKey = false
        didNotifyAuthPrompt = false
        terminalError = nil

        let conn = NWConnection(host: NWEndpoint.Host(trimmed), port: nwPort, using: .tcp)
        connection = conn
        conn.stateUpdateHandler = { [weak self] s in
            switch s {
            case .failed(let e):
                self?.finish(AdbError.transport(e.localizedDescription))
            case .cancelled:
                guard self?.manualDisconnect == false else { return }
                self?.finish(AdbError.closed)
            default:
                break
            }
        }
        conn.start(queue: DispatchQueue.global(qos: .userInitiated))
        startReadLoop()

        do {
            let banner = Data("host::\0".utf8)
            try await sendFrame(Self.cmdCNXN, arg0: 0x01000000, arg1: 262_144, payload: banner)
            // AUTH 公钥流程可能要等用户在车机屏幕上点「允许调试」，给足时间
            let resp = try await nextFrame(timeout: 90)
            guard resp.command == Self.cmdCNXN else {
                throw AdbError.proto("握手响应异常")
            }
            maxPayload = min(max(1024, Int(resp.arg1)), 262_144)
            self.host = trimmed
            self.port = p
            setState(.connected)
            Self.addRecent("\(trimmed):\(p)")
            deviceInfo = try? await loadDeviceInfo()
        } catch {
            finish(error)
            throw error
        }
    }

    func disconnect() {
        manualDisconnect = true
        readTask?.cancel()
        readTask = nil
        connection?.cancel()
        connection = nil
        inbox.removeAll()
        lock.lock()
        let waiter = frameWaiter
        frameWaiter = nil
        lock.unlock()
        waiter?.continuation.resume(throwing: AdbError.closed)
        terminalError = AdbError.closed
        setState(.idle)
        deviceInfo = nil
    }

    // MARK: - 对外命令

    /// 执行 adb shell，返回 stdout+stderr 文本
    func shell(_ command: String, timeout: TimeInterval = 60) async throws -> String {
        let (id, remote) = try await openChannel("shell:" + command)
        var out = Data()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let f = try await nextFrame(timeout: max(1, deadline.timeIntervalSinceNow))
            if f.command == Self.cmdWRTE && f.arg1 == id {
                out.append(f.data)
                try await sendFrame(Self.cmdOKAY, arg0: id, arg1: f.arg0)
            } else if f.command == Self.cmdCLSE && f.arg1 == id {
                try? await sendFrame(Self.cmdOKAY, arg0: id, arg1: f.arg0)
                return String(decoding: out, as: UTF8.self)
            }
            // OKAY 与其它通道的帧忽略；本客户端串行执行，不会有并发通道
        }
        try? await closeChannel(id, remote)
        throw AdbError.timeout
    }

    /// 把本机文件通过 shell stdin 推到车机（cat > path）
    func upload(_ data: Data, to remotePath: String) async throws {
        let (id, remote) = try await openChannel("shell:cat > \(remotePath)")
        let chunkSize = max(1024, min(maxPayload - 64, 32 * 1024))
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunkSize, data.count)
            let chunk = data.subdata(in: offset..<end)
            try await writeChannel(id, remote, chunk)
            offset = end
        }
        try await closeChannel(id, remote)
    }

    func refreshDeviceInfo() async {
        deviceInfo = try? await loadDeviceInfo()
    }

    func loadDeviceInfo() async throws -> AdbDeviceInfo {
        let cmd = [
            "getprop ro.product.model",
            "getprop ro.product.brand",
            "getprop ro.build.version.release",
            "getprop ro.build.version.sdk",
            "getprop ro.serialno",
            "getprop ro.adb.secure",
            "cat /proc/uptime",
            "wm size"
        ].joined(separator: "; ")
        let raw = try await shell(cmd, timeout: 20)
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func at(_ i: Int) -> String { i < lines.count ? lines[i] : "" }
        var info = AdbDeviceInfo()
        info.model = at(0)
        info.brand = at(1)
        info.android = at(2)
        info.sdk = at(3)
        info.serial = at(4)
        info.secure = at(5)
        if let sec = Double(at(6).split(separator: " ").first.map(String.init) ?? "") {
            let h = Int(sec / 3600)
            info.uptime = h > 0 ? "\(h) 小时" : "\(Int(sec / 60)) 分钟"
        }
        if let range = at(7).range(of: "Physical size: ") {
            info.resolution = String(at(7)[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        return info
    }

    func listApps(includeSystem: Bool = true) async throws -> [AdbAppInfo] {
        // 分两次取，才能准确标记「系统应用」；合并成一条命令无法区分两段输出
        let userRaw = try await shell("pm list packages -3", timeout: 30)
        var result: [AdbAppInfo] = []
        var seen = Set<String>()
        for line in userRaw.split(separator: "\n") {
            let pkg = Self.packageName(line)
            if pkg.isEmpty || pkg == "com.zood.carlink" || seen.contains(pkg) { continue }
            seen.insert(pkg)
            result.append(AdbAppInfo(package: pkg, name: Self.shortName(pkg), isSystem: false))
        }
        if includeSystem {
            let systemRaw = try await shell("pm list packages -s", timeout: 30)
            for line in systemRaw.split(separator: "\n") {
                let pkg = Self.packageName(line)
                if pkg.isEmpty || pkg == "com.zood.carlink" || seen.contains(pkg) { continue }
                seen.insert(pkg)
                result.append(AdbAppInfo(package: pkg, name: Self.shortName(pkg), isSystem: true))
            }
        }
        return result
    }

    func startApp(_ pkg: String) async throws -> String {
        try await shell("monkey -p \(pkg) -c android.intent.category.LAUNCHER 1", timeout: 20)
    }

    func stopApp(_ pkg: String) async throws -> String {
        try await shell("am force-stop \(pkg)", timeout: 20)
    }

    func uninstallApp(_ pkg: String) async throws -> String {
        try await shell("pm uninstall \(pkg)", timeout: 40)
    }

    func captureScreenshot() async throws -> Data {
        let raw = try await shell("screencap -p | base64", timeout: 45)
        let compact = raw.utf8.filter { $0 != 10 && $0 != 13 && $0 != 32 && $0 != 9 }
        guard let data = Data(base64Encoded: Data(compact)) else {
            throw AdbError.proto("截图数据解析失败")
        }
        guard data.count > 100 else { throw AdbError.proto("截图数据为空") }
        return data
    }

    func installApk(_ data: Data, fileName: String = "carlink-upload.apk") async throws -> String {
        let safe = fileName.replacingOccurrences(of: "/", with: "_")
        let remote = "/data/local/tmp/\(UUID().uuidString)-\(safe)"
        try await upload(data, to: remote)
        let out = try await shell("pm install -r \(remote); rm -f \(remote)", timeout: 120)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func reboot(powerOff: Bool = false) async throws {
        // 先回执再执行：车机掉线时会抛错，调用方忽略即可
        _ = try? await shell(powerOff ? "reboot -p" : "reboot", timeout: 4)
        disconnect()
    }

    func screenPower(_ on: Bool) async throws {
        _ = try await shell("input keyevent \(on ? 224 : 223)", timeout: 15)
    }

    func recentLogs() async throws -> String {
        try await shell("logcat -d -t 200", timeout: 30)
    }

    // MARK: - 通道底层

    private func openChannel(_ service: String) async throws -> (UInt32, UInt32) {
        guard isConnected else { throw AdbError.notConnected }
        let id = takeLocalId()
        let payload = Data((service + "\0").utf8)
        try await sendFrame(Self.cmdOPEN, arg0: id, arg1: 0, payload: payload)
        while true {
            let f = try await nextFrame(timeout: 15)
            if f.command == Self.cmdOKAY && f.arg1 == id {
                return (id, f.arg0)
            }
            if f.command == Self.cmdWRTE {
                try? await sendFrame(Self.cmdOKAY, arg0: f.arg1, arg1: f.arg0)
            }
        }
    }

    private func writeChannel(_ id: UInt32, _ remote: UInt32, _ data: Data) async throws {
        try await sendFrame(Self.cmdWRTE, arg0: id, arg1: remote, payload: data)
        while true {
            let f = try await nextFrame(timeout: 30)
            if f.command == Self.cmdOKAY && f.arg0 == id && f.arg1 == remote { return }
            if f.command == Self.cmdWRTE && f.arg1 == id {
                try? await sendFrame(Self.cmdOKAY, arg0: id, arg1: f.arg0)
            }
            if f.command == Self.cmdCLSE && f.arg1 == id {
                throw AdbError.proto("传输被车机提前关闭")
            }
        }
    }

    private func closeChannel(_ id: UInt32, _ remote: UInt32) async throws {
        try await sendFrame(Self.cmdCLSE, arg0: id, arg1: remote)
        while true {
            let f = try await nextFrame(timeout: 15)
            if (f.command == Self.cmdCLSE || f.command == Self.cmdOKAY) && f.arg1 == id {
                try? await sendFrame(Self.cmdOKAY, arg0: id, arg1: f.arg0)
                return
            }
        }
    }

    // MARK: - 帧收发

    private func startReadLoop() {
        readTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let header = try await self.receiveExact(24)
                    let cmd = Self.le32(header, 0)
                    let arg0 = Self.le32(header, 4)
                    let arg1 = Self.le32(header, 8)
                    let len = Int(Self.le32(header, 12))
                    let magic = Self.le32(header, 20)
                    guard magic == (cmd ^ 0xFFFFFFFF) else {
                        throw AdbError.proto("帧校验失败")
                    }
                    let payload = len > 0 ? try await self.receiveExact(len) : Data()
                    let frame = AdbFrame(command: cmd, arg0: arg0, arg1: arg1, data: payload)
                    if cmd == Self.cmdAUTH {
                        try await self.handleAuth(frame)
                        continue
                    }
                    self.deliver(frame)
                } catch {
                    if !Task.isCancelled { self.finish(error) }
                    return
                }
            }
        }
    }

    private func receiveExact(_ length: Int) async throws -> Data {
        guard let conn = connection else { throw AdbError.notConnected }
        return try await withCheckedThrowingContinuation { cont in
            conn.receive(minimumIncompleteLength: length, maximumLength: length) { data, _, complete, error in
                if let e = error {
                    cont.resume(throwing: AdbError.transport(e.localizedDescription))
                    return
                }
                guard let d = data, d.count == length, !complete else {
                    cont.resume(throwing: AdbError.closed)
                    return
                }
                cont.resume(returning: d)
            }
        }
    }

    private func sendFrame(_ command: UInt32, arg0: UInt32 = 0, arg1: UInt32 = 0, payload: Data = Data()) async throws {
        guard let conn = connection else { throw AdbError.notConnected }
        var out = Data()
        out.append(contentsOf: Self.bytes(command))
        out.append(contentsOf: Self.bytes(arg0))
        out.append(contentsOf: Self.bytes(arg1))
        out.append(contentsOf: Self.bytes(UInt32(payload.count)))
        var crc: UInt32 = 0
        for b in payload { crc = crc &+ UInt32(b) }
        out.append(contentsOf: Self.bytes(crc))
        out.append(contentsOf: Self.bytes(command ^ 0xFFFFFFFF))
        out.append(payload)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: out, completion: .contentProcessed { err in
                if let e = err { cont.resume(throwing: AdbError.transport(e.localizedDescription)) }
                else { cont.resume() }
            })
        }
    }

    private func nextFrame(timeout: TimeInterval) async throws -> AdbFrame {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if let f = inbox.first {
                inbox.removeFirst()
                lock.unlock()
                cont.resume(returning: f)
                return
            }
            if let e = terminalError {
                lock.unlock()
                cont.resume(throwing: e)
                return
            }
            let waiter = FrameWaiter(continuation: cont)
            frameWaiter = waiter
            lock.unlock()

            DispatchQueue.global().asyncAfter(deadline: .now() + max(0.1, timeout)) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let matched = self.frameWaiter?.id == waiter.id
                if matched { self.frameWaiter = nil }
                self.lock.unlock()
                if matched { cont.resume(throwing: AdbError.timeout) }
            }
        }
    }

    private func deliver(_ frame: AdbFrame) {
        lock.lock()
        if let w = frameWaiter {
            frameWaiter = nil
            lock.unlock()
            w.continuation.resume(returning: frame)
        } else {
            inbox.append(frame)
            lock.unlock()
        }
    }

    private func finish(_ error: Error) {
        lock.lock()
        terminalError = error
        let w = frameWaiter
        frameWaiter = nil
        lock.unlock()
        w?.continuation.resume(throwing: error)
        setError(error.localizedDescription)
        if !isConnected { setState(.failed(error.localizedDescription)) }
        readTask?.cancel()
        readTask = nil
    }

    // MARK: - AUTH 签名

    private func handleAuth(_ frame: AdbFrame) async throws {
        switch frame.arg0 {
        case 1: // AUTH_TOKEN：用本机私钥签名
            guard let sig = signToken(frame.data) else {
                throw AdbError.auth("无法生成签名密钥")
            }
            try await sendFrame(Self.cmdAUTH, arg0: 2, payload: sig)
        case 3: // AUTH_FAILED：把公钥交给车机，让用户点「允许调试」
            if !didSendPublicKey, let key = publicKeyText() {
                didSendPublicKey = true
                if !didNotifyAuthPrompt {
                    didNotifyAuthPrompt = true
                    setError("请在车机屏幕点「允许调试」")
                }
                try await sendFrame(Self.cmdAUTH, arg0: 4, payload: Data(key.utf8))
            } else {
                throw AdbError.auth("车机拒绝了本设备的密钥")
            }
        default:
            break
        }
    }

    private func ensureKey() -> SecKey? {
        if let k = privateKey { return k }
        let tag = "org.zood.carlink.adb.rsa".data(using: .utf8)!
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecReturnRef as String: true
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess {
            let found = item as! SecKey
            privateKey = found
            return found
        }
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tag
            ]
        ]
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, nil) else { return nil }
        privateKey = key
        return key
    }

    private func signToken(_ token: Data) -> Data? {
        guard let key = ensureKey() else { return nil }
        let digest = Insecure.SHA1.hash(data: token)
        return SecKeyCreateSignature(key, .rsaSignatureDigestPKCS1v15SHA1,
                                     Data(digest) as CFData, nil) as Data?
    }

    /// adb 公钥格式：4 字节小端模长 + 小端模数 + 4 字节小端指数长 + 小端指数，再 base64
    private func publicKeyText() -> String? {
        guard let key = ensureKey(),
              let pub = SecKeyCopyPublicKey(key),
              let der = SecKeyCopyExternalRepresentation(pub, nil) as Data? else { return nil }
        var i = 0
        guard der.count > 4, der[i] == 0x30 else { return nil }
        i += 1
        guard Self.derLength(der, &i) != nil else { return nil }
        guard i < der.count, der[i] == 0x02 else { return nil }
        i += 1
        guard let modLen = Self.derLength(der, &i), modLen > 0, i + modLen <= der.count else { return nil }
        var modulus = der.subdata(in: i..<(i + modLen))
        i += modLen
        while modulus.first == 0 { modulus = modulus.dropFirst() }
        guard i < der.count, der[i] == 0x02 else { return nil }
        i += 1
        guard let expLen = Self.derLength(der, &i), expLen > 0, i + expLen <= der.count else { return nil }
        var exponent = der.subdata(in: i..<(i + expLen))
        while exponent.first == 0 { exponent = exponent.dropFirst() }

        var blob = Data()
        let ml = UInt32(modulus.count).littleEndian
        blob.append(contentsOf: Self.bytes(ml))
        blob.append(Data(modulus.reversed()))
        let el = UInt32(exponent.count).littleEndian
        blob.append(contentsOf: Self.bytes(el))
        blob.append(Data(exponent.reversed()))
        return blob.base64EncodedString() + " carlink@ios"
    }

    private static func derLength(_ d: Data, _ i: inout Int) -> Int? {
        guard i < d.count else { return nil }
        let b = d[i]
        i += 1
        if b < 0x80 { return Int(b) }
        let n = Int(b & 0x7F)
        guard n > 0, n <= 4, i + n <= d.count else { return nil }
        var v = 0
        for _ in 0..<n {
            v = (v << 8) | Int(d[i])
            i += 1
        }
        return v
    }

    // MARK: - 状态与历史

    private func setState(_ s: AdbState) {
        DispatchQueue.main.async { self.state = s }
    }

    private func setError(_ s: String?) {
        DispatchQueue.main.async { self.lastError = s }
    }

    static let recentKey = "adb.recent.v1"

    static func loadRecent() -> [String] {
        UserDefaults.standard.stringArray(forKey: recentKey) ?? []
    }

    static func addRecent(_ text: String) {
        var list = loadRecent().filter { $0 != text }
        list.insert(text, at: 0)
        UserDefaults.standard.set(Array(list.prefix(6)), forKey: recentKey)
    }

    static func clearRecent() {
        UserDefaults.standard.removeObject(forKey: recentKey)
    }

    // MARK: - 小工具

    private func takeLocalId() -> UInt32 {
        let v = nextLocalId
        nextLocalId = nextLocalId &+ 1
        return v
    }

    private static func packageName(_ line: Substring) -> String {
        let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.hasPrefix("package:") else { return "" }
        return String(s.dropFirst("package:".count)).trimmingCharacters(in: .whitespaces)
    }

    private static func bytes(_ v: UInt32) -> [UInt8] {
        withUnsafeBytes(of: v.littleEndian) { Array($0) }
    }

    private static func le32(_ d: Data, _ offset: Int) -> UInt32 {
        var v: UInt32 = 0
        for i in 0..<4 { v |= UInt32(d[d.startIndex + offset + i]) << UInt32(8 * i) }
        return v
    }

    private static func shortName(_ pkg: String) -> String {
        let parts = pkg.split(separator: ".").map(String.init)
        return parts.last?.capitalized ?? pkg
    }
}
