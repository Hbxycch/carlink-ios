import SwiftUI

// MARK: - ADB 命令日志
//
// 每条真实命令一条记录：时间、目标、命令、耗时、成功/失败、输出。
// 排查「连不上 / 命令没反应」时先看这里，能直接定位卡在连接、握手还是命令。

struct AdbTraceView: View {
    @ObservedObject private var log = AdbTraceLog.shared

    @State private var onlyFailed = false
    @State private var query = ""
    @State private var confirmClear = false
    @State private var detail: AdbTraceLog.Entry?
    @State private var toast: String?

    private var filtered: [AdbTraceLog.Entry] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return log.items.filter { e in
            if onlyFailed && e.ok { return false }
            if q.isEmpty { return true }
            return e.command.localizedCaseInsensitiveContains(q)
                || e.output.localizedCaseInsensitiveContains(q)
                || e.host.contains(q)
        }
    }

    private var groups: [(String, [AdbTraceLog.Entry])] {
        var out: [(String, [AdbTraceLog.Entry])] = []
        for e in filtered {
            let key = Self.dayTitle(e.at)
            if !out.isEmpty, out[out.count - 1].0 == key {
                out[out.count - 1].1.append(e)
            } else {
                out.append((key, [e]))
            }
        }
        return out
    }

    private var failCount: Int { log.items.filter { !$0.ok }.count }

    var body: some View {
        VStack(spacing: 0) {
            summary
            if log.items.isEmpty {
                empty
            } else {
                List {
                    if !query.isEmpty || onlyFailed {
                        Text("筛出 \(filtered.count) 条 / 共 \(log.items.count) 条")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(groups, id: \.0) { group in
                        Section {
                            ForEach(group.1) { e in
                                Button { detail = e } label: { row(e) }
                                    .buttonStyle(.plain)
                            }
                        } header: {
                            Text(group.0)
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .background(CL.page)
        .navigationTitle("ADB 命令日志")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "搜命令 / 输出 / 地址")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Toggle("只看失败", isOn: $onlyFailed)
                    Button {
                        UIPasteboard.general.string = log.exportText()
                        flash("已复制全部日志")
                    } label: {
                        Label("复制全部", systemImage: "doc.on.doc")
                    }
                    Button(role: .destructive) {
                        confirmClear = true
                    } label: {
                        Label("清空日志", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(item: $detail) { e in AdbTraceDetailSheet(entry: e) }
        .alert("清空全部命令日志？", isPresented: $confirmClear) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) { log.clear() }
        } message: {
            Text("共 \(log.items.count) 条，清空后无法恢复。")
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

    private var summary: some View {
        HStack(spacing: 14) {
            stat("\(log.items.count)", "总记录")
            stat("\(failCount)", "失败", tint: failCount > 0 ? CL.red : nil)
            stat(lastText, "最近一条")
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(CL.card)
        .overlay(alignment: .bottom) { Rectangle().fill(CL.line).frame(height: 0.6) }
    }

    private var lastText: String {
        guard let e = log.items.first else { return "—" }
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: e.at)
    }

    private func stat(_ value: String, _ label: String, tint: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint ?? Color.primary)
                .lineLimit(1).minimumScaleFactor(0.7)
            Text(label).font(.system(size: 9)).foregroundStyle(.tertiary)
        }
    }

    private func row(_ e: AdbTraceLog.Entry) -> some View {
        HStack(spacing: 9) {
            Rectangle()
                .fill(e.ok ? CL.green : CL.red)
                .frame(width: 2.5)
                .clipShape(Capsule())
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(Self.timeText(e.at))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text(e.phase)
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Color.secondary.opacity(0.12)))
                    Spacer(minLength: 2)
                    Text("\(e.ms) ms")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                Text(e.command)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(e.ok ? .primary : Color.red)
                    .lineLimit(2)
                if !e.output.isEmpty {
                    Text(e.output.split(separator: "\n").first.map(String.init) ?? "")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "terminal")
                .font(.system(size: 30))
                .foregroundStyle(.tertiary)
            Text("还没有命令记录").font(.subheadline).foregroundStyle(.secondary)
            Text("连接设备、执行任意功能后，这里会按时间记下每条命令与结果。")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Spacer()
        }
    }

    private func flash(_ s: String) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if toast == s { toast = nil }
        }
    }

    private static func timeText(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: d)
    }

    private static func dayTitle(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return "今天" }
        if cal.isDateInYesterday(d) { return "昨天" }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }
}

// MARK: - 单条详情

struct AdbTraceDetailSheet: View {
    let entry: AdbTraceLog.Entry
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("概览") {
                    kv("时间", entry.at.formatted(date: .abbreviated, time: .standard))
                    kv("结果", entry.ok ? "成功" : "失败")
                    kv("耗时", "\(entry.ms) ms")
                    kv("目标", entry.host.isEmpty ? "—" : "\(entry.host):\(entry.port)")
                    kv("类型", entry.phase)
                }
                Section("命令") {
                    Text(entry.command)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                }
                Section("输出") {
                    if entry.output.isEmpty {
                        Text("（无输出）").font(.system(size: 11)).foregroundStyle(.secondary)
                    } else {
                        Text(entry.output)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
                Section {
                    Button {
                        UIPasteboard.general.string = entry.command + "\n\n" + entry.output
                    } label: {
                        Label("复制这一条", systemImage: "doc.on.doc")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("命令详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func kv(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundStyle(.secondary)
            Spacer()
            Text(v).font(.system(size: 12, design: .monospaced))
        }
    }
}
