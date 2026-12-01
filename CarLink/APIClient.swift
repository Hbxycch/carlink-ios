import Foundation

struct APIError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

/// 车机端 HTTP API 客户端（对应 com.zood.carlink 的接口）
final class APIClient {
    let host: String
    let port: Int
    private let session: URLSession
    /// 心跳专用会话：4s 超时，掉线判定不被大文件传输的 15s/120s 超时拖慢
    private let probeSession: URLSession

    init(host: String, port: Int) {
        self.host = host
        self.port = port
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 3600
        session = URLSession(configuration: cfg)

        let pcfg = URLSessionConfiguration.ephemeral
        pcfg.timeoutIntervalForRequest = 4
        pcfg.timeoutIntervalForResource = 6
        pcfg.waitsForConnectivity = false
        pcfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        probeSession = URLSession(configuration: pcfg)
    }

    var baseURLText: String { "http://\(host):\(port)" }

    func url(_ path: String, query: [String: String] = [:]) -> URL {
        var comps = URLComponents(string: baseURLText + path)!
        if !query.isEmpty {
            comps.queryItems = query
                .sorted { $0.key < $1.key }
                .map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        return comps.url!
    }

    // MARK: - 基础请求

    private func getJSON<T: Decodable>(_ path: String, query: [String: String] = [:]) async throws -> T {
        let (data, resp) = try await session.data(from: url(path, query: query))
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let raw = Self.preview(data)
            ConnLogStore.shared.log("ERR", "HTTP \(http.statusCode) \(path) 响应: \(raw)")
            throw APIError("HTTP \(http.statusCode)：\(raw)")
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            let raw = Self.preview(data)
            ConnLogStore.shared.log("ERR", "解析 \(path) 失败: \(ConnLogStore.describe(error)) 原始响应: \(raw)")
            throw APIError("解析 \(path) 响应失败：\(raw)")
        }
    }

    /// 响应体预览（前 400 字符，用于诊断日志）
    static func preview(_ data: Data) -> String {
        if data.isEmpty { return "<空响应 0 字节>" }
        let s = String(data: data.prefix(400), encoding: .utf8) ?? "<\(data.count) 字节二进制>"
        return s.replacingOccurrences(of: "\n", with: " ")
    }

    /// 原始 GET（诊断用：拿状态码 + 响应体前 400 字符，不做 JSON 解析）
    func raw(path: String) async throws -> (Int, String) {
        let (data, resp) = try await session.data(from: url(path))
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        return (code, Self.preview(data))
    }

