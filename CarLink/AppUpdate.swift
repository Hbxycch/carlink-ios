import Foundation
import SwiftUI

// MARK: - 在线更新（OTA 平台清单：https://ota-dl.zood.org/ota/carlink-ios/ios-version.json）

struct AppUpdateInfo: Codable, Equatable {
    let version: String
    let build: String?
    let ipaUrl: String
    let size: Int64?
    let md5: String?
    let changelog: String?
    let date: String?

    /// 完整版本号显示："1.0.3 (5)"
    var displayVersion: String {
        version + (build.map { " (\($0))" } ?? "")
    }

    /// 忽略版本的去重键（同版本不同 build 也算新版本）
    var key: String { "\(version)#\(build ?? "0")" }
}

@MainActor
final class UpdateChecker: ObservableObject {
    /// OTA 清单地址：走 OTA 平台分发域（清单以静态文件形式存放在 carlink-ios 应用目录下，
    /// 与 ipa 同域同目录，字段结构保持 version/build/ipaUrl/size/md5/changelog/date）
    static let manifestURL = URL(string: "https://ota-dl.zood.org/ota/carlink-ios/ios-version.json")!
    /// 兜底：旧 nginx/Lucky 通道（同一份结构）
    static let legacyManifestURL = URL(string: "https://smartdash-ota.w.zood.org:8888/carlink/ios-version.json")!

    @Published var available: AppUpdateInfo?
    @Published var checking = false
    @Published var lastResultText: String?

    /// 用户已忽略的版本（点击「稍后再说」后不再打扰）
    @AppStorage("dismissedUpdateKey") private var dismissedKey: String = ""

    /// 清单用 nginx 托管且带 Cache-Control: max-age=3600，
    /// 用共享 URLSession 会拿到一小时内的旧清单（表现为「刚发布却不提示新版本」）。
    /// 这里用 ephemeral + 强制忽略缓存，并附加时间戳参数双保险。
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 30
        return URLSession(configuration: cfg)
    }()

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    static var currentBuild: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "0"
    }

    static var currentDisplay: String {
        "\(currentVersion) (\(currentBuild))"
    }

    /// 语义化版本比较：a 是否比 b 新（"1.10.0" > "1.9.2"）
    static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").compactMap { Int($0) }
        let pb = b.split(separator: ".").compactMap { Int($0) }
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // MARK: - 清单解析（兼容平台 ios 段与旧扁平结构）

    /// 平台清单里 versionCode 有时是数字、有时是字符串（如 "66"），两种都接受
    private struct LenientString: Decodable {
        let value: String
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let s = try? c.decode(String.self) { value = s }
            else if let i = try? c.decode(Int.self) { value = String(i) }
            else if let d = try? c.decode(Double.self) { value = String(Int(d)) }
            else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: decoder.codingPath, debugDescription: "既不是字符串也不是数字"))
            }
        }
    }

    private struct ManifestIOS: Decodable {
        let versionCode: LenientString?
        let versionName: String?
        let ipaUrl: String?
        let changelog: String?
        let size: Int64?
        let md5: String?

        var info: AppUpdateInfo? {
            guard let url = ipaUrl, !url.isEmpty else { return nil }
            let ver = (versionName?.isEmpty == false ? versionName! : nil) ?? versionCode?.value ?? ""
            guard !ver.isEmpty else { return nil }
            return AppUpdateInfo(version: ver, build: versionCode?.value, ipaUrl: url,
                                 size: size, md5: md5, changelog: changelog, date: nil)
        }
    }

    private struct Manifest: Decodable {
        let ios: ManifestIOS?
        // 旧扁平结构字段
        let version: String?
        let build: String?
        let versionName: LenientString?
        let versionCode: LenientString?
        let ipaUrl: String?
        let size: Int64?
        let md5: String?
        let changelog: String?
        let date: String?

        var info: AppUpdateInfo? {
            // 优先扁平结构（本应用清单即此形态）；仅当没有 ipaUrl 时才读平台的 ios 段，
            // 避免平台清单里被合并进来的其他 iOS 应用（ios 段为全局共享）覆盖本应用版本。
            if let url = ipaUrl, !url.isEmpty {
                let ver = version ?? versionName?.value ?? versionCode?.value ?? ""
                guard !ver.isEmpty else { return nil }
                return AppUpdateInfo(version: ver, build: build ?? versionCode?.value ?? versionName?.value,
                                     ipaUrl: url, size: size, md5: md5, changelog: changelog, date: date)
            }
            return ios?.info
        }
    }

    private static func fetchInfo(_ base: URL) async throws -> AppUpdateInfo {
        var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970)))]
        guard let url = comps?.url else { throw APIError("清单地址无效") }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw APIError("HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        guard let info = manifest.info else { throw APIError("清单缺少 ipaUrl 或版本号") }
        return info
    }

    /// 拉取清单并比较版本
    /// - Parameter silent: 静默模式（启动自动检查）：无更新/已忽略时不提示，失败不报错
    func check(silent: Bool) async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        do {
            var info: AppUpdateInfo
            do {
                info = try await Self.fetchInfo(Self.manifestURL)
            } catch {
                info = try await Self.fetchInfo(Self.legacyManifestURL)
            }

            // 版本号更大，或同版本号但 build 更高，都算有更新
            let newerVersion = Self.isNewer(info.version, than: Self.currentVersion)
            let newerBuild = info.version == Self.currentVersion
                && Self.isNewer(info.build ?? "0", than: Self.currentBuild)

            if newerVersion || newerBuild {
                if silent && info.key == dismissedKey { return }
                available = info
                lastResultText = nil
            } else {
                available = nil
                if !silent { lastResultText = "已是最新（\(Self.currentDisplay)）" }
            }
        } catch {
            if !silent {
                lastResultText = "检查失败：\(error.localizedDescription)"
            }
        }
    }

    /// 用户选择忽略本次更新
    func dismiss() {
        if let v = available { dismissedKey = v.key }
        available = nil
    }
}
