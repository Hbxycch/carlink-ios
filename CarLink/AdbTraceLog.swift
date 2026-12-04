import Foundation
import SwiftUI

// MARK: - ADB 全量命令日志
//
// 与 AdbOpLog（业务动作 20 条）不同：这里记录每条真实命令，含连接尝试、
// 耗时、返回与错误，落盘保留最近 1000 条，用来排查「连不上 / 命令没反应」。

final class AdbTraceLog: ObservableObject {
    static let shared = AdbTraceLog()

    struct Entry: Identifiable, Codable {
        let id: UUID
        let at: Date
        let host: String
        let port: Int
        let phase: String        // 连接 / 命令 / 推送
        let command: String
        let ok: Bool
        let ms: Int
        let output: String
    }

    @Published private(set) var items: [Entry] = []

    private let limit = 1000
    private let maxOutput = 8_000
    private var pendingSave: DispatchWorkItem?

    private var fileURL: URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                                in: .userDomainMask).first else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("adb-trace.json")
    }

    init() {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([Entry].self, from: data) else { return }
        items = list
    }

    func add(host: String, port: Int, phase: String, command: String,
             ok: Bool, ms: Int, output: String) {
        let trimmed = output.count > maxOutput ? String(output.prefix(maxOutput)) + "\n…（已截断）" : output
        let e = Entry(id: UUID(), at: Date(), host: host, port: port, phase: phase,
                      command: command, ok: ok, ms: ms, output: trimmed)
        let insert = { [weak self] in
            guard let self else { return }
            self.items.insert(e, at: 0)
            if self.items.count > self.limit {
                self.items.removeLast(self.items.count - self.limit)
            }
            self.scheduleSave()
        }
        if Thread.isMainThread { insert() } else { DispatchQueue.main.async(execute: insert) }
    }

    func clear() {
        items = []
        pendingSave?.cancel()
        if let url = fileURL { try? FileManager.default.removeItem(at: url) }
    }

    /// 导出成纯文本，便于整段复制给他人排查
    func exportText() -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return items.reversed().map { e in
            let addr = e.host.isEmpty ? "-" : "\(e.host):\(e.port)"
            let head = "[\(f.string(from: e.at))] \(e.ok ? "OK " : "ERR") \(e.ms)ms \(addr) \(e.phase) \(e.command)"
            return e.output.isEmpty ? head : head + "\n" + e.output
        }.joined(separator: "\n\n")
    }

    private func scheduleSave() {
        pendingSave?.cancel()
        let snapshot = items
        let work = DispatchWorkItem { [weak self] in self?.write(snapshot) }
        pendingSave = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func write(_ list: [Entry]) {
        guard let url = fileURL, let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
