import SwiftUI

// MARK: - ADB 工具 · 车机无障碍（飞鼠）
//
// 飞鼠（UDP 8081 相对位移）不是 ADB 能力，它靠车机端 CarLink 的无障碍服务落地：
//   com.zood.carlink/com.zood.carlink.InputService（设置里显示「CarLink 电视遥控」）
// 这一页只做一件事：一条命令把这套服务打开，打开完飞鼠就能用。
//
// 命令：
//   settings put secure enabled_accessibility_services <原列表>:com.zood.carlink/...InputService
//   settings put secure accessibility_enabled 1
// 关：只把 CarLink 那一条从列表里摘掉，别人的无障碍服务保持原样。

struct AdbAccessibilityView: View {
    @EnvironmentObject var adb: AdbClient
    @EnvironmentObject var opLog: AdbOpLog

    @State private var status: AdbAccessibility?
    @State private var loading = false
    @State private var applying = false
    @State private var failure: String?
    @State private var toast: String?
    @State private var showSwitcher = false
    @State private var showHelp = false

    @State private var host = ""
    @State private var connecting = false

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                headerCard
                if adb.isConnected {
                    stateCard
                    actionCard
                    tipCard
                    if let failure { failureCard(failure) }
                } else {
                    connectCard
                    if let failure { failureCard(failure) }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 28)
        }
        .background(CL.page)
        .navigationTitle("车机无障碍")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { Task { await load() } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(!adb.isConnected || loading || applying)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showHelp = true } label: { Image(systemName: "questionmark.circle") }
            }
        }
        .sheet(isPresented: $showSwitcher) {
            AdbDeviceSwitchSheet().environmentObject(adb)
        }
        .sheet(isPresented: $showHelp) { AdbAccessibilityHelpSheet() }
        .overlay(alignment: .bottom) { toastBar }
        .task { await load() }
        .onAppear {
            if host.isEmpty, let d = AdbClient.loadDevices().first { host = d.address }
        }
    }

    // MARK: 页头

    private var headerCard: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(adb.isConnected ? CL.green.opacity(0.14) : Color.secondary.opacity(0.12))
                    .frame(width: 34, height: 34)
                Image(systemName: "accessibility")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(adb.isConnected ? CL.okText : Color.secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(adb.deviceInfo?.displayName ?? "车机")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(adb.isConnected ? "已连接" : "未连接")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(adb.isConnected ? CL.okText : Color.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(adb.isConnected ? CL.green.opacity(0.14) : Color.secondary.opacity(0.12)))
                }
                Text(adb.isConnected ? "\(adb.host):\(adb.port)" : "无障碍命令只发给当前设备")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button {
                showSwitcher = true
            } label: {
                Text("切换")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Capsule().fill(CL.blue.opacity(0.12)))
                    .foregroundStyle(CL.blue)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 13).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(CL.line, lineWidth: 0.8))
    }

    // MARK: 状态

    private var stateCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: verdictIcon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(verdictTint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verdictTitle)
                        .font(.system(size: 15, weight: .semibold))
                    Text(verdictSubtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 2)
                if loading { ProgressView().scaleEffect(0.75) }
            }
            Divider().opacity(0.5)
            checkRow("无障碍总开关",
                     detail: status.map { $0.enabled ? "accessibility_enabled = 1" : "已关闭" } ?? "读取中",
                     on: status?.enabled == true)
            checkRow("CarLink 遥控服务",
                     detail: status == nil ? "读取中"
                        : (status!.installed ? (status!.carLinkOn ? "已加入启用列表" : "未启用")
                                            : "车上没装 CarLink"),
                     on: status?.carLinkOn == true)
            checkRow("服务绑定",
                     detail: status == nil ? "读取中" : (status!.bound ? "dumpsys 已识别" : "未在运行（可尝试重新开启）"),
                     on: status?.bound == true,
                     neutral: true)
        }
        .padding(13)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2).fill(verdictTint).frame(width: 3)
        }
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
    }

    private var verdictTitle: String {
        guard let s = status else { return "读取中…" }
        if !s.installed { return "车上没有 CarLink" }
        if s.ready { return s.bound ? "飞鼠就绪" : "已开启，等待服务绑定" }
        if s.enabled { return "总开关已开，缺 CarLink 服务" }
        return "无障碍未开启"
    }

    private var verdictSubtitle: String {
        guard let s = status else { return "正在读 secure 设置" }
        if !s.installed { return "需要先把 CarLink 装回车机" }
        if s.ready { return "手机端 工具 › 飞鼠 可直接使用" }
        return "点下方「一键开启」即可，无需在车机上翻设置"
    }

    private var verdictIcon: String {
        guard let s = status else { return "ellipsis.circle" }
        return s.ready ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"
    }

    private var verdictTint: Color {
        guard let s = status else { return Color.secondary }
        return s.ready ? CL.green : CL.orange
    }

    private func checkRow(_ title: String, detail: String, on: Bool, neutral: Bool = false) -> some View {
        HStack(spacing: 8) {
            Image(systemName: on ? "checkmark.circle.fill" : (neutral ? "circle.dashed" : "circle"))
                .font(.system(size: 11))
                .foregroundStyle(on ? CL.green : (neutral ? Color.secondary.opacity(0.6) : CL.orange))
            Text(title).font(.system(size: 11.5, weight: .medium))
            Spacer(minLength: 6)
            Text(detail)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    // MARK: 动作

    private var actionCard: some View {
        VStack(spacing: 8) {
            Button {
                Task { await apply(true) }
            } label: {
                HStack {
                    Text(primaryLabel)
                    Spacer()
                    if applying { ProgressView().tint(.white) }
                    else { Image(systemName: "bolt.fill") }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12).padding(.vertical, 11)
            }
            .buttonStyle(.plain)
            .background(RoundedRectangle(cornerRadius: 11).fill(canApply ? CL.blue : Color.secondary.opacity(0.35)))
            .disabled(!canApply)

            Button {
                Task { await apply(false) }
            } label: {
                HStack {
                    Text("关闭车机无障碍")
                    Spacer()
                    Image(systemName: "power")
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(status?.carLinkOn == true ? CL.red : Color.secondary.opacity(0.5))
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 11).fill(
                    CL.red.opacity(status?.carLinkOn == true ? 0.08 : 0.03)))
            }
            .buttonStyle(.plain)
            .disabled(!canApply || status?.carLinkOn != true)
        }
    }

    private var primaryLabel: String {
        guard let s = status else { return "一键开启" }
        if !s.installed { return "未安装 CarLink" }
        if s.ready { return "已开启（重下发一次）" }
        return "一键开启"
    }

    private var canApply: Bool {
        guard adb.isConnected, !applying else { return false }
        guard let s = status else { return true }
        return s.installed
    }

    // MARK: 说明 / 失败 / 未连接

    private var tipCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("说明").font(.system(size: 11, weight: .semibold))
            Text("飞鼠不是 ADB 能力：ADB 只负责把车机的无障碍服务打开，光标靠 CarLink 的无障碍服务 + UDP 8081 走。")
                .font(.system(size: 10)).foregroundStyle(.secondary)
            Text("只追加 / 只摘除 CarLink 这一条，车机上其它无障碍服务不受影响。")
                .font(.system(size: 10)).foregroundStyle(.secondary)
            Text("车机重启后一般会保留；被系统清掉就再点一次。")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 12).fill(CL.orange.opacity(0.10)))
    }

    private func failureCard(_ msg: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("这次没成功", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.red)
            Text(msg)
                .font(.system(size: 10, design: .monospaced))
                .textSelection(.enabled)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("重试读取") { Task { await load() } }
                Button("重新开启") { Task { await apply(true) } }
            }
            .font(.system(size: 10.5))
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 12).fill(CL.red.opacity(0.08)))
    }

    private var connectCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("连接车机 adbd").font(.system(size: 12, weight: .semibold))
            Text("命令会发给下面这台设备")
                .font(.system(size: 10)).foregroundStyle(.secondary)
            TextField("IP 或 IP:端口", text: $host)
                .keyboardType(.numbersAndPunctuation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(size: 13, design: .monospaced))
                .padding(.horizontal, 10).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 10).fill(CL.card))
            Button {
                Task { await connect() }
            } label: {
                HStack {
                    Label(connecting ? "连接中…" : "连接", systemImage: "cable.connector")
                    Spacer()
                    if connecting { ProgressView() }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.vertical, 9)
                .padding(.horizontal, 12)
            }
            .buttonStyle(.plain)
            .disabled(connecting || host.trimmingCharacters(in: .whitespaces).isEmpty)
            .background(RoundedRectangle(cornerRadius: 10).fill(CL.blue))
            Text("端口留空自动试 9876 → 5555。车机需开「无线调试」，首次连接要在车机上点「允许调试」。")
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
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

    // MARK: 业务

    private func load() async {
        guard adb.isConnected else { status = nil; return }
        loading = true
        defer { loading = false }
        do {
            status = try await adb.loadAccessibility()
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    private func apply(_ on: Bool) async {
        guard adb.isConnected, !applying else { return }
        applying = true
        defer { applying = false }
        let before = status
        do {
            let fresh = try await adb.setAccessibility(on)
            status = fresh
            failure = nil
            if on {
                opLog.add("开启车机无障碍", detail: fresh.ready ? "CarLink 遥控服务已启用，飞鼠可用" : "已下发，未确认")
                flash(fresh.ready ? "无障碍已开启，飞鼠可用" : "已下发，车机未确认")
            } else {
                opLog.add("关闭车机无障碍", detail: "已移除 CarLink 遥控服务")
                flash("已关闭")
            }
        } catch {
            failure = error.localizedDescription
            opLog.add(on ? "开启车机无障碍失败" : "关闭车机无障碍失败",
                      detail: error.localizedDescription, ok: false)
            flash(error.localizedDescription)
            if let before { status = before }
        }
    }

    private func connect() async {
        let text = host.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        let parts = text.split(separator: ":")
        let h = parts.first.map(String.init) ?? text
        let p = parts.count > 1 ? Int(parts[1]) : nil
        connecting = true
        defer { connecting = false }
        failure = nil
        do {
            if let p {
                try await adb.connect(host: h, port: p)
            } else {
                try await adb.connectAuto(host: h)
            }
            await load()
        } catch {
            failure = error.localizedDescription
        }
    }

    private func flash(_ s: String) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
            if toast == s { toast = nil }
        }
    }
}

// MARK: - 说明

struct AdbAccessibilityHelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("这一页做什么") {
                    Text("把车机端 CarLink 的无障碍服务（设置里叫「CarLink 电视遥控」）打开。飞鼠要靠它把位移、点击、滚动落到车机界面上。")
                }
                Section("命令") {
                    Text("settings put secure enabled_accessibility_services …/com.zood.carlink.InputService")
                        .font(.system(size: 11, design: .monospaced))
                    Text("settings put secure accessibility_enabled 1")
                        .font(.system(size: 11, design: .monospaced))
                }
                Section("安全") {
                    Text("已经在用的其它无障碍服务会被保留：开启时追加，关闭时只摘掉 CarLink 那一条。")
                    Text("关掉后飞鼠立刻失效，其它 ADB 功能（截图、启动应用、安装等）不受影响。")
                }
                Section("连不上") {
                    Text("车机需开「无线调试」并点「允许调试」。K706 的 adbd 在 9876，多数盒子是 5555。")
                }
            }
            .navigationTitle("车机无障碍说明")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("知道了") { dismiss() }
                }
            }
        }
    }
}
