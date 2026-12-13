import Foundation

/// 岛内「/」指令面板中的一条**内置指令**（区别于 skill）。
///
/// 设计取舍：内核(wai)的 slash 命令是 TUI 终端层的概念，不经过岛走的
/// app-server / exec 通道，岛拿不到也用不到那套命令。所以这里**自建**一份岛专属、
/// 且每条都能忠实执行的指令表。三种落地方式：
///   - `native`    提交完整 slash 后触发岛的原生动作（开设置某分区 / 新建会话 / 切换计划模式）。
///   - `directive` 提交完整 slash 后改写为一句中文指令并发送给模型（机制保留，当前注册表未用）。
///   - `control`   经 AppServerBridge 调 wai app-server 的控制面 RPC（/compact /fork /rename
///                 /goal /memories），结果以系统提示落进对话区——真正的会话/线程操作。
/// /plan（计划模式）走 `native(.planToggle)`：仅置 bridge 标志，由其在每轮 turn/start 带上 plan
/// 协作模式；岛上以模式指示器（计划胶囊 + 占位提示）反映状态。
struct SlashCommandSpec: Identifiable, Equatable {
    enum Kind: Equatable {
        case native(NativeAction)    // 完整提交后执行的本地动作
        case directive(String)       // 完整提交后改写并发送给模型
        case control(ControlAction)  // app-server 控制面 RPC（compact/fork/rename/…）
    }

    /// 岛能忠实完成的原生动作集合。
    enum NativeAction: Equatable {
        case newConversation                 // 清空对话 + 重置线程
        case openSettings(SettingsSection?)  // 打开设置（可指定直达分区；nil = 保持上次分区）
        case planToggle                      // 开/关计划模式（本地标志，下一轮 turn/start 生效）
        case resumeSession                   // 岛内弹出会话选择器，选一个 thread/resume（不跳设置）
        case startTeach                      // L2「教我做」：本地起演示录制 + 弹前台录制胶囊（不发模型）
    }

    /// 控制面操作：经 AppServerBridge 调 wai app-server 现成方法。
    /// `takesArgument` 为真的（rename/goal/sideChat）补全后会保留 `/cmd `，由用户补参后提交；
    /// 其余无参命令提交完整 slash 后执行。
    enum ControlAction: Equatable {
        case compact          // thread/compact/start
        case fork             // thread/fork（+ 切到副本线程）
        case memoriesToggle   // thread/memoryMode/set（开/关记忆生成）
        case rename           // thread/name/set —— 需参数：新名称
        case goal             // thread/goal/get（无参=查看）/ set（带参=设定）
        case sideChat         // 本地：开一条侧聊（可带话题名）
        case research         // 本地：启动独立科研工作区（需参数：科研方向）

        /// 是否需要一个文本参数（决定选中后是预填等待、还是立即执行）。
        var takesArgument: Bool { self == .rename || self == .goal || self == .sideChat || self == .research }
    }

    let name: String        // 不含 "/"，如 "side"
    let title: String       // 中文标题
    let subtitle: String    // 一句话说明
    let icon: String        // SF Symbol
    let kind: Kind
    /// 仅在灵动岛「/」候选面板展示；非岛侧已有独立入口，不重复列出。
    let islandOnly: Bool

    init(name: String, title: String, subtitle: String, icon: String, kind: Kind, islandOnly: Bool = false) {
        self.name = name
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.kind = kind
        self.islandOnly = islandOnly
    }

    var id: String { name }
    /// 面板里展示的命令字样，如 "/side"。
    var display: String { "/" + name }
}

