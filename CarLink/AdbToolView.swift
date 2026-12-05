import SwiftUI

// MARK: - ADB 工具（独立通道）
//
// 不依赖 CarLink 车机端服务：手机直连 adbd。
// 设计稿：design/monitor/ADB工具_设计图_v1.html

final class AdbOpLog: ObservableObject {
    static let shared = AdbOpLog()

    struct Entry: Identifiable, Codable {
        let id: UUID
        let title: String
        let detail: String
        let ok: Bool
        let at: Date
    }

    @Published private(set) var items: [Entry] = []
    private let key = "adb.op.log.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([Entry].self, from: data) {
            items = list
        }
    }

    func add(_ title: String, detail: String, ok: Bool = true) {
        let e = Entry(id: UUID(), title: title, detail: detail, ok: ok, at: Date())
        items.insert(e, at: 0)
        items = Array(items.prefix(20))
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    func clear() {
        items = []
        UserDefaults.standard.removeObject(forKey: key)
    }
}

struct AdbToolView: View {
    @EnvironmentObject var adb: AdbClient
    @EnvironmentObject var conn: ConnectionStore
    @EnvironmentObject var opLog: AdbOpLog
    @ObservedObject private var trace = AdbTraceLog.shared

    @State private var address = ""
    @State private var portText = "5555"
    @State private var recent = AdbClient.loadRecent()
    @State private var busy = false
    @State private var launching = false
    @State private var toast: String?
    @State private var showMore = false
    @State private var a11y: AdbAccessibility?
    @State private var a11yBusy = false

    private var stateText: String {
        switch adb.state {
        case .idle: return "未连接"
        case .connecting: return "连接中…"
        case .connected: return "ADB 在线"
        case .failed: return "连接失败"
        }
    }

    private var isOn: Bool { adb.isConnected }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                statusCard

