import Foundation

extension BrowserDriver {
    private static let interactiveRoles: Set<String> = [
        "button", "link", "textbox", "searchbox", "combobox", "checkbox", "radio", "switch", "slider",
        "spinbutton", "menuitem", "menuitemcheckbox", "menuitemradio", "option", "tab", "treeitem", "listbox",
        "textField", "TextField", "PopUpButton",
    ]
    private static let skippedRoles: Set<String> = ["none", "generic", "InlineTextBox", "LineBreak", "presentation"]
    /// iframe 元素的角色。网页给 iframe 写了 role="presentation" 或 "none" 时(Azure 门户就是),
    /// Chromium 报 IframePresentational,框里的内容照样要展开。
    private static let frameRoles: Set<String> = ["Iframe", "IframePresentational"]
    private static let urlRoles: Set<String> = ["link", "image", "img"]
    /// 地址要到页面元素上读的:视频、音频,以及懒加载还没换上真图的图片
    private static let mediaRoles: Set<String> = ["image", "img", "video", "audio"]

    /// 网址去掉 https:// 头,快照里省点地方
    private static func shortURL(_ url: String) -> String {
        url.hasPrefix("https://") ? String(url.dropFirst(8)) : url
    }

    /// 图片、视频、音频的真实地址(无障碍树里没有,或只有懒加载的占位图)
    private func mediaSource(_ backend: Int, session: String?) async -> String? {
        guard let resolved = try? await cdp.call("DOM.resolveNode", ["backendNodeId": backend], session: session),
              let objectID = (resolved["object"] as? [String: Any])?["objectId"] as? String,
              let value = try? await callOn(objectID, session: session,
                                            "function() { return {src: (\(Self.sourceFunction))(this)}; }"),
              let src = value["src"] as? String, !src.isEmpty else { return nil }
        return src
    }

    /// 页面里的 JS 函数:元素的真实地址。懒加载的图片 src 是一张占位小图,真地址在 data-src 一类属性里。
    static let sourceFunction = """
    (el) => {
      const abs = (u) => { try { const a = new URL(u, el.baseURI).href; return /^https?:/.test(a) ? a : ''; } catch (e) { return ''; } };
      const first = (list) => { for (const u of list) { const a = u && abs(u.trim()); if (a) return a; } return ''; };
      const real = (u) => u && /^https?:/.test(u) ? u : '';
      const lazy = ['data-src', 'data-original', 'data-lazy-src', 'data-lazy', 'data-url', 'data-echo', 'data-actualsrc']
        .map((n) => el.getAttribute(n));
      const set = (el.getAttribute('data-srcset') || '').split(',')[0].trim().split(' ')[0];
      return real(el.currentSrc) || real(el.src) || first(lazy) || first([set])
        || real((el.querySelector && el.querySelector('source') || {}).src) || '';
    }
    """

    /// frameID:同一个进程里的子框(同源、srcdoc)。不给时取这个 session 的主框。
    func render(session: String?, frameID: String? = nil, depth: Int, owners: [Owner], lines: inout [String]) async throws {
        let tree = try await cdp.call("Accessibility.getFullAXTree", frameID.map { ["frameId": $0] } ?? [:],
                                      session: session)
        let nodes = tree["nodes"] as? [[String: Any]] ?? []
        var byID: [String: [String: Any]] = [:]
        for node in nodes { if let id = node["nodeId"] as? String { byID[id] = node } }
        guard let root = nodes.first(where: { $0["parentId"] == nil }) ?? nodes.first else { return }
        var extra: [Int: Candidate] = [:]
        if let id = root["frameId"] as? String ?? frameID,
           let context = try? await world(frame: id, session: session, main: owners.isEmpty) {
            extra = (try? await controls(context: context, session: session, owners: owners)) ?? [:]
            for backend in extra.keys { contexts[Owner(session: session, backendNodeId: backend)] = context }
            for node in nodes where node["ignored"] as? Bool != true {
                if let backend = node["backendDOMNodeId"] as? Int, let role = Self.axValue(node["role"]),
                   role != "StaticText", !Self.skippedRoles.contains(role) {
                    contexts[Owner(session: session, backendNodeId: backend)] = context
                }
            }
        }
        try await walk(root, byID: byID, session: session, depth: depth, owners: owners, lines: &lines, extra: &extra)
        for key in extra.keys.sorted() {
            lines.append(Self.indent(depth + 1) + describe(extra[key]!))
        }
    }

    private struct Candidate {
        let target: Ref
        let line: String
        let preferred: Bool
    }

    private func describe(_ candidate: Candidate) -> String {
        candidate.line + " [ref=\(register(candidate.target))]"
    }

