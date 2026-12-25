import Foundation
import UniformTypeIdentifiers

extension BrowserDriver {
    struct UploadFile: Equatable {
        let path: String
        let inode: UInt64
        let volume: UInt64
        let size: UInt64
        let modified: Date

        init(_ path: String) throws {
            guard path.hasPrefix("/"), !path.contains("\0") else { throw Failure(message: "需要文件绝对路径") }
            self.path = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            let fm = FileManager.default
            let attrs = try fm.attributesOfItem(atPath: self.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular, fm.isReadableFile(atPath: self.path),
                  let id = attrs[.systemFileNumber] as? NSNumber, let device = attrs[.systemNumber] as? NSNumber,
                  let bytes = attrs[.size] as? NSNumber, let date = attrs[.modificationDate] as? Date else {
                throw Failure(message: "上传需要可读取的普通文件")
            }
            inode = id.uint64Value
            volume = device.uint64Value
            size = bytes.uint64Value
            modified = date
        }

        func accepts(_ accept: String) -> Bool {
            let types = accept.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            let mime = UTType(filenameExtension: URL(fileURLWithPath: path).pathExtension)?.preferredMIMEType
            return types.isEmpty || types.contains { type in
                if type.hasPrefix(".") { return path.lowercased().hasSuffix(type) }
                return type == "*/*" || type == mime || (type.hasSuffix("/*") && mime?.hasPrefix(type.dropLast()) == true)
            }
        }
    }

    // 动态触发器仅在本次操作期间拦截选择器，文件授权前先解除拦截。
    private func chooser(_ target: Ref, x: Double, y: Double) async throws -> String {
        let session = target.session
        var backend: Int?
        let token = cdp.subscribe { method, source, params in
            if method == "Page.fileChooserOpened", session == source, backend == nil {
                backend = params["backendNodeId"] as? Int
            }
        }
        defer { cdp.unsubscribe(token) }
        if session != nil { _ = try await cdp.call("Page.enable", session: session) }
        let method = "Page.setInterceptFileChooserDialog"
        _ = try await cdp.call(method, ["enabled": true], session: session)
        do {
            try await dispatchClick(x, y, target: target)
            for _ in 0..<60 where backend == nil && cdp.page.readable {
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch {
            _ = try? await cdp.call(method, ["enabled": false], session: session)
            throw error
        }
        _ = try await cdp.call(method, ["enabled": false], session: session)
        guard let backend else { throw Failure(message: "已点击，未检测到文件选择器，请先核对页面") }
        let key = Owner(session: session, backendNodeId: backend)
        contexts[key] = contexts[Owner(session: session, backendNodeId: target.backendNodeId)]
        return try await objectID(of: key)
    }

    func upload(_ id: String, paths: [String], confirm: (String) async throws -> Void) async throws -> String {
        guard !paths.isEmpty else { throw Failure(message: "需要选择文件") }
        let files = try paths.map(UploadFile.init)
        let target = try ref(id)
        let page = cdp.page
        let navigation = page.navigation
        let (x, y) = try await point(target)
        guard contexts[Owner(session: target.session, backendNodeId: target.backendNodeId)] != nil else {
            throw Failure(message: "无法核验上传控件来源")
        }
        let trigger = try await objectID(of: target)
        let session = target.session
        let direct = try await cdp.call("Runtime.callFunctionOn", ["objectId": trigger,
            "functionDeclaration": "function(){const c=this.control||this;return c.matches('input[type=file]')?c:null}"],
            session: session)
        let object: String
        let input = (direct["result"] as? [String: Any])?["objectId"] as? String
        if let file = input {
            object = file
        } else {
            object = try await chooser(target, x: x, y: y)
        }
        // 绑定实际接收节点、顶层来源和文件身份，确认期间发生变化就终止。
        func validate() async throws -> String {
            let info = try await callOn(object, session: session, """
                function(){return {origin:this.ownerDocument.location.origin, accept:this.accept,
                  valid:this.type==='file'&&!this.matches(':disabled')&&!this.webkitdirectory,multiple:this.multiple,
                  connected:this.isConnected}}
                """)
            let top = try await cdp.call("Runtime.evaluate", ["expression": "location.origin", "returnByValue": true])
            guard info["connected"] as? Bool == true || input == nil,
                  let site = (top["result"] as? [String: Any])?["value"] as? String,
                  let origin = info["origin"] as? String, site != "null", origin != "null",
                  page.readable, page.navigation == navigation, (try? ref(id)) != nil,
                  info["valid"] as? Bool == true, files.count == 1 || info["multiple"] as? Bool == true,
                  let accept = info["accept"] as? String, files.allSatisfy({ $0.accepts(accept) }) else {
                throw Failure(message: "上传目标已变化或文件数量、类型不符合控件要求")
            }
            return site == origin ? site : "\(site) 中的 \(origin)"
        }
        let site = try await validate()
        let list = files.map { "\($0.path.debugDescription)（\($0.size) 字节）" }.joined(separator: "\n")
        try await confirm("WAI 要向 \(site) 提供以下文件，网页可以立即读取并发送它们。\n\(list)\n")
        guard try await validate() == site, try paths.map(UploadFile.init) == files else {
            throw Failure(message: "文件或接收页面已变化，没有提供文件")
        }
        try Task.checkCancellation()
        _ = try await cdp.call("DOM.setFileInputFiles", ["objectId": object, "files": files.map(\.path)], session: session)
        let state = try? await callOn(object, session: session,
            "function(){return {names:Array.from(this.files,f=>f.name)}}")
        let matched = (state?["names"] as? [String]).map { $0 == files.map { URL(fileURLWithPath: $0.path).lastPathComponent } }
        effect = Effect(kind: "files", matched: matched)
        return matched == true ? "已选择 \(files.count) 个文件，需核对网页上传结果" : "已派发文件选择，需核对页面，勿重复上传"
    }
}
