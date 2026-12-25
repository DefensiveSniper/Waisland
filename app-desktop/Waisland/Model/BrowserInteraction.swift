import Foundation

extension BrowserDriver {
    struct Blocked: LocalizedError {
        let reason: String
        let detail: String
        var blocker: String?
        var errorDescription: String? { detail }
    }

    struct Effect: Encodable {
        let kind: String
        let matched: Bool?
        var status: String { matched.map { $0 ? "verified" : "mismatch" } ?? "unknown" }

        func encode(to encoder: Encoder) throws {
            enum Key: CodingKey { case kind, status, matched }
            var values = encoder.container(keyedBy: Key.self)
            try values.encode(kind, forKey: .kind)
            try values.encode(status, forKey: .status)
            try values.encodeIfPresent(matched, forKey: .matched)
        }
    }

    // 逐层检查裁剪、遮挡和框架边界，子框坐标只在所属视口中做命中测试。
    private static let hitTest = """
    function(px,py) {
      const el=this, c=el.control||el;
      if(!el.isConnected) return {error:'节点已失效'};
      if(c.matches(':disabled,[aria-disabled=true]')||el.closest('[inert],[aria-disabled=true]')) return {error:'控件已禁用'};
      if(!el.checkVisibility({opacityProperty:true,visibilityProperty:true})) return {error:'元素不可见'};
      const r=el.getBoundingClientRect(), view=el.ownerDocument.defaultView;
      let l=Math.max(0,r.left), t=Math.max(0,r.top), b=Math.min(view.innerHeight,r.bottom), h=Math.min(view.innerWidth,r.right);
      for(let p=el.parentElement;p;p=p.parentElement){
        const s=view.getComputedStyle(p), box=p.getBoundingClientRect();
        if(s.overflowX!=='visible'){l=Math.max(l,box.left);h=Math.min(h,box.right)}
        if(s.overflowY!=='visible'){t=Math.max(t,box.top);b=Math.min(b,box.bottom)}
      }
      if(l>=h||t>=b)return {error:'目标在可见区域外'};
      let blocker='';
      for(const [u,v] of [[.5,.5],[.15,.15],[.85,.15],[.15,.85],[.85,.85],[.5,.1],[.5,.9]]) {
        let x=px==null?l+(h-l)*u:r.x+(el.clientLeft+px)*r.width/el.offsetWidth;
        let y=py==null?t+(b-t)*v:r.y+(el.clientTop+py)*r.height/el.offsetHeight;
        let node=el, ok=true;
        while(true){
          const root=node.getRootNode(), hit=root.elementFromPoint(x,y);
          if(!node.contains(hit)){
            const d=hit?.closest('dialog,[role=dialog],[aria-modal=true]')||hit;
            blocker=(d?.getAttribute('role')||d?.localName||'其他元素')+' '+(d?.getAttribute('aria-label')||'').slice(0,60);
            ok=false;break;
          }
          if(root.host){node=root.host;continue}
          break;
        }
        if(ok)return {x,y};
        if(px!=null)break;
      }
      return {error:'目标被遮挡 '+blocker,blocker};
    }
    """

    func point(_ target: Ref, previousPoint: (Double, Double)? = nil) async throws -> (Double, Double) {
        let document = cdp.page.document
        try await cdp.page.prepareClick()
        let chain = target.owners + [Owner(session: target.session, backendNodeId: target.backendNodeId)]
        var objects: [(String, String?)] = []
        for item in chain {
            _ = try await cdp.call("DOM.scrollIntoViewIfNeeded", ["backendNodeId": item.backendNodeId], session: item.session)
            let object = try await objectID(of: item)
            objects.append((object, item.session))
        }
        var previous = previousPoint
        var reason = "布局仍在变化"
        var blocker: String?
        for attempt in 0..<8 {
            var position: (Double, Double)?
            blocker = nil
            for (object, session) in objects.reversed() {
                let result = try await callOn(object, session: session, Self.hitTest,
                                              arguments: position.map { [$0.0, $0.1] } ?? [])
                guard let x = result["x"] as? Double, let y = result["y"] as? Double else {
                    blocker = (result["blocker"] as? String).map(mask)
                    reason = mask(result["error"] as? String ?? "节点已失效")
                    position = nil
                    break
                }
                position = (x, y)
            }
            try Task.checkCancellation()
            guard cdp.page.readable, document == cdp.page.document else { throw Failure(message: "页面已切换") }
            if let position, let previous, position == previous { return position }
            previous = position
            if attempt < 7 { try await Task.sleep(for: .milliseconds(position == nil ? 40 : 16)) }
        }
        throw Blocked(reason: blocker == nil ? "notActionable" : "obscured", detail: reason + "，请重新观察页面", blocker: blocker)
    }

    func dispatchClick(_ x: Double, _ y: Double, target: Ref? = nil) async throws {
        try Task.checkCancellation()
        let document = cdp.page.document
        for type in ["mouseMoved", "mousePressed", "mouseReleased"] {
            guard cdp.page.readable, document == cdp.page.document else { throw Failure(message: "点击期间换页，先核对结果") }
            if type == "mousePressed", let target {
                let check = try await point(target, previousPoint: (x, y))
                guard check == (x, y) else { throw Failure(message: "悬停后目标移动，请重新取快照") }
            }
            var params: [String: Any] = ["type": type, "x": x, "y": y]
            if type != "mouseMoved" { params["button"] = "left"; params["clickCount"] = 1 }
            _ = try await cdp.call("Input.dispatchMouseEvent", params)
        }
    }