extension SlashCommandSpec {
    /// 内置指令全表（呈现顺序 = 数组顺序，最常用在前）。
    /// 注释标注其对应的内核语义，便于和 wai/tui 的 SlashCommand 对齐。
    static let all: [SlashCommandSpec] = [
        // —— 会话控制 ——
        .init(name: "side",  title: "开侧聊", subtitle: "/side 话题 —— 分一条独立线程，共享记忆，不占主会话",
              icon: "arrow.turn.down.right", kind: .control(.sideChat)),
        .init(name: "new",   title: "新建侧聊", subtitle: "另起一条侧聊；主会话永不清空",
              icon: "square.and.pencil", kind: .native(.newConversation), islandOnly: true), // 内核 /new
        .init(name: "resume", title: "恢复会话", subtitle: "在岛内选择一段历史会话继续",
              icon: "clock.arrow.circlepath", kind: .native(.resumeSession), islandOnly: true), // 内核 /resume
        .init(name: "fork", title: "复刻会话", subtitle: "复刻当前会话，在副本上继续",
              icon: "arrow.triangle.branch", kind: .control(.fork)),                        // 内核 /fork
        .init(name: "rename", title: "重命名会话", subtitle: "/rename 新名称",
              icon: "pencil.line", kind: .control(.rename), islandOnly: true),              // 内核 /rename
        .init(name: "compact", title: "压缩上下文", subtitle: "汇总历史，防止逼近上下文上限",
              icon: "arrow.down.right.and.arrow.up.left", kind: .control(.compact)),        // 内核 /compact

        // —— 配置入口（直达设置分区 / 开关） ——
        .init(name: "skills", title: "技能管理", subtitle: "管理导入的传统 Skill",
              icon: "wand.and.stars", kind: .native(.openSettings(.extensions))),           // 内核 /skills
        .init(name: "memories", title: "记忆开关", subtitle: "开启 / 关闭本会话的记忆生成",
              icon: "brain", kind: .control(.memoriesToggle)),                              // 内核 /memories

        // —— 任务 / 模式 ——
        .init(name: "goal", title: "长任务目标", subtitle: "只输 /goal 查看目标，后面跟上目标就设定",
              icon: "target", kind: .control(.goal)),                                       // 内核 /goal
        .init(name: "plan", title: "计划模式", subtitle: "开/关：先规划、必要时征询，不直接动手",
              icon: "list.bullet.clipboard", kind: .native(.planToggle)),                   // 内核 /plan
        .init(name: "teach", title: "教我做（演示录制）", subtitle: "/teach 或 /teach 目标 —— 你亲手演示一遍，WAI 生成 Computer Playbook",
              icon: "eye", kind: .native(.startTeach)),                                      // L2 演示录制：客观触发
        .init(name: "research", title: "自主科研", subtitle: "/research 或 /research 方向 —— 启动独立科研工作区，可直接讨论方向或自动推进全流程",
              icon: "flask", kind: .control(.research)),
    ]
}

/// 面板里的一条候选：内置指令、传统 Skill 或 Teach 产出的 Computer Playbook。
enum SlashItem: Identifiable, Equatable {
    enum Section: Equatable {
        case command
        case skill
        case computerPlaybook

        var title: String {
            switch self {
            case .command: return "指令"
            case .skill: return "技能"
            case .computerPlaybook: return "Playbook"
            }
        }
    }

    case command(SlashCommandSpec)
    case skill(LearnedSkill)
    case computerPlaybook(LearnedSkill)

    var id: String {
        switch self {
        case .command(let c): return "cmd:" + c.id
        case .skill(let s):   return "skill:" + s.id
        case .computerPlaybook(let p): return "playbook:" + p.id
        }
    }

    var section: Section {
        switch self {
        case .command: return .command
        case .skill: return .skill
        case .computerPlaybook: return .computerPlaybook
        }
    }
}

/// 「/」指令面板的纯逻辑：触发判定 + 过滤。与 UI/状态解耦，便于单测与复用。
enum SlashMenu {
    /// 触发判定：看**末尾正在敲的那个"词"**（最后一个空白/换行之后到结尾）。它以 "/" 开头
    /// ——即 "/" 在行首**或紧跟空格**、且其后无空白——才算在敲指令，返回 "/" 之后的查询串。
    /// 这样不止空输入，"前面有文字 + 空格 + /xxx" 也能触发（补全当前这个词）。
    /// 例：`"/"`→`""`、`"/mod"`→`"mod"`、`"帮我 /mod"`→`"mod"`、`"/model x"`/`"a/b"`→nil。
    static func query(in text: String) -> String? {
        let token = activeToken(in: text)
        guard token.first == "/" else { return nil }
        return String(token.dropFirst())
    }

    /// 末尾正在敲的"词" = 最后一个空白/换行之后到结尾；整串无空白时即全串。
    private static func activeToken(in text: String) -> Substring {
        if let ws = text.lastIndex(where: { $0.isWhitespace || $0.isNewline }) {
            return text[text.index(after: ws)...]
        }
        return text[...]
    }

