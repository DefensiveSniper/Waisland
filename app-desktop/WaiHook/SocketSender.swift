import Darwin

/// 一次性把一行写进 WAI 的 Unix socket。非阻塞连接、整体预算内写完,服务端不在就直接放弃。
enum SocketSender {
    static func socketPath(env: [String: String]) -> String {
        if let path = env["WAI_HOOK_SOCKET"], !path.isEmpty { return path }
        var home = env["HOME"] ?? ""
        if home.isEmpty, let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            home = String(cString: dir)
        }
        return home + "/.wai/run/hooks.sock"
    }

    @discardableResult
    static func send(_ line: [UInt8], to path: String, budgetMilliseconds: Int) -> Bool {
        let deadline = now() + UInt64(budgetMilliseconds) * 1_000_000
        var addr = sockaddr_un()
        let pathBytes = Array(path.utf8)
        guard !pathBytes.isEmpty, pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            return false
        }
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc != 0 {
            guard errno == EINPROGRESS, waitWritable(fd, until: deadline) else { return false }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0, err == 0 else { return false }
        }

        var offset = 0
        while offset < line.count {
            let n = line.withUnsafeBytes { raw in
                write(fd, raw.baseAddress! + offset, raw.count - offset)
            }
            if n > 0 { offset += n; continue }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN, waitWritable(fd, until: deadline) { continue }
            return false
        }
        return true
    }

    private static func waitWritable(_ fd: Int32, until deadline: UInt64) -> Bool {
        while true {
            let current = now()
            guard current < deadline else { return false }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ms = Int32(min((deadline - current) / 1_000_000 + 1, 1000))
            let rc = poll(&pfd, 1, ms)
            if rc > 0 { return pfd.revents & Int16(POLLOUT) != 0 }
            if rc < 0, errno == EINTR { continue }
            if rc == 0 { continue }
            return false
        }
    }

    private static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }
}
