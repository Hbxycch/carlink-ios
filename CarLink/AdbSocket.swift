import Foundation

// MARK: - ADB 传输层（BSD socket）
//
// 为什么不用 Network.framework：
//  iOS 的 NWConnection 在 VPN 隧道（Tailscale / CGNAT 100.64/10）下会先做路径评估，
//  路径不满足时进入 .waiting 且不报错，表现为「连接中」卡到超时，而同一地址用
//  URLSession（BSD socket）却能正常连上。ADB 必须走和 URLSession 一样的内核路径。
//
// 线程模型：
//  - readQueue 串行：只做阻塞 recv，循环等到有数据或 socket 关闭；
//  - writeQueue 串行：只做 send；
//  - close() 可在任意线程调用，shutdown 让阻塞 recv 立刻返回。

final class AdbSocket {
    private var fd: Int32 = -1
    private var closed = false
    private let stateLock = NSLock()
    private let readQueue = DispatchQueue(label: "carlink.adb.read")
    private let writeQueue = DispatchQueue(label: "carlink.adb.write")

    var isOpen: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return fd >= 0 && !closed
    }

    // MARK: 建连

    func connect(host: String, port: Int, timeout: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try self.connectBlocking(host: host, port: port, timeout: timeout)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func connectBlocking(host: String, port: Int, timeout: TimeInterval) throws {
        var hints = addrinfo()
        hints.ai_family = AF_INET          // 车机地址均为 IPv4
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var info: UnsafeMutablePointer<addrinfo>?
        let gr = getaddrinfo(host, String(port), &hints, &info)
        guard gr == 0, let first = info else {
            throw AdbError.transport("地址解析失败（\(host)）")
        }
        defer { freeaddrinfo(info) }

        let s = socket(first.pointee.ai_family, first.pointee.ai_socktype, first.pointee.ai_protocol)
        guard s >= 0 else { throw AdbError.transport("无法创建 socket") }

        // socket 关闭后继续写会触发 SIGPIPE，直接杀进程；用 SO_NOSIGPIPE 关掉
        var noSigPipe: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                   socklen_t(MemoryLayout<Int32>.size))

        // 非阻塞 connect + poll 做超时，避免连不上时无限挂起
        let flags = fcntl(s, F_GETFL, 0)
        _ = fcntl(s, F_SETFL, flags | O_NONBLOCK)
        let rc = Darwin.connect(s, first.pointee.ai_addr, first.pointee.ai_addrlen)
        if rc != 0 {
            guard errno == EINPROGRESS else {
                let e = errno
                Darwin.close(s)
                throw AdbError.transport(Self.describe(e))
            }
            var pfd = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
            let pr = poll(&pfd, 1, Int32(max(1, timeout) * 1000))
            guard pr > 0 else {
                Darwin.close(s)
                throw AdbError.timeout
            }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &len)
            guard err == 0 else {
                Darwin.close(s)
                throw AdbError.transport(Self.describe(err))
            }
        }
        _ = fcntl(s, F_SETFL, flags)

        var one: Int32 = 1
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one,
                   socklen_t(MemoryLayout<Int32>.size))
        var rcv = timeval(tv_sec: 20, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &rcv,
                   socklen_t(MemoryLayout<timeval>.size))
        var snd = timeval(tv_sec: 20, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &snd,
                   socklen_t(MemoryLayout<timeval>.size))

        stateLock.lock()
        fd = s
        closed = false
        stateLock.unlock()
    }

    // MARK: 读写

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            writeQueue.async {
                do {
                    try self.writeBlocking(data)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func writeBlocking(_ data: Data) throws {
        let s = currentFD()
        guard s >= 0 else { throw AdbError.closed }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            var off = 0
            while off < raw.count {
                let n = send(s, base.advanced(by: off), raw.count - off, 0)
                if n > 0 {
                    off += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    throw AdbError.timeout
                } else {
                    throw AdbError.transport(Self.describe(errno))
                }
            }
        }
    }

    /// 阻塞读：等到有数据、socket 关闭或连续超时。空闲连接不代表断开，所以超时后继续等。
    func read(max: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            readQueue.async {
                var buf = [UInt8](repeating: 0, count: max)
                while true {
                    let s = self.currentFD()
                    guard s >= 0 else {
                        cont.resume(throwing: AdbError.closed)
                        return
                    }
                    let n = recv(s, &buf, max, 0)
                    if n > 0 {
                        cont.resume(returning: Data(buf[0..<n]))
                        return
                    }
                    if n == 0 {
                        cont.resume(throwing: AdbError.closed)
                        return
                    }
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        if self.isClosed {
                            cont.resume(throwing: AdbError.closed)
                            return
                        }
                        continue          // 空闲，继续等
                    }
                    cont.resume(throwing: AdbError.transport(Self.describe(errno)))
                    return
                }
            }
        }
    }

    var isClosed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return closed
    }

    func close() {
        stateLock.lock()
        let s = fd
        fd = -1
        closed = true
        stateLock.unlock()
        guard s >= 0 else { return }
        shutdown(s, SHUT_RDWR)
        Darwin.close(s)
    }

    private func currentFD() -> Int32 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return closed ? -1 : fd
    }

    private static func describe(_ code: Int32) -> String {
        switch code {
        case ECONNREFUSED: return "连接被拒绝（端口没开）"
        case ECONNRESET: return "连接被重置"
        case ENETUNREACH: return "网络不可达"
        case EHOSTUNREACH: return "主机不可达"
        case ETIMEDOUT: return "连接超时"
        case EBADF: return "连接已被关闭"
        default:
            return strerror(code).map { String(cString: $0) } ?? "errno \(code)"
        }
    }
}
