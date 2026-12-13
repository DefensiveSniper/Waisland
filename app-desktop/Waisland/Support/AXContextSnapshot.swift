import AppKit

/// L1 共享 · AX 上下文快照 —— 把「一个 AX 元素 / 一个屏幕命中点」提炼成语义描述
/// (role / label / identifier / subrole / window / app)。L2 录制(`RecordingService`)与
/// L3 被动采样(`ActivityObserver`,P1b 接入)共用这一层,不再各写一份。
///
/// **超时护栏(重要)**:AX 是**同步跨进程 IPC**——目标 app 挂起(风火轮 / 被调试器挂起)时,
/// 每个 AX 查询默认阻塞到 ~6s,期间调用方线程冻结。`RecordingService.record()` 跑在 MainActor,
/// 原来对命中元素做 AX 查询时**没有**这道护栏(挂起 app 会冻住岛主线程);`ActivityObserver`
/// 早有(`AXUIElementSetMessagingTimeout(_, 0.25)`)。本次提炼把护栏统一到这里:凡是从这里发出的
/// AX 查询,都先把该元素的 messaging timeout 收紧到 0.25s。
enum AXContextSnapshot {
    /// AX 消息超时(秒):挂起 app 最多阻塞这么久,而非默认 ~6s。
    private static let timeout: Float = 0.25