    /// "/" 之前需保留的前缀（含其前的空白）。选中后做**行内替换**：只换掉末尾这个 /token，
    /// 前面已输入的内容原样保留。`"帮我 /front"` → `"帮我 "`；`"/front"` → `""`。
    static func prefixBeforeSlash(in text: String) -> String {
        guard let ws = text.lastIndex(where: { $0.isWhitespace || $0.isNewline }) else { return "" }
        return String(text[...ws])
    }

    /// 生成候选项写回输入框后的纯文本，只替换末尾正在输入的 slash token，不执行任何动作。
    static func completedText(for item: SlashItem, in text: String) -> String {
        let prefix = prefixBeforeSlash(in: text)
        switch item {
        case .command(let spec):
            if case .control(let action) = spec.kind, action.takesArgument {
                return prefix + spec.display + " "
            }
            return prefix + spec.display
        case .skill(let skill):
            return prefix + skill.slug + " "
        case .computerPlaybook(let playbook):
            return prefix + playbook.slug + " "
        }
    }

    /// 解析用户明确提交的无参数内置指令；含前置文本、参数或未知命令时均不匹配。
    static func exactCommand(in text: String) -> SlashCommandSpec? {
        let command = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard command.first == "/", !command.dropFirst().contains(where: { $0.isWhitespace }) else {
            return nil
        }
        return SlashCommandSpec.all.first(where: { $0.display == command })
    }

    /// 把整段输入解析成「控制面指令 + 参数」——供 `submit()` 拦截，使 `/rename 名称`、
    /// `/goal 目标`（以及补了空格的无参控制命令）在回车时执行 RPC，而非作为消息发给模型。
    /// 仅匹配 `.control` 指令；其余（普通文本 / 原生 / directive）返回 nil 走正常发送。
    static func controlInvocation(in text: String) -> (SlashCommandSpec.ControlAction, String)? {
        guard text.first == "/" else { return nil }
        let body = text.dropFirst()
        let parts = body.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        let name = String(parts.first ?? "")
        let arg = parts.count > 1 ? String(parts[1]) : ""
        guard let spec = SlashCommandSpec.all.first(where: { $0.name == name }),
              case .control(let action) = spec.kind else { return nil }
        return (action, arg)
    }

    /// `/teach` 演示录制的解析（供 `submit()` 拦截）：整段以 `/teach` 开头（其后为空，或空格 +
    /// 目标描述）时，返回目标串（可为空字符串），让岛本地直接起录、**不发模型**。否则返回 nil。
    /// 例：`"/teach"`→`""`、`"/teach 在世界时钟添加城市"`→`"在世界时钟添加城市"`、`"教我做X"`→nil。
    static func teachInvocation(in text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t == "/teach" || t.hasPrefix("/teach ") else { return nil }
        return String(t.dropFirst("/teach".count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 解析 `/research` 提交，返回裁剪后的科研方向（无参数时返回空串）。
    static func researchInvocation(in text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t == "/research" || t.hasPrefix("/research ") else { return nil }
        return String(t.dropFirst("/research".count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 顺序固定为指令 → 传统 Skill → Computer Playbook；按 name/title 或 slug/title
    /// 做大小写无关子串匹配。`includeIslandOnly` 为 false 时隐藏仅岛侧展示的指令。
    static func items(query: String, skills: [LearnedSkill], includeIslandOnly: Bool = true) -> [SlashItem] {
        let q = query.lowercased()
        let matchesCmd = { (c: SlashCommandSpec) in
            (includeIslandOnly || !c.islandOnly)
                && (q.isEmpty || c.name.lowercased().contains(q) || c.title.lowercased().contains(q))
        }
        let matchesSkill = { (s: LearnedSkill) in
            q.isEmpty || s.slug.lowercased().contains(q) || s.title.lowercased().contains(q)
        }
        let matched = skills.filter(matchesSkill)
        // evolve 蒸出的是 prose skill,与第三方装的同列;只有 Teach 录制的才是 playbook。
        let traditionalSkills = matched.filter { $0.origin != .playbook }.map(SlashItem.skill)
        let playbooks = matched.filter { $0.origin == .playbook }.map(SlashItem.computerPlaybook)
        return SlashCommandSpec.all.filter(matchesCmd).map(SlashItem.command)
             + traditionalSkills
             + playbooks
    }
}
