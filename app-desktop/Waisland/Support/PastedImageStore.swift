import Foundation

/// 用户发出去的图片落在 `~/.wai/pasted_images/<YYYY-MM-DD>/`,与内核放模型生图的
/// `~/.wai/generated_images/` 并列。消息里记的是这条路径,resume 时气泡照它回显,
/// 所以不能放系统临时目录(那里的粘贴图每次启动都会被清掉)。
///
/// 两种文件:
/// - 新粘贴与 Appshot 截图:`<HHmmss>-<8 位随机>.png`;
/// - 旧会话补回:`restored-<原文件名>.<扩展名>`。原图已不在时,用 rollout 里模型当时
///   看到的那份(内核压缩过的 data URL)写回来,同一张只写一次。
enum PastedImageStore {
    /// 与内核同认 `WAI_HOME`;`WAI_PASTED_IMAGES_ROOT` 供离屏自检指到夹具目录。
    static var root: URL {
        let env = ProcessInfo.processInfo.environment
        if let override = env["WAI_PASTED_IMAGES_ROOT"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath,
                       isDirectory: true)
        }
        let home = env["WAI_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".wai", isDirectory: true)
        return home.appendingPathComponent("pasted_images", isDirectory: true)
    }

    /// 一张新粘贴图的落盘位置(当天目录已建好)。
    static func newPasteURL(now: Date = Date(), root: URL = root) throws -> URL {
        let dir = try dayDirectory(for: now, root: root)
        let stamp = formatter("HHmmss").string(from: now)
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)
        return dir.appendingPathComponent("\(stamp)-\(token).png")
    }

    static func savePNG(_ data: Data) -> URL? {
        guard let file = try? PastedImageStore.newPasteURL(),
              (try? data.write(to: file, options: .atomic)) != nil else { return nil }
        return file
    }

    /// 原图已不在时,把 rollout 里内嵌的那份写回本目录,返回新路径;解析不了返回 nil。
    /// 已经写过就直接复用,反复 resume 不会重复落盘。
    static func restore(dataURL: String, originalPath: String, date: Date,
                        root: URL = root) -> String? {
        guard dataURL.hasPrefix("data:"),
              let comma = dataURL.firstIndex(of: ","),
              dataURL[..<comma].hasSuffix(";base64") else { return nil }
        let mime = dataURL[dataURL.index(dataURL.startIndex, offsetBy: 5)..<comma]
            .split(separator: ";").first.map(String.init) ?? ""
        let ext: String
        switch mime.lowercased() {
        case "image/jpeg", "image/jpg": ext = "jpg"
        case "image/png":               ext = "png"
        case "image/webp":              ext = "webp"
        case "image/gif":               ext = "gif"
        default:                        return nil
        }
        let stem = ((originalPath as NSString).lastPathComponent as NSString)
            .deletingPathExtension
        guard !stem.isEmpty, let dir = try? dayDirectory(for: date, root: root) else { return nil }
        let target = dir.appendingPathComponent("restored-\(stem).\(ext)")
        if FileManager.default.fileExists(atPath: target.path) { return target.path }
        guard let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...]),
                              options: .ignoreUnknownCharacters),
              (try? data.write(to: target, options: .atomic)) != nil else { return nil }
        return target.path
    }

    private static func dayDirectory(for date: Date, root: URL) throws -> URL {
        let dir = root.appendingPathComponent(formatter("yyyy-MM-dd").string(from: date),
                                              isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        return f
    }
}