    func click(_ id: String) async throws -> String {
        let target = try ref(id)
        let (x, y) = try await point(target)
        let toggle = ["radio", "checkbox", "switch"].contains(target.role)
        func checked() async throws -> Bool? {
            let state = try await callOn(try await objectID(of: target), session: target.session, """
                function(){const c=this.control||this;return {checked:c.checked??(c.hasAttribute('aria-checked')?
                  c.getAttribute('aria-checked')==='true':null)}}
                """)
            return state["checked"] as? Bool
        }
        let old = toggle ? try await checked() : nil
        try await dispatchClick(x, y, target: target)
        if let old, let now = try? await checked() {
            effect = Effect(kind: "checked", matched: target.role == "radio" ? now : now != old)
            return "已点击 \(id)，当前\(now ? "选中" : "未选中")"
        }
        return "已点击 \(id)"
    }

    // innerText 会在段落间插入排版换行，按实际块边界保留空段和软换行。
    private static let plainText = #"""
    function plain(root) {
      let out='', block=false, started=false;
      for(const n of root.childNodes){
        if(n.nodeType!==1 && n.nodeType!==3)continue;
        if(n.nodeType===1 && (n.matches('script,style,template,noscript,[hidden]') ||
           (n.isConnected && getComputedStyle(n).display==='none')))continue;
        if(n.nodeType===3 && block && /^[\r\n\t ]+$/.test(n.data))continue;
        const next=/^(P|DIV|LI|H[1-6]|BLOCKQUOTE|PRE)$/.test(n.nodeName);
        if(started && (block||next))out+='\n';
        if(n.nodeType===3)out+=n.data;
        else if(n.nodeName==='BR'){if(root.childNodes.length>1)out+='\n'}
        else out+=plain(n);
        block=next;started=true;
      }
      return out;
    }
    """#

    // 选区和内容只在本地比较，回执不携带原值或凭证。
    func fill(_ id: String, text: String, allowedHosts: [String]?, insert: Bool, approved: Field) async throws -> String {
        let target = try ref(id)
        _ = try await point(target)
        if !insert {
            _ = try await cdp.call("DOM.focus", ["backendNodeId": target.backendNodeId], session: target.session)
        }
        let object = try await objectID(of: target)
        let field = try await field(id, allowedHosts: allowedHosts)
        guard field == approved else { throw Failure(message: "输入目标属性已变化，请重新确认") }
        let ready = try await callOn(object, session: target.session, """
            function(insert) {
              const root=this.getRootNode(), doc=this.ownerDocument, active=root.activeElement;
              if(!this.isConnected || !(active===this || this.contains(active) ||
                (doc.designMode==='on' && this===doc.body))) return {};
              if(!this.isContentEditable) {
                if(!insert)this.select();
                if(insert && this.selectionStart==null)return {};
                return {prefix:insert?this.value.slice(0,this.selectionStart):'',
                        suffix:insert?this.value.slice(this.selectionEnd):''};
              }
              const s=root.getSelection?.()||doc.getSelection();
              if(!insert){
                const r=doc.createRange();r.selectNodeContents(this);s.removeAllRanges();s.addRange(r);
              }
              if(!s.rangeCount||!this.contains(s.anchorNode)||!this.contains(s.focusNode))return {};
              const range=s.getRangeAt(0), before=doc.createRange(), after=doc.createRange();
              before.selectNodeContents(this);after.selectNodeContents(this);
              before.setEnd(range.startContainer,range.startOffset);after.setStart(range.endContainer,range.endOffset);
              \(Self.plainText)
              return {prefix:plain(before.cloneContents()),suffix:plain(after.cloneContents())};
            }
            """, arguments: [insert])
        guard let prefix = ready["prefix"] as? String, let suffix = ready["suffix"] as? String,
              cdp.page.readable, (try? ref(id)) != nil else {
            throw Failure(message: "焦点或选区不在 \(id) 内，没有输入")
        }
        try Task.checkCancellation()
        _ = try await cdp.call("Input.insertText", ["text": text])
        let after = try? await callOn(object, session: target.session, """
            function(){ if(!this.isConnected)return {};
              \(Self.plainText)
              return {value:this.isContentEditable?plain(this):this.value} }
            """)
        guard let value = after?["value"] as? String else {
            return "已派发输入，目标变化，请核对 \(id)"
        }
        let expected = (prefix + text + suffix).replacingOccurrences(of: "\r\n", with: "\n")
        let matched = value == expected
        effect = Effect(kind: "text", matched: matched)
        if matched { return "已在 \(id) 填入，内容匹配" }
        return "已派发输入，\(id) 内容不匹配" + (field.type == "password" || allowedHosts != nil ? "" : "，期望 \(expected.count) 字，实际 \(value.count) 字")
    }
}
