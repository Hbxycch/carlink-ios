import SwiftUI
import CoreMotion
import UIKit

// MARK: - 飞鼠（触摸板 + 按键面板 + 滚动条）
//
// 相对位移是这套东西的关键：手机端只发「这一帧移动了多少」，光标位置永远由电视端维护。
// 好处是手机不需要知道电视的真实分辨率，丢一两个 UDP 包也只是少走一点，
// 不会像绝对坐标那样「跳一下再被拉回来」。
//
// 手势映射：
//   滑动          → 移动光标
//   轻点          → 左键单击（等 200ms 看有没有第二下）
//   双击          → 双击（第一下的单击会被取消）
//   按住 0.45s 再拖 → 拖动（continueStroke 连续手势，Android 8+ 才跟手）
//   长按不动      → 长按（弹菜单）
//   右侧竖条      → 滚轮
//
// 触摸板铺满整块可用区域；方向键 / OK 收进「按键」面板，
// 点底部「按键」才浮在触摸板上，不占平时滑动的手势空间。
//
// 中心 OK 发的是 DPAD_CENTER 而不是「在光标处点一下」——电视 UI 的确定键与鼠标点击
// 在部分 ROM 上不等价，遥控式导航必须用真正的确定键。

@MainActor
struct AirMouseView: View {
    @EnvironmentObject var conn: ConnectionStore

    @StateObject private var mouse = AirMouseLink()
    @State private var status: InputStatus?
    @State private var loadError: String?
    @State private var toast: String?
    @State private var showSettings = false
    @State private var showKeyboard = false
    @State private var showPowerConfirm = false

    /// 触摸板手势状态
    @State private var pressStart: Date?
    @State private var lastPoint: CGPoint = .zero
    @State private var moved = false
    @State private var dragging = false
    @State private var pendingTap: Task<Void, Never>?
    /// 中央提示是否已被淡出（第一次滑动后隐藏，免得一直挡着手）
    @State private var padHintFaded = false

    /// 按键面板是否浮在触摸板上
    @State private var showPadKeys = false

    // 滚动条
    @State private var vDragActive = false
    @State private var vDragLast: CGFloat = 0

    // 横向拖动条（左右滑动 = 拖动电视画面）
    @State private var hDragActive = false
    @State private var hDragLast: CGFloat = 0

    // 陀螺仪
    @State private var gyroOn = false
    @State private var lastYaw: Double?
    @State private var lastPitch: Double?
    private let motion = CMMotionManager()

    /// 手机 1pt → 电视多少像素（电视端再乘自己的灵敏度）
    private let gain: CGFloat = 2.2

    /// 竖条与横条统一粗细（设计稿：竖条宽 = 横条高）
    private static let barThickness: CGFloat = 46

