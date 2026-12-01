import SwiftUI
import UIKit

// MARK: - 遥控器（方向 / OK / 音量 / 主页 / 返回 / 菜单 / 输入源 / 电源）
//
// 全部走车机端 /api/input/key，由电视端映射成 keyevent。
// 主页 / 返回 / 最近任务优先用无障碍 performGlobalAction（即使无线 ADB 关着也能用），
// 其余按键走本地 root adbd —— 电视上这些键本来就该由系统处理，不需要光标。

@MainActor
struct RemoteControlView: View {
    @EnvironmentObject var conn: ConnectionStore

    @State private var toast: String?
    @State private var busy = false
    @State private var showPowerConfirm = false
    @State private var autoRepeat: Task<Void, Never>?

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                topRow
                dpad
                navRow
                mediaRow
                volumeRow
                footnote
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(CL.page)
        .navigationTitle("遥控器")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { autoRepeat?.cancel() }
        .alert("电源", isPresented: $showPowerConfirm) {
            Button("熄屏", role: .destructive) { send("sleep") }
            Button("点亮") { send("wakeup") }
            Button("取消", role: .cancel) {}
        } message: {
            Text("走 KEYCODE_SLEEP / WAKEUP。部分电视把这组键交给输入源处理，可能没有反应。")
        }
        .overlay(alignment: .bottom) {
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

    // MARK: 布局

    private var topRow: some View {
        HStack(spacing: 10) {
            capButton("电源", icon: "power", tint: CL.red) { showPowerConfirm = true }
            capButton("输入源", icon: "rectangle.on.rectangle") { send("input") }
        }
    }

    private var dpad: some View {
        ZStack {
            Circle()
                .fill(CL.card)
                .overlay(Circle().stroke(CL.line, lineWidth: 0.8))
                .shadow(color: Color.black.opacity(0.06), radius: 8, y: 3)

            // 环形方向区
            VStack {
                arrow("chevron.up", "up")
                Spacer()
                arrow("chevron.down", "down")
            }
            .padding(.vertical, 18)
            HStack {
                arrow("chevron.left", "left")
                Spacer()
                arrow("chevron.right", "right")
            }
            .padding(.horizontal, 18)

            Button {
                send("ok")
            } label: {
                ZStack {
                    Circle().fill(CL.blue.opacity(0.12)).frame(width: 92, height: 92)
                    Circle().stroke(CL.blue.opacity(0.4), lineWidth: 1).frame(width: 92, height: 92)
                    Text("OK")
                        .font(.system(size: 19, weight: .semibold, design: .rounded))
                        .foregroundStyle(CL.blue)
                }
            }
            .buttonStyle(.plain)
        }
        .frame(width: 268, height: 268)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }

    private func arrow(_ icon: String, _ key: String) -> some View {
        Button {
            send(key)
        } label: {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 62, height: 50)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var navRow: some View {
        HStack(spacing: 10) {
            capButton("主页", icon: "house") { send("home") }
            capButton("返回", icon: "arrow.uturn.backward") { send("back") }
            capButton("菜单", icon: "list.bullet") { send("menu") }
            capButton("最近", icon: "rectangle.stack") { send("recents") }
        }
    }

    private var mediaRow: some View {
        HStack(spacing: 10) {
            capButton("快退", icon: "backward.fill") { send("rw") }
            capButton("播放", icon: "playpause.fill") { send("playpause") }
            capButton("快进", icon: "forward.fill") { send("ff") }
            capButton("静音", icon: "speaker.slash") { send("mute") }
        }
    }

    private var volumeRow: some View {
        HStack(spacing: 10) {
            holdButton("音量 −", icon: "speaker.minus") { send("voldown", hold: true) }
            holdButton("音量 +", icon: "speaker.plus") { send("volup", hold: true) }
        }
    }

    private var footnote: some View {
        Text("长按音量键可连续调节。主页 / 返回 / 最近任务走无障碍全局动作，不依赖无线 ADB；其余按键需要电视端 ADB 通道在线。")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
    }

    // MARK: 按钮样式

    private func capButton(_ title: String, icon: String, tint: Color? = nil,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 16, weight: .medium))
                Text(title).font(.system(size: 10, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
            .foregroundStyle(tint ?? .primary)
            .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(CL.card))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(CL.line, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
    }

    /// 按住连发（音量键最需要）
    private func holdButton(_ title: String, icon: String,
                            action: @escaping (String, Bool) -> Void) -> some View {
        let name = title.contains("+") ? "volup" : "voldown"
        return Button {
            action(name, true)
        } label: {
            Label(title, systemImage: icon)
                .font(.footnote.weight(.medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(CL.card))
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(CL.line, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.45)
                .onEnded { _ in
                    autoRepeat?.cancel()
                    autoRepeat = Task {
                        for _ in 0..<12 {
                            if Task.isCancelled { return }
                            await MainActor.run { _ = action(name, false) }
                            try? await Task.sleep(nanoseconds: 160_000_000)
                        }
                    }
                }
        )
    }

    // MARK: 发送

    private func send(_ key: String, hold: Bool = false) {
        guard let client = conn.client else {
            flash("未连接电视")
            return
        }
        if busy && !hold { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                _ = try await client.inputKey(key)
            } catch {
                flash(TransferTabView.errorText(error))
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
