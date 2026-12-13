import Foundation

/// L2 · learned-skill drafts (from evolve's session distillation and `/teach` via
/// `app-desktop/tools/skysight/teach.py`) and their promotion through a **trust ladder**.
///
/// Skills are now stored in the **standard Agent Skills format** so wai's own
/// `core-skills` loader (and any Agent-Skills-compatible tool) can load them
/// natively — no more `TRUSTED.md` instruction-injection side-channel:
///   - `~/.wai/evolve/skills/<slug>/SKILL.md`         loaded natively — draft, adopted or verified alike
///   - `~/.wai/evolve/skills/<slug>/meta.json`        wai's state-machine metadata (kept beside,
///                                             so SKILL.md stays a clean standard file)
///   - `~/.wai/evolve/skills/<slug>/.history/`        older versions, saved before every overwrite
///   - `~/.wai/evolve/skills/.drafts/<slug>/`         停用区:"." dir, loader skips it (meta.disabled=true)
///   - `~/.wai/evolve/skills/learned-skills.jsonl`    append-only audit (written by Python)
///
/// Status (meta.json) is a label, not a location: draft (distilled or demonstrated),
/// adopted (vouched for by the user or by score), verified (real-world success held up).
/// Drafts load like everything else and are iterated by the in-session revision turn
/// right after they are used (IslandViewModel+SkillRevision). 位置只决定加载与否:
/// 根目录 = 加载,停用区 = 不加载。2026-10-28 以前草稿放在 `.drafts/`,启动时
/// `migrateDrafts()` 把没被停用的 WAI 草稿迁回根目录。
/// `~/.wai/evolve/skills/` 下三类 skill 的来源。**传统 skill 不标注**,故缺省即 `.installed`。
/// 原始值与 Python 侧 `skill_store.ORIGIN_*` 逐字对应。
enum SkillOrigin: String {
    case installed          // 第三方下载/导入,frontmatter 无 origin 键
    case playbook = "wai-playbook"   // /teach 录制演示蒸馏
    case evolve = "wai-evolve"       // 历史会话自进化蒸馏
}

struct LearnedSkill: Identifiable, Equatable {
    let slug: String
    let title: String
    /// 列表/面板副标题 = SKILL.md frontmatter 的 description(触发条件),与内核注入同源。
    let subtitle: String
    /// 蒸馏 skill 的触发原话(meta.json goal),仅预览页溯源展示;非蒸馏为空。
    let sourceGoal: String
    let source: String          // recording id
    let ts: String
    let path: String            // SKILL.md path
    let status: String          // skeleton | draft | adopted | verified
    let confidence: String      // high | medium | low
    let version: Int
    let execRate: Double?        // 执行成功率(skill_score 写的),nil = 尚未打分
    let needsRefine: Bool        // 成效校验判定实战不行,建议重录/完善
    let thumbsUp: Int            // 归因到本 skill 的用户 👍 数(打分第三维)
    let thumbsDown: Int          // 用户 👎 数(权重高于执行率)
    /// 这条 skill 打哪来。判据是 SKILL.md frontmatter 的 `metadata.origin`
    /// (与 Python 侧 skill_store.ORIGINS 同源);缺省 = 第三方安装的传统 skill。
    let origin: SkillOrigin
    var body: String
    var id: String { slug }
    /// 被用户或成效认可过 = adopted 或 verified。与是否加载无关(草稿也被加载)。
    var adopted: Bool { status == "adopted" || status == "verified" }
    /// 在根目录 = 被内核加载;在停用区 = 不加载。
    let active: Bool
    /// 供 TrustBadge 直接展示的信任级别(= status)。
    var trust: String { status }
}

enum SkillStore {
    static var root: URL { AppPaths.skillsRoot }
    static var draftsRoot: URL { root.appendingPathComponent(".drafts", isDirectory: true) }

    // MARK: - Reads

    static func load() -> [LearnedSkill] {
        migrateLegacyFlat()
        let out = scanDir(root) + scanDir(draftsRoot)
        // 加载中的先,再按时间倒序。
        return out.sorted { $0.active != $1.active ? $0.active : ($0.ts > $1.ts) }
    }

    /// wai 真正会**原生加载、可直接使用**的 skill = 落在 `~/.wai/evolve/skills/` 根目录的那些
    /// (停用区 `.drafts` 与 `.system` 不被加载)。「/」指令面板据此列出可选 skill。
    ///
    /// 判据是**位置**(在根目录)而非 meta 的 `adopted` 状态：第三方 Agent Skill 直接装进根目录时
    /// 往往没有 meta.json（如 frontend-slides），按状态过滤会把它们误排除。
    static func usable() -> [LearnedSkill] {
        migrateLegacyFlat()
        return scanDir(root).sorted { $0.ts > $1.ts }
    }

