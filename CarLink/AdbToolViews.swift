import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - ADB 工具 · 应用管理

struct AdbAppsView: View {
    @EnvironmentObject var adb: AdbClient
    @EnvironmentObject var conn: ConnectionStore
    @EnvironmentObject var opLog: AdbOpLog

    /// 从快捷功能进入时预置意图：stop / uninstall
    var initialAction: String? = nil

    @State private var apps: [AdbAppInfo] = []
    @State private var allApps: [AdbAppInfo] = []
    /// 车机服务在线时拿到的真名（PackageManager loadLabel），覆盖 ADB 侧猜测名
    @State private var serviceNames: [String: String] = [:]
    @State private var query = ""
    @State private var scope = 0
    @State private var loading = false
    @State private var loadError: String?
    @State private var startedAt: Date?
    @State private var busyPkg: String?
    @State private var pending: AdbAppInfo?
    @State private var pendingAction = "uninstall"
    @State private var toast: String?

    /// 显示名：服务真名优先，其次内置映射 / 包名可读化
    private func title(_ app: AdbAppInfo) -> String {
        if let n = serviceNames[app.package], !n.isEmpty { return n }
        return app.name
    }

    private var filtered: [AdbAppInfo] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: [AdbAppInfo]
        switch scope {
        case 0: base = allApps.filter { !$0.isSystem }
        case 1: base = allApps.filter { $0.isSystem }
        default: base = allApps
        }
        let named = base.filter {
            q.isEmpty
            || title($0).localizedCaseInsensitiveContains(q)
            || $0.package.localizedCaseInsensitiveContains(q)
        }
        return named.sorted {
            let a = title($0), b = title($1)
            if a != b { return a.localizedStandardCompare(b) == .orderedAscending }
            return $0.package < $1.package
        }
    }

    var body: some View {
        List {
            if let action = initialAction {
                Section {
                    Text(action == "stop"
                         ? "点应用右侧「关闭」强制停止；不影响 ADB 连接。"
                         : "点应用右侧「卸载」；系统会再次确认，操作不可撤销。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section {
                Picker("范围", selection: $scope) {
                    Text("用户").tag(0)
                    Text("系统").tag(1)
                    Text("全部").tag(2)
                }
                .pickerStyle(.segmented)
                TextField("搜索名称或包名", text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            Section {
                if loading {
                    HStack(alignment: .top, spacing: 8) {
                        ProgressView().padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("正在读取应用列表…").font(.subheadline)
                            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                                Text(elapsedText(now: ctx.date))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                    }
                    .padding(.vertical, 2)
                } else if let loadError {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("读取失败", systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(CL.orange)
                        Text(loadError)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button("重试") { Task { await load() } }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            if !adb.isConnected {
                                Text("ADB 已断开，请返回上一页重连")
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                } else {
                    ForEach(filtered) { app in
                        appRow(app)
                    }
                    if filtered.isEmpty {
                        Text("没有匹配的应用").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text(loading ? "读取中" : "\(filtered.count) 个应用")
            } footer: {
                Text("CarLink 自身不列出。系统应用卸载只对当前用户生效，恢复出厂可回滚。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("应用管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { Task { await load() } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(loading)
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .alert("确认操作？", isPresented: Binding(
            get: { pending != nil },
            set: { if !$0 { pending = nil } }
        )) {
            Button("取消", role: .cancel) { pending = nil }
            Button(pendingAction == "uninstall" ? "卸载" : "关闭", role: .destructive) {
                let target = pending
                let action = pendingAction
                pending = nil
                if let target { Task { await perform(action, target) } }
            }
        } message: {
            Text(pendingAction == "uninstall"
                 ? "将删除「\(pending.map { title($0) } ?? "")」及其全部数据，不可撤销。"
                 : "将强制停止「\(pending.map { title($0) } ?? "")」，正在运行的任务会中断。")
        }
        .overlay(alignment: .bottom) { toastBar }
    }

    @ViewBuilder
    private func appRow(_ app: AdbAppInfo) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: "app.fill")
                    .foregroundStyle(app.isSystem ? CL.orange : CL.blue)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title(app)).font(.system(size: 12.5, weight: .medium))
                    Text(app.package)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
                if app.isSystem {
                    Text("系统").font(.system(size: 9)).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 12) {
                Button {
                    Task { await perform("start", app) }
                } label: { Label("启动", systemImage: "play.fill") }
                Button {
                    pending = app; pendingAction = "stop"
                } label: { Label("关闭", systemImage: "stop.fill") }
                Button(role: .destructive) {
                    pending = app; pendingAction = "uninstall"
                } label: { Label("卸载", systemImage: "trash") }
                if busyPkg == app.package { ProgressView().scaleEffect(0.7) }
                Spacer(minLength: 0)
            }
            .font(.system(size: 10.5, weight: .medium))
            .buttonStyle(.borderless)
            .disabled(busyPkg != nil)
        }
        .padding(.vertical, 3)
    }

    private func elapsedText(now: Date) -> String {
        guard let startedAt else { return "请稍候" }
        let s = max(0, Int(now.timeIntervalSince(startedAt)))
        if s < 3 { return "已用 \(s) 秒" }
        if s < 15 { return "已用 \(s) 秒 · 车机包管理器较慢，正常" }
        return "已用 \(s) 秒 · 超过 40 秒会自动失败并提示原因"
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        loadError = nil
        startedAt = Date()
        defer { loading = false }
        guard adb.isConnected else {
            loadError = "ADB 未连接，请返回上一页重新连接"
            return
        }
        do {
            let list = try await adb.listApps(includeSystem: true)
            allApps = list
            apps = list
            if list.isEmpty {
                loadError = "车机返回了空列表，可能是包管理器权限受限，点重试再来一次"
            }
            await loadServiceNames()
        } catch {
            loadError = error.localizedDescription
            opLog.add("读取应用列表失败", detail: error.localizedDescription, ok: false)
        }
    }

    /// 车机服务在线时用 PackageManager 的真名覆盖（ADB 侧读不到系统 label）
    private func loadServiceNames() async {
        guard conn.isConnected, let api = conn.client else { return }
        guard let d = try? await api.deviceAppsDict(scope: "all") else { return }
        let list = (d["apps"] as? [[String: Any]]) ?? []
        var map: [String: String] = [:]
        for a in list {
            guard let pkg = a["package"] as? String else { continue }
            let name = (a["name"] as? String) ?? ""
            if !name.isEmpty, name != pkg { map[pkg] = name }
        }
        if !map.isEmpty { serviceNames = map }
    }

    private func perform(_ action: String, _ app: AdbAppInfo) async {
        guard busyPkg == nil else { return }
        busyPkg = app.package
        defer { busyPkg = nil }
        do {
            switch action {
            case "start": _ = try await adb.startApp(app.package)
            case "stop": _ = try await adb.stopApp(app.package)
            default: _ = try await adb.uninstallApp(app.package)
            }
            if action == "uninstall" {
                allApps.removeAll { $0.package == app.package }
            }
            let verb = action == "start" ? "启动" : (action == "stop" ? "关闭" : "卸载")
            opLog.add("\(verb)应用 · \(title(app))", detail: app.package)
            flash("已\(verb) \(title(app))")
        } catch {
            opLog.add("\(action)失败 · \(title(app))", detail: error.localizedDescription, ok: false)
            flash(error.localizedDescription)
        }
    }

    private func flash(_ s: String) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { if toast == s { toast = nil } }
    }

    private var toastBar: some View {
        Group {
            if let toast {
                Text(toast).font(.footnote.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(Color.black.opacity(0.78)))
                    .padding(.bottom, 20)
            }
        }
    }
}

// MARK: - ADB 工具 · 截图

struct AdbScreenshotView: View {
    @EnvironmentObject var adb: AdbClient
    @EnvironmentObject var opLog: AdbOpLog

    @State private var image: UIImage?
    @State private var busy = false
    @State private var meta = ""
    @State private var toast: String?

    var body: some View {
        List {
            Section {
                if let image {
                    Image(uiImage: image)
                        .resizable().scaledToFit()
                        .frame(maxHeight: 260)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("还没有截图，点下面「截取」").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("当前画面")
            } footer: {
                if !meta.isEmpty { Text(meta).font(.caption2) }
            }

            Section {
                Button {
                    Task { await capture() }
                } label: {
                    HStack {
                        Label("截取", systemImage: "camera.viewfinder")
                        Spacer()
                        if busy { ProgressView() }
                    }
                }
                .disabled(busy)
                Button {
                    Task { await save() }
                } label: { Label("保存到相册", systemImage: "square.and.arrow.down") }
                .disabled(image == nil)
                Button {
                    if let image { UIPasteboard.general.image = image; flash("已复制图片") }
                } label: { Label("复制图片", systemImage: "doc.on.doc") }
                .disabled(image == nil)
            }

            Section("说明") {
                Text("截图走 adb shell screencap，不经过 CarLink 服务。4K 画面回传约 1–3 秒。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("截图")
        .navigationBarTitleDisplayMode(.inline)
        .overlay(alignment: .bottom) { toastBar }
    }

    private func capture() async {
        busy = true
        defer { busy = false }
        do {
            let data = try await adb.captureScreenshot()
            image = UIImage(data: data)
            meta = "\(Int(data.count / 1024)) KB · 经 ADB 直传"
            opLog.add("ADB 截图", detail: meta)
            flash("截图完成")
        } catch {
            opLog.add("截图失败", detail: error.localizedDescription, ok: false)
            flash(error.localizedDescription)
        }
    }

    private func save() async {
        guard let image, let data = image.pngData() else { return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("adb-shot-\(Int(Date().timeIntervalSince1970)).png")
        try? data.write(to: url)
        guard await PhotoSaver.requestAddAuthorization() else {
            flash("未获得相册权限")
            return
        }
        do {
            _ = try await PhotoSaver.saveToAlbum(fileAt: url)
            flash("已存入相册")
        } catch {
            flash("保存失败：\(error.localizedDescription)")
        }
    }

    private func flash(_ s: String) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { if toast == s { toast = nil } }
    }

    private var toastBar: some View {
        Group {
            if let toast {
                Text(toast).font(.footnote.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(Color.black.opacity(0.78)))
                    .padding(.bottom, 20)
            }
        }
    }
}

// MARK: - ADB 工具 · 安装 APK

struct AdbToolInstallView: View {
    @EnvironmentObject var adb: AdbClient
    @EnvironmentObject var opLog: AdbOpLog

    @State private var picked: (url: URL, name: String, size: Int64)?
    @State private var showPicker = false
    @State private var busy = false
    @State private var result = ""
    @State private var toast: String?

    var body: some View {
        List {
            Section("状态") {
                HStack {
                    Label("ADB 通道", systemImage: "cable.connector")
                    Spacer()
                    Text(adb.state.text).font(.caption).foregroundStyle(adb.isConnected ? CL.green : CL.orange)
                }
                HStack {
                    Label("车机地址", systemImage: "car.fill")
                    Spacer()
                    Text(adb.isConnected ? "\(adb.host):\(adb.port)" : "—")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("APK") {
                Button {
                    showPicker = true
                } label: {
                    HStack {
                        Label(picked == nil ? "选择本机 APK" : "重新选择", systemImage: "folder")
                        Spacer()
                    }
                }
                if let p = picked {
                    HStack {
                        Text(p.name).font(.subheadline)
                        Spacer()
                        Text(Fmt.bytes(p.size)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button {
                    Task { await install() }
                } label: {
                    HStack {
                        Label("安装到车机", systemImage: "square.and.arrow.up")
                        Spacer()
                        if busy { ProgressView() }
                    }
                }
                .disabled(busy || picked == nil || !adb.isConnected)
                Text("经 ADB 推送到 /data/local/tmp 后执行 pm install -r，覆盖安装保留数据，签名需一致。上限 200 MB。")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            if !result.isEmpty {
                Section("安装结果") {
                    Text(result)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }
            }

            Section("说明") {
                Text("不允许覆盖 CarLink 自身承载的组件；升级车机端请走 OTA。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("安装 APK")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showPicker,
                      allowedContentTypes: [UTType(filenameExtension: "apk") ?? .item],
                      allowsMultipleSelection: false) { res in
            switch res {
            case .success(let urls):
                guard let src = urls.first else { return }
                let scoped = src.startAccessingSecurityScopedResource()
                defer { if scoped { src.stopAccessingSecurityScopedResource() } }
                let dst = FileManager.default.temporaryDirectory
                    .appendingPathComponent("adb-apk-\(UUID().uuidString).apk")
                do {
                    try? FileManager.default.removeItem(at: dst)
                    try FileManager.default.copyItem(at: src, to: dst)
                    let size = (try FileManager.default.attributesOfItem(atPath: dst.path)[.size] as? NSNumber)?.int64Value ?? 0
                    picked = (dst, src.lastPathComponent, size)
                } catch {
                    flash("读取失败：\(error.localizedDescription)")
                }
            case .failure(let e):
                flash("选择失败：\(e.localizedDescription)")
            }
        }
        .overlay(alignment: .bottom) { toastBar }
    }

    private func install() async {
        guard let picked, adb.isConnected else { return }
        busy = true
        defer { busy = false }
        do {
            let data = try Data(contentsOf: picked.url)
            guard data.count <= 200 * 1024 * 1024 else { throw APIError("APK 超过 200 MB") }
            let out = try await adb.installApk(data, fileName: picked.name)
            result = out.isEmpty ? "（无输出）" : out
            let ok = out.lowercased().contains("success")
            opLog.add(ok ? "安装 APK · \(picked.name)" : "安装失败 · \(picked.name)",
                      detail: String(out.prefix(120)), ok: ok)
            flash(ok ? "安装成功" : "安装结束，请查看结果")
        } catch {
            result = "失败：\(error.localizedDescription)"
            opLog.add("安装失败 · \(picked.name)", detail: error.localizedDescription, ok: false)
            flash(error.localizedDescription)
        }
    }

    private func flash(_ s: String) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { if toast == s { toast = nil } }
    }

    private var toastBar: some View {
        Group {
            if let toast {
                Text(toast).font(.footnote.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(Color.black.opacity(0.78)))
                    .padding(.bottom, 20)
            }
        }
    }
}

// MARK: - ADB 工具 · Shell

struct AdbShellView: View {
    @EnvironmentObject var adb: AdbClient
    @EnvironmentObject var opLog: AdbOpLog

    @State private var command = ""
    @State private var output = "输入命令后点执行。"
    @State private var busy = false
    @State private var history: [String] = []
    private static let key = "adb.shell.history.v1"

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                TextField("如 dumpsys window | head", text: $command)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 12, design: .monospaced))
                    .padding(.horizontal, 10).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 10).fill(CL.card))
                    .onSubmit { Task { await run() } }
                Button {
                    Task { await run() }
                } label: {
                    if busy { ProgressView() } else { Image(systemName: "play.fill") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy || command.trimmingCharacters(in: .whitespaces).isEmpty || !adb.isConnected)
            }
            .padding(.horizontal, 14)

            if !history.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(history.prefix(8), id: \.self) { h in
                            Button { command = h } label: {
                                Text(h)
                                    .font(.system(size: 10, design: .monospaced))
                                    .lineLimit(1)
                                    .padding(.horizontal, 9).padding(.vertical, 5)
                                    .background(Capsule().fill(CL.blue.opacity(0.10)))
                                    .foregroundStyle(CL.blue)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }

            ScrollView {
                Text(output)
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(RoundedRectangle(cornerRadius: 12).fill(CL.card))
            .padding(.horizontal, 14)
        }
        .background(CL.page)
        .navigationTitle("Shell 命令")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { history = UserDefaults.standard.stringArray(forKey: Self.key) ?? [] }
    }

    private func run() async {
        let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty, !busy else { return }
        busy = true
        output = "$ \(cmd)\n执行中…"
        defer { busy = false }
        do {
            let out = try await adb.shell(cmd, timeout: 90)
            output = "$ \(cmd)\n" + (out.isEmpty ? "（无输出）" : out)
            var list = history.filter { $0 != cmd }
            list.insert(cmd, at: 0)
            history = Array(list.prefix(12))
            UserDefaults.standard.set(history, forKey: Self.key)
            opLog.add("Shell · \(cmd)", detail: String(out.prefix(80)))
        } catch {
            output = "$ \(cmd)\n失败：\(error.localizedDescription)"
            opLog.add("Shell 失败 · \(cmd)", detail: error.localizedDescription, ok: false)
        }
    }
}

// MARK: - ADB 工具 · 日志

struct AdbLogsView: View {
    @EnvironmentObject var adb: AdbClient
    @EnvironmentObject var opLog: AdbOpLog

    @State private var text = ""
    @State private var busy = false

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Button {
                    Task { await load() }
                } label: {
                    Label(busy ? "抓取中…" : "抓取最近 200 行", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)
                Spacer()
                Button {
                    UIPasteboard.general.string = text
                } label: { Label("复制", systemImage: "doc.on.doc") }
                .disabled(text.isEmpty)
            }
            .padding(.horizontal, 14)

            ScrollView {
                Text(text.isEmpty ? "点上面按钮抓取 logcat。" : text)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(RoundedRectangle(cornerRadius: 12).fill(CL.card))
            .padding(.horizontal, 14)
        }
        .background(CL.page)
        .navigationTitle("抓日志")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        busy = true
        defer { busy = false }
        do {
            text = try await adb.recentLogs()
            opLog.add("抓取日志", detail: "\(text.count) 字符")
        } catch {
            text = "失败：\(error.localizedDescription)"
            opLog.add("抓日志失败", detail: error.localizedDescription, ok: false)
        }
    }
}

// MARK: - ADB 工具 · 设备信息

struct AdbDeviceInfoView: View {
    @EnvironmentObject var adb: AdbClient

    var body: some View {
        List {
            if let i = adb.deviceInfo {
                Section {
                    kv("型号", i.model)
                    kv("品牌", i.brand)
                    kv("Android", i.android)
                    kv("API", i.sdk)
                    kv("序列号", i.serial)
                    kv("分辨率", i.resolution)
                    kv("密度", i.density.isEmpty ? "" : "\(i.density) dpi")
                    kv("运行时间", i.uptime)
                    kv("adb.secure", i.secure)
                } header: {
                    Text("设备信息")
                }
            } else {
                Section {
                    Text("尚未读取设备信息").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Section {
                Button {
                    Task { await adb.refreshDeviceInfo() }
                } label: { Label("重新读取", systemImage: "arrow.clockwise") }
            } footer: {
                Text("数据来自 getprop / wm size / proc uptime，经 ADB 直连读取。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("设备信息")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func kv(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundStyle(.secondary)
            Spacer()
            Text(v.isEmpty ? "—" : v).font(.subheadline).lineLimit(1).minimumScaleFactor(0.7)
        }
    }
}

// MARK: - ADB 工具 · 电源

struct AdbPowerView: View {
    @EnvironmentObject var adb: AdbClient
    @EnvironmentObject var opLog: AdbOpLog

    let powerOff: Bool
    @State private var confirm = false
    @State private var busy = false

    var body: some View {
        List {
            Section {
                Button(role: .destructive) { confirm = true } label: {
                    Label(powerOff ? "关闭车机" : "重启车机",
                          systemImage: powerOff ? "power" : "arrow.clockwise")
                }
                .disabled(busy)
            } footer: {
                Text(powerOff
                     ? "先回执再执行，约 2 秒后整机断电。关机后需手动开机并打开 App 才会连回 CarLink。"
                     : "先回执再执行，约 30 秒重新上线。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(powerOff ? "关闭车机" : "重启车机")
        .navigationBarTitleDisplayMode(.inline)
        .alert(powerOff ? "确认关闭车机？" : "确认重启车机？", isPresented: $confirm) {
            Button("取消", role: .cancel) {}
            Button(powerOff ? "关机" : "重启", role: .destructive) {
                Task { await act() }
            }
        } message: {
            Text(powerOff ? "关机后不会自动重启，需手动开机。" : "正在播放的内容会中断。")
        }
    }

    private func act() async {
        busy = true
        defer { busy = false }
        do {
            try await adb.reboot(powerOff: powerOff)
            opLog.add(powerOff ? "ADB 关机" : "ADB 重启", detail: adb.host)
        } catch {
            // 设备掉线导致的错误属预期，不记为失败
            opLog.add(powerOff ? "ADB 关机指令已下发" : "ADB 重启指令已下发", detail: adb.host)
        }
    }
}

// MARK: - ADB 工具 · 屏幕

struct AdbScreenView: View {
    @EnvironmentObject var adb: AdbClient
    @EnvironmentObject var opLog: AdbOpLog

    @State private var confirm = false
    @State private var toast: String?

    var body: some View {
        List {
            Section {
                Button { Task { await power(true) } } label: {
                    Label("点亮屏幕", systemImage: "sun.max")
                }
                Button(role: .destructive) { confirm = true } label: {
                    Label("熄灭屏幕", systemImage: "moon.zzz")
                }
            } footer: {
                Text("走 KEYCODE_WAKEUP(224) / KEYCODE_SLEEP(223)。部分电视交给输入源处理，不一定有反应；HDMI-CEC 可能连带关掉外接盒子。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("屏幕控制")
        .navigationBarTitleDisplayMode(.inline)
        .alert("熄灭屏幕？", isPresented: $confirm) {
            Button("取消", role: .cancel) {}
            Button("熄屏", role: .destructive) { Task { await power(false) } }
        }
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast).font(.footnote).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(Color.black.opacity(0.78)))
                    .padding(.bottom, 20)
            }
        }
    }

    private func power(_ on: Bool) async {
        do {
            try await adb.screenPower(on)
            opLog.add(on ? "点亮屏幕" : "熄灭屏幕", detail: adb.host)
            toast = on ? "已发送点亮指令" : "已发送熄屏指令"
        } catch {
            toast = error.localizedDescription
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { if toast != nil { toast = nil } }
    }
}
