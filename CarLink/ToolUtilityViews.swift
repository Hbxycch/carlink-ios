import SwiftUI
import UIKit

// MARK: - 屏幕控制（截图 / 电视屏幕开关）
//
// 电视端能做的只有「截一张当前画面」和「发 WAKEUP / SLEEP 键」——
// 亮度调节各家 ROM 实现不一（有的走 /sys 节点、有的被 TV 输入源接管），
// 首版不做，避免给出一个点了没反应的滑块。

@MainActor
struct ScreenToolsView: View {
    @EnvironmentObject var conn: ConnectionStore

    @State private var image: UIImage?
    @State private var meta = ""
    @State private var busy = false
    @State private var toast: String?
    @State private var screenOn = true

    var body: some View {
        List {
            Section {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                    if !meta.isEmpty {
                        Text(meta).font(.caption2).foregroundStyle(.secondary)
                    }
                } else {
                    Text("还没有截图。点下面「截取当前画面」拉一张。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("当前画面")
            }

            Section {
                Button {
                    capture()
                } label: {
                    HStack {
                        Label("截取当前画面", systemImage: "camera.viewfinder")
                        Spacer()
                        if busy { ProgressView() }
                    }
                }
                .disabled(busy || conn.client == nil)

                Button {
                    power(!screenOn)
                } label: {
                    Label(screenOn ? "关掉电视屏幕" : "点亮电视屏幕",
                          systemImage: screenOn ? "moon.zzz" : "sun.max")
                }
                .disabled(conn.client == nil)
            } footer: {
                Text("熄屏走 KEYCODE_SLEEP(223) / WAKEUP(224)。部分电视把这些键交给输入源处理，不一定有反应；有 HDMI-CEC 的设备可能连带关掉外接盒子。")
            }

            Section("说明") {
                Text("电视画面 4K 时 PNG 可能 2~4 MB，走 WiFi 拉取约 1~3 秒。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("屏幕控制")
        .navigationBarTitleDisplayMode(.inline)
        .overlay(alignment: .bottom) { toastBar }
    }

    private var toastBar: some View {
        Group {
            if let toast {
                Text(toast)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(Color.black.opacity(0.78)))
                    .padding(.bottom, 20)
            }
        }
    }

    private func capture() {
        guard let client = conn.client, !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let shot = try await client.captureScreen()
                image = UIImage(data: shot.data)
                meta = "\(shot.width)×\(shot.height) · \(Fmt.bytes(Int64(shot.data.count)))"
                    + (shot.isLive ? " · 现场截屏" : " · 最近一张（ADB 不可用）")
            } catch {
                flash(TransferTabView.errorText(error))
            }
        }
    }

    private func power(_ on: Bool) {
        guard let client = conn.client else { return }
        Task {
            do {
                try await client.screenPower(on: on)
                screenOn = on
                flash(on ? "已发送点亮指令" : "已发送熄屏指令")
            } catch {
                flash("失败：\(TransferTabView.errorText(error))")
            }
        }
    }

    private func flash(_ s: String) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if toast == s { toast = nil }
        }
    }
}

// MARK: - 系统维护（重启 / 无线 ADB / 日志 / 性能）
//
// 关机不做：Android TV 上 `reboot -p` 在部分盒子会直接掉电、遥控唤不醒，
// 只保留「重启」，且必须二次确认（与设计图 6A 一致）。

@MainActor
struct SystemToolsView: View {
    @EnvironmentObject var conn: ConnectionStore

    @State private var adb: [String: Any]?
    @State private var busy = false
    @State private var confirmReboot = false
    @State private var output: OutputBox?
    @State private var toast: String?

    struct OutputBox: Identifiable {
        let id = UUID()
        let title: String
        let text: String
    }