    /// 可交互角色:hit-test 命中容器/无 label 时,沿祖先链上溯找首个这类元素的 role+label。
    /// hit-test 命中的常是无 title 的布局容器(AXGroup/AXScrollArea/AXStaticText),真正可点的
    /// 按钮/行/链接在其祖先链上;不上溯就只剩无语义的 `click AXGroup`。
    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXMenuItem", "AXMenuButton", "AXMenuBarItem", "AXCheckBox",
        "AXRadioButton", "AXPopUpButton", "AXLink", "AXTextField", "AXTextArea",
        "AXSearchField", "AXComboBox", "AXCell", "AXRow", "AXTab", "AXOutline",
        "AXDisclosureTriangle", "AXSlider", "AXSegmentedControl", "AXColorWell",
        "AXStepper", "AXIncrementor", "AXImage",
    ]

    // MARK: - L2 入口:命中点 → 语义元组

    /// 全局坐标下的元素 → `{role,label,identifier,subrole,window,app,hit_role}`(命中容器或无
    /// label 时沿 `AXParent` 上溯 ≤4 层找「可交互 + 有 label」祖先)。**输出键与旧
    /// `RecordingService.elementUnder` 逐字一致**(此次为纯提炼 + 加超时护栏,不改语义)。
    /// 注:Chromium 网页内容的 AX 常未展开 → 仍可能只命中容器;那部分语义靠 replay 阶段
    /// computer 工具置位 `AXEnhancedUserInterface` 后的 get_app_state 补回。
    static func hitTest(at point: CGPoint) -> [String: Any]? {
        let sys = AXUIElementCreateSystemWide()
        var elRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sys, Float(point.x), Float(point.y), &elRef) == .success,
              let el = elRef else { return nil }
        AXUIElementSetMessagingTimeout(el, timeout)   // 护栏:命中元素的后续查询封顶 0.25s

        let hitRole = copyStr(el, kAXRoleAttribute)
        var role = hitRole
        var label = labelOf(el)
        var semEl = el   // role/label/identifier 取自的「语义元素」,默认=命中元素

        // 命中容器或无 label → 上溯找语义祖先(role 可交互且有 label)。
        let hitIsInteractive = hitRole.map(interactiveRoles.contains) ?? false
        if label == nil || !hitIsInteractive {
            var cur: AXUIElement? = parentOf(el)
            var hops = 0
            while let c = cur, hops < 4 {
                if let r = copyStr(c, kAXRoleAttribute), interactiveRoles.contains(r),
                   let l = labelOf(c) {
                    role = r; label = l; semEl = c
                    break
                }
                cur = parentOf(c)
                hops += 1
            }
        }

        var out: [String: Any] = [:]
        if let role { out["role"] = role }
        if let label { out["label"] = label }
        // AXIdentifier:稳定、与语言无关——computer-use 的 find_elements 直接按它匹配,是回放重定位
        // 最可靠的锚;subrole 帮区分同 role 元素(如 AXSecureTextField)。都取自上面定位到的语义元素。
        if let ident = copyStr(semEl, "AXIdentifier") { out["identifier"] = ident }
        if let sub = copyStr(semEl, kAXSubroleAttribute as String) { out["subrole"] = sub }
        if let hitRole, hitRole != role { out["hit_role"] = hitRole }
        if let wt = windowTitle(of: el) { out["window"] = wt }
        var pid: pid_t = 0
        if AXUIElementGetPid(el, &pid) == .success,
           let app = NSRunningApplication(processIdentifier: pid)?.localizedName {
            out["app"] = app
        }
        return out.isEmpty ? nil : out
    }

    /// 系统焦点元素是否为安全输入框(密码框):录制/采样都据此**绝不记 value**。
    static func focusedIsSecure() -> Bool {
        let sys = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let f = focused, CFGetTypeID(f) == AXUIElementGetTypeID() else { return false }
        // swiftlint:disable:next force_cast
        let el = f as! AXUIElement
        AXUIElementSetMessagingTimeout(el, timeout)
        var sub: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &sub) == .success,
           let s = sub as? String {
            return s == (kAXSecureTextFieldSubrole as String)
        }
        return false
    }

    // MARK: - L3 入口:焦点窗口语义上下文

    /// 焦点元素/窗口的**便宜**上下文 → `{focus, doc}`(每拍都调,**不做**窗口文本扫描)。
    /// - `focus` = 焦点元素 `role「label」`;**焦点在密码框时只留 role**(不带 label——labelOf 会读 AXValue);
    /// - `doc`   = 焦点窗口 `AXDocument` 文件路径(Codex "local artifact paths")。
    /// 昂贵的窗口文本扫描拆到 `focusedWindowText`,由 ActivityObserver **仅在写事件时**调——
    /// 避免每拍(含被去重、不落盘的 tick)白扫主线程 AX。
    static func focusedContext(pid: pid_t) -> [String: Any]? {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, timeout)
        var out: [String: Any] = [:]
        let focused = copyFocused(appEl)
        if let fe = focused, let role = copyStr(fe, kAXRoleAttribute) {
            // 密码框:只报 role,绝不带 label(labelOf 会读 AXValue)。
            out["focus"] = isSecure(fe) ? role : (labelOf(fe).map { "\(role)「\($0)」" } ?? role)
        }
        if let win = focusedWindow(appEl: appEl, focused: focused),
           let doc = copyStr(win, "AXDocument") {
            out["doc"] = doc
        }
        return out.isEmpty ? nil : out
    }

    /// 焦点窗口的**有界可见文本**(写事件时才调)。焦点在**密码框** → 整窗不采(返回 nil);
    /// 扫描中也跳过任何 `AXSecureTextField` 子角色元素(纵深防捕获密码)。
    static func focusedWindowText(pid: pid_t) -> String? {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, timeout)
        let focused = copyFocused(appEl)
        if let fe = focused, isSecure(fe) { return nil }   // 焦点在密码框:整窗不采文本
        guard let win = focusedWindow(appEl: appEl, focused: focused) else { return nil }
        return windowText(win)
    }

    /// app 的焦点元素(设好超时;取不到 → nil)。
    private static func copyFocused(_ appEl: AXUIElement) -> AXUIElement? {
        var fRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &fRef) == .success,
              let f = fRef, CFGetTypeID(f) == AXUIElementGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast
        let fe = f as! AXUIElement
        AXUIElementSetMessagingTimeout(fe, timeout)
        return fe
    }

    /// 元素是否安全输入框(密码框)子角色。
    private static func isSecure(_ el: AXUIElement) -> Bool {
        copyStr(el, kAXSubroleAttribute as String) == (kAXSecureTextFieldSubrole as String)
    }

    /// 焦点窗口:优先取焦点元素的 `AXWindow`,拿不到退到 app 的 `AXFocusedWindow`。
    private static func focusedWindow(appEl: AXUIElement, focused: AXUIElement?) -> AXUIElement? {
        if let focused {
            var winRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(focused, kAXWindowAttribute as CFString, &winRef) == .success,
               let w = winRef, CFGetTypeID(w) == AXUIElementGetTypeID() {
                // swiftlint:disable:next force_cast
                let win = w as! AXUIElement; AXUIElementSetMessagingTimeout(win, timeout); return win
            }
        }
        var fwRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &fwRef) == .success,
           let w = fwRef, CFGetTypeID(w) == AXUIElementGetTypeID() {
            // swiftlint:disable:next force_cast
            let win = w as! AXUIElement; AXUIElementSetMessagingTimeout(win, timeout); return win
        }
        return nil
    }

    /// 焦点窗口的有界可见文本:BFS 窗口子树,收 AXStaticText/AXTextArea/AXTextField/AXHeading 的值。
    /// **双硬上界**(防挂起 app / 巨树冻主线程):节点预算 60 + 墙钟 0.2s + 收集 ≤10 段/总 ≤600 字。
    /// 每层最多入队 20 个子节点,防超宽层撑爆队列。
    private static func windowText(_ win: AXUIElement) -> String? {
        let deadline = Date().addingTimeInterval(0.2)
        let wantRoles: Set<String> = ["AXStaticText", "AXTextArea", "AXTextField", "AXHeading"]
        var queue: [AXUIElement] = [win]
        var nodeBudget = 60
        var collected: [String] = []
        var total = 0
        while !queue.isEmpty, nodeBudget > 0, collected.count < 10, total < 600, Date() < deadline {
            let el = queue.removeFirst()
            nodeBudget -= 1
            AXUIElementSetMessagingTimeout(el, timeout)
            if let role = copyStr(el, kAXRoleAttribute), wantRoles.contains(role),
               copyStr(el, kAXSubroleAttribute as String) != (kAXSecureTextFieldSubrole as String),
               let v = copyStr(el, kAXValueAttribute) ?? copyStr(el, kAXTitleAttribute) {
                let s = String(v.prefix(80))
                collected.append(s); total += s.count
            }
            var kidsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kidsRef) == .success,
               let kids = kidsRef as? [AXUIElement] {
                queue.append(contentsOf: kids.prefix(20))
            }
        }
        let joined = collected.joined(separator: " · ")
        return joined.isEmpty ? nil : String(joined.prefix(600))
    }

    // MARK: - AX 原语(共用)

    /// AXTitle → AXDescription → AXValue 的首个非空(截 80),命中元素与祖先共用。
    private static func labelOf(_ el: AXUIElement) -> String? {
        let l = copyStr(el, kAXTitleAttribute)
            ?? copyStr(el, kAXDescriptionAttribute)
            ?? copyStr(el, kAXValueAttribute)
        if let l, !l.isEmpty { return String(l.prefix(80)) }
        return nil
    }

    /// AXParent,类型校验后返回并收紧其超时(失败 → nil,终止上溯)。
    private static func parentOf(_ el: AXUIElement) -> AXUIElement? {
        var p: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &p) == .success,
              let p, CFGetTypeID(p) == AXUIElementGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast
        let parent = p as! AXUIElement
        AXUIElementSetMessagingTimeout(parent, timeout)   // 护栏:上溯的每个祖先也封顶
        return parent
    }

    /// 元素所属窗口的标题(kAXWindowAttribute 直达;截 120),给 replay 阶段定位窗口。
    private static func windowTitle(of el: AXUIElement) -> String? {
        var win: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXWindowAttribute as CFString, &win) == .success,
              let win, CFGetTypeID(win) == AXUIElementGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast
        let winEl = win as! AXUIElement
        AXUIElementSetMessagingTimeout(winEl, timeout)
        if let t = copyStr(winEl, kAXTitleAttribute), !t.isEmpty {
            return String(t.prefix(120))
        }
        return nil
    }

    /// 读一个 AX 字符串属性(非空才返回)。
    private static func copyStr(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let s = ref as? String, !s.isEmpty else { return nil }
        return s
    }
}
