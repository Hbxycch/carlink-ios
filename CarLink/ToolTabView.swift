import SwiftUI

// MARK: - 工具 Tab（电视遥控 + 维修）
//
// 结构固定为「连接条 → 三大件 → 8 宫格」：
//   三大件是每天都要用的（飞鼠 / 遥控器 / 输入法），位置和大小都不动，
//   肌肉记忆才建立得起来；8 宫格是偶尔用的运维功能，放下面。
//
// 所有入口都先看车机端能力位（carInfo.inputMode）：
// 老版本车机没有 /api/input/*，这里直接给出「去升级」，而不是让人点进去看一堆
// 404 错误。

@MainActor
struct ToolTabView: View {
    @EnvironmentObject var conn: ConnectionStore
    @EnvironmentObject var nav: AppNav

    @State private var status: InputStatus?
    @State private var loading = false
    @State private var error: String?
    @State private var showA11yHint = false

    private var connected: Bool { conn.state == .connected }
    private var supported: Bool { conn.carInfo?.inputMode == true }
    private var tileAlpha: Double { connected && supported ? 1 : 0.45 }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    connCard
                    if !connected {
                        offlineHint
                    } else if !supported {
                        upgradeHint
                    }
                    // 宫格常驻：依赖车机端的入口置灰，ADB 工具始终可用
                    trio
                    grid
                    if connected && supported { p0Note }
                }
                .padding(.horizontal, 14)
                .padding(.top, 6)
                .padding(.bottom, 28)
            }
            .background(CL.page)
            .navigationTitle("工具")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await refresh() }
                    } label: {
                        if loading {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(loading || !connected)
                }
            }
            .task { await refresh() }
            .refreshable { await refresh() }
            .alert("开启电视端遥控", isPresented: $showA11yHint) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text("在电视上打开：设置 › 无障碍 › CarLink 电视遥控 › 开启。\n\n这一步必须用电视遥控器手动点，App 无法自行授权。开启后飞鼠、遥控器、输入法才能用。")
            }
        }
    }

    // MARK: 连接条

    private var connCard: some View {
        HStack(spacing: 9) {
            Circle()
                .fill(connected ? CL.green : Color.secondary.opacity(0.4))
                .frame(width: 8, height: 8)
                .overlay(Circle().stroke((connected ? CL.green : .clear).opacity(0.25), lineWidth: 4))

            VStack(alignment: .leading, spacing: 1) {
                Text(conn.carInfo?.deviceName ?? (connected ? "已连接" : "未连接"))
                    .font(.system(size: 13, weight: .semibold))
                Text(detailLine)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            a11yBadge
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(CL.line, lineWidth: 0.8))
    }

    private var detailLine: String {
        guard connected else { return "去「车机」页连接电视" }
        let host = conn.client?.host ?? ""
        let port = conn.client?.port ?? 0
        return "\(host):\(port) · v\(conn.carInfo?.version ?? "?")"
    }

    private var a11yBadge: some View {
        Button {
            showA11yHint = true
        } label: {
            HStack(spacing: 4) {
                Image(systemName: status?.ready == true ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 9, weight: .bold))
                Text(status?.ready == true ? "遥控就绪" : "未开遥控")
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(status?.ready == true ? CL.okText : CL.orange)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(status?.ready == true ? CL.okBg : CL.orange.opacity(0.14)))
        }
        .buttonStyle(.plain)
    }

    // MARK: 三大件

    private var trio: some View {
        HStack(spacing: 8) {
            NavigationLink {
                AirMouseView()
            } label: {
                trioCard("飞鼠", "触摸板 / 陀螺仪", icon: "cursorarrow.rays", main: true)
            }
            .buttonStyle(.plain)

            NavigationLink {
                RemoteControlView()
            } label: {
                trioCard("遥控器", "方向 / 音量", icon: "av.remote", main: false)
            }
            .buttonStyle(.plain)

            NavigationLink {
                KeyboardInputView()
            } label: {
                trioCard("输入法", "整句 / 实时", icon: "keyboard", main: false)
            }
            .buttonStyle(.plain)
        }
        .opacity(connected && supported ? 1 : 0.48)
        .allowsHitTesting(connected && supported)
    }

    private func trioCard(_ title: String, _ sub: String, icon: String, main: Bool) -> some View {
        VStack(spacing: 4) {
            ZStack {
                Circle()
                    .fill(main ? Color.white.opacity(0.18) : CL.blueBg)
                    .frame(width: 34, height: 34)
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(main ? .white : CL.blue)
            }
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(main ? .white : .primary)
            Text(sub)
                .font(.system(size: 8.5))
                .foregroundStyle(main ? Color.white.opacity(0.72) : .secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(main ? Color(uiColor: UIColor(red: 0.184, green: 0.490, blue: 0.372, alpha: 1)) : CL.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(main ? Color.clear : CL.line, lineWidth: 0.8)
        )
    }

    // MARK: 宫格

    private var grid: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("维修与运维").font(.system(size: 11.5, weight: .semibold))
                Spacer()
                Text("9 个入口").font(.system(size: 9.5)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 2)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4),
                      spacing: 12) {
                NavigationLink { AdbInstallView() } label: {
                    tile("软件安装", "装 APK", "square.and.arrow.down", .blue)
                        .opacity(tileAlpha)
                }
                .disabled(!connected || !supported)

                NavigationLink { DeviceStatusView() } label: {
                    tile("应用管理", "启停卸载", "square.grid.2x2", .purple)
                        .opacity(tileAlpha)
                }
                .disabled(!connected || !supported)

                NavigationLink { CarFilesBrowserView() } label: {
                    tile("文件管理", "内部 / U 盘", "folder", .orange)
                        .opacity(tileAlpha)
                }
                .disabled(!connected || !supported)

                NavigationLink { ScreenToolsView() } label: {
                    tile("屏幕控制", "截图 / 熄屏", "display", .teal)
                        .opacity(tileAlpha)
                }
                .disabled(!connected || !supported)

                NavigationLink { SystemToolsView() } label: {
                    tile("系统维护", "重启 / 日志", "wrench.and.screwdriver", .pink)
                        .opacity(tileAlpha)
                }
                .disabled(!connected || !supported)

                NavigationLink { ConsoleView() } label: {
                    tile("开发调试", "命令行", "terminal", .gray)
                        .opacity(tileAlpha)
                }
                .disabled(!connected || !supported)

                NavigationLink { AdbShortcutsView() } label: {
                    tile("快捷指令", "本地管理", "bolt.horizontal", .yellow)
                }

                NavigationLink { AdbToolView() } label: {
                    tile("ADB 工具", "独立通道", "cable.connector", .green)
                }

                // 走 adbd，不依赖车机端服务；未连时页内直接连
                NavigationLink { AdbSettingsView() } label: {
                    tile("打开设置", "车机 / 系统", "gearshape", .indigo)
                }
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(CL.line, lineWidth: 0.8))
    }

    private enum Tint { case blue, purple, orange, teal, pink, gray, yellow, green, indigo }

    private func tile(_ title: String, _ sub: String, _ icon: String, _ tint: Tint) -> some View {
        VStack(spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(bg(tint))
                    .frame(width: 40, height: 40)
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(fg(tint))
            }
            Text(title)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(sub)
                .font(.system(size: 7.5))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    private func bg(_ t: Tint) -> Color {
        switch t {
        case .blue: return CL.blueBg
        case .purple: return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 0.16, green: 0.14, blue: 0.36, alpha: 1)
            : UIColor(red: 0.925, green: 0.918, blue: 0.992, alpha: 1) })
        case .orange: return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 0.32, green: 0.22, blue: 0.10, alpha: 1)
            : UIColor(red: 0.992, green: 0.933, blue: 0.878, alpha: 1) })
        case .teal: return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 0.10, green: 0.28, blue: 0.29, alpha: 1)
            : UIColor(red: 0.886, green: 0.945, blue: 0.945, alpha: 1) })
        case .pink: return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 0.32, green: 0.12, blue: 0.14, alpha: 1)
            : UIColor(red: 0.992, green: 0.914, blue: 0.918, alpha: 1) })
        case .yellow: return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 0.30, green: 0.24, blue: 0.08, alpha: 1)
            : UIColor(red: 0.984, green: 0.941, blue: 0.851, alpha: 1) })
        case .gray: return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(white: 0.24, alpha: 1)
            : UIColor(white: 0.94, alpha: 1) })
        case .green: return CL.green.opacity(0.14)
        case .indigo: return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 0.12, green: 0.15, blue: 0.34, alpha: 1)
            : UIColor(red: 0.918, green: 0.937, blue: 0.996, alpha: 1) })
        }
    }

    private func fg(_ t: Tint) -> Color {
        switch t {
        case .blue: return CL.blue
        case .purple: return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 0.70, green: 0.66, blue: 0.99, alpha: 1)
            : UIColor(red: 0.353, green: 0.286, blue: 0.812, alpha: 1) })
        case .orange: return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 0.98, green: 0.66, blue: 0.36, alpha: 1)
            : UIColor(red: 0.788, green: 0.463, blue: 0.165, alpha: 1) })
        case .teal: return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 0.42, green: 0.80, blue: 0.80, alpha: 1)
            : UIColor(red: 0.169, green: 0.490, blue: 0.490, alpha: 1) })
        case .pink: return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 0.94, green: 0.55, blue: 0.58, alpha: 1)
            : UIColor(red: 0.761, green: 0.333, blue: 0.357, alpha: 1) })
        case .yellow: return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 0.90, green: 0.76, blue: 0.36, alpha: 1)
            : UIColor(red: 0.659, green: 0.475, blue: 0.110, alpha: 1) })
        case .gray: return .secondary
        case .green: return CL.green
        case .indigo: return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 0.66, green: 0.76, blue: 0.99, alpha: 1)
            : UIColor(red: 0.204, green: 0.353, blue: 0.780, alpha: 1) })
        }
    }

    // MARK: 提示

    private var offlineHint: some View {
        VStack(spacing: 10) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
            Text("先连上电视").font(.system(size: 13, weight: .semibold))
            Text("飞鼠、遥控器、输入法要走电视端服务；「ADB 工具」可独立使用。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("去连接") { nav.tab = .car }
                .font(.system(size: 12, weight: .medium))
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
    }

    private var upgradeHint: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.up.circle")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(CL.orange)
            Text("电视端版本过旧").font(.system(size: 13, weight: .semibold))
            Text("当前 v\(conn.carInfo?.version ?? "?")，遥控输入需要 v1.1.38 及以上。\n在「设置 › 检查更新」里升级电视端后再回来。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
    }

    private var p0Note: some View {
        Text("首版 16 项已就绪：飞鼠三件（触摸板 / 陀螺仪 / 设置）、遥控器、输入法、投屏（车机页）、截图连拍、熄屏、软件安装、应用管理、卸载冻结、抓日志、性能、无线 ADB、坐标点击。")
            .font(.system(size: 9.5))
            .foregroundStyle(.tertiary)
            .lineSpacing(2)
            .padding(.horizontal, 4)
    }

    // MARK: 数据

    private func refresh() async {
        guard let client = conn.client else {
            status = nil
            return
        }
        loading = true
        defer { loading = false }
        do {
            status = try await client.inputStatus()
            error = nil
        } catch {
            self.error = TransferTabView.errorText(error)
        }
    }
}