    // 在隔离世界批量提取交互语义，属性名携带元数据，属性值保留真实节点供 CDP 寻址。
    private func controls(context: Int, session: String?, owners: [Owner]) async throws -> [Int: Candidate] {
        let script = """
        (() => {
          const out=Object.create(null), roots=[document], modal=document.querySelector(':modal');
          const overlay='dialog[open],[role=dialog],[role=alertdialog],[aria-modal=true],[aria-hidden=true i]';
          const native='input,button,textarea,select,a[href]';
          let n=0;
          for(const root of roots) for(const el of root.querySelectorAll('*')) {
            if(el.shadowRoot) roots.push(el.shadowRoot);
            const edit=document.designMode==='on'?el===document.body:el.isContentEditable && !el.parentElement?.isContentEditable;
            const control=el.control || el, file=control.matches('input[type=file]');
            const label=control!==el;
            const extra=el.matches('[onclick],[tabindex],[aria-haspopup],[style*="pointer"],[role=button],[role=textbox]');
            if(!edit && !file && !label && !extra && !el.matches(native)){
              if(!el.matches('[class],svg') || getComputedStyle(el).cursor!=='pointer' ||
                 (el.parentElement && getComputedStyle(el.parentElement).cursor==='pointer'))continue;
            }
            if(modal && !modal.contains(el) || el.closest('[inert]')) continue;
            if(label && !control.matches('input[type=checkbox],input[type=radio],input[type=file]'))continue;
            if(label && control.checkVisibility({opacityProperty:true,visibilityProperty:true}) &&
               getComputedStyle(control).pointerEvents!=='none' && control.getBoundingClientRect().width>1) continue;
            if(!edit && !file && !label && el.matches(native) && !el.closest(overlay)) continue;
            if(!edit && !label && !file && el.parentElement?.closest('button,a[href],[role=button],[onclick]')) continue;
            if(!el.checkVisibility({opacityProperty:true,visibilityProperty:true})) continue;
            const r=el.getBoundingClientRect();
            if(!r.width || !r.height) continue;
            if(el.closest('[aria-hidden=true i]') && !el.contains(root.elementFromPoint(r.x+r.width/2,r.y+r.height/2)))continue;
            if(!edit && !file && !label && !el.matches(native) && !el.hasAttribute('role') &&
               !el.hasAttribute('onclick') && !el.hasAttribute('aria-haspopup') &&
               el.tabIndex<0 && getComputedStyle(el).cursor!=='pointer') continue;
            const role=edit?'textbox':file?'upload':control.matches('input[type=checkbox],input[type=radio]')?
                control.type:el.matches('button,input:is([type=submit],[type=button],[type=reset])')?'button':
                el.matches('input,textarea')?'textbox':el.getAttribute('role')||'clickable';
            const name=el.getAttribute('aria-label')||el.labels?.[0]?.innerText||el.getAttribute('placeholder')||
                el.getAttribute('data-placeholder')||el.title||(!edit && el.innerText)||el.querySelector('img')?.alt||'';
            let flags=control.matches(':disabled,[aria-disabled=true]')?' [disabled]':'';
            if(edit) flags+=' [richtext] [multiline]';
            if(file) flags+=' [upload]'+(control.accept?' [accept='+control.accept.slice(0,80)+']':'');
            if(['radio','checkbox'].includes(control.type)) flags+=control.checked?' [checked]':' [unchecked]';
            out[JSON.stringify([String(n++),role,name.slice(0,120),flags])]=el;
          }
          return n?out:null;
        })()
        """
        let group = UUID().uuidString
        let result = try await cdp.call("Runtime.evaluate", ["contextId": context, "expression": script,
            "objectGroup": group], session: session)
        guard let array = (result["result"] as? [String: Any])?["objectId"] as? String else { return [:] }
        defer { Task { _ = try? await cdp.call("Runtime.releaseObjectGroup", ["objectGroup": group], session: session) } }
        let properties = try await cdp.call("Runtime.getProperties", ["objectId": array, "ownProperties": true], session: session)
        var controls: [Int: Candidate] = [:]
        for property in properties["result"] as? [[String: Any]] ?? [] {
            guard let key = property["name"] as? String,
                  let parts = try? JSONDecoder().decode([String].self, from: Data(key.utf8)), parts.count == 4,
                  let value = property["value"] as? [String: Any], value["subtype"] as? String == "node",
                  let object = value["objectId"] as? String,
                  let description = try? await cdp.call("DOM.describeNode", ["objectId": object], session: session),
                  let backend = (description["node"] as? [String: Any])?["backendNodeId"] as? Int else { continue }
            let name = Self.clip(mask(parts[2]), 120)
            let ref = Ref(session: session, backendNodeId: backend, owners: owners,
                          role: Self.clip(mask(parts[1]), 40), name: Self.clip(name, 40))
            let label = name.isEmpty ? "" : " \"\(name)\""
            let line = "- \(ref.role)\(label)\(Self.clip(mask(parts[3]), 180))"
            controls[backend] = Candidate(target: ref, line: line, preferred: parts[1] == "upload" || parts[3].contains("[richtext]"))
        }
        return controls
    }

