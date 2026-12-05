import Foundation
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
    var density = ""

    var displayName: String {
        if brand.isEmpty { return model.isEmpty ? "Android 设备" : model }
        return "\(brand) \(model)"
    }
}

/// wm density 的三种状态：物理值、覆盖值（nil 表示跟随系统）、当前生效值
struct AdbDensity: Equatable {
    var physical: Int = 0
    var override: Int?
    var effective: Int = 0
    var resolution: String = ""

    var isOverridden: Bool { override != nil }
}

/// 车机无障碍服务状态（CarLink 电视遥控 = 飞鼠的落地执行者）
struct AdbAccessibility: Equatable {
    /// accessibility_enabled 总开关
    var enabled: Bool = false
    /// enabled_accessibility_services 里的全部组件
    var services: [String] = []
    /// com.zood.carlink 是否还在车上
    var installed: Bool = false
    /// dumpsys accessibility 里看到该服务且未被标 disabled
    var bound: Bool = false
    var raw: String = ""

    var carLinkOn: Bool { services.contains(AdbClient.carLinkA11yService) }
    /// 飞鼠可用的判定：总开关开 + 本服务在启用列表里
    var ready: Bool { enabled && carLinkOn }
}

/// 最近连接过的设备（带上次成功时间）
struct AdbRecentDevice: Identifiable, Codable, Hashable {
    var host: String
    var port: Int
    var name: String
    var lastAt: Date

    var id: String { "\(host):\(port)" }
    var address: String { "\(host):\(port)" }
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
    // "CLSE"：必须是大写 C（0x43）。曾误写成 0x45536C43（"ClSE"），
    // 导致命令执行完、输出也收到了，却永远等不到结束帧，全部命令超时。
    private static let cmdCLSE: UInt32 = 0x45534C43
    private static let cmdAUTH: UInt32 = 0x48545541

    private let gate = AdbGate()

    private var socket: AdbSocket?
    private var readTask: Task<Void, Never>?
    private var nextLocalId: UInt32 = 1
    private var maxPayload = 64 * 1024
    private var didSendPublicKey = false
    /// 本轮连接里发过几次签名；第 2 次仍被拒就改递公钥（与 adb 行为一致）
    private var authSignCount = 0
    /// 递完公钥后设备还在发 token 的次数，超过 3 次视为被拒
    private var postKeyTokens = 0
    /// 公钥是否已提交给设备（跨重连保留，用于 UI 提示与自动重试）
    private var authKeySubmitted = false
    private var privateKey: SecKey?
    private var terminalError: Error?
    private var didNotifyAuthPrompt = false
    /// 主动断开时忽略关闭回调，避免误报连接失败
    private var manualDisconnect = false
    /// 日志里用的连接目标：连接成功前 host/port 还没写入，先用这里
    private var traceHost = ""
    private var tracePort = 0

    private let lock = NSLock()
    private var frames: [AdbFrame] = []
    private var frameWaiter: FrameWaiter?