    var body: some View {
        VStack(spacing: 10) {
            header
            HStack(alignment: .top, spacing: 8) {
                pad
                scrollBar
            }
            .frame(maxHeight: .infinity)
            horizontalBar
            keyRow
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 10)
        .background(CL.padPage)
        .navigationTitle("飞鼠")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .accessibilityLabel("飞鼠设置")
            }
        }
        .task { await load() }
        .onDisappear {
            stopGyro()
            mouse.close()
            pendingTap?.cancel()
        }
        .sheet(isPresented: $showSettings) {
            AirMouseSettingsSheet(status: status) { body in
                await saveConfig(body)
            }
        }
        .sheet(isPresented: $showKeyboard) {
            NavigationStack { KeyboardInputView() }
        }
        .alert("关掉电视屏幕？", isPresented: $showPowerConfirm) {
            Button("熄屏", role: .destructive) { power(false) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("发 KEYCODE_SLEEP，部分电视会被输入源接管而不响应。")
        }
        .overlay(alignment: .bottom) { toastView }
    }

    // MARK: 顶栏

    private var header: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(status?.ready == true ? CL.green : CL.orange)
                .frame(width: 7, height: 7)
            Text(status.map { "\($0.screenW)×\($0.screenH)" } ?? "读取中…")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
            Spacer()
            HStack(spacing: 4) {
                Image(systemName: mouse.connected ? "wifi" : "wifi.slash")
                    .font(.system(size: 10, weight: .semibold))
                Text(mouse.connected ? "UDP \(status?.udpPort ?? 8081)" : (mouse.degraded ? "HTTP 兜底" : "连接中"))
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(mouse.connected ? CL.okText : .secondary)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Capsule().fill(mouse.connected ? CL.okBg : CL.blueBg.opacity(0.5)))
        }
    }

    // MARK: 触摸板（铺满整块可用区域）

    private var pad: some View {
        GeometryReader { geo in
            ZStack {
                // 手势只挂在背景层：按键面板浮在上面时，按钮优先响应，滑动依然透传
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(CL.padFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .stroke(CL.padEdge, lineWidth: 2)
                    )
                    .shadow(color: Color.black.opacity(0.06), radius: 6, y: 2)
                    .contentShape(Rectangle())
                    .gesture(padGesture)

                // 居中提示：图标 + 两行说明
                if !showPadKeys && !gyroOn {
                    padHint
                        .opacity(padHintFaded ? 0 : 1)
                        .animation(.easeOut(duration: 0.25), value: padHintFaded)
                }

                if showPadKeys {
                    padKeys(size: geo.size)
                } else if gyroOn {
                    // 面板收起时仍开着陀螺仪，给个提示
                    VStack {
                        Spacer(minLength: 0)
                        Text("陀螺仪 · 转动手机移动光标")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(CL.blue)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(Capsule().fill(CL.blueBg))
                            .padding(.bottom, 12)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 触摸板中央的占位提示：手型图标 + 两行灰色说明
    private var padHint: some View {
        VStack(spacing: 10) {
            Image(systemName: "hand.tap")
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(Color.secondary.opacity(0.55))
            VStack(spacing: 2) {
                Text("单指移动光标 · 点击触发点击")
                Text("双指触控操作")
            }
            .font(.system(size: 11))
            .foregroundStyle(Color.secondary.opacity(0.75))
            .multilineTextAlignment(.center)
        }
        .allowsHitTesting(false)
    }

    /// 浮在触摸板上的按键面板：方向键圆盘 + 中心 OK + 陀螺仪开关
    private func padKeys(size: CGSize) -> some View {
        let disc = max(148, min(size.width, size.height) * 0.86)
        return VStack(spacing: 8) {
            Spacer(minLength: 0)
            ZStack {
                // 圆盘本体不参与命中测试：空白处照样能滑动移光标，只有按钮拦触摸
                Circle()
                    .fill(CL.card.opacity(0.97))
                    .frame(width: disc, height: disc)
                    .overlay(Circle().stroke(CL.line, lineWidth: 0.8))
                    .shadow(color: Color.black.opacity(0.10), radius: 12, y: 4)
                    .allowsHitTesting(false)

                dirKey("chevron.up", "up").offset(y: -disc * 0.31)
                dirKey("chevron.down", "down").offset(y: disc * 0.31)
                dirKey("chevron.left", "left").offset(x: -disc * 0.31)
                dirKey("chevron.right", "right").offset(x: disc * 0.31)

                Button {
                    key("ok")
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color.white)
                            .frame(width: disc * 0.30, height: disc * 0.30)
                            .shadow(color: Color.black.opacity(0.08), radius: 3, y: 1)
                        Text("OK")
                            .font(.system(size: max(14, disc * 0.055), weight: .semibold, design: .rounded))
                            .foregroundStyle(CL.blue)
                    }
                }
                .buttonStyle(.plain)
            }
            .frame(width: disc, height: disc)

            Spacer(minLength: 0)
            gyroToggle
            Text("圆盘空白处滑动可移动光标")
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
        }
        .frame(width: size.width, height: size.height)
    }

    /// 面板里的陀螺仪开关（转手机移动光标）
    private var gyroToggle: some View {
        Button {
            toggleGyro()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "gyroscope")
                    .font(.system(size: 11, weight: .medium))
                Text(gyroOn ? "陀螺仪 已开" : "陀螺仪 关")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(gyroOn ? CL.blue : Color.secondary)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(Capsule().fill(gyroOn ? CL.blueBg : CL.card))
            .overlay(Capsule().stroke(gyroOn ? CL.blue.opacity(0.35) : CL.line, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
    }

    private func dirKey(_ icon: String, _ keyName: String) -> some View {
        Button {
            key(keyName)
        } label: {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(CL.blue)
                .frame(width: 38, height: 38)
                .background(Circle().fill(CL.blue.opacity(0.12)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }

    // MARK: 右侧竖条（上下滑动 · 拖动屏幕）
    //
    // 车机端 dragMove(dx, dy) 支持纵向（InputService 里 ny = clampY(dragY + dy*sens)），
    // 所以竖条能真正上下拖动画面，和底部横条是同一条 continueStroke 通道。
    //
    // 顶部的双箭头是滚轮快捷键：点一下 = 滚一格（保留原来的滚动能力），
    // 拖条身 = 上下拖动屏幕。竖条与底部横条同宽同高（都 46pt），视觉对称。

    private var scrollBar: some View {
        ZStack {
            // 拖动手势挂底层：上面的 chevron 按钮才能正常点
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(vDragActive ? CL.blueBg : CL.barTrack)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(vDragActive ? CL.blue.opacity(0.35) : .clear, lineWidth: 0.8)
                )
                .contentShape(Rectangle())
                .gesture(verticalDragGesture)

            VStack(spacing: 0) {
                // 滚轮快捷键：上/下各一个
                VStack(spacing: 2) {
                    Button { scrollBy(1) } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 12, weight: .bold))
                            .frame(width: 30, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.primary.opacity(0.72))

                    Button { scrollBy(-1) } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 12, weight: .bold))
                            .frame(width: 30, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.primary.opacity(0.72))
                }
                .padding(.top, 10)

                Spacer(minLength: 8)

                // 竖排文字：每字正立，自上而下
                verticalText("上下滑动")
                Text("·")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.4))
                    .padding(.vertical, 4)
                verticalText("拖动屏幕")

                Spacer(minLength: 8)
            }
            .frame(width: Self.barThickness)
            .allowsHitTesting(true)
        }
        .frame(width: Self.barThickness)
        .frame(maxHeight: .infinity)
    }

    /// 竖排中文：每个字正立，自上而下排列（不是整块旋转）
    private func verticalText(_ s: String) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(s), id: \.self) { ch in
                Text(String(ch))
                    .font(.system(size: 12, weight: .medium))
            }
        }
        .foregroundStyle(Color.primary.opacity(0.72))
    }

    /// 滚一格
    private func scrollBy(_ notches: Int) {
        mouse.send(.scroll, arg: notches)
    }

    // MARK: 底部横条（左右滑动 · 拖动屏幕）

    private var horizontalBar: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            Image(systemName: "arrow.left.and.right")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(hDragActive ? CL.blue : Color.primary.opacity(0.78))
            Text(hDragActive ? "左右滑动 · 拖动中" : "左右滑动 · 拖动屏幕")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(hDragActive ? CL.blue : Color.primary.opacity(0.78))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(height: Self.barThickness)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(hDragActive ? CL.blueBg : CL.barTrack)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(hDragActive ? CL.blue.opacity(0.35) : .clear, lineWidth: 0.8)
        )
        .contentShape(Rectangle())
        .gesture(horizontalDragGesture)
    }

    private var horizontalDragGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                if !hDragActive {
                    hDragActive = true
                    hDragLast = 0
                    mouse.send(.dragStart)
                }
                let delta = v.translation.width - hDragLast
                hDragLast = v.translation.width
                let dx = Int((delta * gain).rounded())
                if dx != 0 { mouse.send(.dragMove, dx: dx, dy: 0) }
            }
            .onEnded { _ in
                if hDragActive {
                    hDragActive = false
                    mouse.send(.dragEnd)
                }
                hDragLast = 0
            }
    }

    /// 竖条手势：上下拖 = 上下拖动屏幕（continueStroke 连续手势，与横条同一条通道）
    private var verticalDragGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                if !vDragActive {
                    vDragActive = true
                    vDragLast = 0
                    mouse.send(.dragStart)
                }
                let delta = v.translation.height - vDragLast
                vDragLast = v.translation.height
                let dy = Int((delta * gain).rounded())
                if dy != 0 { mouse.send(.dragMove, dx: 0, dy: dy) }
            }
            .onEnded { _ in
                if vDragActive {
                    vDragActive = false
                    mouse.send(.dragEnd)
                }
                vDragLast = 0
            }
    }

    // MARK: 触摸板手势

    private var padGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                if pressStart == nil {
                    pressStart = Date()
                    lastPoint = v.startLocation
                    moved = false
                    dragging = false
                }
                let dx = v.location.x - lastPoint.x
                let dy = v.location.y - lastPoint.y
                if abs(dx) > 0.6 || abs(dy) > 0.6 {
                    lastPoint = v.location
                    if hypot(v.translation.width, v.translation.height) > 5 { moved = true }
                    // 滑过一次就把中央提示淡掉，别一直挡着画面
                    if moved && !padHintFaded { padHintFaded = true }
                    let held = Date().timeIntervalSince(pressStart ?? Date())
                    // 按住超过 0.45s 再移动 = 拖动对象（不是移光标）
                    if !dragging, held > 0.45 {
                        dragging = true
                        mouse.send(.dragStart)
                    }
                    let sx = Int((dx * gain).rounded())
                    let sy = Int((dy * gain).rounded())
                    if sx != 0 || sy != 0 {
                        mouse.send(dragging ? .dragMove : .move, dx: sx, dy: sy)
                    }
                }
            }
            .onEnded { _ in
                let held = pressStart.map { Date().timeIntervalSince($0) } ?? 0
                pressStart = nil
                if dragging {
                    dragging = false
                    mouse.send(.dragEnd)
                    return
                }
                guard !moved else { return }
                if held > 0.6 {
                    mouse.send(.long)
                } else {
                    tapOnce()
                }
            }
    }

    /// 单击 / 双击区分：先挂 200ms，期间来了第二下就发双击并取消单击
    private func tapOnce() {
        if let t = pendingTap {
            t.cancel()
            pendingTap = nil
            mouse.send(.double)
            return
        }
        pendingTap = Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                mouse.send(.tap)
                pendingTap = nil
            }
        }
    }

    // MARK: 底部按键

    private var keyRow: some View {
        HStack(spacing: 8) {
            keyButton("power", "电源", danger: true)
            keyButton("keyboard", "键盘")
            keyButton("keys", "按键", active: showPadKeys)
            keyButton("back", "返回")
        }
    }

    private func keyButton(_ id: String, _ title: String, active: Bool = false, danger: Bool = false) -> some View {
        Button {
            switch id {
            case "power": showPowerConfirm = true
            case "keyboard": showKeyboard = true
            case "keys": showPadKeys.toggle()
            case "back": key("back")
            default: break
            }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: iconName(id))
                    .font(.system(size: 15, weight: .medium))
                Text(title).font(.system(size: 9.5, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .foregroundStyle(danger ? CL.red : (active ? .white : .primary))
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(active ? CL.blue : CL.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(CL.line, lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
    }

    private func iconName(_ id: String) -> String {
        switch id {
        case "power": return "power"
        case "keyboard": return "keyboard"
        case "keys": return "dpad"
        default: return "arrow.uturn.backward"
        }
    }

    private var toastView: some View {
        Group {
            if let toast {
                Text(toast)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(Color.black.opacity(0.78)))
                    .padding(.bottom, 12)
            }
        }
    }

    // MARK: 动作

    private func key(_ name: String) {
        guard let client = conn.client else {
            flash("未连接电视")
            return
        }
        Task { try? await client.inputKey(name) }
    }

    private func power(_ on: Bool) {
        guard let client = conn.client else { return }
        Task {
            do {
                try await client.screenPower(on: on)
                flash(on ? "已点亮" : "已熄屏")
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

    // MARK: 陀螺仪

    private func toggleGyro() {
        if gyroOn { stopGyro() } else { startGyro() }
    }

    private func startGyro() {
        guard motion.isDeviceMotionAvailable else {
            flash("本机没有可用的陀螺仪")
            return
        }
        gyroOn = true
        lastYaw = nil
        lastPitch = nil
        motion.deviceMotionUpdateInterval = 1.0 / 60.0
        motion.startDeviceMotionUpdates(to: .main) { dm, _ in
            guard gyroOn, let dm else { return }
            let yaw = dm.attitude.yaw
            let pitch = dm.attitude.pitch
            defer { lastYaw = yaw; lastPitch = pitch }
            guard let ly = lastYaw, let lp = lastPitch else { return }
            // yaw 会在 ±π 处折返，先归一到 [-π, π]
            var dy = yaw - ly
            if dy > .pi { dy -= 2 * .pi }
            if dy < -.pi { dy += 2 * .pi }
            let dp = pitch - lp
            let sx = Int((-dy * 620).rounded())
            let sy = Int((-dp * 620).rounded())
            if abs(sx) > 120 || abs(sy) > 120 { return }   // 手抖 / 快速翻身，丢掉这一帧
            if sx != 0 || sy != 0 { mouse.send(.move, dx: sx, dy: sy) }
        }
    }

    private func stopGyro() {
        gyroOn = false
        lastYaw = nil
        lastPitch = nil
        motion.stopDeviceMotionUpdates()
    }

    // MARK: 数据

    private func load() async {
        guard let client = conn.client else {
            loadError = "未连接"
            return
        }
        do {
            let st = try await client.inputStatus()
            status = st
            mouse.attach(client: client, host: client.host, port: st.udpPort)
            if !st.ready { flash(st.hint.isEmpty ? "电视端遥控服务未开启" : st.hint) }
            // 电视端 UDP 没起来（服务未开）时主动拉一次，端口被占会看到明确报错
            if !st.udpRunning {
                _ = try? await client.mouseStart()
            }
        } catch {
            loadError = TransferTabView.errorText(error)
            flash(loadError ?? "")
        }
    }

    private func saveConfig(_ body: [String: Any]) async {
        guard let client = conn.client else { return }
        do {
            let st = try await client.inputConfig(body)
            status = st
            flash("设置已保存")
        } catch {
            flash("保存失败：\(TransferTabView.errorText(error))")
        }
    }
}

// MARK: - 飞鼠设置

struct AirMouseSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss

    let status: InputStatus?
    let save: ([String: Any]) async -> Void

    @State private var sensitivity: Double = 1.0
    @State private var cursorSize: Double = 22
    @State private var scrollStep: Double = 120
    @State private var color = "#34C759"
    @State private var hideMs: Double = 4000
    @State private var loaded = false

    private static let colors = ["#34C759", "#007AFF", "#FF9500", "#FFFFFF"]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("灵敏度")
                            Spacer()
                            Text(String(format: "%.1f×", sensitivity))
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $sensitivity, in: 0.3...2.5, step: 0.1)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("光标大小")
                            Spacer()
                            Text("\(Int(cursorSize)) dp")
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $cursorSize, in: 10...48, step: 1)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("滚动步进")
                            Spacer()
                            Text("\(Int(scrollStep)) px")
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $scrollStep, in: 40...400, step: 10)
                    }
                } header: {
                    Text("手感")
                } footer: {
                    Text("灵敏度在电视端生效，换手机不用重新调。步进越大，滚一格走得越远。")
                }

                Section("光标颜色") {
                    HStack(spacing: 14) {
                        ForEach(Self.colors, id: \.self) { hex in
                            Button {
                                color = hex
                            } label: {
                                Circle()
                                    .fill(Color(hex: hex))
                                    .frame(width: 26, height: 26)
                                    .overlay(Circle().stroke(Color.primary.opacity(color == hex ? 0.55 : 0.12),
                                                             lineWidth: color == hex ? 2 : 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                }

                Section {
                    Picker("静止隐藏", selection: $hideMs) {
                        Text("不隐藏").tag(0.0)
                        Text("2 秒").tag(2000.0)
                        Text("4 秒").tag(4000.0)
                        Text("8 秒").tag(8000.0)
                    }
                } footer: {
                    Text("光标停住后淡出，避免看电视时一直有个圈挡着；一动就回来。")
                }
            }
            .navigationTitle("飞鼠设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        Task {
                            await save([
                                "sensitivity": sensitivity,
                                "cursorSize": Int(cursorSize),
                                "scrollStep": Int(scrollStep),
                                "cursorColor": color,
                                "hideMs": Int(hideMs)
                            ])
                            dismiss()
                        }
                    }
                    .fontWeight(.semibold)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                guard !loaded, let s = status else { return }
                loaded = true
                sensitivity = s.sensitivity
                cursorSize = Double(s.cursorSize)
                scrollStep = Double(s.scrollStep)
                color = s.cursorColor
                hideMs = Double(s.hideMs)
            }
        }
    }
}

// MARK: - 小工具

extension Color {
    /// #RRGGBB → Color（车机端光标颜色用十六进制字符串传递）
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        var v: UInt64 = 0
        Scanner(string: s).scanHexInt64(&v)
        let r = Double((v >> 16) & 0xFF) / 255
        let g = Double((v >> 8) & 0xFF) / 255
        let b = Double(v & 0xFF) / 255
        self.init(red: r, green: g, blue: b)
    }
}
