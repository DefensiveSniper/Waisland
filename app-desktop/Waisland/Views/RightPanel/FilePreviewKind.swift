import Foundation
import UniformTypeIdentifiers

/// 文件预览走哪条路:Markdown 原生渲染、代码高亮、QuickLook,或只给提示。
enum FilePreviewKind: Equatable {
    case markdown
    /// `language` 是 highlight.js 的语言名,nil 为纯文本。
    case code(language: String?)
    case image
    case pdf
    case quickLook
    /// docx、xlsx、pptx:渲染成可选中的内容
    case office(OfficeFormat)
    case binary
    case tooLarge(bytes: Int64)
    case missing

    /// 文本类预览要整份读进内存再交给渲染器,超过它就只给提示。
    static let textSizeLimit: Int64 = 2 * 1024 * 1024
    /// 再大的 Office 文件在网页里解析太慢,交给系统预览
    static let officeSizeLimit: Int64 = 50 * 1024 * 1024

    /// 不能编辑、但看得到内容的预览:路径条上有框选按钮
    var allowsMarquee: Bool {
        switch self {
        case .image, .pdf, .quickLook, .office: return true
        default: return false
        }
    }

    /// 判定顺序:已知代码扩展名优先(`.ts` 在系统里是视频流),再按系统类型,最后嗅探内容。
    static func classify(_ url: URL) -> FilePreviewKind {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return .missing }
        if isDirectory.boolValue { return .quickLook }
        let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0

        let ext = url.pathExtension.lowercased()
        if FileLanguage.markdownExtensions.contains(ext) {
            return size > textSizeLimit ? .tooLarge(bytes: size) : .markdown
        }
        if let language = FileLanguage.forFile(url) {
            if size > textSizeLimit { return .tooLarge(bytes: size) }
            return FilePreviewText.looksBinary(url) ? .binary : .code(language: language.id)
        }
        if let format = OfficeFormat(rawValue: ext), size <= officeSizeLimit { return .office(format) }
        // 老式 .doc 在系统类型里不算复合文档,但系统预览看得了
        if ext == "doc" { return .quickLook }
        if let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .image) { return .image }
            if type.conforms(to: .pdf) { return .pdf }
            let quickLookTypes: [UTType] = [.audiovisualContent, .presentation, .spreadsheet,
                                            .compositeContent, .rtf, .rtfd, .font, .threeDContent]
            if quickLookTypes.contains(where: type.conforms(to:)) { return .quickLook }
        }
        if size > textSizeLimit { return .tooLarge(bytes: size) }
        return FilePreviewText.looksBinary(url) ? .binary : .code(language: nil)
    }
}

/// 走网页渲染的 Office 格式,原始值就是扩展名
enum OfficeFormat: String, Equatable {
    case docx, xlsx, pptx
}

/// 扩展名到 highlight.js 语言名与页脚显示名;只收随包 common 构建里有的语言。
struct FileLanguage: Equatable {
    let id: String
    let displayName: String

    static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd"]

    static func forFile(_ url: URL) -> FileLanguage? {
        if let byName = byFileName[url.lastPathComponent] { return byName }
        return byExtension[url.pathExtension.lowercased()]
    }

    private static func lang(_ id: String, _ name: String) -> FileLanguage {
        FileLanguage(id: id, displayName: name)
    }

    private static let byFileName: [String: FileLanguage] = [
        "Makefile": lang("makefile", "Makefile"),
        "GNUmakefile": lang("makefile", "Makefile"),
        "Gemfile": lang("ruby", "Ruby"),
        "Rakefile": lang("ruby", "Ruby"),
        "Podfile": lang("ruby", "Ruby"),
        ".zshrc": lang("bash", "Shell"),
        ".bashrc": lang("bash", "Shell"),
    ]

    private static let byExtension: [String: FileLanguage] = {
        let table: [(String, [String])] = [
            ("swift|Swift", ["swift"]),
            ("python|Python", ["py", "pyw", "pyi"]),
            ("javascript|JavaScript", ["js", "mjs", "cjs", "jsx"]),
            ("typescript|TypeScript", ["ts", "tsx", "mts", "cts"]),
            ("rust|Rust", ["rs"]),
            ("go|Go", ["go"]),
            ("c|C", ["c", "h"]),
            ("cpp|C++", ["cpp", "cc", "cxx", "hpp", "hh", "hxx"]),
            ("objectivec|Objective-C", ["m", "mm"]),
            ("java|Java", ["java"]),
            ("kotlin|Kotlin", ["kt", "kts"]),
            ("csharp|C#", ["cs"]),
            ("vbnet|VB.NET", ["vb"]),
            ("ruby|Ruby", ["rb"]),
            ("php|PHP", ["php"]),
            ("perl|Perl", ["pl", "pm"]),
            ("lua|Lua", ["lua"]),
            ("r|R", ["r"]),
            ("bash|Shell", ["sh", "bash", "zsh", "command"]),
            ("sql|SQL", ["sql"]),
            ("json|JSON", ["json", "jsonl", "jsonc"]),
            ("yaml|YAML", ["yaml", "yml"]),
            ("ini|TOML", ["toml"]),
            ("ini|INI", ["ini", "cfg", "conf"]),
            ("xml|HTML", ["html", "htm", "xhtml"]),
            ("xml|XML", ["xml", "plist", "xib", "storyboard", "entitlements"]),
            ("css|CSS", ["css"]),
            ("scss|SCSS", ["scss"]),
            ("less|Less", ["less"]),
            ("graphql|GraphQL", ["graphql", "gql"]),
            ("diff|Diff", ["diff", "patch"]),
            ("makefile|Makefile", ["mk", "mak"]),
            ("wasm|WebAssembly", ["wat", "wast"]),
            ("plaintext|纯文本", ["txt", "text", "log", "csv", "tsv"]),
        ]
        var map: [String: FileLanguage] = [:]
        for (spec, extensions) in table {
            let parts = spec.split(separator: "|", maxSplits: 1).map(String.init)
            for ext in extensions { map[ext] = lang(parts[0], parts[1]) }
        }
        return map
    }()
}

