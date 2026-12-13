import Foundation

/// 文件列表右键菜单落到盘上的操作。都不盖掉已有的东西,出错时抛一句能直接给人看的话。
enum FileOperations {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 新建时输入框里的默认名字,重名就往后编号
    static func defaultName(folder: Bool, in parent: URL) -> String {
        let stem = folder ? "未命名文件夹" : "未命名"
        let suffix = folder ? "" : ".txt"
        var name = stem + suffix
        var number = 2
        while FileManager.default.fileExists(atPath: parent.appendingPathComponent(name).path) {
            name = "\(stem) \(number)\(suffix)"
            number += 1
        }
        return name
    }

    /// 去掉首尾空白后的名字;不能用就抛错
    static func validName(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { throw Failure(message: "名字不能是空的") }
        if name == "." || name == ".." { throw Failure(message: "这个名字不能用") }
        if name.contains("/") || name.contains(":") || name.contains("\0") {
            throw Failure(message: "名字里不能有 / 或 :")
        }
        if name.utf8.count > 255 { throw Failure(message: "名字太长了") }
        return name
    }

    static func createFile(named raw: String, in parent: URL) throws -> URL {
        let name = try validName(raw)
        let url = parent.appendingPathComponent(name, isDirectory: false)
        do {
            try Data().write(to: url, options: .withoutOverwriting)
        } catch {
            throw failure(error, name: name)
        }
        return url
    }

    static func createFolder(named raw: String, in parent: URL) throws -> URL {
        let name = try validName(raw)
        let url = parent.appendingPathComponent(name, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        } catch {
            throw failure(error, name: name)
        }
        return url
    }

    /// 改名不盖掉同名的东西。只改大小写时在不分大小写的盘上新旧是同一个文件,要走普通改名
    static func rename(_ url: URL, to raw: String) throws -> URL {
        let name = try validName(raw)
        guard name != url.lastPathComponent else { return url }
        let target = url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: url.hasDirectoryPath)
        let caseOnly = name.caseInsensitiveCompare(url.lastPathComponent) == .orderedSame && isSameItem(url, target)
        let result = caseOnly
            ? Darwin.rename(url.path, target.path)
            : renamex_np(url.path, target.path, UInt32(RENAME_EXCL))
        guard result == 0 else {
            switch errno {
            case EEXIST, ENOTEMPTY: throw Failure(message: "这里已经有「\(name)」了")
            case EACCES, EPERM, EROFS: throw Failure(message: "没有权限改这个名字")
            default: throw Failure(message: "改不了名字：\(String(cString: strerror(errno)))")
            }
        }
        return target
    }

    /// 移到废纸篓,返回它在废纸篓里的位置
    @discardableResult
    static func trash(_ url: URL) throws -> URL? {
        var resulting: NSURL?
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        } catch {
            throw Failure(message: "移不到废纸篓：\(error.localizedDescription)")
        }
        return resulting as URL?
    }

    private static func isSameItem(_ lhs: URL, _ rhs: URL) -> Bool {
        var left = stat(), right = stat()
        guard lstat(lhs.path, &left) == 0, lstat(rhs.path, &right) == 0 else { return false }
        return left.st_dev == right.st_dev && left.st_ino == right.st_ino
    }

    private static func failure(_ error: Error, name: String) -> Failure {
        let code = (error as? CocoaError)?.code
        if code == .fileWriteFileExists { return Failure(message: "这里已经有「\(name)」了") }
        if code == .fileWriteNoPermission || code == .fileWriteVolumeReadOnly {
            return Failure(message: "没有权限在这里新建")
        }
        return Failure(message: "建不了：\(error.localizedDescription)")
    }
}
