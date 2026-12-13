import Foundation

/// 外部智能体 hook 的接收端:Unix socket(目录 0700、socket 0600),一行一个 JSON 事件,只收同一用户的连接。
/// 坏行、超长行直接丢弃;解码在后台串行队列,事件按到达顺序投递到主线程。
final class HookServer {
    enum StartError: Error, Equatable {
        case pathTooLong
        case alreadyRunning
        case posix(String, Int32)
    }

    static let maxLineBytes = 64 * 1024
    static let maxClients = 64
    /// 单个连接最长保留时间;上报端一次只写一行,超时的连接视为卡死。
    static let clientTimeout: TimeInterval = 5

    /// `WAI_HOOK_SOCKET` 覆盖默认路径(测试与并行实例用)。
    static var defaultSocketPath: String {
        if let path = ProcessInfo.processInfo.environment["WAI_HOOK_SOCKET"], !path.isEmpty {
            return path
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wai/run/hooks.sock").path
    }

    let socketPath: String
    private let handler: @MainActor (HookEvent) -> Void
    private let queue = DispatchQueue(label: "wai.hook-server")
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var clients: [Int32: Client] = [:]
    private var droppedLines = 0

    private final class Client {
        let fd: Int32
        let source: DispatchSourceRead
        var buffer = Data()
        var overflowed = false
        init(fd: Int32, source: DispatchSourceRead) { self.fd = fd; self.source = source }
    }

    init(socketPath: String = HookServer.defaultSocketPath,
         handler: @escaping @MainActor (HookEvent) -> Void) {
        self.socketPath = socketPath
        self.handler = handler
    }

    /// 走到 deinit 时已无其它引用,直接清理;可能正处在内部队列上,不能再 sync。
    deinit { stopLocked() }

    func start() throws {
        try queue.sync { try startLocked() }
    }

    func stop() {
        queue.sync { stopLocked() }
    }

    /// 被丢弃的坏行数(测试观测用)。
    var droppedLineCount: Int { queue.sync { droppedLines } }

    // MARK: - Listen

    private func startLocked() throws {
        guard listenFD < 0 else { return }
        var addr = sockaddr_un()
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw StartError.pathTooLong }
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: pathBytes) }

        let dir = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        chmod(dir, 0o700)
        try removeStaleSocket(&addr)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StartError.posix("socket", errno) }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let err = errno
            close(fd)
            throw StartError.posix("bind", err)
        }
        chmod(socketPath, 0o600)
        guard listen(fd, 64) == 0 else {
            let err = errno
            close(fd)
            unlink(socketPath)
            throw StartError.posix("listen", err)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPending() }
        source.setCancelHandler { close(fd) }
        source.resume()
        acceptSource = source
    }

    /// 能连上说明另一个实例在用,不抢;连不上的残留文件才删。
    private func removeStaleSocket(_ addr: inout sockaddr_un) throws {
        var st = stat()
        guard lstat(socketPath, &st) == 0 else { return }
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        if probe >= 0 {
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            close(probe)
            if rc == 0 { throw StartError.alreadyRunning }
        }
        guard unlink(socketPath) == 0 else { throw StartError.posix("unlink", errno) }
    }

    private func stopLocked() {
        for client in clients.values { drop(client) }
        clients.removeAll()
        guard listenFD >= 0 else { return }
        acceptSource?.cancel()
        acceptSource = nil
        listenFD = -1
        unlink(socketPath)
    }

    // MARK: - Clients

    private func acceptPending() {
        while true {
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else { return }
            var uid: uid_t = 0, gid: gid_t = 0
            guard clients.count < Self.maxClients,
                  getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
                close(fd)
                continue
            }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            let client = Client(fd: fd, source: source)
            clients[fd] = client
            source.setEventHandler { [weak self, weak client] in
                guard let self, let client else { return }
                self.readAvailable(client)
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            queue.asyncAfter(deadline: .now() + Self.clientTimeout) { [weak self, weak client] in
                guard let self, let client, self.clients[client.fd] === client else { return }
                self.finish(client)
            }
        }
    }

    private func readAvailable(_ client: Client) {
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = chunk.withUnsafeMutableBytes { read(client.fd, $0.baseAddress, $0.count) }
            if n > 0 {
                consume(chunk[0..<n], client)
                continue
            }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN { return }
            finish(client)
            return
        }
    }

    /// 超长行:丢弃到下一个换行为止,不把整条连接拖死。
    private func consume(_ bytes: ArraySlice<UInt8>, _ client: Client) {
        for byte in bytes {
            if byte == 0x0A {
                if client.overflowed {
                    droppedLines += 1
                } else if !client.buffer.isEmpty {
                    deliver(client.buffer)
                }
                client.buffer.removeAll(keepingCapacity: true)
                client.overflowed = false
                continue
            }
            guard !client.overflowed else { continue }
            if client.buffer.count >= Self.maxLineBytes {
                client.overflowed = true
                client.buffer.removeAll(keepingCapacity: true)
                continue
            }
            client.buffer.append(byte)
        }
    }

    /// 连接结束时末行没有换行也照常处理。
    private func finish(_ client: Client) {
        if client.overflowed {
            droppedLines += 1
        } else if !client.buffer.isEmpty {
            deliver(client.buffer)
        }
        client.buffer.removeAll()
        clients[client.fd] = nil
        drop(client)
    }

    private func drop(_ client: Client) {
        client.source.cancel()
    }

    private func deliver(_ line: Data) {
        guard let event = HookEvent.decode(line: line) else {
            droppedLines += 1
            return
        }
        let handler = self.handler
        DispatchQueue.main.async {
            MainActor.assumeIsolated { handler(event) }
        }
    }
}