/// 文本预览的读取:编码识别、行数、二进制嗅探。
enum FilePreviewText {
    struct Decoded: Equatable {
        let text: String
        let encodingName: String
        let lineCount: Int
        /// 存回去时照原样还原:编码(UTF-16 带字节序)、开头的 BOM、整篇 CRLF。
        /// 混用换行的文件不改写成 LF,`text` 里保留原样,存回去一字不差。
        var encoding: String.Encoding = .utf8
        var bom = false
        var crlf = false
    }

    private static let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))

    /// 前 8 KB 里出现 NUL 即视为二进制;带 UTF-16 BOM 的除外。
    static func looksBinary(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return true }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 8192)) ?? Data()
        return looksBinary(head)
    }

    static func looksBinary(_ head: Data) -> Bool {
        if head.starts(with: [0xFF, 0xFE]) || head.starts(with: [0xFE, 0xFF]) { return false }
        return head.contains(0)
    }

    /// 依次试 UTF-8、UTF-16(BOM)、GB18030;都不行返回 nil,按二进制处理。
    static func decode(_ data: Data) -> Decoded? {
        let candidates: [(String.Encoding, String)]
        if data.starts(with: [0xFF, 0xFE]) {
            candidates = [(.utf16LittleEndian, "UTF-16")]
        } else if data.starts(with: [0xFE, 0xFF]) {
            candidates = [(.utf16BigEndian, "UTF-16")]
        } else {
            candidates = [(.utf8, "UTF-8"), (gb18030, "GB18030")]
        }
        // BOM 按字节认,解码前去掉,免得留在正文里;存回去时再补上
        let utf8BOM = data.starts(with: [0xEF, 0xBB, 0xBF])
        let bomLength = candidates.first?.0 == .utf8 ? (utf8BOM ? 3 : 0) : 2
        let body = data.dropFirst(bomLength)
        for (encoding, name) in candidates {
            guard var text = String(data: body, encoding: encoding) else { continue }
            let bom = encoding == .utf8 ? utf8BOM : encoding != gb18030
            // 整篇都是 CRLF 才改成 LF 来显示与编辑;混用的保持原样
            let crlf = text.contains("\r\n") && !text.replacingOccurrences(of: "\r\n", with: "").contains("\n")
            if crlf { text = text.replacingOccurrences(of: "\r\n", with: "\n") }
            return Decoded(text: text, encodingName: name, lineCount: lineCount(text),
                           encoding: encoding, bom: bom, crlf: crlf)
        }
        return nil
    }

    /// 编辑后的文本按读进来时的格式编回字节;编码装不下时返回 nil。
    static func encode(_ text: String, like original: Decoded) -> Data? {
        let body = original.crlf ? text.replacingOccurrences(of: "\n", with: "\r\n") : text
        guard let encoded = body.data(using: original.encoding, allowLossyConversion: false) else { return nil }
        guard original.bom else { return encoded }
        switch original.encoding {
        case .utf16LittleEndian: return Data([0xFF, 0xFE]) + encoded
        case .utf16BigEndian: return Data([0xFE, 0xFF]) + encoded
        default: return Data([0xEF, 0xBB, 0xBF]) + encoded
        }
    }

    /// 写回文件:先写同目录的临时文件再换上去,中途出错原文件不受影响;
    /// 符号链接写到它指向的文件,权限(可执行位等)沿用原文件。
    static func write(_ data: Data, to url: URL) throws {
        let target = url.resolvingSymlinksInPath()
        let fm = FileManager.default
        let original = try? fm.attributesOfItem(atPath: target.path)
        let temp = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).wai-\(UUID().uuidString.prefix(8))")
        do {
            try data.write(to: temp)
            if let permissions = original?[.posixPermissions] {
                try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: temp.path)
            }
            if original == nil {
                try fm.moveItem(at: temp, to: target)
            } else {
                _ = try fm.replaceItemAt(target, withItemAt: temp)
            }
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
    }

    /// 行数按换行计,末尾换行不另算一行;空文件为 0。
    static func lineCount(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var count = 0
        for byte in text.utf8 where byte == 0x0A { count += 1 }
        return text.hasSuffix("\n") ? count : count + 1
    }
}
