import Darwin

/// 进程级兜底:总时限到点、写断开的 socket、运行时崩溃,一律静默以 0 退出。
enum HookGuard {
    static func arm(deadlineMilliseconds: Int) {
        signal(SIGPIPE, SIG_IGN)
        for sig in [SIGALRM, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE] {
            signal(sig) { _ in _exit(0) }
        }
        var timer = itimerval(
            it_interval: timeval(tv_sec: 0, tv_usec: 0),
            it_value: timeval(tv_sec: deadlineMilliseconds / 1000,
                              tv_usec: Int32((deadlineMilliseconds % 1000) * 1000)))
        setitimer(ITIMER_REAL, &timer, nil)
    }
}

enum HookArguments {
    static let sources: Set<String> = ["claude", "codex", "deepseek"]

    /// 支持 `--source x` 与 `--source=x`;缺失或不认识的来源返回 nil(不上报)。
    static func source(_ args: [String]) -> String? {
        var it = args.dropFirst().makeIterator()
        while let arg = it.next() {
            if arg == "--source", let value = it.next() {
                return sources.contains(value) ? value : nil
            }
            if arg.hasPrefix("--source=") {
                let value = String(arg.dropFirst("--source=".count))
                return sources.contains(value) ? value : nil
            }
        }
        return nil
    }
}

enum StdinReader {
    /// 读到 EOF;超过上限的部分继续读掉但丢弃,宿主写 stdin 不会因管道被提前关闭而报错。
    static func readAll(capBytes: Int) -> (bytes: [UInt8], truncated: Bool) {
        var out: [UInt8] = []
        out.reserveCapacity(64 * 1024)
        var truncated = false
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = chunk.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            let room = capBytes - out.count
            if room > 0 { out.append(contentsOf: chunk[0..<min(n, room)]) }
            if n > room { truncated = true }
        }
        return (out, truncated)
    }
}
