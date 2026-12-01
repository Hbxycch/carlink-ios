import Foundation
import Network

/// 飞鼠增量流（手机 → 电视 UDP 8081）
///
/// 为什么单独开一条 UDP：一秒钟几十个位移包，每个都走一次 HTTP 建连 + JSON 解析，
/// 电视上的光标会一顿一顿地跳。UDP 只发 8 字节定长包，丢一两帧只是少走一点，
/// 观感比「卡住重连」好得多。
///
/// 包格式（8 字节，大端，与车机端 MouseServer 一致）：
///   [0] magic 0x43  [1] type  [2..3] dx  [4..5] dy  [6..7] arg
///
/// UDP 不通（防火墙 / 不在同一网段 / 电视端端口被占）时自动降级 HTTP：
/// 位移 55ms 合批一次，点击按键各发一条 —— 手感差些，但功能不缺。
@MainActor
final class AirMouseLink: ObservableObject {

    enum Packet: UInt8 {
        case move = 1
        case tap = 2
        case double = 3
        case long = 4
        case scroll = 5
        case key = 6
        case dragStart = 8
        case dragMove = 9
        case dragEnd = 10
        case back = 11
        case home = 12
        case recents = 13
    }

    @Published private(set) var connected = false
    @Published private(set) var sent = 0
    @Published private(set) var error: String?
    /// true = UDP 不可用，正在走 HTTP 兜底
    @Published private(set) var degraded = false

    private var conn: NWConnection?
    private let queue = DispatchQueue(label: "org.zood.carlink.mouse")
    private var client: APIClient?
    private var host = ""
    private var port: UInt16 = 8081

    private var accX = 0
    private var accY = 0
    private var flushTask: Task<Void, Never>?

    // MARK: - 连接

    /// 绑定目标。同一个 host:port 重复调用不会重建连接。
    func attach(client: APIClient?, host: String, port: Int) {
        self.client = client
        let p = UInt16(max(1, min(65535, port)))
        if conn != nil, self.host == host, self.port == p { return }
        close()
        guard !host.isEmpty, let nwPort = NWEndpoint.Port(rawValue: p) else { return }
        self.host = host
        self.port = p

        let c = NWConnection(host: NWEndpoint.Host(host),
                             port: nwPort,
                             using: .udp)
        conn = c
        c.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    self.connected = true
                    self.degraded = false
                    self.error = nil
                case .waiting(let e):
                    self.connected = false
                    self.degraded = true
                    self.error = "UDP 等待中：\(e.localizedDescription)"
                case .failed(let e):
                    self.connected = false
                    self.degraded = true
                    self.error = "UDP 不可用，已改用 HTTP：\(e.localizedDescription)"
                case .cancelled:
                    self.connected = false
                default:
                    break
                }
            }
        }
        c.start(queue: queue)
    }

    func close() {
        flushTask?.cancel()
        flushTask = nil
        conn?.cancel()
        conn = nil
        connected = false
        accX = 0
        accY = 0
    }

    // MARK: - 发送

    func send(_ type: Packet, dx: Int = 0, dy: Int = 0, arg: Int = 0) {
        guard let c = conn, connected else {
            httpFallback(type, dx: dx, dy: dy, arg: arg)
            return
        }
        var data = Data(capacity: 8)
        data.append(0x43)
        data.append(type.rawValue)
        appendInt16(&data, dx)
        appendInt16(&data, dy)
        appendInt16(&data, arg)
        c.send(content: data, completion: .contentProcessed { _ in })
        sent += 1
    }

    private func appendInt16(_ data: inout Data, _ v: Int) {
        let clamped = Int16(max(-32768, min(32767, v)))
        let be = UInt16(bitPattern: clamped).bigEndian
        withUnsafeBytes(of: be) { data.append(contentsOf: $0) }
    }

    // MARK: - HTTP 兜底

    private func httpFallback(_ type: Packet, dx: Int, dy: Int, arg: Int) {
        guard let client else { return }
        switch type {
        case .move, .dragMove:
            accX += dx
            accY += dy
            scheduleFlush()
        case .tap:
            Task { try? await client.inputTap() }
        case .double:
            Task { try? await client.inputTap(mode: "double") }
        case .long:
            Task { try? await client.inputTap(mode: "long") }
        case .scroll:
            Task { try? await client.inputScroll(arg == 0 ? 1 : arg) }
        case .key:
            Task { try? await client.inputKey(String(arg)) }
        case .dragStart:
            Task { try? await client.inputDrag("start") }
        case .dragEnd:
            Task { try? await client.inputDrag("end") }
        case .back:
            Task { try? await client.inputKey("back") }
        case .home:
            Task { try? await client.inputKey("home") }
        case .recents:
            Task { try? await client.inputKey("recents") }
        }
    }

    /// 位移合批：55ms 一次，最多 18 次/秒 —— 再快手机端自己就先卡了
    private func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 55_000_000)
            guard let self else { return }
            let x = self.accX, y = self.accY
            self.accX = 0
            self.accY = 0
            self.flushTask = nil
            if (x != 0 || y != 0), let c = self.client {
                try? await c.inputMove(dx: x, dy: y)
            }
        }
    }
}