    /// 仅返回**导入的传统技能**(frontmatter 无 origin)——直接下载/安装的第三方 SKILL.md，
    /// 区别于 wai 自己蒸馏的 playbook / evolve skill。供「扩展」标签页展示。
    static func loadImported() -> [LearnedSkill] {
        migrateLegacyFlat()
        // 也扫停用区:停用一个导入技能 = 把它移出根目录(loader 不再扫),但列表仍要列出它。
        return (scanDir(root) + scanDir(draftsRoot))
            .filter { $0.origin == .installed }
            .sorted { $0.active != $1.active ? $0.active : ($0.slug < $1.slug) }
    }

    /// 历史会话自进化蒸馏出的 skill(草稿 + 已采纳),供「学到的关于我」面板展示。
    static func loadEvolved() -> [LearnedSkill] { loadDistilled(.evolve) }

    /// /teach 录制演示蒸馏出的 Computer Playbook(草稿 + 已采纳)。
    static func loadPlaybooks() -> [LearnedSkill] { loadDistilled(.playbook) }

    /// wai 自己蒸馏的两类:加载中的排前,同组按时间倒序。
    private static func loadDistilled(_ origin: SkillOrigin) -> [LearnedSkill] {
        migrateLegacyFlat()
        return (scanDir(root) + scanDir(draftsRoot))
            .filter { $0.origin == origin }
            .sorted { $0.active != $1.active ? $0.active : ($0.ts > $1.ts) }
    }