    var body: some View {
        List {
            Section {
                HStack {
                    Label("无线 ADB", systemImage: "bolt.horizontal")
                    Spacer()
                    if let adb {
                        let ok = (adb["adb"] as? Bool) ?? false
                        Text(ok ? "在线" : "未连接")
                            .font(.footnote)
                            .foregroundStyle(ok ? CL.okText : .secondary)
                    } else {
                        Text("—").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let adb, let port = adb["port"] as? NSNumber, port.intValue > 0 {
                    Text("端口 \(port.intValue)")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Button("刷新状态") { loadAdb() }
            } header: {
                Text("通道")
            } footer: {
                Text("飞鼠与按键不依赖 ADB；但抓日志、装应用、部分机型的熄屏键需要它在线。")
            }

            Section("诊断") {
                actionRow("抓最近 200 行日志", icon: "doc.text.magnifyingglass") {
                    run("日志", "logcat -d -t 200")
                }
                actionRow("内存与进程概况", icon: "memorychip") {
                    run("性能", "dumpsys meminfo | head -30")
                }
                actionRow("存储占用", icon: "internaldrive") {
                    run("存储", "df -h /data /sdcard")
                }
                actionRow("机型与系统版本", icon: "info.circle") {
                    run("系统", "getprop ro.product.model; getprop ro.build.version.release; getprop ro.build.display.id")
                }
            }

            Section {
                Button(role: .destructive) {
                    confirmReboot = true
                } label: {
                    Label("重启电视", systemImage: "arrow.clockwise")
                }
                .disabled(busy || conn.client == nil)
            } header: {
                Text("电源")
            } footer: {
                Text("先回执再执行，约 30 秒重新上线。关掉电源键没有做：部分盒子 reboot -p 之后遥控唤不醒。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("系统维护")
        .navigationBarTitleDisplayMode(.inline)
        .task { loadAdb() }
        .alert("确认重启电视？", isPresented: $confirmReboot) {
            Button("重启", role: .destructive) { reboot() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("正在播放的内容会立刻中断。")
        }
        .sheet(item: $output) { box in
            NavigationStack {
                ScrollView {
                    Text(box.text.isEmpty ? "（无输出）" : box.text)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
                .navigationTitle(box.title)
                .navigationBarTitleDisplayMode(.inline)
            }
            .presentationDetents([.medium, .large])
        }
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast).font(.footnote.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(Color.black.opacity(0.78)))
                    .padding(.bottom, 20)
            }
        }
    }

    private func actionRow(_ title: String, icon: String, run body: @escaping () -> Void) -> some View {
        Button(action: body) {
            Label(title, systemImage: icon)
        }
        .disabled(busy || conn.client == nil)
    }

    private func loadAdb() {
        guard let client = conn.client else { return }
        Task {
            adb = try? await client.adbStatus()
        }
    }

    private func run(_ title: String, _ cmd: String) {
        guard let client = conn.client, !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let r = try await client.runAdbShell(command: cmd)
                let out = r["output"] as? String ?? "\(r)"
                output = OutputBox(title: title, text: out)
            } catch {
                output = OutputBox(title: title, text: "执行失败：\(TransferTabView.errorText(error))")
            }
        }
    }

    private func reboot() {
        guard let client = conn.client else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await client.rebootCar()
                toast = "重启指令已下发"
            } catch {
                toast = "失败：\(TransferTabView.errorText(error))"
            }
        }
    }
}

// MARK: - 开发调试（命令行）
//
// 与「快捷指令」的区别：那边是存下来的固定指令，这边是随手敲一条看输出。
// 全部走车机端 /api/device/shell（本地 root adbd 回环）。

@MainActor
struct ConsoleView: View {
    @EnvironmentObject var conn: ConnectionStore

    @State private var command = ""
    @State private var output = ""
    @State private var busy = false
    @State private var history: [String] = []

    private static let key = "console.history.v1"

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                Text(output.isEmpty ? "输入命令后执行，输出会显示在这里。" : output)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .background(CL.card)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 14)

            if !history.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(history.prefix(6), id: \.self) { h in
                            Button {
                                command = h
                            } label: {
                                Text(h)
                                    .font(.system(.caption2, design: .monospaced))
                                    .lineLimit(1)
                                    .padding(.horizontal, 9).padding(.vertical, 5)
                                    .background(Capsule().fill(CL.blueBg))
                                    .foregroundStyle(CL.blueInk)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .padding(.top, 8)
            }

            HStack(spacing: 8) {
                TextField("如 dumpsys window | head", text: $command)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(.footnote, design: .monospaced))
                    .padding(.horizontal, 10).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 10).fill(CL.page))
                    .onSubmit { run() }
                Button {
                    run()
                } label: {
                    if busy {
                        ProgressView()
                    } else {
                        Image(systemName: "play.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy || command.trimmingCharacters(in: .whitespaces).isEmpty || conn.client == nil)
            }
            .padding(14)
        }
        .background(CL.page)
        .navigationTitle("命令行")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { history = UserDefaults.standard.stringArray(forKey: Self.key) ?? [] }
    }

    private func run() {
        let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty, let client = conn.client, !busy else { return }
        busy = true
        output = "$ \(cmd)\n执行中…"
        Task {
            defer { busy = false }
            do {
                let r = try await client.runAdbShell(command: cmd)
                let out = r["output"] as? String ?? ""
                let ms = (r["ms"] as? NSNumber)?.intValue ?? 0
                output = "$ \(cmd)\n" + (out.isEmpty ? "（无输出）" : out) + "\n\n— \(ms) ms"
                remember(cmd)
            } catch {
                output = "$ \(cmd)\n失败：\(TransferTabView.errorText(error))"
            }
        }
    }

    private func remember(_ cmd: String) {
        var list = history.filter { $0 != cmd }
        list.insert(cmd, at: 0)
        history = Array(list.prefix(12))
        UserDefaults.standard.set(history, forKey: Self.key)
    }
}
