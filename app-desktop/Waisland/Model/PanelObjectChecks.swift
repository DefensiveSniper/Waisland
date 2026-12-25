import Darwin
import Foundation

/// 内核只收到本次补丁的版本串，文件内容和终端输出都不参与比较。
struct PanelFileVersion: Equatable {
    let identity: String
    let revision: String
    let changed: String
    var token: String { identity + ":" + revision + ":" + changed }

    static func read(_ url: URL) -> Self? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        let identity = "\(info.st_dev):\(info.st_ino)"
        let modified = info.st_mtimespec, changed = info.st_ctimespec
        return Self(identity: identity, revision: "\(info.st_size):\(modified.tv_sec):\(modified.tv_nsec)",
                    changed: "\(changed.tv_sec):\(changed.tv_nsec)")
    }

    /// 新建文件也绑定父目录，审批期间目录被替换或软链接改指时停止操作。
    static func patchTarget(_ url: URL) -> (version: Self?, token: String)? {
        var node = stat()
        if lstat(url.path, &node) == 0 {
            guard let version = read(url) else { return nil }
            return (version, "\(node.st_dev):\(node.st_ino):" + version.token)
        }
        guard errno == ENOENT else { return nil }
        var parent = url.deletingLastPathComponent()
        while true {
            if lstat(parent.path, &node) == 0 {
                guard let version = read(parent) else { return nil }
                return (nil, "new:" + version.identity)
            }
            guard errno == ENOENT, parent.path != "/" else { return nil }
            parent.deleteLastPathComponent()
        }
    }
}

@MainActor
final class PanelObjectChecks {
    private struct File {
        let chat: UUID
        let url: URL
        let version: PanelFileVersion?
        var displaced = false
    }

    struct TerminalLocation: Equatable {
        let directory: URL
        let identity: String
        let shell: String

        @MainActor init?(_ session: TerminalSession) {
            guard let directory = session.localShellDirectory,
                  let version = PanelFileVersion.read(directory) else { return nil }
            self.directory = directory
            identity = version.identity
            shell = session.recorder.mark
        }
    }

    private var files: [File] = []

    func observe(_ url: URL, for chat: UUID) {
        let key = url.standardizedFileURL
        remember(File(chat: chat, url: key, version: PanelFileVersion.read(key)))
    }

    private func remember(_ item: File) {
        files.removeAll { $0.chat == item.chat && $0.url.path == item.url.path }
        files.append(item)
        if files.count > 64 { files.removeFirst(files.count - 64) }
    }

    enum Query { case summary, path, tab }

    /// 路径查询只刷新同一对象。显式查看标签才能重新定位同名替换后的文件。
    func describe(_ url: URL, for chat: UUID, query: Query) -> String {
        let previous = files.first { $0.chat == chat && $0.url.path == url.path }
        if previous?.displaced == true, query != .tab { return "原对象已移动或移除，请核对新位置" }
        guard let current = PanelFileVersion.read(url) else { return "路径已失效，请核对当前位置" }
        let replaced = previous.map { $0.displaced || $0.version?.identity != current.identity } ?? false
        if replaced, query != .tab {
            return "同一路径已指向其他对象，请通过当前文件标签核对或由用户重新提供文件"
        }
        if previous == nil || query != .summary {
            remember(File(chat: chat, url: url, version: current))
        }
        if replaced { return "标签已指向新对象，请核对目标并重新读取" }
        guard let previous else { return "已定位" }
        return previous.version == current ? "版本一致" : "文件已修改，请重新读取"
    }

    func knows(_ url: URL, chat: UUID) -> Bool {
        files.contains { $0.chat == chat && $0.url.path == url.path }
    }

    func invalidate(_ old: URL) {
        let root = old.standardizedFileURL
        for index in files.indices where FileTabSession.path(files[index].url, isInside: root) {
            files[index].displaced = true
        }
    }

    func moved(from old: URL, to new: URL, follow: (UUID, URL, URL) -> Bool) {
        let old = old.standardizedFileURL
        let affected = files.filter { !$0.displaced && FileTabSession.path($0.url, isInside: old) }
        invalidate(old)
        for item in affected {
            let target = FileTabSession.moved(item.url, from: old, to: new).standardizedFileURL
            guard let before = item.version, let current = PanelFileVersion.read(target),
                  before.identity == current.identity, follow(item.chat, item.url, target) else { continue }
            // 改名会改变 ctime，内容同时变化时仍沿用原版本，直到会话重新核对。
            remember(File(chat: item.chat, url: target, version: before.revision == current.revision ? current : before))
        }
    }

    /// 一次核对全部源和目标，拒绝时不向调用方披露其他会话的路径或草稿。
    func checkFiles(_ paths: [String], for chat: ChatSession, panel: RightPanelModel) -> EventKitService.Outcome {
        guard !paths.isEmpty, paths.allSatisfy({ $0.hasPrefix("/") && !$0.utf8.contains(0) }) else {
            return .fail("缺少有效的本地文件路径。")
        }
        var versions: [String] = []
        for path in paths {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard let target = PanelFileVersion.patchTarget(url) else {
                return .fail("无法确认目标文件或目录的身份，已停止整份补丁。")
            }
            if panel.hasUnsavedChanges(at: url, identity: target.version?.identity) {
                return .fail("目标有未保存的编辑，已停止整份补丁。请保留用户修改，等编辑处理完再核对。")
            }
            if let previous = files.first(where: { $0.chat == chat.id && $0.url.path == url.path }),
               previous.displaced || previous.version != target.version || target.version == nil {
                return .fail("已接触的文件位置、身份或版本发生变化。请用 internal_context 核对原对象和最新路径，重新读取后再决定是否继续。")
            }
            versions.append(target.token)
        }
        return .done(versions.joined(separator: "|"))
    }

    func forget(_ chat: UUID) {
        files.removeAll { $0.chat == chat }
    }
}