    /// 扫一个目录下每个 `<slug>/SKILL.md` + `meta.json`。`.` 开头的子目录(.drafts/.system)
    /// 跳过 —— 在 root 上扫时这天然排除了草稿目录与系统 skill。
    private static func scanDir(_ dir: URL) -> [LearnedSkill] {
        let inRoot = dir.standardizedFileURL == root.standardizedFileURL
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        var out: [LearnedSkill] = []
        for d in entries {
            let slug = d.lastPathComponent
            if slug.hasPrefix(".") { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: d.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let skillMd = d.appendingPathComponent("SKILL.md")
            guard let body = readBody(skillMd.path) else { continue }
            let metaURL = d.appendingPathComponent("meta.json")
            let meta = readMetaDict(metaURL.path)
            // meta.json 优先(写盘时与 frontmatter 同源),回退读 SKILL.md。两处都没有时:
            // 有 meta.json = origin 键引入之前 Teach 写的 playbook(旧判据),否则第三方装的。
            let origin = (meta["origin"] as? String).flatMap(SkillOrigin.init(rawValue:))
                ?? frontmatterOrigin(skillMd.path)
                ?? (FileManager.default.fileExists(atPath: metaURL.path) ? .playbook : .installed)
            out.append(makeSkill(
                slug: slug,
                path: skillMd.path,
                body: body,
                meta: meta,
                origin: origin,
                inRoot: inRoot
            ))
        }
        return out
    }

    private static func makeSkill(
        slug: String,
        path: String,
        body: String,
        meta: [String: Any],
        origin: SkillOrigin,
        inRoot: Bool
    ) -> LearnedSkill {
        let exec = meta["exec"] as? [String: Any]
        let fb = meta["feedback"] as? [String: Any]
        // 副标题以 frontmatter description 为准(模型看到的就是它);meta.goal 是用户原话,
        // 只当无 description 时兜底,避免蒸馏/导入两个列表文案口径不一致。
        let rawGoal = (meta["goal"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let subtitleText = frontmatterDescription(path) ?? rawGoal ?? ""
        return LearnedSkill(
            slug: slug,
            title: (meta["title"] as? String) ?? slug,
            subtitle: subtitleText,
            sourceGoal: rawGoal ?? "",
            source: (meta["source"] as? String) ?? "",
            ts: (meta["ts"] as? String) ?? "",
            path: path,
            // 第三方技能没有状态机,缺省恒为 adopted,不随停用挪位改变;WAI 产物缺 status 时按位置推断。
            status: (meta["status"] as? String)
                ?? (origin == .installed || inRoot ? "adopted" : "draft"),
            confidence: (meta["confidence"] as? String) ?? "medium",
            version: (meta["version"] as? Int) ?? 1,
            execRate: exec?["rate"] as? Double,
            needsRefine: (meta["needs_refine"] as? Bool) ?? false,
            thumbsUp: (fb?["up"] as? Int) ?? 0,
            thumbsDown: (fb?["down"] as? Int) ?? 0,
            origin: origin,
            body: body,
            active: inRoot)
    }

    /// SKILL.md 正文(去掉 YAML frontmatter 与可能的前导 HTML 注释),供预览/展示。
    private static func readBody(_ path: String) -> String? {
        guard var text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        if text.hasPrefix("---") {
            // 去掉首个 frontmatter 块(--- 到下一个 ---)。
            let afterOpen = text.index(text.startIndex, offsetBy: 3)
            if let close = text.range(of: "\n---", range: afterOpen..<text.endIndex) {
                text = String(text[close.upperBound...])
            }
        }
        return text
            .replacingOccurrences(of: #"^\s*<!--.*?-->\s*"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 从 SKILL.md 的 YAML frontmatter 取 `description:`（单行；去引号）。
    /// 供没有 meta.json 的第三方 skill 当副标题用。无 frontmatter / 无该字段返回 nil。
    private static func frontmatterDescription(_ path: String) -> String? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8), text.hasPrefix("---") else { return nil }
        let afterOpen = text.index(text.startIndex, offsetBy: 3)
        guard let close = text.range(of: "\n---", range: afterOpen..<text.endIndex) else { return nil }
        for raw in text[afterOpen..<close.lowerBound].split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.lowercased().hasPrefix("description:") else { continue }
            var v = String(line.dropFirst("description:".count)).trimmingCharacters(in: .whitespaces)
            if v.count >= 2, v.hasPrefix("\""), v.hasSuffix("\"") { v = String(v.dropFirst().dropLast()) }
            return v.isEmpty ? nil : v
        }
        return nil
    }

    /// 从 SKILL.md frontmatter 取 `metadata.origin`(缩进两格的子键)。无该键返回 nil。
    private static func frontmatterOrigin(_ path: String) -> SkillOrigin? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8), text.hasPrefix("---") else { return nil }
        let afterOpen = text.index(text.startIndex, offsetBy: 3)
        guard let close = text.range(of: "\n---", range: afterOpen..<text.endIndex) else { return nil }
        for raw in text[afterOpen..<close.lowerBound].split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("origin:") else { continue }
            let v = String(line.dropFirst("origin:".count))
                .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            return SkillOrigin(rawValue: v)
        }
        return nil
    }

    private static func readMetaDict(_ path: String) -> [String: Any] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return o
    }

    // 注:写草稿(save_skill)已移到 Python(app-desktop/tools/skysight/teach.py → skill_store.write_draft)。
    // 这里只保留**读取**与人工 adopt/unadopt/delete（UI 侧）。

    /// 根目录里的这条技能是不是 WAI 自己沉淀的(会话蒸馏或 Computer Playbook)。
    /// 技能用过之后的会话内修订只针对这类;第三方安装的与系统技能只读。
    nonisolated static func isWaiSkill(_ slug: String) -> Bool {
        guard !slug.isEmpty, !slug.hasPrefix("."), !slug.contains("/") else { return false }
        let d = root.appendingPathComponent(slug)
        let meta = readMetaDict(d.appendingPathComponent("meta.json").path)
        let origin = (meta["origin"] as? String).flatMap(SkillOrigin.init(rawValue:))
            ?? frontmatterOrigin(d.appendingPathComponent("SKILL.md").path)
        return origin == .evolve || origin == .playbook
    }

    /// 根目录里的 WAI 技能是否仍处草稿期（未 adopted/verified）。
    nonisolated static func isWaiDraft(_ slug: String) -> Bool {
        guard isWaiSkill(slug) else { return false }
        let meta = readMetaDict(root.appendingPathComponent(slug).appendingPathComponent("meta.json").path)
        let status = (meta["status"] as? String) ?? "adopted"
        return status != "adopted" && status != "verified"
    }

    // MARK: - Mutations (采纳 / 停用 / 启用 / 删除;状态语义与 Python promote/demote 一致)

    /// 采纳:status→adopted(用户认可)。在停用区的顺手挪回根目录重新加载。
    static func adopt(_ skill: LearnedSkill) {
        if !skill.active { moveSkill(slug: skill.slug, toRoot: true) }
        updateMeta(dir: root.appendingPathComponent(skill.slug), origin: skill.origin) { meta in
            meta["status"] = "adopted"
            meta["promoted_by"] = "user"
            meta["needs_refine"] = false
            // 采纳时刻 = skill_score 的观察起点(只算采纳之后的反馈/动作);与 Python promote 一致。
            meta["promoted_at"] = ISO8601DateFormatter().string(from: Date())
            meta["disabled"] = false
        }
    }

    /// 停用:挪进停用区 `.drafts/<slug>`(loader 不扫,内容与状态保留),标 disabled,
    /// 启动迁移不会把它挪回来。导入的技能同样走这条。
    static func disable(_ skill: LearnedSkill) {
        guard skill.active else { return }
        moveSkill(slug: skill.slug, toRoot: false)
        updateMeta(dir: draftsRoot.appendingPathComponent(skill.slug), origin: skill.origin) { meta in
            meta["disabled"] = true
        }
    }

    /// 启用:从停用区挪回根目录,状态不变(草稿仍是草稿)。
    static func enable(_ skill: LearnedSkill) {
        guard !skill.active else { return }
        moveSkill(slug: skill.slug, toRoot: true)
        updateMeta(dir: root.appendingPathComponent(skill.slug), origin: skill.origin) { meta in
            meta["disabled"] = false
        }
    }

    /// 删除:移除两处可能的目录。重新蒸馏出来才会回来。
    static func delete(_ skill: LearnedSkill) {
        let fm = FileManager.default
        for base in [root, draftsRoot] {
            let d = base.appendingPathComponent(skill.slug)
            if fm.fileExists(atPath: d.path) { try? fm.removeItem(at: d) }
        }
    }

    /// 在停用区与根目录之间移动 skill 目录。目标已有同名目录时不动(不覆盖别的技能)。
    private static func moveSkill(slug: String, toRoot: Bool) {
        let fm = FileManager.default
        let src = (toRoot ? draftsRoot : root).appendingPathComponent(slug)
        let dst = (toRoot ? root : draftsRoot).appendingPathComponent(slug)
        guard fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) else { return }
        try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.moveItem(at: src, to: dst)
    }

    private static func updateMeta(dir: URL, origin: SkillOrigin, _ change: (inout [String: Any]) -> Void) {
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        let metaURL = dir.appendingPathComponent("meta.json")
        var meta = readMetaDict(metaURL.path)
        // 必须写 origin:停用一个**导入**技能会在这里首次创建 meta.json,而扫描侧的回退判据
        // 是「有 meta.json 但无 origin ⇒ 旧 playbook」,不写就会把它错分到 Computer Playbook。
        if meta["origin"] == nil { meta["origin"] = origin.rawValue }
        change(&meta)
        if let data = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted]) {
            try? data.write(to: metaURL)
        }
    }

    /// 2026-10-28 起草稿直接放根目录被加载。把留在 `.drafts/` 的 WAI 草稿(evolve 蒸馏 / Playbook)
    /// 挪回根目录;第三方技能在那里就是被停用的,标了 disabled 的也是,都不动;根目录已有同名的跳过。
    /// 启动时调一次,幂等。与 Python `skill_store.migrate_drafts` 同一规则。返回挪过去的 slug。
    @discardableResult
    static func migrateDrafts() -> [String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: draftsRoot, includingPropertiesForKeys: nil)
        else { return [] }
        var moved: [String] = []
        for d in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let slug = d.lastPathComponent
            guard !slug.hasPrefix("."), !fm.fileExists(atPath: root.appendingPathComponent(slug).path)
            else { continue }
            let meta = readMetaDict(d.appendingPathComponent("meta.json").path)
            let origin = (meta["origin"] as? String).flatMap(SkillOrigin.init(rawValue:))
                ?? frontmatterOrigin(d.appendingPathComponent("SKILL.md").path)
            guard origin == .evolve || origin == .playbook, (meta["disabled"] as? Bool) != true else { continue }
            moveSkill(slug: slug, toRoot: true)
            moved.append(slug)
        }
        return moved
    }


    // MARK: - Migration

    /// 把早期的**扁平** `~/.wai/evolve/skills/<slug>.md`(无 frontmatter,wai loader 扫不到)一次性
    /// 迁成标准 `.drafts/<slug>/SKILL.md` + meta.json(status=skeleton,需重审);顺手清掉退役的
    /// `TRUSTED.md` 与旧的 `adopted.json`。幂等:没有扁平文件就 no-op。
    private static func migrateLegacyFlat() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for f in entries where f.pathExtension == "md" {
            let slug = f.deletingPathExtension().lastPathComponent
            if slug == "TRUSTED" { try? fm.removeItem(at: f); continue }  // 退役的注入旁路文件
            let raw = (try? String(contentsOf: f, encoding: .utf8)) ?? ""
            let bodyOnly = raw.replacingOccurrences(
                of: #"^\s*<!--.*?-->\s*"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let dst = draftsRoot.appendingPathComponent(slug, isDirectory: true)
            try? fm.createDirectory(at: dst, withIntermediateDirectories: true)
            let fmText = "---\nname: \(slug)\ndescription: \"\(slug)\"\nmetadata:\n  short-description: \"\(slug)\"\n---\n\n"
            try? (fmText + bodyOnly + "\n").write(
                to: dst.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
            let meta: [String: Any] = [
                "slug": slug, "title": slug, "goal": "", "status": "skeleton",
                "confidence": "low", "version": 1, "source": "legacy",
                "ts": "", "needs_refine": true,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted]) {
                try? data.write(to: dst.appendingPathComponent("meta.json"))
            }
            try? fm.removeItem(at: f)
        }
        // 退役的二元采纳记录(新格式用 meta.json status)。
        try? fm.removeItem(at: root.appendingPathComponent("adopted.json"))
    }
}
