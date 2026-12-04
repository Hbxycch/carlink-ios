import SwiftUI

// MARK: - ADB 工具 · 打开设置
//
// 车机上有两套设置：
//  - 厂商「车机设置」com.qf.carsettings/.activity.CarSettingsActivity（用户眼里的设置）
//  - Android 系统设置 android.settings.SETTINGS（开发者选项、无线调试在那边）
// 全部走 adbd，不依赖车机端 CarLink 服务是否在线。

struct AdbSettingsView: View {
    @EnvironmentObject var adb: AdbClient
    @EnvironmentObject var opLog: AdbOpLog

    @State private var busy: String?
    @State private var result: Outcome?
    @State private var toast: String?
    @State private var showSwitcher = false
    @State private var host = ""
    @State private var connecting = false
    @State private var failure: String?

    private struct Outcome: Equatable {
        let title: String
        let ok: Bool
        let text: String
        let ms: Int
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                headerCard
                if adb.isConnected {
                    actionCard
                    if let result { resultCard(result) }
                    tipCard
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
        .navigationTitle("打开设置")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showSwitcher) {
            AdbDeviceSwitchSheet().environmentObject(adb)
        }
        .overlay(alignment: .bottom) { toastBar }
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
                Image(systemName: "gearshape")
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
                Text(adb.isConnected ? "\(adb.host):\(adb.port)" : "设置页命令只发给当前设备")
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

    // MARK: 两个入口

    private var actionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("打开哪一套设置").font(.system(size: 12, weight: .semibold))
            row(id: "car", title: "车机设置", sub: "com.qf.carsettings · 车辆 / 显示 / 音量",
                icon: "car.side", tint: CL.blue)
            row(id: "system", title: "Android 设置", sub: "android.settings · 开发者选项 / 无线调试",
                icon: "gearshape.2", tint: CL.okText)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
    }

    private func row(id: String, title: String, sub: String, icon: String, tint: Color) -> some View {
        Button {
            Task { await open(system: id == "system", title: title) }
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9)
                        .fill(tint.opacity(0.12))
                        .frame(width: 34, height: 34)
                    Image(systemName: icon)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(tint)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(sub)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 4)
                if busy == id {
                    ProgressView().scaleEffect(0.8)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
            .background(RoundedRectangle(cornerRadius: 11).fill(Color.secondary.opacity(0.07)))
        }
        .buttonStyle(.plain)
        .disabled(busy != nil)
    }

    // MARK: 结果

    private func resultCard(_ r: Outcome) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: r.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(r.ok ? CL.okText : CL.red)
                Text(r.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(r.ok ? Color.primary : CL.red)
                Spacer()
                if r.ms > 0 {
                    Text("\(r.ms) ms").font(.system(size: 9.5)).foregroundStyle(.tertiary)
                }
            }
            Text(r.text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(8)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
    }

    private var tipCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("说明").font(.system(size: 11, weight: .semibold))
            Text("设置会在车机屏幕上打开，手机这边只负责下发命令，看不到设置界面。")
                .font(.system(size: 10)).foregroundStyle(.secondary)
            Text("车机上没装厂商设置时会自动回退到 Android 设置；两个都失败才报错。")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
    }

    private var failureCard: some View {
        Group {
            if let failure {
                VStack(alignment: .leading, spacing: 4) {
                    Text("打开失败").font(.system(size: 11, weight: .semibold)).foregroundStyle(CL.red)
                    Text(failure).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14).fill(CL.red.opacity(0.08)))
            }
        }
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

    private func open(system: Bool, title: String) async {
        guard busy == nil else { return }
        busy = system ? "system" : "car"
        defer { busy = nil }
        let t0 = Date()
        do {
            let msg = try await adb.openSettings(system: system)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            result = Outcome(title: msg, ok: true, text: system
                            ? "am start -a android.settings.SETTINGS"
                            : "am start -n com.qf.carsettings/.activity.CarSettingsActivity", ms: ms)
            opLog.add(title, detail: "\(msg) · \(adb.host):\(adb.port)")
            flash(msg)
        } catch {
            let text = (error as? AdbError)?.errorDescription ?? error.localizedDescription
            result = Outcome(title: "打开失败", ok: false, text: text,
                            ms: Int(Date().timeIntervalSince(t0) * 1000))
            opLog.add("打开设置失败", detail: text, ok: false)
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
        } catch {
            failure = error.localizedDescription
        }
    }

    private func flash(_ s: String) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if toast == s { toast = nil }
        }
    }
}
