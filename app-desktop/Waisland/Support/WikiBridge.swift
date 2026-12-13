import Foundation
import PDFKit
import Vision
import AppKit

/// 知识库(app-desktop/tools/wiki)的 Swift 侧入口。
/// 队列语义全在 Python(`wk_run.py` 子命令);这里只负责调起子进程、解码 JSON,
/// 以及 GUI 进程独有的能力:PDFKit 文本层 + Vision OCR(工具链 python3 没有 pyobjc)。
enum WikiBridge {
    struct Counts: Decodable, Equatable {
        var pages = 0, raw = 0, pending = 0, held = 0
        var merged_week = 0, lint_issues = 0
    }

    struct Status: Decodable, Equatable {
        var enabled = false
        var root = ""
        var drive_path = ""
        var drive_ok = false
        var push_raw = false
        var last_push = ""
        var last_run = ""
        var mirror_note = ""
        var counts: Counts?
    }

    struct HeldItem: Decodable, Identifiable, Equatable {
        let id: String
        var agent: String?
        var target: String?
        var op: String?
        var reason: String?
        var preview: String?
        var conflict: Bool?
        /// 暂扣之后又改过这页、已纳入的投稿方:有就说明这页后来已被别的投稿改过
        var later: [String]?
    }

    /// 一条待确认投稿的全文(`held-show <id>`);列表里的 HeldItem 只带 600 字预览。
    struct HeldDetail: Decodable, Equatable {
        var id = ""
        var agent: String?
        var target: String?
        var op: String?
        var reason: String?
        var body = ""
        var path = ""
    }

    struct Versions: Decodable, Equatable {
        var id = ""
        var target = ""
        var base = ""
        var current = ""
        var external = ""
    }

    /// 跑 `wk_run.py <args>`:退出 0 返回 stdout,否则 nil。绝不抛。
    static func run(_ args: [String], stdinJSON: [String: Any]? = nil) async -> String? {
        guard let script = AppPaths.toolScript("wiki/wk_run.py") else { return nil }
        return await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["python3", script] + args
            var env = AppPaths.toolEnvironment()
            env["WAI_EVOLVE_PORT"] = String(EventKitHTTPServer.port)
            p.environment = env
            let out = Pipe()
            p.standardOutput = out
            p.standardError = AppPaths.toolStderrHandle() ?? FileHandle.nullDevice
            var inPipe: Pipe?
            if stdinJSON != nil { inPipe = Pipe(); p.standardInput = inPipe }
            do { try p.run() } catch { return nil }
            if let inPipe, let data = try? JSONSerialization.data(withJSONObject: stdinJSON!) {
                inPipe.fileHandleForWriting.write(data)
                try? inPipe.fileHandleForWriting.close()
            }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return nil }
            let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (s?.isEmpty == false) ? s : nil
        }.value
    }

    static func decode<T: Decodable>(_ type: T.Type, _ args: [String]) async -> T? {
        guard let out = await run(args), let data = out.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    static func status() async -> Status? { await decode(Status.self, ["status"]) }
    static func held() async -> [HeldItem] { await decode([HeldItem].self, ["held"]) ?? [] }
    static func heldDetail(_ id: String) async -> HeldDetail? { await decode(HeldDetail.self, ["held-show", id]) }
    static func versions(_ id: String) async -> Versions? { await decode(Versions.self, ["versions", id]) }

    @discardableResult
    static func setConfig(enabled: Bool? = nil, drivePath: String? = nil, pushRaw: Bool? = nil) async -> Bool {
        var args = ["config"]
        if let enabled { args += ["--enabled", enabled ? "true" : "false"] }
        if let drivePath { args += ["--drive-path", drivePath] }
        if let pushRaw { args += ["--push-raw", pushRaw ? "true" : "false"] }
        return await run(args) != nil
    }

    // MARK: - 抽取(PDF 文本层 + 扫描页/图片 OCR)

    /// 知识库根(WAI_WIKI_ROOT 可覆盖,与 Python 侧一致)。
    static var root: String {
        AppPaths.wikiRoot.path
    }

    /// `/wiki/extract` 只读知识库根与配置的 Drive 镜像目录之下的文件,不当通用文件读取器。
    static func isAllowedExtractPath(_ path: String) -> Bool {
        var roots = [root]
        let cfgURL = URL(fileURLWithPath: root).appendingPathComponent("config.json")
        if let data = try? Data(contentsOf: cfgURL),
           let cfg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let drive = cfg["drive_path"] as? String, !drive.isEmpty {
            roots.append(NSString(string: drive).expandingTildeInPath)
        }
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return roots.contains { base in
            let resolved = URL(fileURLWithPath: base).resolvingSymlinksInPath().path
            return target.hasPrefix(resolved + "/")
        }
    }

    /// `POST /wiki/extract {path, max_pages}` 的实现。只读本地文件,不写任何东西。
    static func extract(path: String, maxPages: Int) async -> [String: Any] {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.isReadableFile(atPath: path) else {
            return ["ok": false, "message": "文件不可读：\(path)"]
        }
        let ext = url.pathExtension.lowercased()
        return await Task.detached(priority: .utility) {
            if ext == "pdf" { return extractPDF(url, maxPages: maxPages) }
            guard let image = NSImage(contentsOf: url),
                  let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                return ["ok": false, "message": "无法读取图片"]
            }
            return ["ok": true, "kind": "image", "text": ocr(cg)]
        }.value
    }

    private static func extractPDF(_ url: URL, maxPages: Int) -> [String: Any] {
        guard let doc = PDFDocument(url: url) else { return ["ok": false, "message": "无法打开 PDF"] }
        if doc.isLocked { return ["ok": false, "message": "PDF 已加密"] }
        if doc.pageCount > maxPages {
            return ["ok": false, "message": "PDF 有 \(doc.pageCount) 页，超过上限 \(maxPages)"]
        }
        var pages: [String] = []
        var ocrPages: [Int] = []
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { pages.append(""); continue }
            let text = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.count >= 20 {
                pages.append(text)
                continue
            }
            // 文本层为空(扫描件):渲染成图再 OCR
            let bounds = page.bounds(for: .mediaBox)
            let scale: CGFloat = 2
            let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            let thumb = page.thumbnail(of: size, for: .mediaBox)
            if let cg = thumb.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                pages.append(ocr(cg))
                ocrPages.append(i + 1)
            } else {
                pages.append(text)
            }
        }
        let title = (doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String) ?? ""
        return ["ok": true, "kind": "pdf", "title": title, "pages": pages, "ocr_pages": ocrPages]
    }

    private static func ocr(_ image: CGImage) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return "" }
        let observations = request.results ?? []
        // Vision 坐标原点在左下:按 y 从上到下、x 从左到右排成阅读顺序
        let sorted = observations.sorted {
            abs($0.boundingBox.midY - $1.boundingBox.midY) > 0.01
                ? $0.boundingBox.midY > $1.boundingBox.midY
                : $0.boundingBox.minX < $1.boundingBox.minX
        }
        return sorted.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
