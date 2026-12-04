import SwiftUI

// MARK: - ADB 工具 · 屏幕密度
//
// 设计稿：design/monitor/屏幕密度与设备切换_设计图_v1.html
// 命令：wm density <值> / wm density reset，全部发给「当前设备」。
// 换设备 = 断开 + 连新，不做多设备并行。

struct AdbDensityView: View {
    @EnvironmentObject var adb: AdbClient
    @EnvironmentObject var opLog: AdbOpLog

    @State private var density: AdbDensity?
    @State private var loading = false
    @State private var failure: String?
    @State private var selected = 200
    @State private var customOn = false
    @State private var customText = ""
    @State private var applying = false

    @State private var undo: UndoState?
    @State private var undoToken = 0
    @State private var remain = 0

    @State private var toast: String?
    @State private var showSwitcher = false
    @State private var showHelp = false

    @State private var host = ""
    @State private var connecting = false

    private static let presets = [160, 200, 240, 280, 320]
    private static let commonCustom = [200, 240, 270]
    private static let undoSeconds = 30

    private struct UndoState: Equatable {
        /// 应用前的覆盖值；nil 表示改前没有覆盖，撤销等价于 reset
        var previous: Int?
        var applied: Int
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                headerCard
                if adb.isConnected {
                    valueCard
                    if customOn { customCard }
                    presetCard
                    actionCard
                    if let undo { undoBar(undo) }
                    tipCard
                    if let failure { failureCard(failure) }
                    historyLink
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
        .navigationTitle("屏幕密度")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showHelp = true } label: { Image(systemName: "questionmark.circle") }
            }
        }
        .sheet(isPresented: $showSwitcher) {
            AdbDeviceSwitchSheet().environmentObject(adb)
        }
        .sheet(isPresented: $showHelp) { AdbDensityHelpSheet() }
        .overlay(alignment: .bottom) { toastBar }
        .task { await load() }
        .task(id: undoToken) { await runUndoTimer() }
        .onAppear {
            if host.isEmpty, let d = AdbClient.loadDevices().first { host = d.address }
        }
    }

    // MARK: 页头设备条

    private var headerCard: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(adb.isConnected ? CL.green.opacity(0.14) : Color.secondary.opacity(0.12))
                    .frame(width: 34, height: 34)
                Image(systemName: "display")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(adb.isConnected ? CL.green : Color.secondary)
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
                Text(adb.isConnected ? "\(adb.host):\(adb.port)" : "命令只对当前设备生效")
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

    // MARK: 读值

    private var valueCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("当前生效密度")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if loading { ProgressView().scaleEffect(0.7) }
                else if let d = density, d.effective > 0 {
                    Text("dpi").font(.system(size: 9)).foregroundStyle(.tertiary)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(density.map { "\($0.effective)" } ?? "—")
                    .font(.system(size: 34, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text("dpi").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 2) {
                    Text("物理 \(density?.physical ?? 0)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text("覆盖 \(density?.override.map(String.init) ?? "—")")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            Text(valueSubtitle)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(13)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2).fill(CL.blue).frame(width: 3)
        }
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
    }

    private var valueSubtitle: String {
        guard let d = density else { return "读取中，或点下方「重试」" }
        if let o = d.override {
            return "系统覆盖值 \(o) dpi · 物理 \(d.physical) dpi"
        }
        return "来自物理密度，未做覆盖"
    }

    // MARK: 自定义

    private var customCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("自定义密度").font(.system(size: 11, weight: .semibold))
                Spacer()
                Text("72–640 整数").font(.system(size: 9)).foregroundStyle(.tertiary)
            }
            HStack(spacing: 6) {
                TextField("输入 dpi", text: $customText)
                    .keyboardType(.numberPad)
                    .font(.system(size: 15, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 9).fill(CL.card))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(
                        customText.isEmpty || applyValue != nil ? CL.line : CL.red, lineWidth: 0.8))
                Text("dpi").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                Text("常用").font(.system(size: 9)).foregroundStyle(.tertiary)
                ForEach(Self.commonCustom, id: \.self) { v in
                    Button { customText = "\(v)" } label: {
                        Text("\(v)")
                            .font(.system(size: 10, design: .monospaced))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(Color.secondary.opacity(0.10)))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            if !customText.isEmpty, applyValue == nil {
                Text("超出 72–640，车机会拒绝")
                    .font(.system(size: 9.5)).foregroundStyle(.red)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
    }

    // MARK: 预设

    private var presetCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("预设档位").font(.system(size: 11, weight: .semibold))
                Spacer()
                Text("点一下选中，再点「应用」").font(.system(size: 9)).foregroundStyle(.tertiary)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                ForEach(Self.presets, id: \.self) { v in
                    chip(String(v), hint(v), on: !customOn && selected == v, isCurrent: density?.effective == v) {
                        customOn = false
                        selected = v
                    }
                }
                chip("自定义", customOn ? "手输 dpi" : "72–640",
                     on: customOn, isCurrent: false) {
                    customOn = true
                    if customText.isEmpty, let e = density?.effective { customText = "\(e)" }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
    }

    private func chip(_ title: String, _ sub: String, on: Bool, isCurrent: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                HStack(spacing: 3) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    if isCurrent {
                        Text("当前")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(CL.blue)
                            .padding(.horizontal, 3).padding(.vertical, 1)
                            .background(Capsule().fill(CL.blue.opacity(0.14)))
                    }
                }
                Text(sub).font(.system(size: 8)).foregroundStyle(.tertiary).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 10).fill(on ? CL.blue.opacity(0.10) : CL.page))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(on ? CL.blue : Color.clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func hint(_ v: Int) -> String {
        switch v {
        case 160: return "更大图标"
        case 200: return "界面变小"
        case 240: return "接近手机"
        case 280: return "更紧凑"
        case 320: return "极紧凑"
        default: return ""
        }
    }

    // MARK: 动作

    private var actionCard: some View {
        VStack(spacing: 8) {
            Button {
                guard let v = applyValue else { return }
                Task { await apply(v) }
            } label: {
                HStack {
                    Text(applyLabel)
                    Spacer()
                    if applying { ProgressView().tint(.white) }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12).padding(.vertical, 10)
            }
            .buttonStyle(.plain)
            .background(RoundedRectangle(cornerRadius: 11).fill(canApply ? CL.blue : Color.secondary.opacity(0.35)))
            .disabled(!canApply || applying)

            Button {
                Task { await reset() }
            } label: {
                HStack {
                    Text("恢复默认（wm density reset）")
                    Spacer()
                    Image(systemName: "arrow.uturn.backward")
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(density?.override == nil ? Color.secondary.opacity(0.5) : CL.blue)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 11).fill(CL.blue.opacity(density?.override == nil ? 0.04 : 0.10)))
            }
            .buttonStyle(.plain)
            .disabled(applying || density?.override == nil)
        }
    }

    private var applyValue: Int? {
        if customOn {
            let t = customText.trimmingCharacters(in: .whitespaces)
            guard let v = Int(t), AdbClient.densityRange.contains(v) else { return nil }
            return v
        }
        return selected
    }

    private var canApply: Bool {
        guard let v = applyValue, let d = density else { return false }
        return v != d.effective
    }

    private var applyLabel: String {
        guard let v = applyValue else { return "应用密度" }
        guard let d = density else { return "应用密度 \(v)" }
        if v == d.effective { return "已是 \(v) dpi" }
        return "应用密度 \(v)"
    }

    // MARK: 撤销

    private func undoBar(_ u: UndoState) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("已应用 \(u.applied) dpi")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                Text(remain > 0 ? "\(remain) 秒内可撤销，超时后只能手动「恢复默认」" : "撤销窗口已过")
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(2)
                ProgressView(value: Double(max(remain, 0)), total: Double(Self.undoSeconds))
                    .tint(CL.green)
                    .scaleEffect(x: 1, y: 0.7, anchor: .center)
            }
            Spacer(minLength: 2)
            Button {
                Task { await undoChange() }
            } label: {
                Text("撤销")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Capsule().fill(Color.white.opacity(0.16)))
            }
            .buttonStyle(.plain)
            .disabled(applying)
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 13).fill(Color.black.opacity(0.82)))
    }

    private func runUndoTimer() async {
        guard undo != nil else { remain = 0; return }
        remain = Self.undoSeconds
        while remain > 0 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if Task.isCancelled { return }
            remain -= 1
        }
        if !Task.isCancelled {
            withAnimation { undo = nil }
            remain = 0
        }
    }

    // MARK: 提示 / 失败 / 记录

    private var tipCard: some View {
        Text("改的是系统 overlay，重启车机后仍然生效；要回到出厂密度必须点「恢复默认」。")
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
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
                    .font(.system(size: 10.5))
                Button("一键恢复默认") { Task { await reset() } }
                    .font(.system(size: 10.5))
            }
            .buttonStyle(.bordered)
            Text("排查：① 车机无线调试是否还连着 ② 车机是否在弹「允许调试」 ③ 端口 K706 用 9876、多数盒子用 5555")
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 12).fill(CL.red.opacity(0.08)))
    }

    private var historyLink: some View {
        NavigationLink { AdbDensityHistoryView() } label: {
            HStack {
                Image(systemName: "clock.arrow.circlepath")
                Text("密度变更记录").font(.system(size: 11.5))
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            .foregroundStyle(CL.blue)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 12).fill(CL.card))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(CL.line, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
    }

    // MARK: 未连接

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
        guard adb.isConnected else { density = nil; return }
        loading = true
        defer { loading = false }
        let t0 = Date()
        do {
            let d = try await adb.loadDensity()
            density = d
            selected = d.effective
            let inPreset = Self.presets.contains(d.effective)
            customOn = !inPreset && d.effective > 0
            if customOn { customText = "\(d.effective)" }
            failure = nil
        } catch {
            failure = "\(error.localizedDescription)（已等 \(Int(Date().timeIntervalSince(t0))) 秒）"
        }
    }

    private func apply(_ value: Int) async {
        guard let cur = density, !applying else { return }
        applying = true
        defer { applying = false }
        do {
            let fresh = try await adb.setDensity(value)
            density = fresh
            undo = UndoState(previous: cur.override, applied: fresh.effective)
            undoToken += 1
            failure = nil
            opLog.add("调整屏幕密度", detail: "\(cur.effective) → \(fresh.effective) dpi")
            flash("已改为 \(fresh.effective) dpi")
        } catch {
            failure = error.localizedDescription
            opLog.add("调整屏幕密度失败", detail: error.localizedDescription, ok: false)
            flash(error.localizedDescription)
        }
    }

    private func reset() async {
        guard !applying else { return }
        let cur = density
        applying = true
        defer { applying = false }
        do {
            let fresh = try await adb.resetDensity()
            density = fresh
            undo = UndoState(previous: cur?.override, applied: fresh.effective)
            undoToken += 1
            selected = fresh.effective
            customOn = !Self.presets.contains(fresh.effective)
            failure = nil
            opLog.add("恢复默认密度", detail: "覆盖 \(cur?.override.map(String.init) ?? "无") → 系统 \(fresh.effective) dpi")
            flash("已恢复系统密度")
        } catch {
            failure = error.localizedDescription
            opLog.add("恢复默认密度失败", detail: error.localizedDescription, ok: false)
            flash(error.localizedDescription)
        }
    }

    private func undoChange() async {
        guard let u = undo, !applying else { return }
        applying = true
        defer { applying = false }
        do {
            let fresh: AdbDensity
            if let prev = u.previous {
                fresh = try await adb.setDensity(prev)
            } else {
                fresh = try await adb.resetDensity()
            }
            density = fresh
            selected = fresh.effective
            customOn = !Self.presets.contains(fresh.effective)
            if customOn { customText = "\(fresh.effective)" }
            opLog.add("撤销密度修改", detail: "恢复为 \(fresh.effective) dpi")
            undo = nil
            remain = 0
            failure = nil
            flash("已撤销")
        } catch {
            flash(error.localizedDescription)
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

// MARK: - 设备切换面板

struct AdbDeviceSwitchSheet: View {
    @EnvironmentObject var adb: AdbClient
    @Environment(\.dismiss) private var dismiss

    @State private var host = ""
    @State private var portText = ""
    @State private var busy = false
    @State private var failure: String?
    @State private var recent = AdbClient.loadDevices()
    @State private var pending: AdbRecentDevice?
    @State private var confirmOn = false

    var body: some View {
        NavigationStack {
            List {
                if adb.isConnected {
                    Section {
                        HStack(spacing: 10) {
                            Image(systemName: "display").foregroundStyle(CL.green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(adb.deviceInfo?.displayName ?? "当前设备")
                                    .font(.subheadline.weight(.medium))
                                Text("\(adb.host):\(adb.port)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("在用")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(CL.okText)
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(Capsule().fill(CL.green.opacity(0.14)))
                        }
                    } header: {
                        Text("当前设备")
                    }
                }

                Section {
                    HStack(spacing: 8) {
                        TextField("192.168.6.42", text: $host)
                            .keyboardType(.numbersAndPunctuation)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(size: 13, design: .monospaced))
                        Divider().frame(height: 18)
                        TextField("自动", text: $portText)
                            .keyboardType(.numberPad)
                            .frame(width: 58)
                            .font(.system(size: 13, design: .monospaced))
                    }
                    Button {
                        Task { await connect(host: trimmedHost, port: explicitPort) }
                    } label: {
                        HStack {
                            Label("连接", systemImage: "cable.connector")
                            Spacer()
                            if busy { ProgressView().scaleEffect(0.8) }
                        }
                    }
                    .disabled(busy || trimmedHost.isEmpty)
                } header: {
                    Text("手动输入")
                } footer: {
                    Text("端口留空自动试 9876 → 5555，两个都不通会分别报错。切换会断开当前这条 ADB 会话。")
                }

                Section {
                    if recent.isEmpty {
                        Text("连接过的设备会出现在这里")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        ForEach(recent) { d in
                            Button {
                                guard d.address != "\(adb.host):\(adb.port)" || !adb.isConnected else {
                                    dismiss(); return
                                }
                                pending = d
                                confirmOn = true
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "desktopcomputer")
                                        .foregroundStyle(d.address == "\(adb.host):\(adb.port)" && adb.isConnected
                                                         ? CL.green : CL.blue)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(d.name.isEmpty ? d.host : d.name)
                                            .font(.system(size: 12.5, weight: .medium))
                                            .foregroundStyle(.primary)
                                        Text("\(d.address) · \(ago(d.lastAt))")
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("切换")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(CL.blue)
                                }
                            }
                        }
                    }
                } header: {
                    Text("最近设备")
                } footer: {
                    if !recent.isEmpty {
                        Button("清除最近设备记录") {
                            AdbClient.clearDevices()
                            recent = []
                        }
                        .font(.system(size: 10.5))
                    }
                }

                if let failure {
                    Section {
                        Text(failure).font(.system(size: 11)).foregroundStyle(.red)
                    } header: {
                        Text("失败原因")
                    }
                }
            }
            .navigationTitle("切换设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .alert("切换设备？", isPresented: $confirmOn, presenting: pending) { d in
                Button("取消", role: .cancel) {}
                Button("断开并连接") { Task { await connect(host: d.host, port: d.port) } }
            } message: { d in
                Text("将断开 \(adb.host):\(adb.port)，改连 \(d.address)。正在执行的操作会中断。")
            }
            .onAppear {
                if host.isEmpty {
                    if adb.isConnected { host = adb.host; portText = "\(adb.port)" }
                    else if let d = recent.first { host = d.host; portText = "\(d.port)" }
                }
            }
        }
    }

    private var trimmedHost: String {
        host.trimmingCharacters(in: .whitespaces)
    }

    private var explicitPort: Int? {
        let t = portText.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        guard let p = Int(t), p > 0, p <= 65535 else { return nil }
        return p
    }

    private func connect(host: String, port: Int?) async {
        guard !host.isEmpty else { return }
        busy = true
        defer { busy = false }
        failure = nil
        do {
            if let port {
                try await adb.connect(host: host, port: port)
            } else {
                try await adb.connectAuto(host: host)
            }
            AdbClient.upsertDevice(host: adb.host, port: adb.port, name: adb.deviceInfo?.displayName ?? "")
            recent = AdbClient.loadDevices()
            dismiss()
        } catch {
            failure = error.localizedDescription
        }
    }

    private func ago(_ d: Date) -> String {
        if d == .distantPast { return "上次连接" }
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.unitsStyle = .short
        return f.localizedString(for: d, relativeTo: Date())
    }
}

// MARK: - 密度变更记录

struct AdbDensityHistoryView: View {
    @EnvironmentObject var opLog: AdbOpLog

    private var items: [AdbOpLog.Entry] {
        opLog.items.filter { $0.title.contains("密度") }
    }

    var body: some View {
        List {
            if items.isEmpty {
                Section {
                    Text("还没有密度调整记录").font(.subheadline).foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(items) { e in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(e.title).font(.subheadline.weight(.medium))
                                    .foregroundStyle(e.ok ? Color.primary : Color.red)
                                Spacer()
                                Text(e.at.formatted(date: .abbreviated, time: .shortened))
                                    .font(.system(size: 9.5)).foregroundStyle(.secondary)
                            }
                            Text(e.detail)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                } footer: {
                    Text("最多保留 20 条，与其它 ADB 操作共用同一份日志。旧值 → 新值写在明细里，出问题可按时间回溯。")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("密度变更记录")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 说明

struct AdbDensityHelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("这一页做什么") {
                    Text("通过 ADB 直接改车机屏幕密度（wm density）。密度变小 → 界面元素变小、同屏内容更多；密度变大 → 图标更大。")
                }
                Section("两条命令") {
                    Text("wm density 200 → 把密度设为 200 dpi")
                    Text("wm density reset → 清除覆盖，回到物理密度")
                }
                Section("注意") {
                    Text("写的是系统 overlay，重启车机不会恢复。设得太小可能让界面难以操作，用「恢复默认」或 30 秒内的「撤销」回退。")
                    Text("命令只发给当前设备。换设备请用页头「切换」，会先断开旧会话。")
                }
                Section("连不上") {
                    Text("车机需开「无线调试」并点「允许调试」。K706 的 adbd 在 9876，多数盒子是 5555。")
                }
            }
            .navigationTitle("屏幕密度说明")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("知道了") { dismiss() }
                }
            }
        }
    }
}
