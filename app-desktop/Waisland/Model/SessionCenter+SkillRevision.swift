import Foundation

/// 技能用过之后在同一会话里当场修订(取代原先的后台快速路径与「发现更优路径」确认卡)。
/// 笔记见 .agents/notes/implemented/architecture/2026-10-28-skill-revision-in-session.md。
///
/// 内核在技能被点名注入或被读取(shell 命中)时往 `~/.wai/evolve/skills/runs.jsonl` 记
/// `{slug, thread, turn}`。一轮正常结束后,岛查这一轮用过哪些 **WAI 自己沉淀的**技能
/// (会话蒸馏或 Computer Playbook,草稿和已采纳都算;第三方与系统技能不算),有就在同一线程
/// 跑一轮静默修订:同一个助手刚走完这条路,对照着决定改不改,改就调 `skill_revise`,不改就直接结束。
/// 触发条件:这一轮不是岛自己的静默轮、没报错、用户没有排队的消息(有就先发用户的,下一轮再看)。
@MainActor
extension SessionCenter {

    /// 内核记录技能使用的文件。
    nonisolated static var skillRunsURL: URL { AppPaths.skillsRoot.appendingPathComponent("runs.jsonl") }

    /// 只读文件尾这么多字节:runs.jsonl 只追加,本轮的行一定在末尾。
    nonisolated static let skillRunsTailBytes = 64 * 1024

    /// 这一轮用过的 WAI 技能(去重,按出现顺序)。
    nonisolated static func usedWaiSkills(thread: String?, turn: String?,
                                         runsURL: URL = skillRunsURL) -> [String] {
        guard let thread, let turn, !thread.isEmpty, !turn.isEmpty,
              let handle = try? FileHandle(forReadingFrom: runsURL) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(skillRunsTailBytes) ? size - UInt64(skillRunsTailBytes) : 0
        try? handle.seek(toOffset: start)
        let data = handle.readDataToEndOfFile()
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        if start > 0, !lines.isEmpty { lines.removeFirst() }   // 截在半行上的第一行丢掉
        var out: [String] = []
        for line in lines {
            guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  o["thread"] as? String == thread, o["turn"] as? String == turn,
                  let slug = o["slug"] as? String, !out.contains(slug),
                  SkillStore.isWaiSkill(slug) else { continue }
            out.append(slug)
        }
        return out
    }

    /// 过滤需要当场修订的技能：本轮有失败步骤时全审；顺利跑完仅审草稿期技能，避免成熟技能每轮空检。
    nonisolated static func skillsNeedingRevision(
        _ slugs: [String],
        hadFailedStep: Bool,
        isDraft: (String) -> Bool = SkillStore.isWaiDraft
    ) -> [String] {
        hadFailedStep ? slugs : slugs.filter(isDraft)
    }

    /// 在同一会话里跑一轮静默修订。
    func runSkillRevision(_ chat: ChatSession, slugs: [String]) {
        guard !slugs.isEmpty, chat.isIdle, !chat.isReconfiguring, chat.queuedInputs.isEmpty else { return }
        runAgentTurn(on: chat, userBubble: "修订刚用过的技能", agentInput: [.text(Self.skillRevisionNotice(slugs))],
                     islandNotice: true)
    }

    static func skillRevisionNotice(_ slugs: [String]) -> String {
        let list = slugs.map { "「\($0)」(~/.wai/evolve/skills/\($0)/SKILL.md)" }.joined(separator: "、")
        return """
            <island_notice kind="skill_revise" skills="\(slugs.joined(separator: ","))" body="hidden">
            你刚才这一轮用到了 WAI 自己沉淀的技能:\(list)。这是岛发起的修订检查,不是用户发言。\
            对照你这一轮实际走通的路径,看这份技能要不要改:
            - 任务还没做完(还在等用户补充、确认或下一步)→ 直接结束这一轮,等做完那一轮再看。
            - 步骤有错、缺了关键一步、你实际走了一条明显更短更稳的路,或者踩到了技能里没写的死路 → \
            先读一遍现在的 SKILL.md,再用 skill_revise 写回修订后的完整正文(## 步骤、## 验证、\
            ## 已确认的死路 三段齐全,不含 frontmatter),reason 写一句改了什么。
            - 照着走顺了、没有可改的 → 直接结束这一轮。
            只写下次还用得上的东西,别把这次的临时值(PID、临时路径、这次的具体内容)写进去。改完直接结束,这一轮的正文用户看不到。
            </island_notice>
            """
    }
}