    /// 校验状态码。4xx 时服务端 body 里带中文原因（如"无法创建接收目录"），
    /// 直接透传比只显示 "HTTP 400" 有用得多。
    static func checkHTTP(_ resp: URLResponse, body: Data? = nil) throws {
        guard let http = resp as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            if let body = body,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let msg = obj["error"] as? String, !msg.isEmpty {
                throw APIError(msg)
            }
            throw APIError("HTTP \(http.statusCode)")
        }
    }

    // MARK: - 信息 / 状态

    func info() async throws -> CarInfo {
        try await getJSON("/api/info")
    }

    func status() async throws -> StatusResponse {
        try await getJSON("/api/status")
    }

    /// 心跳探测：拿实时状态 + 往返耗时（ms）。用 4s 短超时，掉线能秒级发现。
    func ping() async throws -> (StatusResponse, Int) {
        let t0 = Date()
        let (data, resp) = try await probeSession.data(from: url("/api/status"))
        try Self.checkHTTP(resp, body: data)
        let s: StatusResponse
        do {
            s = try JSONDecoder().decode(StatusResponse.self, from: data)
        } catch {
            throw APIError("解析 /api/status 响应失败：\(Self.preview(data))")
        }
        return (s, max(1, Int(Date().timeIntervalSince(t0) * 1000)))
    }

    /// 存储卷（内部存储 / SD 卡 / USB 的总量与剩余）
    func volumes() async throws -> [VolumeInfo] {
        let r: VolumeListResponse = try await getJSON("/api/volumes")
        return r.volumes
    }

    // MARK: - 文件列表

    func files(type: String, camera: String? = nil, category: String? = nil) async throws -> [CarFile] {
        var q = ["type": type]
        if let c = camera, c != "all" { q["camera"] = c }
        if let cat = category { q["category"] = cat }
        let r: FileListResponse = try await getJSON("/api/files", query: q)
        return r.files
    }

    /// 分页拉取（SD 卡上万条录像时必须用这个，否则一次几 MB JSON 会把弱车机拖到超时）
    func filesPage(type: String, camera: String? = nil, category: String? = nil,
                   limit: Int = 60, offset: Int = 0, refresh: Bool = false) async throws -> FilePage {
        var q = ["type": type, "limit": "\(limit)", "offset": "\(offset)"]
        if let c = camera, c != "all" { q["camera"] = c }
        if let cat = category { q["category"] = cat }
        if refresh { q["refresh"] = "1" }
        let r: FileListResponse = try await getJSON("/api/files", query: q)
        return FilePage(files: r.files,
                        total: r.total ?? r.files.count,
                        hasMore: r.hasMore ?? false,
                        indexing: r.indexing ?? false,
                        scanned: r.scanned ?? 0)
    }

    /// 截图列表
    func screenshots() async throws -> [CarFile] {
        try await files(type: "screenshot")
    }
    /// 记录仪分类列表
    func dashcam(category: MediaCategory) async throws -> [CarFile] {
        try await files(type: "dashcam", category: category.apiValue)
    }

    /// 车机文件浏览（内部存储 / SD 卡 / U 盘）。path 传空 = 列出各存储卷
    func browse(path: String, limit: Int = 300, offset: Int = 0) async throws -> BrowseResponse {
        try await getJSON("/api/browse", query: ["path": path,
                                                "limit": "\(limit)",
                                                "offset": "\(offset)"])
    }

    // MARK: - 下载（流式播放 / 缩略图）

    func downloadURL(path: String, format: String? = nil) -> URL {
        var q = ["path": path]
        if let f = format { q["format"] = f }
        return url("/api/download", query: q)
    }

    /// 缩略图 URL（车机端 thumbnails 与视频同目录，允许下载）
    func thumbURL(_ file: CarFile) -> URL? {
        guard let t = file.thumb else { return nil }
        return downloadURL(path: t)
    }

    /// 下载原始文件数据（缩略图等小文件）
    func fetchRaw(path: String) async throws -> Data {
        let (data, resp) = try await session.data(from: downloadURL(path: path))
        try Self.checkHTTP(resp)
        return data
    }

    // MARK: - 车机状态（字段动态，用字典承载避免脆 Codable）

    func deviceInfoDict() async throws -> [String: Any] {
        try await getJSONDict("/api/device/info")
    }

    /// - Parameter scope: user（默认）/ system / all，需车机端 v1.1.35+；老版本会忽略该参数
    func deviceAppsDict(scope: String? = nil) async throws -> [String: Any] {
        var q: [String: String] = [:]
        if let scope { q["scope"] = scope }
        return try await getJSONDict("/api/device/apps", query: q)
    }

    func devicePeripheralsDict() async throws -> [String: Any] {
        try await getJSONDict("/api/device/peripherals")
    }

    private func getJSONDict(_ path: String, query: [String: String] = [:]) async throws -> [String: Any] {
        let (data, resp) = try await session.data(from: url(path, query: query))
        try Self.checkHTTP(resp)
        guard let d = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError("响应格式错误")
        }
        return d
    }

    // MARK: - 分片上传

    func uploadInit(name: String, size: Int64, dir: String? = nil) async throws -> UploadInitResponse {
        var req = URLRequest(url: url("/api/upload/init"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["name": name, "size": size]
        if let d = dir, !d.isEmpty { body["dir"] = d }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        try Self.checkHTTP(resp, body: data)
        return try JSONDecoder().decode(UploadInitResponse.self, from: data)
    }

    func uploadChunk(id: String, offset: Int64, body: Data) async throws -> Int64 {
        var req = URLRequest(url: url("/api/upload", query: ["id": id, "offset": String(offset)]))
        req.httpMethod = "PUT"
        req.httpBody = body
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 120
        let (data, resp) = try await session.data(for: req)
        try Self.checkHTTP(resp, body: data)
        let r = try JSONDecoder().decode(UploadChunkResponse.self, from: data)
        guard r.ok, let newOffset = r.offset else {
            throw APIError(r.error ?? "上传分片失败")
        }
        return newOffset
    }

    func uploadComplete(id: String) async throws -> UploadCompleteResponse {
        var req = URLRequest(url: url("/api/upload/\(id)/complete"))
        req.httpMethod = "POST"
        let (data, resp) = try await session.data(for: req)
        try Self.checkHTTP(resp, body: data)
        let r = try? JSONDecoder().decode(UploadCompleteResponse.self, from: data)
        if let r = r { return r }
        // 服务端返回非 JSON 时兜底
        return UploadCompleteResponse(ok: (resp as? HTTPURLResponse)?.statusCode == 200,
                                      saved: nil, path: nil, name: nil, error: nil)
    }

    // MARK: - 车机快照流（/api/camera/frame）

    /// 单帧 JPEG 地址（带时间戳绕过缓存）
    func cameraFrameURL(cam: String) -> URL {
        url("/api/camera/frame", query: ["cam": cam,
                                         "t": "\(Int(Date().timeIntervalSince1970 * 1000))"])
    }

    /// 拉一帧 JPEG。用 6s 短超时：车机首帧可能要准备管线，但不能拖住整个界面。
    func fetchCameraFrame(cam: String) async throws -> Data {
        var req = URLRequest(url: cameraFrameURL(cam: cam))
        req.timeoutInterval = 6
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let msg = obj["error"] as? String, !msg.isEmpty {
                throw APIError(msg)
            }
            throw APIError("HTTP \(http.statusCode)")
        }
        return data
    }

    func cameraStatus() async throws -> [CameraFrameStatus] {
        let r: CameraFramesResponse = try await getJSON("/api/camera/status")
        return r.frames
    }

    // MARK: - 摄像头推流

    func streamStatus() async throws -> StreamStatusResponse {
        try await getJSON("/api/stream/status")
    }

    // MARK: - 车机屏幕截图（/api/screen/capture）

    /// 一次截图结果。source: adb = 现场截屏；cache = 车机 ADB 不可用时回退最近一张
    struct ScreenCapture {
        let data: Data
        let source: String
        let ms: Int
        let width: Int
        let height: Int
        let note: String?

        var isLive: Bool { source == "adb" }
    }

    /// 让车机现场截一张屏（PNG）。12s 超时：车机侧实测 0.4~0.6s，留足余量但不干等。
    func captureScreen() async throws -> ScreenCapture {
        var req = URLRequest(url: url("/api/screen/capture",
                                      query: ["t": "\(Int(Date().timeIntervalSince1970 * 1000))"]))
        req.timeoutInterval = 12
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw APIError("无效响应") }
        guard (200..<300).contains(http.statusCode) else {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let msg = obj["error"] as? String, !msg.isEmpty {
                throw APIError(msg)
            }
            throw APIError(http.statusCode == 404 ? "车机端不支持截图，请升级到 1.1.29" : "HTTP \(http.statusCode)")
        }
        func headerInt(_ name: String) -> Int {
            Int(http.value(forHTTPHeaderField: name) ?? "") ?? 0
        }
        let noteRaw = http.value(forHTTPHeaderField: "X-CarLink-Capture-Note")
        return ScreenCapture(data: data,
                             source: http.value(forHTTPHeaderField: "X-CarLink-Capture") ?? "adb",
                             ms: headerInt("X-CarLink-Capture-Ms"),
                             width: headerInt("X-CarLink-Width"),
                             height: headerInt("X-CarLink-Height"),
                             note: noteRaw?.removingPercentEncoding)
    }

    /// 车机 CarCap 目录里最近的截图（名称 / 大小 / 时间 / 路径）
    func recentScreenshots(limit: Int = 20) async throws -> ScreenShotsResponse {
        try await getJSON("/api/screen/recent", query: ["limit": "\(limit)"])
    }

    /// 远程重启车机整机（车机端 v1.1.30+）。
    /// 车机端会先回 200 再延迟 1.5s 执行 reboot，避免连接被掐断让客户端误判失败。
    func rebootCar() async throws {
        var req = URLRequest(url: url("/api/device/reboot"))
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode == 404 {
            throw APIError("车机端不支持远程重启，请先升级到 v1.1.30")
        }
        try Self.checkHTTP(resp, body: data)
    }

    /// 远程关闭车机整机（车机端 v1.1.39+）。
    /// 与 reboot 一样：车机端先回 200 再延迟 1.5s 执行 poweroff / reboot -p，
    /// 连接随系统断电断开属预期，客户端不当作错误。
    func powerOffCar() async throws {
        var req = URLRequest(url: url("/api/device/power"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["action": "shutdown"])
        req.timeoutInterval = 8
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode == 404 {
            throw APIError("车机端不支持远程关机，请先升级到 v1.1.39")
        }
        try Self.checkHTTP(resp, body: data)
    }

    /// 远程启动 / 关闭 / 卸载车机上的应用（车机端 v1.1.31+，卸载需 v1.1.36+）。
    /// 车机端走本地 root adbd 回环执行 monkey / am force-stop / pm uninstall，
    /// 返回 ok + message + output；卸载必须带 confirm，车机端会再校验一次。
    func controlApp(packageName: String, action: String, confirm: Bool = false) async throws -> [String: Any] {
        var req = URLRequest(url: url("/api/device/app/control"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = action == "uninstall" ? 45 : 20
        var body: [String: Any] = ["package": packageName, "action": action]
        if confirm { body["confirm"] = true }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode == 404 {
            throw APIError("车机端不支持应用启动/关闭，请先升级到 v1.1.31")
        }
        try Self.checkHTTP(resp, body: data)
        guard let d = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError("响应格式错误")
        }
        return d
    }

    /// 查询车机本地 adbd 回环状态（在线 / 端口 / 上次耗时 / 错误）
    func adbStatus() async throws -> [String: Any] {
        let (data, resp) = try await session.data(for: URLRequest(url: url("/api/device/adb/status")))
        if let http = resp as? HTTPURLResponse, http.statusCode == 404 {
            throw APIError("车机端不支持 ADB 工具，请先升级到 v1.1.32")
        }
        try Self.checkHTTP(resp, body: data)
        guard let d = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError("响应格式错误")
        }
        return (d["adb"] as? [String: Any]) ?? d
    }

    /// 执行一条自定义 ADB shell 命令（车机端 v1.1.32+，返回 ok / output / ms）
    func runAdbShell(command: String) async throws -> [String: Any] {
        var req = URLRequest(url: url("/api/device/shell"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 20
        req.httpBody = try JSONSerialization.data(withJSONObject: ["command": command])
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode == 404 {
            throw APIError("车机端不支持 ADB 快捷指令，请先升级到 v1.1.32")
        }
        try Self.checkHTTP(resp, body: data)
        guard let d = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError("响应格式错误")
        }
        return d
    }

    // MARK: - ADB 安装应用（车机端 v1.1.33+）

    /// 手机先按链接把 APK 下载到临时文件，再走上传安装。
    /// 好处：不要求车机自身能访问外网，带签名 / 时效的下载地址也能用。
    func downloadApkToTemp(_ link: String) async throws -> URL {
        guard let u = URL(string: link),
              let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw APIError("请输入 http/https 开头的有效 APK 地址")
        }
        var req = URLRequest(url: u)
        req.timeoutInterval = 180
        let (tmp, resp) = try await session.download(for: req)
        try Self.checkHTTP(resp)
        let dst = FileManager.default.temporaryDirectory
            .appendingPathComponent("carlink-apk-\(Int(Date().timeIntervalSince1970)).apk")
        try? FileManager.default.removeItem(at: dst)
        try FileManager.default.copyItem(at: tmp, to: dst)
        return dst
    }

    /// 让车机自己按 URL 下载 APK 并安装（需车机可访问该地址）
    func installApkFromURL(_ link: String) async throws -> ApkInstallResult {
        var req = URLRequest(url: url("/api/device/app/install/url"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 300
        req.httpBody = try JSONSerialization.data(withJSONObject: ["url": link])
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode == 404 {
            throw APIError("车机端不支持 ADB 安装应用，请先升级到 v1.1.33")
        }
        try Self.checkHTTP(resp, body: data)
        return try Self.parseInstall(data)
    }

    /// 上传本机 APK 到车机并安装。progress 回调 0...1（上传阶段）。
    /// body 是二进制，不能用 URLRequest.httpBody + data(for:) 的通用封装，
    /// 走 uploadTask(fromFile:) + delegate 才有进度、也不会把整个 APK 读进内存。
    func installApk(fileAt: URL, progress: @escaping (Double) -> Void) async throws -> ApkInstallResult {
        var comps = URLComponents(string: baseURLText + "/api/device/app/install")!
        comps.queryItems = [URLQueryItem(name: "name", value: fileAt.lastPathComponent)]
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "POST"
        req.setValue("application/vnd.android.package-archive", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 300

        let delegate = UploadProgressDelegate(progress)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 300
        cfg.timeoutIntervalForResource = 600
        let uploadSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { uploadSession.finishTasksAndInvalidate() }

        let pair: (Data, URLResponse) = try await withCheckedThrowingContinuation {
            (cont: CheckedContinuation<(Data, URLResponse), Error>) in
            let task = uploadSession.uploadTask(with: req, fromFile: fileAt) { d, r, e in
                if let e = e { cont.resume(throwing: e) }
                else if let r = r { cont.resume(returning: (d ?? Data(), r)) }
                else { cont.resume(throwing: APIError("上传无响应")) }
            }
            task.resume()
        }
        let (data, resp) = pair
        if let http = resp as? HTTPURLResponse, http.statusCode == 404 {
            throw APIError("车机端不支持 ADB 安装应用，请先升级到 v1.1.33")
        }
        try Self.checkHTTP(resp, body: data)
        return try Self.parseInstall(data)
    }

    private static func parseInstall(_ data: Data) throws -> ApkInstallResult {
        guard let d = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError("响应格式错误：" + preview(data))
        }
        return ApkInstallResult(d)
    }

    /// 远程修改车机配置（键名与车机端 /api/config 一致，
    /// 如 stream_front_on / stream_front_url；改完车机会自动重载推流）
    func updateConfig(_ body: [String: Any]) async throws {
        var req = URLRequest(url: url("/api/config"))
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        try Self.checkHTTP(resp, body: data)
    }

    // MARK: - 电视 / 车机遥控输入（车机端 v1.1.38+）
    //
    // 飞鼠的实时位移走 UDP（AirMouseLink），这里只放「一条一条发也不影响手感」的动作：
    // 点击、按键、文本、滚动、配置。UDP 被防火墙拦掉时，AirMouseLink 会回退到这里的 move。

    private func postJSON(_ path: String, _ body: [String: Any],
                          timeout: TimeInterval = 12) async throws -> [String: Any] {
        var req = URLRequest(url: url(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode == 404 {
            throw APIError("电视端不支持遥控输入，请先升级到 v1.1.38")
        }
        // 503 = 无障碍没开，车机端的中文原因原样透出，界面直接展示
        try Self.checkHTTP(resp, body: data)
        guard let d = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError("响应格式错误：\(Self.preview(data))")
        }
        return d
    }

    func inputStatus() async throws -> InputStatus {
        let d: [String: Any] = try await getJSONDict("/api/input/status")
        return InputStatus(d)
    }

    func inputConfig(_ body: [String: Any]) async throws -> InputStatus {
        InputStatus(try await postJSON("/api/input/config", body))
    }

    func inputDiagnose() async throws -> [String: Any] {
        try await getJSONDict("/api/input/diagnose")
    }

    func inputMove(dx: Int, dy: Int) async throws {
        _ = try await postJSON("/api/input/move", ["dx": dx, "dy": dy], timeout: 5)
    }

    /// mode: tap | double | long；坐标传 nil = 用电视端光标当前位置
    func inputTap(x: Int? = nil, y: Int? = nil, mode: String = "tap") async throws {
        var body: [String: Any] = ["mode": mode]
        if let x, let y { body["x"] = x; body["y"] = y }
        _ = try await postJSON("/api/input/tap", body)
    }

    func inputScroll(_ notches: Int) async throws {
        _ = try await postJSON("/api/input/scroll", ["dy": notches], timeout: 6)
    }

    /// action: start | move | end（连续拖动，Android 8+ 才跟手）
    func inputDrag(_ action: String, dx: Int = 0, dy: Int = 0) async throws {
        _ = try await postJSON("/api/input/drag", ["action": action, "dx": dx, "dy": dy], timeout: 6)
    }

    /// 按键名见车机端 Api.keyCode()：home / back / up / down / left / right / ok /
    /// volup / voldown / power / menu / input / mute / playpause / next / prev …
    @discardableResult
    func inputKey(_ name: String) async throws -> [String: Any] {
        try await postJSON("/api/input/key", ["key": name], timeout: 8)
    }

    /// mode: clip（整句）| live（实时追加）| auto
    func inputText(_ text: String, mode: String = "auto") async throws -> [String: Any] {
        try await postJSON("/api/input/text", ["text": text, "mode": mode], timeout: 15)
    }

    func mouseStart(port: Int = 0) async throws -> [String: Any] {
        var body: [String: Any] = ["action": "start"]
        if port > 0 { body["port"] = port }
        let d = try await postJSON("/api/input/mouse", body, timeout: 8)
        return (d["mouse"] as? [String: Any]) ?? d
    }

    /// 电视屏幕开 / 关（KEYCODE_WAKEUP / SLEEP，部分电视与盒子不支持）
    func screenPower(on: Bool) async throws {
        _ = try await postJSON("/api/device/screen", ["on": on], timeout: 8)
    }
}

// MARK: - 电视端输入状态（/api/input/status）

struct InputStatus {
    var ready = false
    var mode = "adb"
    var x = 0
    var y = 0
    var screenW = 1920
    var screenH = 1080
    var sensitivity = 1.0
    var cursorSize = 22
    var cursorColor = "#34C759"
    var scrollStep = 120
    var hideMs = 4000
    var smooth = true
    var udpPort = 8081
    var udpRunning = false
    var packets = 0
    var hint = ""

    init(_ d: [String: Any]) {
        ready = d["ready"] as? Bool ?? false
        mode = d["mode"] as? String ?? "adb"
        x = (d["x"] as? NSNumber)?.intValue ?? 0
        y = (d["y"] as? NSNumber)?.intValue ?? 0
        screenW = (d["screenW"] as? NSNumber)?.intValue ?? 1920
        screenH = (d["screenH"] as? NSNumber)?.intValue ?? 1080
        if let c = d["config"] as? [String: Any] {
            sensitivity = (c["sensitivity"] as? NSNumber)?.doubleValue ?? 1.0
            cursorSize = (c["cursorSize"] as? NSNumber)?.intValue ?? 22
            cursorColor = c["cursorColor"] as? String ?? "#34C759"
            scrollStep = (c["scrollStep"] as? NSNumber)?.intValue ?? 120
            hideMs = (c["hideMs"] as? NSNumber)?.intValue ?? 4000
            smooth = c["smooth"] as? Bool ?? true
        }
        if let u = d["udp"] as? [String: Any] {
            udpPort = (u["port"] as? NSNumber)?.intValue ?? 8081
            udpRunning = u["running"] as? Bool ?? false
            packets = (u["packets"] as? NSNumber)?.intValue ?? 0
        }
        hint = d["hint"] as? String ?? ""
    }
}

// MARK: - APK 安装结果

struct ApkInstallResult {
    let ok: Bool
    let package: String
    let versionName: String
    let versionCode: Int
    let size: Int64
    let ms: Int
    let output: String
    let name: String
    let message: String

    init(_ d: [String: Any]) {
        ok = d["ok"] as? Bool == true
        package = d["package"] as? String ?? ""
        versionName = d["versionName"] as? String ?? ""
        versionCode = (d["versionCode"] as? NSNumber)?.intValue ?? 0
        size = (d["size"] as? NSNumber)?.int64Value ?? 0
        ms = (d["ms"] as? NSNumber)?.intValue ?? 0
        output = d["output"] as? String ?? ""
        name = d["name"] as? String ?? ""
        message = d["message"] as? String ?? ""
    }
}

/// 上传进度回调（URLSession delegate 在后台队列触发，调用方自行切主线程）
private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate {
    private let onProgress: (Double) -> Void

    init(_ onProgress: @escaping (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        let p = min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend))
        DispatchQueue.main.async { self.onProgress(p) }
    }
}