    private func walk(_ node: [String: Any], byID: [String: [String: Any]], session: String?, depth: Int,
                      owners: [Owner], lines: inout [String], extra: inout [Int: Candidate]) async throws {
        let children = (node["childIds"] as? [String] ?? []).compactMap { byID[$0] }
        let ignored = node["ignored"] as? Bool ?? false
        let role = Self.axValue(node["role"]) ?? ""
        let name = mask(Self.axValue(node["name"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let backend = node["backendDOMNodeId"] as? Int

        if !ignored, Self.frameRoles.contains(role), let backend {
            // 统计、广告用的看不见的框:不列,里面的内容也不展开
            if let box = try? await cdp.call("DOM.getBoxModel", ["backendNodeId": backend], session: session),
               let model = box["model"] as? [String: Any],
               (model["width"] as? Double ?? 0) * (model["height"] as? Double ?? 0) < 16 {
                return
            }
            let ref = register(Ref(session: session, backendNodeId: backend, owners: owners, role: "iframe",
                            name: Self.clip(name, 40)))
            lines.append(Self.indent(depth) + "- iframe\(name.isEmpty ? "" : " \"\(Self.clip(name, 80))\"") [ref=\(ref)]")
            if let frame = try? await cdp.call("DOM.describeNode", ["backendNodeId": backend], session: session),
               let frameID = (frame["node"] as? [String: Any])?["frameId"] as? String {
                // 跨域框:内容在另一个 session 里,点击坐标要加上框在父页面里的位置
                if let child = frameSessions[frameID] {
                    try await render(session: child, depth: depth + 1,
                                     owners: owners + [Owner(session: session, backendNodeId: backend)],
                                     lines: &lines)
                    return
                }
                // 同进程跨源框也不能从子文档访问父窗口，统一沿宿主链核对坐标。
                if children.isEmpty {
                    try await render(session: session, frameID: frameID, depth: depth + 1,
                                     owners: owners + [Owner(session: session, backendNodeId: backend)],
                                     lines: &lines)
                    return
                }
            }
            for c in children {
                try await walk(c, byID: byID, session: session, depth: depth + 1, owners: owners, lines: &lines,
                               extra: &extra)
            }
            return
        }

        var nextDepth = depth
        if let backend, let supplemental = extra.removeValue(forKey: backend),
           !Self.interactiveRoles.contains(role) || supplemental.preferred || ignored {
            lines.append(Self.indent(depth) + describe(supplemental))
            nextDepth += 1
        } else if !ignored, !Self.skippedRoles.contains(role), role != "RootWebArea" || !name.isEmpty {
            if role == "StaticText" {
                if !name.isEmpty { lines.append(Self.indent(depth) + "- text: " + Self.clip(name, 200)) }
            } else {
                var line = Self.indent(depth) + "- " + role
                if !name.isEmpty { line += " \"\(Self.clip(name, 120))\"" }
                if let value = Self.axValue(node["value"]).map(mask), !value.isEmpty, value != name {
                    line += " value=\"\(Self.clip(value, 80))\""
                }
                // 链接与媒体带上地址:不点开也知道链到哪、图和视频在哪
                let kind = role.lowercased()
                if let url = Self.property(node, "url"), url.hasPrefix("http"), Self.urlRoles.contains(kind) {
                    line += " url=\"\(Self.clip(mask(Self.shortURL(url)), 100))\""
                } else if Self.mediaRoles.contains(kind), let backend,
                          let url = await mediaSource(backend, session: session) {
                    line += " url=\"\(Self.clip(mask(Self.shortURL(url)), 100))\""
                }
                line += Self.states(node)
                let focusable = Self.property(node, "focusable") == "true"
                if let backend, Self.interactiveRoles.contains(role) || focusable {
                    let ref = register(Ref(session: session, backendNodeId: backend, owners: owners,
                                    role: role, name: Self.clip(name, 40)))
                    line += " [ref=\(ref)]"
                }
                lines.append(line)
            }
            nextDepth = depth + 1
        }
        if role == "StaticText" { return }   // 文字节点的子节点是逐行的 InlineTextBox
        for c in children {
            try await walk(c, byID: byID, session: session, depth: nextDepth, owners: owners, lines: &lines,
                           extra: &extra)
        }
    }

    func mask(_ s: String) -> String {
        sensitiveValues.reduce(s) { text, secret in
            secret.count < 4 ? text : text.replacingOccurrences(of: secret, with: "••••")
        }
    }

    private static func axValue(_ any: Any?) -> String? {
        guard let dict = any as? [String: Any], let value = dict["value"] else { return nil }
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    private static func property(_ node: [String: Any], _ name: String) -> String? {
        let props = node["properties"] as? [[String: Any]] ?? []
        guard let p = props.first(where: { $0["name"] as? String == name }) else { return nil }
        return axValue(p["value"])
    }

    private static func states(_ node: [String: Any]) -> String {
        var out = ""
        for (key, label) in [("checked", "checked"), ("selected", "selected"), ("expanded", "expanded"),
                             ("disabled", "disabled"), ("focused", "focused")] {
            if let v = property(node, key), v == "true" || v == "mixed" { out += " [\(label)\(v == "mixed" ? "=mixed" : "")]" }
        }
        if let level = property(node, "level") { out += " [level=\(level)]" }
        return out
    }

    private static func indent(_ depth: Int) -> String { String(repeating: "  ", count: min(depth, 24)) }

    static func clip(_ s: String, _ n: Int) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ")
        return flat.count > n ? String(flat.prefix(n)) + "…" : flat
    }
}
