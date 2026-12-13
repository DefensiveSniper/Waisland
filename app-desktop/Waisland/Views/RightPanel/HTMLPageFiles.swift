import Foundation
import UniformTypeIdentifiers
import WebKit

/// 给 HTML 预览供文件。走自家协议才能在响应里写明编码,没声明 charset 的 UTF-8 页面不会被猜错。
/// 只供这个页面所在文件夹里的东西;页面放进沙箱(独立来源),脚本读不到同文件夹的其它文件。
@MainActor
final class HTMLPageFiles: NSObject, WKURLSchemeHandler {
    static let scheme = "wai-page"

    private var page: URL?
    private var root: URL?
    /// 改过没存时页面本身从这里出,不读盘
    private var buffer: String?
    private var bufferMIME: String?
    private var bufferCSP: String?
    private var running: Set<ObjectIdentifier> = []

    /// 换成这个文件,返回载入它用的地址
    func show(_ file: URL, buffer: String?, mime: String? = nil, csp: String? = nil) -> URL {
        page = file.standardizedFileURL
        root = file.deletingLastPathComponent().resolvingSymlinksInPath()
        self.buffer = buffer
        bufferMIME = mime
        bufferCSP = csp
        return Self.address(of: file)
    }

    static func address(of file: URL) -> URL {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = "local"
        parts.path = file.standardizedFileURL.path
        parts.fragment = file.fragment
        return parts.url ?? file
    }

    /// 页面自己,或者解开符号链接后还在它的文件夹里
    func allows(_ address: URL) -> Bool {
        let file = URL(fileURLWithPath: address.path).standardizedFileURL
        if file == page { return true }
        guard let root else { return false }
        return file.resolvingSymlinksInPath().path.hasPrefix(root.path + "/")
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let address = task.request.url, allows(address) else {
            task.didFailWithError(URLError(.noPermissionsToReadFile))
            return
        }
        let file = URL(fileURLWithPath: address.path).standardizedFileURL
        let buffered = file == page ? buffer : nil
        let mimeOverride = file == page ? bufferMIME : nil
        let cspOverride = file == page ? bufferCSP : nil
        let range = task.request.value(forHTTPHeaderField: "Range")
        let id = ObjectIdentifier(task)
        running.insert(id)
        Task { @MainActor [weak self] in
            let reply = await Task.detached {
                Self.read(file, buffer: buffered, mimeOverride: mimeOverride, cspOverride: cspOverride, range: range)
            }.value
            // 停掉之后再回话 WebKit 会抛异常
            guard let self, self.running.remove(id) != nil else { return }
            guard let reply,
                  let response = HTTPURLResponse(url: address, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                                 headerFields: reply.headers) else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            task.didReceive(response)
            task.didReceive(reply.data)
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        running.remove(ObjectIdentifier(task))
    }

    struct Reply: Sendable {
        let status: Int
        let headers: [String: String]
        let data: Data
    }

    /// 音视频按段取,一次最多给这么多
    private nonisolated static let maxChunk = 8 * 1024 * 1024

    nonisolated static func read(_ file: URL, buffer: String?,
                                         mimeOverride: String? = nil, cspOverride: String? = nil,
                                         range: String?) -> Reply? {
        let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        if let buffer {
            let data = Data(buffer.utf8)
            let resolvedMIME = mimeOverride ?? mime
            return Reply(status: 200,
                         headers: headers(mime: resolvedMIME, utf8: true, length: data.count, csp: cspOverride),
                         data: data)
        }
        if let range, let reply = readRange(file, mime: mime, range: range) { return reply }
        guard let data = try? Data(contentsOf: file) else { return nil }
        // 不是 UTF-8 的不写编码,交给页面自己的声明或 BOM
        let utf8 = isText(mime) && String(data: data, encoding: .utf8) != nil
        return Reply(status: 200, headers: headers(mime: mime, utf8: utf8, length: data.count), data: data)
    }

    private nonisolated static func readRange(_ file: URL, mime: String, range: String) -> Reply? {
        guard range.hasPrefix("bytes=") else { return nil }
        let bounds = range.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int(bounds[0]),
              let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, start < size,
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let asked = Int(bounds[1]).map { min($0, size - 1) } ?? size - 1
        let end = min(asked, start + maxChunk - 1)
        guard end >= start, (try? handle.seek(toOffset: UInt64(start))) != nil,
              let data = try? handle.read(upToCount: end - start + 1) else { return nil }
        var fields = headers(mime: mime, utf8: false, length: data.count)
        fields["Content-Range"] = "bytes \(start)-\(start + data.count - 1)/\(size)"
        return Reply(status: 206, headers: fields, data: data)
    }

    private nonisolated static func isText(_ mime: String) -> Bool {
        mime.hasPrefix("text/") || mime.contains("javascript") || mime.contains("json") || mime.contains("xml")
    }

    private nonisolated static func headers(mime: String, utf8: Bool, length: Int, csp: String? = nil) -> [String: String] {
        var fields = [
            "Content-Type": utf8 ? mime + "; charset=utf-8" : mime,
            "Content-Length": String(length),
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-store",
            "Content-Security-Policy": csp ?? "sandbox allow-scripts allow-forms allow-popups allow-modals",
        ]
        // 沙箱页面载字体要跨域许可;其它文件不给,脚本才读不到
        if mime.hasPrefix("font/") { fields["Access-Control-Allow-Origin"] = "*" }
        return fields
    }
}