                if isOn {
                    deviceCard
                    launchCard
                    a11yCard
                    quickSection
                    logSection
                } else {
                    connectCard
                    recentCard
                    guideCard
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 28)
        }
        .background(CL.page)
        .navigationTitle("ADB 工具")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { AdbTraceView() } label: {
                    Image(systemName: "list.bullet.rectangle")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showMore = true
                } label: {
                    Image(systemName: "questionmark.circle")
                }
            }
            ToolbarItem(placement: .topBarLeading) {
                if isOn {
                    Button("断开") { adb.disconnect(); flash("已断开 ADB") }
                }
            }
        }
        .sheet(isPresented: $showMore) { AdbHelpSheet() }
        .overlay(alignment: .bottom) { toastBar }
        .onAppear {
            if address.isEmpty {
                if let host = conn.client?.host, !host.isEmpty { address = host }
                else if let first = recent.first {
                    let parts = first.split(separator: ":")
                    address = parts.first.map(String.init) ?? ""
                    if parts.count > 1 { portText = String(parts[1]) }
                }
            }
        }
        .task(id: isOn) {
            if isOn { await loadA11y() } else { a11y = nil }
        }
    }

    // MARK: 状态条

    private var statusCard: some View {
        HStack(spacing: 9) {
            Circle()
                .fill(isOn ? CL.green : (busy ? CL.orange : Color.secondary.opacity(0.45)))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(isOn ? (adb.deviceInfo?.displayName ?? "Android 设备") : "独立 ADB 通道")
                    .font(.system(size: 13, weight: .semibold))
                Text(isOn ? "\(adb.host):\(adb.port)" : "不经过 CarLink 车机端服务")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(stateText)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(isOn ? CL.okText : CL.orange)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Capsule().fill(isOn ? CL.green.opacity(0.12) : CL.orange.opacity(0.14)))
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 13).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(CL.line, lineWidth: 0.8))
    }

    // MARK: 未连接

    private var connectCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("连接设备").font(.system(size: 12, weight: .semibold))
            HStack(spacing: 6) {
                TextField("192.168.6.42", text: $address)
                    .keyboardType(.decimalPad)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 13, design: .monospaced))
                    .padding(.horizontal, 10).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 10).fill(CL.card))
                TextField("5555", text: $portText)
                    .keyboardType(.numberPad)
                    .font(.system(size: 13, design: .monospaced))
                    .frame(width: 62)
                    .padding(.horizontal, 8).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 10).fill(CL.card))
            }
            Button {
                Task { await connect() }
            } label: {
                HStack {
                    Label(busy ? "连接中…" : "连接", systemImage: "cable.connector")
                    Spacer()
                    if busy { ProgressView() }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.vertical, 9)
            }
            .buttonStyle(.plain)
            .disabled(busy || address.trimmingCharacters(in: .whitespaces).isEmpty)
            .background(RoundedRectangle(cornerRadius: 10).fill(CL.blue))
            if let err = adb.lastError, !err.isEmpty {
                Text(err)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
            }
            NavigationLink { AdbAuthKeyView() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "key.fill")
                    Text("车机不弹「允许调试」？导入电脑 ADB 密钥")
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                }
                .font(.system(size: 11))
                .foregroundStyle(CL.blue)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
    }

    private var recentCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("最近设备").font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("清除") { AdbClient.clearRecent(); recent = [] }
                    .font(.system(size: 10.5))
            }
            if recent.isEmpty {
                Text("连接过的设备会出现在这里").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    .padding(.vertical, 8)
            } else {
                ForEach(recent, id: \.self) { item in
                    Button {
                        let parts = item.split(separator: ":")
                        address = parts.first.map(String.init) ?? item
                        if parts.count > 1 { portText = String(parts[1]) }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "desktopcomputer")
                                .foregroundStyle(CL.blue)
                            Text(item)
                                .font(.system(size: 11.5, design: .monospaced))
                            Spacer()
                            Image(systemName: "arrow.up.left")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 7)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
    }

    private var guideCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("车机侧准备", systemImage: "info.circle")
                .font(.system(size: 12, weight: .semibold))
            Text("1. 打开 设置 › 开发者选项 › 无线调试")
            Text("2. 首次连接时，车机屏幕点「允许调试」")
            Text("3. 端口不通可试 9876（部分盒子用 adbd 回环口）")
            Text("4. 屏幕不弹「允许调试」＝ROM 裁掉了授权弹窗，用上面的「授权密钥」导入电脑 adbkey 免弹窗连接")
        }
        .font(.system(size: 10.5))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.orange.opacity(0.10)))
    }

    // MARK: 已连接

    private var deviceCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(adb.deviceInfo?.displayName ?? "Android 设备")
                .font(.system(size: 14, weight: .semibold))
            Text("\(adb.host):\(adb.port) · 延迟低 · ADB 已授权")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Image(systemName: AdbKeyStore.isImported ? "key.fill" : "iphone")
                Text(AdbKeyStore.isImported ? "授权：电脑 adbkey（免弹窗）" : "授权：本机密钥")
            }
            .font(.system(size: 9.5))
            .foregroundStyle(AdbKeyStore.isImported ? CL.blue : Color.secondary.opacity(0.6))
            if let info = adb.deviceInfo {
                HStack(spacing: 12) {
                    chip("Android", info.android)
                    chip("分辨率", info.resolution)
                    chip("密度", info.density.isEmpty ? "" : "\(info.density) dpi")
                    chip("运行", info.uptime)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
    }

    private func chip(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.system(size: 9)).foregroundStyle(.tertiary)
            Text(v.isEmpty ? "—" : v).font(.system(size: 10.5, weight: .medium))
        }
    }

    /// 打开车机端：车机服务没起来时，这是最快让 App 上线的方式
    private var launchCard: some View {
        Button {
            Task { await launchCarLink() }
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(CL.blue.opacity(0.12))
                        .frame(width: 36, height: 36)
                    Image(systemName: "play.rectangle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(CL.blue)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("打开车机端 CarLink")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text("走 am start 直接拉起，不需要车机服务在线")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if launching {
                    ProgressView().scaleEffect(0.8)
                } else {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(CL.blue)
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
        .disabled(launching)
    }

    /// 飞鼠就绪：一键把车机端无障碍服务打开，不需要进车机设置里翻
    @ViewBuilder
    private var a11yCard: some View {
        if a11y?.ready == true {
            NavigationLink { AdbAccessibilityView() } label: {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(CL.green.opacity(0.14))
                            .frame(width: 36, height: 36)
                        Image(systemName: "accessibility")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(CL.okText)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("飞鼠就绪")
                            .font(.system(size: 13, weight: .semibold))
                        Text("车机无障碍已开启 · 工具 › 飞鼠 可直接用")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.green.opacity(0.35), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
        } else {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(CL.orange.opacity(0.12))
                            .frame(width: 36, height: 36)
                        Image(systemName: "accessibility")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(CL.orange)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("飞鼠就绪（车机无障碍）")
                            .font(.system(size: 13, weight: .semibold))
                        Text(a11ySubtitle)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 4)
                    if a11yBusy { ProgressView().scaleEffect(0.8) }
                }
                Button {
                    Task { await enableA11y() }
                } label: {
                    HStack {
                        Text(a11y == nil ? "读取状态…" : "一键开启车机无障碍")
                        Spacer()
                        Image(systemName: "bolt.fill")
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11).padding(.vertical, 9)
                }
                .buttonStyle(.plain)
                .background(RoundedRectangle(cornerRadius: 10).fill(
                    (a11y == nil || a11y?.installed == false) ? Color.secondary.opacity(0.35) : CL.blue))
                .disabled(a11yBusy || a11y == nil || a11y?.installed == false)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
        }
    }

    private var a11ySubtitle: String {
        guard let a = a11y else { return "正在读车机无障碍设置…" }
        if !a.installed { return "车上没有 CarLink，先装回包再开" }
        if a.enabled { return "总开关已开，还缺 CarLink 遥控服务" }
        return "开了才能用飞鼠；只动 CarLink 这一条，不影响别的服务"
    }

    private var quickSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("快捷功能").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("按使用频率排序").font(.system(size: 9.5)).foregroundStyle(.tertiary)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 12) {
                ForEach(Self.quicks) { q in
                    NavigationLink {
                        destination(q.id)
                    } label: {
                        VStack(spacing: 4) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(q.danger ? CL.red.opacity(0.12) : CL.blue.opacity(0.10))
                                    .frame(width: 38, height: 38)
                                Image(systemName: q.icon)
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(q.danger ? CL.red : CL.blue)
                            }
                            Text(q.title)
                                .font(.system(size: 9.5, weight: .medium))
                                .lineLimit(1).minimumScaleFactor(0.8)
                            Text(q.sub)
                                .font(.system(size: 7.5)).foregroundStyle(.tertiary)
                                .lineLimit(1).minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
    }

    @ViewBuilder
    private func destination(_ id: String) -> some View {
        switch id {
        case "apps": AdbAppsView()
        case "stop": AdbAppsView(initialAction: "stop")
        case "uninstall": AdbAppsView(initialAction: "uninstall")
        case "shot": AdbScreenshotView()
        case "install": AdbToolInstallView()
        case "logs": AdbLogsView()
        case "shell": AdbShellView()
        case "info": AdbDeviceInfoView()
        case "reboot", "power": AdbPowerView(powerOff: id == "power")
        case "screen": AdbScreenView()
        case "density": AdbDensityView()
        case "settings": AdbSettingsView()
        case "a11y": AdbAccessibilityView()
        case "authkey": AdbAuthKeyView()
        case "shortcuts": AdbShortcutsView()
        default: AdbHelpSheet()
        }
    }

    private var logSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("最近操作").font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("清空") { opLog.clear() }.font(.system(size: 10.5))
            }
            if opLog.items.isEmpty {
                Text("执行操作后会记录在这里").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    .padding(.vertical, 8)
            } else {
                ForEach(opLog.items.prefix(6)) { e in
                    HStack(spacing: 8) {
                        Image(systemName: e.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(e.ok ? CL.green : CL.orange)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(e.title).font(.system(size: 11, weight: .medium))
                            Text(e.detail + " · " + e.at.formatted(date: .omitted, time: .shortened))
                                .font(.system(size: 9)).foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 5)
                }
            }
            NavigationLink { AdbTraceView() } label: {
                HStack(spacing: 7) {
                    Image(systemName: "terminal")
                    Text("全部命令日志").font(.system(size: 11.5))
                    Spacer()
                    Text("\(trace.items.count) 条")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                .padding(.top, 7)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
    }

    // MARK: 动作

    private func connect() async {
        guard let p = Int(portText.trimmingCharacters(in: .whitespaces)), p > 0, p <= 65535 else {
            flash("端口需为 1–65535")
            return
        }
        busy = true
        defer { busy = false }
        do {
            try await adb.connect(host: address, port: p)
            recent = AdbClient.loadRecent()
            flash("ADB 已连接")
        } catch {
            flash(error.localizedDescription)
        }
    }

    private func flash(_ s: String) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
            if toast == s { toast = nil }
        }
    }

    private func launchCarLink() async {
        guard !launching else { return }
        launching = true
        defer { launching = false }
        do {
            let out = try await adb.launchCarLink()
            let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
            opLog.add("打开车机端", detail: trimmed.isEmpty ? "已下发启动指令" : String(trimmed.prefix(70)))
            flash("已唤起车机端")
        } catch {
            opLog.add("打开车机端失败", detail: error.localizedDescription, ok: false)
            flash(error.localizedDescription)
        }
    }

    private func loadA11y() async {
        guard adb.isConnected else { a11y = nil; return }
        do {
            a11y = try await adb.loadAccessibility()
        } catch {
            a11yLoadFailed(error)
        }
    }

    private func enableA11y() async {
        guard adb.isConnected, !a11yBusy else { return }
        a11yBusy = true
        defer { a11yBusy = false }
        do {
            let fresh = try await adb.setAccessibility(true)
            a11y = fresh
            opLog.add("开启车机无障碍", detail: fresh.ready ? "CarLink 遥控服务已启用，飞鼠可用" : "已下发，未确认")
            flash(fresh.ready ? "无障碍已开启，飞鼠可用" : "已下发，车机未确认")
        } catch {
            opLog.add("开启车机无障碍失败", detail: error.localizedDescription, ok: false)
            flash(error.localizedDescription)
            await loadA11y()
        }
    }

    private func a11yLoadFailed(_ error: Error) {
        a11y = nil
        flash(error.localizedDescription)
    }

    private var toastBar: some View {
        Group {
            if let toast {
                Text(toast)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(Color.black.opacity(0.78)))
                    .padding(.bottom, 18)
            }
        }
    }

    private struct Quick: Identifiable {
        let id: String
        let title: String
        let sub: String
        let icon: String
        var danger = false
    }

    private static let quicks: [Quick] = [
        Quick(id: "apps", title: "启动应用", sub: "包名", icon: "play.circle"),
        Quick(id: "stop", title: "关闭应用", sub: "force-stop", icon: "stop.circle"),
        Quick(id: "uninstall", title: "卸载应用", sub: "二次确认", icon: "trash", danger: true),
        Quick(id: "shot", title: "截图", sub: "屏幕", icon: "camera.viewfinder"),
        Quick(id: "install", title: "安装 APK", sub: "本地文件", icon: "square.and.arrow.down"),
        Quick(id: "logs", title: "抓日志", sub: "logcat", icon: "doc.text.magnifyingglass"),
        Quick(id: "shell", title: "Shell", sub: "随手命令", icon: "terminal"),
        Quick(id: "info", title: "设备信息", sub: "型号 / 版本", icon: "info.circle"),
        Quick(id: "reboot", title: "重启", sub: "二次确认", icon: "arrow.clockwise", danger: true),
        Quick(id: "power", title: "关机", sub: "二次确认", icon: "power", danger: true),
        Quick(id: "screen", title: "熄屏 / 点亮", sub: "KEYCODE", icon: "moon.zzz"),
        Quick(id: "density", title: "屏幕密度", sub: "DPI", icon: "textformat.size"),
        Quick(id: "settings", title: "打开设置", sub: "车机 / 系统", icon: "gearshape"),
        Quick(id: "a11y", title: "车机无障碍", sub: "飞鼠就绪", icon: "accessibility"),
        Quick(id: "authkey", title: "授权密钥", sub: "免弹窗", icon: "key.fill"),
        Quick(id: "shortcuts", title: "快捷指令", sub: "本地管理", icon: "bolt.horizontal")
    ]
}

struct AdbHelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("这是什么") {
                    Text("ADB 工具通过手机直连车机的 adbd（无线调试 5555 / 9876），不经过 CarLink 车机端服务。车机 App 未启动、版本过旧、无障碍未开时同样可用。")
                }
                Section("使用前") {
                    Text("车机需开启：设置 › 开发者选项 › 无线调试。首次连接车机会弹「允许调试」，必须点允许。")
                    Text("截图走 screencap，安装走 pm install，均为 root 级 ADB 能力。")
                }
                Section("边界") {
                    Text("ADB 不支持相对位移鼠标。但「车机无障碍」这一项能把车机端 CarLink 的遥控服务打开，开了之后工具页的飞鼠就能用。")
                }
            }
            .navigationTitle("ADB 工具说明")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("知道了") { dismiss() }
                }
            }
        }
    }
}
