import SwiftUI

// MARK: - 输入法（把手机当电视键盘）
//
// 两种模式，对应两种电视端能力：
//   整句（默认）—— SET_TEXT 一次性写入输入框（替换原内容），中文一样能用；
//                  失败退「剪贴板 + 粘贴」，这是最稳的路径。
//   实时        —— 每输入一个字符就把增量 SET_TEXT 进焦点框，像真键盘逐字上屏。
//                  焦点框一旦丢失就退回整句，并在界面上说清楚原因。
//
// 一个绕不开的约束：Android 的 `input text` 天生不支持中文（只吃 ASCII），
// 所以中文绝不该走那条路。这里两条模式都走无障碍 SET_TEXT，中文反而是可靠的；
// 真正不可靠的是「当前根本没有可写输入框」—— 所以下面加了诊断区。

@MainActor
struct KeyboardInputView: View {
    @EnvironmentObject var conn: ConnectionStore
    @Environment(\.dismiss) private var dismiss

    enum Mode: String, CaseIterable, Identifiable {
        case sentence = "整句"
        case live = "实时"
        var id: String { rawValue }
        var apiValue: String { self == .sentence ? "clip" : "live" }
    }

    @State private var mode: Mode = .sentence
    @State private var text = ""
    @State private var busy = false
    @State private var toast: String?
    @State private var diag: [String: Any]?
    @State private var diagLoading = false
    @State private var recent: [String] = []
    /// 实时模式已经上屏的前缀，用来算增量
    @State private var sentPrefix = ""
    @FocusState private var focused: Bool

    private static let key = "keyboard.recent.v1"

    var body: some View {
        List {
            modeSection
            composeSection
            quickKeysSection
            diagnoseSection
            if !recent.isEmpty { recentSection }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("输入法")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            recent = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
            await refreshDiag()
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

    // MARK: 模式

    private var modeSection: some View {
        Section {
            Picker("模式", selection: $mode) {
                ForEach(Mode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: mode) { _ in
                sentPrefix = ""
                text = ""
            }
        } footer: {
            Text(mode == .sentence
                 ? "整句：把整段文字一次写进电视当前的输入框（会替换框里原有内容）。中文最稳。"
                 : "实时：每敲一个字就上屏一次，像真键盘。电视上必须已经有一个处于焦点状态的输入框，否则会自动退回整句。")
        }
    }

    // MARK: 输入

    private var composeSection: some View {
        Section {
            TextField(mode == .sentence ? "输入要发送的文字" : "边打边上屏…",
                      text: $text, axis: .vertical)
                .lineLimit(2...5)
                .focused($focused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onChange(of: text) { new in
                    if mode == .live { handleLiveChange(new) }
                }

            Button {
                sendAll()
            } label: {
                HStack {
                    Label(mode == .sentence ? "发送到电视" : "上屏", systemImage: "paperplane.fill")
                    Spacer()
                    if busy { ProgressView() }
                }
            }
            .disabled(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      || conn.client == nil)
        } header: {
            Text("内容")
        }
    }

    private var quickKeysSection: some View {
        Section("常用键") {
            HStack(spacing: 8) {
                quickKey("回车", "return")
                quickKey("退格", "delete.left")
                quickKey("空格", "space")
                quickKey("搜索", "magnifyingglass")
            }
            .padding(.vertical, 2)
        }
    }

    private func quickKey(_ title: String, _ icon: String) -> some View {
        Button {
            let name: String
            switch title {
            case "回车": name = "enter"
            case "退格": name = "del"
            case "空格": name = "space"
            default: name = "search"
            }
            guard let client = conn.client else { return }
            Task { try? await client.inputKey(name) }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 14, weight: .medium))
                Text(title).font(.system(size: 10, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(CL.page))
        }
        .buttonStyle(.plain)
        .disabled(conn.client == nil)
    }

    // MARK: 诊断

    private var diagnoseSection: some View {
        Section {
            row("遥控服务", diag.map { ($0["ready"] as? Bool) == true ? "已开启" : "未开启" } ?? "—",
                ok: (diag?["ready"] as? Bool) == true)
            row("当前输入框", diag.map { ($0["editable"] as? Bool) == true ? "可写入" : "没有可写输入框" } ?? "—",
                ok: (diag?["editable"] as? Bool) == true)
            if let pkg = diag?["package"] as? String, !pkg.isEmpty {
                Text(pkg).font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary)
            }
            if let clip = diag?["clipboard"] as? String, !clip.isEmpty {
                Text("剪贴板：\(clip.prefix(40))")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Button {
                Task { await refreshDiag() }
            } label: {
                HStack {
                    Label("刷新诊断", systemImage: "stethoscope")
                    Spacer()
                    if diagLoading { ProgressView() }
                }
            }
        } header: {
            Text("为什么发不进去")
        } footer: {
            Text("电视上要先点开一个能打字的地方（搜索框 / 账号输入框），再把焦点停在那里。没有焦点输入框时，任何注入方式都写不进去。")
        }
    }

    private func row(_ title: String, _ value: String, ok: Bool) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .font(.footnote)
                .foregroundStyle(ok ? CL.okText : .secondary)
        }
    }

    // MARK: 最近

    private var recentSection: some View {
        Section("最近发送") {
            ForEach(recent, id: \.self) { s in
                Button {
                    text = s
                } label: {
                    Text(s)
                        .font(.footnote)
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                }
            }
        }
    }

    // MARK: 动作

    private func sendAll() {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, let client = conn.client, !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let r = try await client.inputText(body, mode: mode.apiValue)
                let used = r["mode"] as? String ?? mode.apiValue
                if used != mode.apiValue {
                    flash("已降级为整句上屏（电视上没有可写输入框）")
                } else {
                    flash(mode == .sentence ? "已发送" : "已上屏")
                }
                if mode == .sentence {
                    remember(body)
                    text = ""
                } else {
                    sentPrefix = text
                }
            } catch {
                flash("失败：\(TransferTabView.errorText(error))")
            }
        }
    }

    /// 实时模式：只发新增的字符，避免整段重写把光标顶到末尾
    private func handleLiveChange(_ new: String) {
        guard let client = conn.client else { return }
        guard new.hasPrefix(sentPrefix) else {
            // 删字 / 选中替换：无法逐字回退，交给「上屏」整段重写
            sentPrefix = ""
            return
        }
        let delta = String(new.dropFirst(sentPrefix.count))
        guard !delta.isEmpty else { return }
        sentPrefix = new
        Task {
            do {
                let r = try await client.inputText(delta, mode: "live")
                if (r["mode"] as? String) != "live" {
                    flash("电视上没有焦点输入框，已退回整句模式")
                    await MainActor.run { mode = .sentence }
                }
            } catch {
                sentPrefix = String(new.dropLast(delta.count))
                flash("上屏失败：\(TransferTabView.errorText(error))")
            }
        }
    }

    private func refreshDiag() async {
        guard let client = conn.client else { return }
        diagLoading = true
        defer { diagLoading = false }
        diag = try? await client.inputDiagnose()
    }

    private func remember(_ s: String) {
        var list = recent.filter { $0 != s }
        list.insert(s, at: 0)
        recent = Array(list.prefix(8))
        UserDefaults.standard.set(recent, forKey: Self.key)
    }

    private func flash(_ s: String) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if toast == s { toast = nil }
        }
    }
}
