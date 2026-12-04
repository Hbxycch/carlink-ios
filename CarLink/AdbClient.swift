import Foundation
import Network
import CryptoKit
import Security

// MARK: - ADB 协议客户端
//
// 独立于 CarLink 车机端 HTTP 服务：手机直连车机 adbd（无线调试 5555 / 9876）。
//
// 关键约束（v1.0.32 重写）：
//  1) 一个 socket 只能有一个通道在跑。所有对外操作走 AdbGate 串行闸门，
//     否则两条命令同时等帧会互相抢 waiter，表现为「转圈永远不结束」。
//  2) 读循环按字节流缓存后再切帧，不用 receive(minimumIncompleteLength:) 的
//     短读假设，避免半帧卡死。
//  3) 任何一步超时都会主动断开并报错，绝不留一个「看起来在线」的死连接。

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
    case busy
    case auth(String)
    case transport(String)
    case proto(String)

    var errorDescription: String? {
        switch self {
        case .invalidAddress: return "请输入设备地址，如 192.168.6.42:5555"
        case .notConnected: return "ADB 未连接"
        case .closed: return "ADB 连接已断开"
        case .timeout: return "ADB 操作超时"
        case .busy: return "上一条命令还在执行"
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

/// 字节缓存：只在读循环内部使用
private final class ByteBuffer {
    var data = Data()
}

/// 串行闸门：同一时刻只允许一个 ADB 通道操作
actor AdbGate {
    private var busy = false
    private var queue: [CheckedContinuation<Void, Never>] = []

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.append(c)
        }
    }

    private func release() {
        if queue.isEmpty {
            busy = false
        } else {
            queue.removeFirst().resume()
        }
    }

    func run<T>(_ body: () async throws -> T) async throws -> T {
        await acquire()
        do {
            let value = try await body()
            release()
            return value
        } catch {
            release()
            throw error
        }
    }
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

    private let gate = AdbGate()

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
    private var frames: [AdbFrame] = []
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
        publish { self.state = .connecting }
        publish { self.lastError = nil }
        didSendPublicKey = false
        didNotifyAuthPrompt = false
        // disconnect() 会把 terminalError 置成 closed，不清掉的话握手第一帧就抛「连接已断开」
        lock.lock()
        terminalError = nil
        frames.removeAll()
        frameWaiter = nil
        lock.unlock()

        do {
            try await gate.run { () async throws -> Void in
                try await self.handshake(host: trimmed, port: p, nwPort: nwPort)
                // 自检：握手成功不等于 shell 通道可用，先跑一条最小命令
                let probe = try await self.shellLocked("echo carlink-adb-ok", timeout: 12)
                guard probe.contains("carlink-adb-ok") else {
                    throw AdbError.proto("shell 通道无响应")
                }
                self.publish {
                    self.host = trimmed
                    self.port = p
                    self.state = .connected
                    self.lastError = nil
                }
                Self.addRecent("\(trimmed):\(p)")
            }
        } catch {
            // 授权弹窗没人点，最终表现也是超时；给一句能照着做的提示
            if didNotifyAuthPrompt, case AdbError.timeout = error {
                let e = AdbError.auth("车机上没有点「允许调试」")
                finish(e)
                throw e
            }
            finish(error)
            throw error
        }

        // 设备信息异步补读，不阻塞连接返回
        Task { await self.refreshDeviceInfo() }
    }

    func disconnect() {
        manualDisconnect = true
        readTask?.cancel()
        readTask = nil
        connection?.cancel()
        connection = nil
        lock.lock()
        frames.removeAll()
        let waiter = frameWaiter
        frameWaiter = nil
        terminalError = AdbError.closed
        lock.unlock()
        waiter?.continuation.resume(throwing: AdbError.closed)
        publish {
            self.state = .idle
            self.deviceInfo = nil
        }
    }

    private func handshake(host: String, port: Int, nwPort: NWEndpoint.Port) async throws {
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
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

        let banner = Data("host::\0".utf8)
        try await sendFrame(Self.cmdCNXN, arg0: 0x01000000, arg1: 262_144, payload: banner)
        // AUTH 公钥流程要等用户在车机屏幕上点「允许调试」，给足时间
        let resp = try await awaitFrame(timeout: 90)
        guard resp.command == Self.cmdCNXN else { throw AdbError.proto("握手响应异常") }
        maxPayload = min(max(1024, Int(resp.arg1)), 262_144)
    }

    // MARK: - 对外命令（全部走串行闸门）

    func shell(_ command: String, timeout: TimeInterval = 60) async throws -> String {
        try await gate.run {
            try await self.shellLocked(command, timeout: timeout)
        }
    }

    /// 把本机文件通过 shell stdin 推到车机（cat > path）
    func upload(_ data: Data, to remotePath: String) async throws {
        try await gate.run {
            try await self.uploadLocked(data, to: remotePath)
        }
    }

    func refreshDeviceInfo() async {
        guard connection != nil else { return }
        let info = try? await gate.run { try await self.loadDeviceInfoLocked() }
        if let info {
            publish { self.deviceInfo = info }
        }
    }

    func listApps(includeSystem: Bool = true) async throws -> [AdbAppInfo] {
        try await gate.run {
            try await self.listAppsLocked(includeSystem: includeSystem)
        }
    }

    func startApp(_ pkg: String) async throws -> String {
        try await shell("monkey -p \(pkg) -c android.intent.category.LAUNCHER 1", timeout: 20)
    }

    func stopApp(_ pkg: String) async throws -> String {
        try await shell("am force-stop \(pkg)", timeout: 20)
    }

    /// 拉起车机端 CarLink（不依赖车机服务是否在线）
    func launchCarLink() async throws -> String {
        let pkg = "com.zood.carlink"
        let out = try await shell("am start -n \(pkg)/.MainActivity", timeout: 20)
        let lower = out.lowercased()
        if lower.contains("error") || lower.contains("does not exist") {
            let alt = try await shell("monkey -p \(pkg) -c android.intent.category.LAUNCHER 1", timeout: 20)
            let altLower = alt.lowercased()
            if altLower.contains("no activities found") || altLower.contains("aborted") {
                throw AdbError.proto("车机上没找到 CarLink（可能未安装或被停用）")
            }
            return alt
        }
        return out
    }

    func uninstallApp(_ pkg: String) async throws -> String {
        try await shell("pm uninstall \(pkg)", timeout: 40)
    }

    func captureScreenshot() async throws -> Data {
        let raw = try await shell("screencap -p | base64", timeout: 45)
        let compact = raw.utf8.filter { $0 != 10 && $0 != 13 && $0 != 32 && $0 != 9 }
        guard !compact.isEmpty, let data = Data(base64Encoded: Data(compact)) else {
            throw AdbError.proto("截图数据解析失败")
        }
        guard data.count > 100 else { throw AdbError.proto("截图数据为空") }
        return data
    }

    func installApk(_ data: Data, fileName: String = "carlink-upload.apk") async throws -> String {
        let safe = fileName.replacingOccurrences(of: "/", with: "_")
        let remote = "/data/local/tmp/\(UUID().uuidString)-\(safe)"
        let out: String = try await gate.run { () async throws -> String in
            try await self.uploadLocked(data, to: remote)
            return try await self.shellLocked("pm install -r \(remote); rm -f \(remote)", timeout: 120)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func reboot(powerOff: Bool = false) async throws {
        // 先回执再执行：车机掉线时会抛错，调用方忽略即可
        _ = try? await gate.run {
            try await self.shellLocked(powerOff ? "reboot -p" : "reboot",
                                       timeout: 3, abortOnTimeout: false)
        }
        disconnect()
    }

    func screenPower(_ on: Bool) async throws {
        _ = try await shell("input keyevent \(on ? 224 : 223)", timeout: 15)
    }

    func recentLogs() async throws -> String {
        try await shell("logcat -d -t 200", timeout: 30)
    }

    // MARK: - 通道底层

    private func shellLocked(_ command: String,
                             timeout: TimeInterval,
                             abortOnTimeout: Bool = true) async throws -> String {
        do {
            let (id, _) = try await openChannelLocked("shell:" + command)
            var out = Data()
            let deadline = Date().addingTimeInterval(timeout)
            while true {
                let remain = deadline.timeIntervalSinceNow
                if remain <= 0 { throw AdbError.timeout }
                let f = try await awaitFrame(timeout: remain)
                if f.command == Self.cmdWRTE && f.arg1 == id {
                    out.append(f.data)
                    try await sendFrame(Self.cmdOKAY, arg0: id, arg1: f.arg0)
                } else if f.command == Self.cmdCLSE && f.arg1 == id {
                    try? await sendFrame(Self.cmdOKAY, arg0: id, arg1: f.arg0)
                    return String(decoding: out, as: UTF8.self)
                }
                // 其它通道/握手残留帧直接丢弃；串行闸门保证没有并发通道
            }
        } catch {
            // 超时后 socket 上的帧序已不可信，主动断开，避免下一次操作卡在死连接上
            if case AdbError.timeout = error, abortOnTimeout {
                abortSocket(reason: "命令超时：\(String(command.prefix(48)))")
            }
            throw error
        }
    }

    private func uploadLocked(_ data: Data, to remotePath: String) async throws {
        let (id, remote) = try await openChannelLocked("shell:cat > \(remotePath)")
        let chunkSize = max(1024, min(maxPayload - 64, 32 * 1024))
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunkSize, data.count)
            try await writeChannelLocked(id, remote, data.subdata(in: offset..<end))
            offset = end
        }
        await closeChannel(id, remote)
    }

    private func openChannelLocked(_ service: String) async throws -> (UInt32, UInt32) {
        // 用 connection 判活而不是 state：连接自检阶段 state 还没置成 connected
        guard connection != nil else { throw AdbError.notConnected }
        let id = takeLocalId()
        let payload = Data((service + "\0").utf8)
        try await sendFrame(Self.cmdOPEN, arg0: id, arg1: 0, payload: payload)
        let deadline = Date().addingTimeInterval(15)
        while true {
            let remain = deadline.timeIntervalSinceNow
            if remain <= 0 { throw AdbError.timeout }
            let f = try await awaitFrame(timeout: remain)
            if f.command == Self.cmdOKAY && f.arg1 == id { return (id, f.arg0) }
            if f.command == Self.cmdCLSE && f.arg1 == id {
                throw AdbError.proto("车机拒绝服务：\(service)")
            }
        }
    }

    /// 推数据：不等 OKAY 回执。TCP 本身有背压，adbd 按序处理；
    /// 等回执一旦 id 方向判断错就会每 32KB 卡一次，20MB 的 APK 直接卡死。
    private func writeChannelLocked(_ id: UInt32, _ remote: UInt32, _ data: Data) async throws {
        try await sendFrame(Self.cmdWRTE, arg0: id, arg1: remote, payload: data)
        for f in takePendingFrames() {
            if f.command == Self.cmdCLSE && f.arg1 == id {
                throw AdbError.proto("传输被车机提前关闭")
            }
            if f.command == Self.cmdWRTE && f.arg1 == id {
                try? await sendFrame(Self.cmdOKAY, arg0: id, arg1: f.arg0)
            }
        }
    }

    private func takePendingFrames() -> [AdbFrame] {
        lock.lock()
        defer { lock.unlock() }
        let all = frames
        frames.removeAll()
        return all
    }

    /// 关闭通道：adbd 不保证回执，最多等 3 秒，不报错
    private func closeChannel(_ id: UInt32, _ remote: UInt32) async {
        _ = try? await sendFrame(Self.cmdCLSE, arg0: id, arg1: remote)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            guard let f = try? await awaitFrame(timeout: max(0.5, deadline.timeIntervalSinceNow)) else { return }
            if (f.command == Self.cmdCLSE || f.command == Self.cmdOKAY) && f.arg1 == id {
                _ = try? await sendFrame(Self.cmdOKAY, arg0: id, arg1: f.arg0)
                return
            }
        }
    }

    // MARK: - 业务命令

    private func loadDeviceInfoLocked() async throws -> AdbDeviceInfo {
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
        let raw = try await shellLocked(cmd, timeout: 20)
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

    private func listAppsLocked(includeSystem: Bool) async throws -> [AdbAppInfo] {
        // 一次往返取两段，用标记分隔，避免第二条命令和残留帧抢通道
        let marker = "@@@SYS@@@"
        let script = includeSystem
            ? "pm list packages -3; echo \(marker); pm list packages -s"
            : "pm list packages -3"
        var raw = try await shellLocked(script, timeout: 40)

        // 部分盒子 pm 走不通（无 PackageManager 权限），退回 cmd package
        if !raw.contains("package:") {
            let alt = includeSystem
                ? "cmd package list packages -3; echo \(marker); cmd package list packages -s"
                : "cmd package list packages -3"
            raw = try await shellLocked(alt, timeout: 40)
        }
        guard raw.contains("package:") else {
            let fatal = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AdbError.proto(fatal.isEmpty ? "车机没有返回应用列表" : fatal)
        }

        var userRaw = raw
        var systemRaw = ""
        if let r = raw.range(of: marker) {
            userRaw = String(raw[raw.startIndex..<r.lowerBound])
            systemRaw = String(raw[r.upperBound...])
        }

        var result: [AdbAppInfo] = []
        var seen = Set<String>()
        for line in userRaw.split(separator: "\n") {
            let pkg = Self.packageName(line)
            if pkg.isEmpty || pkg == "com.zood.carlink" || seen.contains(pkg) { continue }
            seen.insert(pkg)
            result.append(AdbAppInfo(package: pkg, name: Self.shortName(pkg), isSystem: false))
        }
        for line in systemRaw.split(separator: "\n") {
            let pkg = Self.packageName(line)
            if pkg.isEmpty || pkg == "com.zood.carlink" || seen.contains(pkg) { continue }
            seen.insert(pkg)
            result.append(AdbAppInfo(package: pkg, name: Self.shortName(pkg), isSystem: true))
        }
        return result.sorted { ($0.isSystem ? 1 : 0, $0.name.lowercased()) < ($1.isSystem ? 1 : 0, $1.name.lowercased()) }
    }

    // MARK: - 帧收发

    private func startReadLoop() {
        readTask = Task { [weak self] in
            guard let self else { return }
            let buf = ByteBuffer()
            do {
                while !Task.isCancelled {
                    let header = try await self.readExact(buf, 24)
                    let cmd = Self.le32(header, 0)
                    let arg0 = Self.le32(header, 4)
                    let arg1 = Self.le32(header, 8)
                    let len = Int(Self.le32(header, 12))
                    let magic = Self.le32(header, 20)
                    guard magic == (cmd ^ 0xFFFFFFFF), len >= 0, len <= 4 * 1024 * 1024 else {
                        throw AdbError.proto("帧校验失败")
                    }
                    let payload = len > 0 ? try await self.readExact(buf, len) : Data()
                    let frame = AdbFrame(command: cmd, arg0: arg0, arg1: arg1, data: payload)
                    if cmd == Self.cmdAUTH {
                        try await self.handleAuth(frame)
                        continue
                    }
                    self.deliver(frame)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.finish(error)
            }
        }
    }

    /// 从字节流里精确取 n 字节；不足就继续收，绝不假设一次 receive 刚好给满
    private func readExact(_ buf: ByteBuffer, _ n: Int) async throws -> Data {
        while buf.data.count < n {
            try await pump(buf)
        }
        let out = Data(buf.data.prefix(n))
        buf.data.removeFirst(n)
        return out
    }

    private func pump(_ buf: ByteBuffer) async throws {
        while true {
            guard let conn = connection else { throw AdbError.notConnected }
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, complete, error in
                    if let e = error {
                        cont.resume(throwing: AdbError.transport(e.localizedDescription))
                    } else if let d = data, !d.isEmpty {
                        cont.resume(returning: d)
                    } else if complete {
                        cont.resume(throwing: AdbError.closed)
                    } else {
                        cont.resume(returning: Data())
                    }
                }
            }
            if !chunk.isEmpty {
                buf.data.append(chunk)
                return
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

    private func awaitFrame(timeout: TimeInterval) async throws -> AdbFrame {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if !frames.isEmpty {
                let f = frames.removeFirst()
                lock.unlock()
                cont.resume(returning: f)
                return
            }
            if let e = terminalError {
                lock.unlock()
                cont.resume(throwing: e)
                return
            }
            if frameWaiter != nil {
                // 串行闸门生效时不应出现；真出现了就报错，绝不覆盖导致前一个永远等不到
                lock.unlock()
                cont.resume(throwing: AdbError.busy)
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
            frames.append(frame)
            if frames.count > 2048 { frames.removeFirst(frames.count - 2048) }
            lock.unlock()
        }
    }

    /// 通道中断/超时：socket 帧序已不可信，直接断开，避免后续操作卡在死连接上
    private func abortSocket(reason: String) {
        guard connection != nil else { return }
        manualDisconnect = true
        readTask?.cancel()
        readTask = nil
        connection?.cancel()
        connection = nil
        lock.lock()
        frames.removeAll()
        let w = frameWaiter
        frameWaiter = nil
        terminalError = AdbError.closed
        lock.unlock()
        w?.continuation.resume(throwing: AdbError.closed)
        publish {
            self.state = .failed(reason)
            self.lastError = reason
        }
    }

    private func finish(_ error: Error) {
        lock.lock()
        terminalError = error
        let w = frameWaiter
        frameWaiter = nil
        lock.unlock()
        w?.continuation.resume(throwing: error)
        // 先置位，避免 connection.cancel() 触发的 .cancelled 回调覆盖掉真实错误
        manualDisconnect = true
        readTask?.cancel()
        readTask = nil
        connection?.cancel()
        publish {
            self.lastError = error.localizedDescription
            self.state = .failed(error.localizedDescription)
            self.deviceInfo = nil
        }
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
                    publish { self.lastError = "请在车机屏幕点「允许调试」" }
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
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let found = item as! SecKey? {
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

    private func publish(_ body: @escaping () -> Void) {
        if Thread.isMainThread { body() } else { DispatchQueue.main.async(execute: body) }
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

    /// 包名转可读名：com.kugou.android → Kugou；跳过 android / app / client 这类无信息后缀
    private static let genericTail: Set<String> = [
        "android", "app", "apps", "client", "mobile", "phone", "tv", "hd", "lite",
        "main", "launcher", "service", "application", "pad", "pro", "plus", "lite", "cn"
    ]

    private static func shortName(_ pkg: String) -> String {
        let parts = pkg.split(separator: ".").map(String.init).filter { !$0.isEmpty }
        guard !parts.isEmpty else { return pkg }
        var idx = parts.count - 1
        while idx > 0, genericTail.contains(parts[idx].lowercased()) { idx -= 1 }
        let raw = parts[idx]
        let cleaned = raw.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        return cleaned.isEmpty ? pkg : cleaned.capitalized
    }
}
