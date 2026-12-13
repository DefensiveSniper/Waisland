import Darwin
import Foundation

/// 认连到本机端口的是不是自己拉起的内核。岛内 MCP 的审批在内核,别的进程(包括模型在 shell 里跑的 curl)
/// 直接连端口就绕过了审批。不用口令:放命令行参数会被 ps 看到,放环境变量会被模型的 shell 继承,
/// 放文件沙箱里读得到。按连接查对端进程,没有东西可泄露。
enum KernelPeers {
    private static let lock = NSLock()
    /// 弱引用:桥回收进程后自然消失
    private static let kernels = NSHashTable<Process>.weakObjects()

    /// AppServerBridge 拉起内核后登记。
    static func register(_ process: Process) {
        lock.lock()
        defer { lock.unlock() }
        kernels.add(process)
    }

    /// 对端端口 `peerPort` 连到本服务 `serverPort` 的那条连接,是不是某个还在跑的内核开的。
    static func isKernel(peerPort: UInt16, serverPort: UInt16) -> Bool {
        lock.lock()
        let pids = kernels.allObjects.filter(\.isRunning).map(\.processIdentifier)
        lock.unlock()
        return pids.contains { owns(pid: $0, localPort: peerPort, remotePort: serverPort) }
    }

    /// 进程有没有一条从 `localPort` 连到 `remotePort` 的 TCP 连接。
    static func owns(pid: pid_t, localPort: UInt16, remotePort: UInt16) -> Bool {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return false }
        // 量完到取之间可能又开了几个,多留一截
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 64)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard filled > 0 else { return false }
        return fds.prefix(Int(filled) / stride).contains { fd in
            guard fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { return false }
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP) else { return false }
            let tcp = info.psi.soi_proto.pri_tcp.tcpsi_ini
            return port(tcp.insi_lport) == localPort && port(tcp.insi_fport) == remotePort
        }
    }

    /// 内核给的是网络字节序的 16 位,放在 Int32 的低半边
    private static func port(_ raw: Int32) -> UInt16 {
        UInt16(bigEndian: UInt16(truncatingIfNeeded: raw))
    }
}