    deinit {
        readTask?.cancel()
        socket?.close()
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
        traceHost = trimmed
        tracePort = p

        manualDisconnect = false
        publish { self.state = .connecting }
        publish { self.lastError = nil }
        didSendPublicKey = false
        didNotifyAuthPrompt = false
        authKeySubmitted = false
        // disconnect() 会把 terminalError 置成 closed，不清掉的话握手第一帧就抛「连接已断开」
        lock.lock()
        terminalError = nil
        frames.removeAll()
        frameWaiter = nil
        lock.unlock()

        let t0 = Date()
        func record(_ ok: Bool, _ detail: String) {
            AdbTraceLog.shared.add(host: trimmed, port: p, phase: "连接",
                                   command: "connect \(trimmed):\(p)", ok: ok,
                                   ms: Int(Date().timeIntervalSince(t0) * 1000),
                                   output: detail)
        }

        do {
            try await gate.run { () async throws -> Void in
                var attempt = 0
                while true {
                    attempt += 1
                    do {
                        try await self.handshake(host: trimmed, port: p)
                        break
                    } catch {
                        if case AdbError.auth = error { throw error }
                        // 公钥已提交：设备在等用户点「允许调试」，期间常会先关掉连接。
                        // 自动重连等它，最多 12 轮（约 25 秒；单轮握手本身可等 90 秒）
                        guard self.authKeySubmitted, attempt < 12, !Task.isCancelled else { throw error }
                        self.publish { self.lastError = "已请求授权，请在车机屏幕点「允许调试」" }
                        self.closeTransport()
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                    }
                }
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
                Self.upsertDevice(host: trimmed, port: p, name: "")
            }
            record(true, "TCP 已建立 · CNXN 握手通过 · shell 自检通过")
        } catch {
            record(false, error.localizedDescription)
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

    /// 只给 IP 时按 9876 → 5555 顺序试端口。
    /// K706 这类盒子 adbd 挂在 9876，标准无线调试是 5555；授权失败不换端口重试。
    func connectAuto(host: String, ports: [Int] = [9876, 5555]) async throws {
        var last: Error = AdbError.invalidAddress
        for p in ports {
            do {
                try await connect(host: host, port: p)
                return
            } catch {
                if case AdbError.auth = error { throw error }
                last = error
            }
        }
        throw last
    }

    func disconnect() {
        manualDisconnect = true
        readTask?.cancel()
        readTask = nil
        socket?.close()
        socket = nil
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

    /// 授权重试用：只拆传输层，不动 state / lastError，方便立刻重连
    private func closeTransport() {
        readTask?.cancel()
        readTask = nil
        socket?.close()
        socket = nil
        lock.lock()
        frames.removeAll()
        let waiter = frameWaiter
        frameWaiter = nil
        terminalError = nil
        lock.unlock()
        waiter?.continuation.resume(throwing: AdbError.closed)
    }

    private func handshake(host: String, port: Int) async throws {
        let s = AdbSocket()
        do {
            try await s.connect(host: host, port: port, timeout: 8)
        } catch {
            throw error
        }
        socket = s
        // 每条新连接都要重新走一次签名 → 公钥，不能沿用上一条
        authSignCount = 0
        postKeyTokens = 0
        didSendPublicKey = false
        lock.lock()
        terminalError = nil
        frames.removeAll()
        frameWaiter = nil
        lock.unlock()
        startReadLoop()

        let banner = Data("host::\0".utf8)
        try await sendFrame(Self.cmdCNXN, arg0: 0x01000000, arg1: 262_144, payload: banner)
        // adbd 通常 1 秒内回 CNXN；需要授权时会一直等到用户点「允许调试」，给 90 秒
        var waited: TimeInterval = 0
        while true {
            do {
                let resp = try await awaitFrame(timeout: 5)
                guard resp.command == Self.cmdCNXN else { throw AdbError.proto("握手响应异常") }
                maxPayload = min(max(1024, Int(resp.arg1)), 262_144)
                return
            } catch AdbError.timeout {
                waited += 5
                if didSendPublicKey && waited < 90 { continue }
                throw AdbError.timeout
            }
        }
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
        guard socket != nil else { return }
        let info = try? await gate.run { try await self.loadDeviceInfoLocked() }
        if let info {
            publish {
                self.deviceInfo = info
                // 设备名要等 getprop 回来才知道，补写一次到最近设备
                Self.upsertDevice(host: self.host, port: self.port, name: info.displayName)
            }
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

    /// 拉开机设置页。默认厂商「车机设置」，system=TRUE 走 Android 设置。
    /// 逐条尝试，第一条真正拉起前台的就返回；am 的成败只能靠输出文本判断。
    func openSettings(system: Bool = false) async throws -> String {
        let attempts: [(String, String)] = system
            ? [("Android 设置", "am start -a android.settings.SETTINGS"),
               ("设置主页", "am start -n com.android.settings/.homepage.SettingsHomepageActivity")]
            : [("车机设置", "am start -n com.qf.carsettings/.activity.CarSettingsActivity"),
               ("Android 设置", "am start -a android.settings.SETTINGS"),
               ("设置主页", "am start -n com.android.settings/.homepage.SettingsHomepageActivity")]
        var last = ""
        for (label, cmd) in attempts {
            let out: String
            do {
                out = try await shell(cmd, timeout: 15)
            } catch {
                // 一条拉不起来不影响下一条；只有全挂才报错
                last = error.localizedDescription
                if case AdbError.timeout = error { throw error }
                continue
            }
            if Self.amFailed(out) {
                last = out.trimmingCharacters(in: .whitespacesAndNewlines)
                continue
            }
            return "已打开\(label)"
        }
        throw AdbError.proto(last.isEmpty ? "车机上没有可用的设置入口" : String(last.prefix(160)))
    }

    /// am 没有可靠的退出码，只能看输出：出现 Starting / brought to the front 才算成功
    private static func amFailed(_ out: String) -> Bool {
        let s = out.lowercased()
        if s.contains("starting:") { return false }
        if s.contains("brought to the front") { return false }
        return true
    }

    // MARK: - 无障碍（飞鼠前置条件）

    /// 车机端 CarLink 的无障碍服务组件，飞鼠（UDP 8081 相对位移）靠它落地
    static let carLinkA11yService = "com.zood.carlink/com.zood.carlink.InputService"

    func loadAccessibility() async throws -> AdbAccessibility {
        try await gate.run { try await self.loadAccessibilityLocked() }
    }

    private func loadAccessibilityLocked() async throws -> AdbAccessibility {
        let cmd = "settings get secure enabled_accessibility_services; echo @@SEP@@; "
            + "settings get secure accessibility_enabled; echo @@SEP@@; "
            + "pm path com.zood.carlink; echo @@SEP@@; "
            + "dumpsys accessibility | grep InputService | head -3"
        let raw = try await shellLocked(cmd, timeout: 30)
        return Self.parseAccessibility(raw)
    }

    static func parseAccessibility(_ raw: String) -> AdbAccessibility {
        var a = AdbAccessibility()
        a.raw = raw
        let parts = raw.components(separatedBy: "@@SEP@@")
        let svc = parts.indices.contains(0) ? parts[0] : ""
        a.services = svc
            .split(separator: ":")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.lowercased() != "null" }
        let flag = parts.indices.contains(1)
            ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        a.enabled = flag.hasPrefix("1")
        let path = parts.indices.contains(2) ? parts[2] : ""
        a.installed = path.contains("package:")
        let dump = (parts.indices.contains(3) ? parts[3] : "").lowercased()
        a.bound = dump.contains("inputservice") && !dump.contains("disabled")
        return a
    }

    /// 开 / 关车机无障碍。开着别的服务时只追加 / 只摘除 CarLink 这一条，不动别人的。
    func setAccessibility(_ on: Bool) async throws -> AdbAccessibility {
        try await gate.run { try await self.setAccessibilityLocked(on) }
    }

    private func setAccessibilityLocked(_ on: Bool) async throws -> AdbAccessibility {
        let current = try await loadAccessibilityLocked()
        guard current.installed else {
            throw AdbError.proto("车机上没装 CarLink（com.zood.carlink），无法开启无障碍服务")
        }
        var list = current.services
        if on {
            if !list.contains(Self.carLinkA11yService) { list.append(Self.carLinkA11yService) }
        } else {
            list.removeAll { $0 == Self.carLinkA11yService }
        }

        var cmds: [String] = []
        if list.isEmpty {
            cmds.append("settings delete secure enabled_accessibility_services")
            cmds.append("settings put secure accessibility_enabled 0")
        } else {
            cmds.append("settings put secure enabled_accessibility_services \(list.joined(separator: ":"))")
            cmds.append("settings put secure accessibility_enabled 1")
        }
        let out = try await shellLocked(cmds.joined(separator: "; ") + "; echo @@OK@@", timeout: 30)
        let low = out.lowercased()
        if low.contains("permission denied") || low.contains("exception") || low.contains("error:") {
            throw AdbError.proto(Self.firstProblemLine(out))
        }

        // 系统写 secure 设置后偶尔要一拍才生效，等 0.6s 再回读一次
        var fresh = try await loadAccessibilityLocked()
        if on && !fresh.ready {
            try? await Task.sleep(nanoseconds: 600_000_000)
            fresh = try await loadAccessibilityLocked()
        }
        if on && !fresh.ready {
            throw AdbError.proto("命令已下发，但车机没确认开启（可能被系统策略拦下）")
        }
        return fresh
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

    // MARK: - 屏幕密度

    /// android 侧 overlay 的安全区间；超出会被 wm 拒绝或把界面缩到不可用
    static let densityRange = 72...640

    func loadDensity() async throws -> AdbDensity {
        let raw = try await shell("wm density; echo @@SIZE@@; wm size", timeout: 20)
        let d = Self.parseDensity(raw)
        guard d.effective > 0 else { throw AdbError.proto("读不到当前密度") }
        return d
    }

    func setDensity(_ value: Int) async throws -> AdbDensity {
        guard Self.densityRange.contains(value) else {
            throw AdbError.proto("密度需在 \(Self.densityRange.lowerBound)–\(Self.densityRange.upperBound) 之间")
        }
        return try await applyDensity("wm density \(value)")
    }

    func resetDensity() async throws -> AdbDensity {
        try await applyDensity("wm density reset")
    }

    /// 写-读合成一次往返：写完立刻回读，避免「静默失败」被当成成功
    private func applyDensity(_ command: String) async throws -> AdbDensity {
        let raw = try await shell("\(command); echo @@OK@@; wm density; echo @@SIZE@@; wm size", timeout: 40)
        let lower = raw.lowercased()
        if lower.contains("exception") || lower.contains("error:") || lower.contains("permission denied") {
            throw AdbError.proto(Self.firstProblemLine(raw))
        }
        let d = Self.parseDensity(raw)
        guard d.effective > 0 else { throw AdbError.proto("车机没有返回新的密度值") }
        return d
    }

    static func parseDensity(_ raw: String) -> AdbDensity {
        var d = AdbDensity()
        for line in raw.split(separator: "\n") {
            let s = line.trimmingCharacters(in: .whitespaces)
            let low = s.lowercased()
            if low.hasPrefix("physical density:") {
                d.physical = Int(s.dropFirst("physical density:".count).trimmingCharacters(in: .whitespaces)) ?? 0
            } else if low.hasPrefix("override density:") {
                d.override = Int(s.dropFirst("override density:".count).trimmingCharacters(in: .whitespaces))
            } else if low.hasPrefix("physical size:") {
                d.resolution = String(s.dropFirst("physical size:".count)).trimmingCharacters(in: .whitespaces)
            }
        }
        d.effective = d.override ?? d.physical
        return d
    }

    private static func firstProblemLine(_ raw: String) -> String {
        let hit = raw.split(separator: "\n").first { line in
            let l = line.lowercased()
            return l.contains("exception") || l.contains("error") || l.contains("permission")
        }
        let text = hit.map { $0.trimmingCharacters(in: .whitespaces) } ?? "车机拒绝了这次密度修改"
        return String(text.prefix(90))
    }

    // MARK: - 通道底层

    private func shellLocked(_ command: String,
                             timeout: TimeInterval,
                             abortOnTimeout: Bool = true) async throws -> String {
        let t0 = Date()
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
                    let text = String(decoding: out, as: UTF8.self)
                    traceCommand(command, ok: true, from: t0, output: text)
                    return text
                }
                // 其它通道/握手残留帧直接丢弃；串行闸门保证没有并发通道
            }
        } catch {
            traceCommand(command, ok: false, from: t0,
                         output: (error as? AdbError)?.errorDescription ?? error.localizedDescription)
            // 超时后 socket 上的帧序已不可信，主动断开，避免下一次操作卡在死连接上
            if case AdbError.timeout = error, abortOnTimeout {
                abortSocket(reason: "命令超时：\(String(command.prefix(48)))")
            }
            throw error
        }
    }

    private func traceCommand(_ command: String, ok: Bool, from t0: Date, output: String) {
        let h = traceHost.isEmpty ? host : traceHost
        let p = tracePort == 0 ? port : tracePort
        AdbTraceLog.shared.add(host: h, port: p, phase: "命令", command: command,
                               ok: ok, ms: Int(Date().timeIntervalSince(t0) * 1000),
                               output: Self.summarize(output))
    }

    /// 大输出（截图 base64、应用列表）只留头尾，避免日志被一个命令塞满
    private static func summarize(_ text: String) -> String {
        guard text.count > 2000 else { return text }
        let head = String(text.prefix(800))
        let tail = String(text.suffix(400))
        return head + "\n…（中间省略 \(text.count - 1200) 字符）…\n" + tail
    }

    private func uploadLocked(_ data: Data, to remotePath: String) async throws {
        let t0 = Date()
        do {
            let (id, remote) = try await openChannelLocked("shell:cat > \(remotePath)")
            let chunkSize = max(1024, min(maxPayload - 64, 32 * 1024))
            var offset = 0
            while offset < data.count {
                let end = min(offset + chunkSize, data.count)
                try await writeChannelLocked(id, remote, data.subdata(in: offset..<end))
                offset = end
            }
            await closeChannel(id, remote)
            let h = traceHost.isEmpty ? host : traceHost
            let p = tracePort == 0 ? port : tracePort
            AdbTraceLog.shared.add(host: h, port: p, phase: "推送",
                                   command: "push \(remotePath)", ok: true,
                                   ms: Int(Date().timeIntervalSince(t0) * 1000),
                                   output: "\(data.count) 字节")
        } catch {
            let h = traceHost.isEmpty ? host : traceHost
            let p = tracePort == 0 ? port : tracePort
            AdbTraceLog.shared.add(host: h, port: p, phase: "推送",
                                   command: "push \(remotePath)", ok: false,
                                   ms: Int(Date().timeIntervalSince(t0) * 1000),
                                   output: (error as? AdbError)?.errorDescription ?? error.localizedDescription)
            throw error
        }
    }

    private func openChannelLocked(_ service: String) async throws -> (UInt32, UInt32) {
        // 用 socket 判活而不是 state：连接自检阶段 state 还没置成 connected
        guard socket != nil else { throw AdbError.notConnected }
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
            "wm size",
            "wm density"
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
        // wm density 可能输出两行（物理 + 覆盖），用整体文本解析而不靠行号
        let dens = Self.parseDensity(raw)
        if dens.effective > 0 { info.density = "\(dens.effective)" }
        if info.resolution.isEmpty { info.resolution = dens.resolution }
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
            if pkg.isEmpty || seen.contains(pkg) { continue }
            seen.insert(pkg)
            result.append(AdbAppInfo(package: pkg, name: Self.displayName(pkg), isSystem: false))
        }
        for line in systemRaw.split(separator: "\n") {
            let pkg = Self.packageName(line)
            if pkg.isEmpty || seen.contains(pkg) { continue }
            seen.insert(pkg)
            result.append(AdbAppInfo(package: pkg, name: Self.displayName(pkg), isSystem: true))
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
        guard let s = socket else { throw AdbError.notConnected }
        let chunk = try await s.read(max: 64 * 1024)
        if chunk.isEmpty { throw AdbError.closed }
        buf.data.append(chunk)
    }

    private func sendFrame(_ command: UInt32, arg0: UInt32 = 0, arg1: UInt32 = 0, payload: Data = Data()) async throws {
        guard let s = socket else { throw AdbError.notConnected }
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

        try await s.write(out)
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
        guard socket != nil else { return }
        manualDisconnect = true
        readTask?.cancel()
        readTask = nil
        socket?.close()
        socket = nil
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
        // 先置位，避免关闭回调覆盖掉真实错误
        manualDisconnect = true
        readTask?.cancel()
        readTask = nil
        socket?.close()
        socket = nil
        publish {
            self.lastError = error.localizedDescription
            self.state = .failed(error.localizedDescription)
            self.deviceInfo = nil
        }
    }

    // MARK: - AUTH 签名

    private func handleAuth(_ frame: AdbFrame) async throws {
        switch frame.arg0 {
        case 1: // AUTH_TOKEN：先签名；签名不被认可（设备不认识本机密钥）就递公钥
            if didSendPublicKey {
                postKeyTokens += 1
                if postKeyTokens > 3 {
                    throw AdbError.auth("车机没有接受本机密钥（屏幕上的「允许调试」是否点了允许）")
                }
                return
            }
            if authSignCount == 0 {
                authSignCount += 1
                guard let sig = signToken(frame.data) else {
                    throw AdbError.auth("无法生成签名密钥")
                }
                try await sendFrame(Self.cmdAUTH, arg0: 2, payload: sig)
            } else {
                try await sendPublicKey()
            }
        case 2: // 设备发来的签名帧，主机侧不该收到，忽略
            break
        case 3: // 设备要求公钥（也可能就是主机刚递过的公钥被回显）
            if didSendPublicKey { throw AdbError.auth("车机拒绝了本设备的密钥") }
            try await sendPublicKey()
        default:
            break
        }
    }

    /// 把公钥交给设备：协议里固定 arg0 = 3（AUTH_RSAPUBLICKEY），不是 4。
    /// 设备收到后会在屏幕上弹「允许USB调试吗」，用户点允许才会回 CNXN。
    private func sendPublicKey() async throws {
        guard let key = publicKeyText() else {
            throw AdbError.auth("无法导出本机公钥")
        }
        didSendPublicKey = true
        authKeySubmitted = true
        if !didNotifyAuthPrompt {
            didNotifyAuthPrompt = true
            publish { self.lastError = "请在车机屏幕点「允许调试」" }
        }
        try await sendFrame(Self.cmdAUTH, arg0: 3, payload: Data(key.utf8))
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

    // MARK: 最近设备（带时间与设备名，供切换面板用）

    static let deviceKey = "adb.recent.devices.v2"

    static func loadDevices() -> [AdbRecentDevice] {
        if let data = UserDefaults.standard.data(forKey: deviceKey),
           let list = try? JSONDecoder().decode([AdbRecentDevice].self, from: data),
           !list.isEmpty {
            return list
        }
        // 从旧的纯文本记录迁移一次；时间未知用 distantPast 占位
        return loadRecent().compactMap { item in
            let parts = item.split(separator: ":")
            guard let h = parts.first.map(String.init), !h.isEmpty else { return nil }
            let p = parts.count > 1 ? (Int(parts[1]) ?? 5555) : 5555
            return AdbRecentDevice(host: h, port: p, name: "", lastAt: .distantPast)
        }
    }

    static func upsertDevice(host: String, port: Int, name: String) {
        guard !host.isEmpty else { return }
        let key = "\(host):\(port)"
        var list = loadDevices()
        let oldName = list.first { $0.id == key }?.name ?? ""
        list.removeAll { $0.id == key }
        list.insert(AdbRecentDevice(host: host, port: port,
                                    name: name.isEmpty ? oldName : name,
                                    lastAt: Date()), at: 0)
        list = Array(list.prefix(6))
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: deviceKey)
        }
        addRecent(key)
    }

    static func clearDevices() {
        UserDefaults.standard.removeObject(forKey: deviceKey)
        clearRecent()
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

    /// 包名 → 显示名。adbd 侧拿不到系统 label（设备无 aapt、dumpsys 也不输出 label），
    /// 这里先用内置常见包名表兜底；连上车机服务时由 /api/device/apps 的真名覆盖。
    private static let knownAppNames: [String: String] = [
        // 车机（K706 / ROCO 实测清单）
        "com.zood.carlink": "车机文件互传",
        "com.zood.carpower": "电源管理",
        "com.zood.screenlock": "屏幕锁",
        "com.carcap.screenkit": "车机抓屏",
        "com.qf.carsettings": "车机设置",
        "com.smartdash.monitor": "智能仪表",
        "com.cch.gekoocfg": "智科中继配置",
        "com.carblue.scanner": "车载蓝牙扫描",
        "com.dwy.tvremote.plugin": "ADBox Plugin",
        "com.y.hw.charge": "HW 智能充电器",
        "com.fuckingbms.cast": "两轮智控",
        "ant.bms": "ANT BMS",
        "ant.bmsv2": "ANT BMS V2",
        "probe.ble": "BleProbe",
        "probe.density": "密度切换",
        "com.mixplorer.beta": "MiXplorer",
        "uni.unief9c31d": "GEKOO",
        // 车载媒体
        "com.tencent.qqmusiccar": "QQ音乐",
        "com.tencent.qqmusic": "QQ音乐",
        "com.netease.cloudmusic.iot": "网易云音乐",
        "com.netease.cloudmusic": "网易云音乐",
        "cn.kuwo.kwmusiccar": "酷我音乐",
        "com.kugou.android.auto": "酷狗音乐",
        "com.kugou.android": "酷狗音乐",
        "com.ximalaya.ting.android.car": "喜马拉雅",
        "com.ximalaya.ting.android": "喜马拉雅",
        "com.autonavi.amapauto": "高德地图",
        "com.autonavi.minimap": "高德地图",
        "com.baidu.naviauto": "百度地图",
        "com.baidu.baidumap": "百度地图",
        // 工具 / 系统
        "com.iflytek.inputmethod": "讯飞输入法",
        "com.tailscale.ipn": "Tailscale",
        "com.wireguard.android": "WireGuard",
        "com.microsoft.emmx": "Edge",
        "com.netease.uuremote": "UU远程",
        "com.android.settings": "设置",
        "com.android.chrome": "Chrome",
        "com.android.vending": "Google Play",
        "com.google.android.youtube": "YouTube",
        "com.google.android.apps.maps": "Google 地图",
        "com.spotify.music": "Spotify",
        // 国内常用
        "com.tencent.mm": "微信",
        "com.tencent.mobileqq": "QQ",
        "com.tencent.wework": "企业微信",
        "com.sina.weibo": "微博",
        "com.taobao.taobao": "淘宝",
        "com.jingdong.app.mall": "京东",
        "com.eg.android.alipaygphone": "支付宝",
        "com.ss.android.ugc.aweme": "抖音",
        "com.smile.gifmaker": "快手",
        "tv.danmaku.bili": "哔哩哔哩",
        "com.qiyi.video": "爱奇艺",
        "com.tencent.qqlive": "腾讯视频",
        "com.youku.phone": "优酷",
        "com.dianping.v1": "大众点评"
    ]

    private static func displayName(_ pkg: String) -> String {
        if let n = knownAppNames[pkg.lowercased()], !n.isEmpty { return n }
        return shortName(pkg)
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
        let cleaned = raw
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: #"([a-z0-9])([A-Z])"#, with: "$1 $2", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? pkg : cleaned.capitalized
    }
}
