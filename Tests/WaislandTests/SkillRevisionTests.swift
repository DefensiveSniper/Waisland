import XCTest
@testable import Waisland

/// 技能用过之后的会话内修订、草稿可加载与停用区的回归。技能根目录指到临时目录。
@MainActor
final class SkillRevisionTests: XCTestCase {

    /// 第一次回一轮普通回答(带内核 turn id),之后只写正文不调 tell_user;记下收到的每条输入。
    private final class ScriptedBridge: AgentBridge, @unchecked Sendable {
        var inputs: [String] = []
        func steer(inputItems: [AgentInputItem]) async throws {}
        func reply(to message: String) -> AsyncStream<AgentEvent> {
            inputs.append(message)
            let first = inputs.count == 1
            return AsyncStream { c in
                if first {
                    c.yield(.turnStarted(threadID: "t-1", turnID: "turn-1"))
                    c.yield(.token("做好了"))
                } else {
                    c.yield(.token("照着走顺了,不用改。"))
                }
                c.yield(.done)
                c.finish()
            }
        }
    }

    private var root: URL!

    override func setUp() {
        super.setUp()
        UserDefaults.standard.set(false, forKey: SettingsKeys.soundEnabled)
        UserDefaults.standard.set(false, forKey: SettingsKeys.notifEnabled)
        KeychainStore.bypass = true
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("skills-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        setenv("WAI_SKILLS_ROOT", root.path, 1)
    }

    override func tearDown() {
        unsetenv("WAI_SKILLS_ROOT")
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func makeSkill(_ slug: String, origin: String?, in dir: URL? = nil, meta extra: [String: Any] = [:]) {
        let d = (dir ?? root).appendingPathComponent(slug)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try? "---\nname: \(slug)\ndescription: x\n---\n\n## 步骤\n\n1. a\n\n## 验证\n\nok\n"
            .write(to: d.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        guard let origin else { return }
        var meta: [String: Any] = ["slug": slug, "origin": origin, "status": "draft"]
        meta.merge(extra) { _, new in new }
        let data = try? JSONSerialization.data(withJSONObject: meta)
        try? data?.write(to: d.appendingPathComponent("meta.json"))
    }

    private func writeRuns(_ rows: [[String: String]]) {
        let text = rows.compactMap { try? JSONSerialization.data(withJSONObject: $0) }
            .map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n") + "\n"
        try? text.write(to: root.appendingPathComponent("runs.jsonl"), atomically: true, encoding: .utf8)
    }

    func testOnlyWaiSkillsUsedInThisTurnAreRevised() {
        makeSkill("wai-a", origin: "wai-evolve")
        makeSkill("playbook-b", origin: "wai-playbook")
        makeSkill("lark-mail", origin: nil)   // 第三方安装,没有 meta
        writeRuns([
            ["slug": "wai-a", "thread": "t-1", "turn": "turn-1", "type": "implicit"],
            ["slug": "lark-mail", "thread": "t-1", "turn": "turn-1", "type": "implicit"],
            ["slug": "wai-a", "thread": "t-1", "turn": "turn-1", "type": "injected"],
            ["slug": "playbook-b", "thread": "t-1", "turn": "turn-0", "type": "implicit"],
            ["slug": "playbook-b", "thread": "t-2", "turn": "turn-1", "type": "implicit"],
        ])
        XCTAssertEqual(SessionCenter.usedWaiSkills(thread: "t-1", turn: "turn-1"), ["wai-a"])
        XCTAssertEqual(SessionCenter.usedWaiSkills(thread: nil, turn: "turn-1"), [])
    }

    /// 用过 WAI 技能的一轮正常结束 → 同一会话里接着跑一轮静默修订,正文不上屏、不留气泡。
    func testRevisionTurnFollowsASkillUsingTurn() async {
        makeSkill("wai-a", origin: "wai-evolve")
        writeRuns([["slug": "wai-a", "thread": "t-1", "turn": "turn-1", "type": "implicit"]])
        let bridge = ScriptedBridge()
        let vm = IslandViewModel()
        let chat = ChatSession(agent: bridge, permissionMode: .auto)
        chat.dormantThreadID = "t-1"
        vm.chatSessions.append(chat)
        vm.center.runAgentTurn(on: chat, userBubble: "帮我做", agentInput: [.text("帮我做")])
        for _ in 0..<150 where bridge.inputs.count < 2 || chat.isBusy {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(bridge.inputs.count, 2)
        XCTAssertTrue(bridge.inputs.last?.contains(#"kind="skill_revise""#) ?? false)
        XCTAssertTrue(bridge.inputs.last?.contains("wai-a") ?? false)
        XCTAssertEqual(chat.messages.map(\.text), ["帮我做", "做好了"], "修订轮没调 tell_user,不留气泡")
    }

    func testAdoptedSkillSkipsRevisionUnlessStepFailed() {
        makeSkill("draft-s", origin: "wai-evolve", meta: ["status": "draft"])
        makeSkill("adopted-s", origin: "wai-evolve", meta: ["status": "adopted"])
        makeSkill("verified-s", origin: "wai-playbook", meta: ["status": "verified"])
        XCTAssertTrue(SkillStore.isWaiDraft("draft-s"))
        XCTAssertFalse(SkillStore.isWaiDraft("adopted-s"))
        XCTAssertFalse(SkillStore.isWaiDraft("verified-s"))

        let all = ["draft-s", "adopted-s", "verified-s"]
        XCTAssertEqual(
            SessionCenter.skillsNeedingRevision(all, hadFailedStep: false),
            ["draft-s"],
            "无失败步骤时仅修订草稿期技能"
        )
        XCTAssertEqual(
            SessionCenter.skillsNeedingRevision(all, hadFailedStep: true),
            all,
            "有失败步骤时全部用到的 WAI 技能都触发修订"
        )
    }

    func testDraftsMigrateExceptDisabledAndThirdParty() {
        let drafts = root.appendingPathComponent(".drafts")
        makeSkill("evo-draft", origin: "wai-evolve", in: drafts)
        makeSkill("off", origin: "wai-evolve", in: drafts, meta: ["disabled": true])
        makeSkill("third", origin: nil, in: drafts)
        XCTAssertEqual(SkillStore.migrateDrafts(), ["evo-draft"])
        XCTAssertTrue(SkillStore.usable().contains { $0.slug == "evo-draft" }, "迁过来的草稿被加载")
        XCTAssertFalse(SkillStore.usable().contains { $0.slug == "off" })
    }

    func testDisableAndEnableMoveBetweenRootAndDisabledArea() {
        makeSkill("evo", origin: "wai-evolve")
        let skill = SkillStore.load().first { $0.slug == "evo" }!
        XCTAssertTrue(skill.active)
        SkillStore.disable(skill)
        let off = SkillStore.load().first { $0.slug == "evo" }!
        XCTAssertFalse(off.active)
        XCTAssertEqual(SkillStore.migrateDrafts(), [], "停用的不会被启动迁移挪回去")
        SkillStore.enable(off)
        XCTAssertTrue(SkillStore.load().first { $0.slug == "evo" }!.active)
    }
}
