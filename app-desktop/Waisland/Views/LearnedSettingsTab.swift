import SwiftUI
import AppKit

// MARK: - 设置 ▸ 学到的关于我
// 从 SettingsView.swift 拆出(代码审查 2026-06-12:控制单文件行数 < 1000,CLAUDE.md 规则1)。
// Computer Playbook 已迁至 Computer Use；本页只管理自进化与长期记忆数据。

/// WAI 从使用中学到的东西:「关于你」画像、从会话蒸馏的技能、连招与常用实体,
/// 以及控制这套学习的开关。数据都在本地 ~/.wai/evolve 与 ~/.wai/evolve/skills;
/// 删除即时生效,之后只有被管线再次学到才会回来。
struct LearnedSettingsTab: View {
    @AppStorage(SettingsKeys.evolveEnabled) private var enabled = true
    @AppStorage(SettingsKeys.evolveAutomationEnabled) private var automation = false
    @AppStorage(SettingsKeys.memoriesSensorEnabled) private var sensor = true
    @ObservedObject private var embed = EmbeddingService.shared
    @State private var profile: [EvolveProfileFact] = []
    @State private var routines: [EvolveStore.EvolveRoutine] = []
    @State private var entities: [EvolveStore.EvolveEntity] = []
    @State private var evolvedSkills: [LearnedSkill] = []
    /// 本页所有弹窗的唯一出口(见 body 末尾 .sheet 的说明)。
    @State private var sheet: LearnedSheet?

    enum LearnedSheet: Identifiable {
        case memoryGraph
        case daily(DailyEntry)
        case skill(LearnedSkill)
        case wikiConflict(String)
        case wikiHeld(String)

        var id: String {
            switch self {
            case .memoryGraph:      return "graph"
            case .daily(let d):     return "daily:\(d.id)"
            case .skill(let s):     return "skill:\(s.id)"
            case .wikiConflict(let id): return "wiki:\(id)"
            case .wikiHeld(let id): return "wikiHeld:\(id)"
            }
        }
    }
    @State private var status = EvolveStatus()
    @State private var skysightPreview = ""
    @State private var dailies: [DailyEntry] = []
    /// 正在「重试叙事」的日子,以及上一次重试没写成的原因(按日期)。
    @State private var redoing: Set<String> = []
    @State private var redoNotes: [String: String] = [:]
    @State private var refreshGeneration = 0
    /// 第一次读盘回来之前:「关于你」用骨架占位,不先说一句「还没有沉淀」
    @State private var loaded = false

    var body: some View {
        Form {
            // 开关置顶:进这页多数是来改行为的,统计与数据列表是查看用的,顺序按「先控制后观察」。
            // 小字说明移到各自开关标题正下方(原先整段挤在 Section footer 里,与通用设置页统一,复用 SettingLabel)。
            Section {
                Toggle(isOn: $enabled) {
                    SettingLabel(
                        title: "启用自进化",
                        caption: "关掉后不再后台学习，也不再把「关于你」带进对话。下次启动生效。"
                    )
                }
                .onChange(of: enabled) { _, on in
                    EvolveAutomationScheduler.shared.setMasterEnabled(on)
                    if !on { automation = false }
                }
                Toggle(isOn: $sensor) {
                    SettingLabel(
                        title: "记忆传感器(memories)",
                        caption: "每次会话结束把对话整理成记忆。下次启动生效。"
                    )
                }
                .disabled(!enabled)
                Toggle("每 6 小时后台固结", isOn: $automation)
                .disabled(!enabled)
                .onChange(of: automation) { _, on in
                    EvolveAutomationScheduler.shared.setEnabled(on)
                }
                LabeledContent {
                    Text(embed.runState.label)
                        .font(.system(size: 11.5))
                        .foregroundStyle(embed.runState == .online || embed.runState == .onlineExternal
                                         || embed.runState == .onlineRemote
                                         ? .green : .secondary)
                } label: {
                    SettingLabel(
                        title: "个人向量库(embedding)",
                        caption: "在「模型」页的 Embedding 里启停。"
                    )
                }
            } header: {
                Text("开关")
            }
            .listRowBackground(Color.settingsCard)

            // 概览计数全部取自本页实时读盘的 @State(与下方各列表同一份数据),不再读
            // status.json 快照 —— 快照只在完整 pipeline 跑完时更新,而 remember 工具直接写
            // profile.jsonl、面板删除只跑 --render-only,两者都不会刷新它,数字会与列表对不上。
            Section {
                LabeledContent("学习自", value: "\(status.episodes) 次任务(其中摸索成功 \(status.struggles) 次)")
                LabeledContent("关于你", value: "\(profile.count) 条事实")
                if !status.lastRun.isEmpty {
                    LabeledContent("上次固结", value: Self.prettyTime(status.lastRun))
                }
                // 图谱入口收在概览末位:它渲染的就是上面「关于你」那一份 profile,纯只读。
                Button {
                    sheet = .memoryGraph
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle().fill(Color.orange.opacity(0.12))
                            Image(systemName: "point.3.connected.trianglepath.dotted")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.orange)
                        }
                        .frame(width: 34, height: 34)

                        Text("查看记忆图谱")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)

                        Spacer()

                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } header: {
                Text("概览")
            } footer: {
                HStack {
                    Text("数据只存在本机。")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("打开数据目录") {
                        NSWorkspace.shared.open(EvolveStore.root)
                    }
                }
            }
            .listRowBackground(Color.settingsCard)

            // Skysight 采集配置(被动活动记忆/传感器/后台摘要模型)已独立成
            // 设置 ▸ SkySight 分区(v3.1);本页只保留**消费侧**——画像、每日回顾与最近活动预览。

            // 「关于你」区:evolve 大脑跨会话固结的用户画像,
            // 与注入同源(render.py 读 profile.jsonl),删除即从下次注入消失。
            Section {
                if !loaded {
                    SkeletonRows(count: 4, rowHeight: 36, horizontalPadding: 0)
                } else if profile.isEmpty {
                    Text("还没有沉淀「关于你」——正常使用 WAI,跨会话稳定出现的偏好/身份/常用项会自动固结到这里。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                PagedList(data: profile, perPage: 5) { fact in
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(Self.categoryLabel(fact.category))
                                    .font(.system(size: 9.5, weight: .medium))
                                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                                    .background(Capsule().fill(.white.opacity(0.08)))
                                    .foregroundStyle(.secondary)
                                Text(fact.value)
                                    .font(.system(size: 12.5)).lineLimit(2)
                            }
                            Text("置信 \(Int((fact.confidence * 100).rounded()))%"
                                 + (fact.source == "remember" ? "，是你主动让我记住的" : ""))
                                .font(.system(size: 10.5)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("删除") { EvolveStore.deleteFact(fact) { refresh() } }
                            .buttonStyle(.plain).font(.system(size: 11))
                            .foregroundStyle(.red.opacity(0.85))
                    }
                }
            } header: {
                Text("关于你 — WAI 跨会话了解到的")
            } footer: {
                dataDirFooter("高置信会注入每次会话", EvolveStore.root)
            }
            .listRowBackground(Color.settingsCard)

            // 知识库区:记「事」(项目决策、资料、结论),与上面的「关于你」并列;
            // 数据在 ~/.wai/evolve/wiki,队列语义全在 tools/wiki/wk_run.py。
            KnowledgeSettingsSection(onOpenConflict: { sheet = .wikiConflict($0) },
                                     onOpenHeld: { sheet = .wikiHeld($0) })

            if !evolvedSkills.isEmpty {
                Section {
                    PagedList(data: evolvedSkills, perPage: 5) { s in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(s.slug).font(.system(size: 12.5)).lineLimit(1)
                                Text(s.subtitle).font(.system(size: 11))
                                    .foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Text(!s.active ? "已停用" : (s.status == "verified" ? "已验证" : (s.adopted ? "已采纳" : "草稿")))
                                .font(.system(size: 10.5))
                                .foregroundStyle(s.active && s.adopted ? .green : .secondary)
                            Button("查看") { sheet = .skill(s) }
                                .buttonStyle(.plain).font(.system(size: 11))
                                .foregroundStyle(.blue.opacity(0.9))
                            if s.active && !s.adopted {
                                Button("采纳") { SkillStore.adopt(s); refresh() }
                                    .buttonStyle(.plain).font(.system(size: 11))
                            }
                            Button(s.active ? "停用" : "启用") {
                                s.active ? SkillStore.disable(s) : SkillStore.enable(s)
                                refresh()
                            }
                            .buttonStyle(.plain).font(.system(size: 11))
                            Button("删除") { SkillStore.delete(s); refresh() }
                                .buttonStyle(.plain).font(.system(size: 11))
                                .foregroundStyle(.red.opacity(0.85))
                        }
                    }
                } header: {
                    Text("技能 — 从历史会话蒸馏")
                } footer: {
                    dataDirFooter("草稿立即生效，每次用过后按实际走通的做法修订，旧版留在 .history 里。", SkillStore.root)
                }
                .listRowBackground(Color.settingsCard)
            }

            if !routines.isEmpty {
                Section {
                    PagedList(data: routines, perPage: 5) { r in
                        HStack {
                            Text("「\(r.a)」之后常接「\(r.b)」")
                                .font(.system(size: 12.5)).lineLimit(1)
                            Text("(\(r.n) 次)")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                            Spacer()
                            Button("删除") { EvolveStore.deleteRoutine(r); refresh() }
                                .buttonStyle(.plain).font(.system(size: 11))
                                .foregroundStyle(.red.opacity(0.85))
                        }
                    }
                } header: {
                    Text("连招 — 观察到的使用习惯")
                } footer: {
                    dataDirFooter("", EvolveStore.root)
                }
                .listRowBackground(Color.settingsCard)
            }

            if !entities.isEmpty {
                Section {
                    PagedList(data: entities, perPage: 6) { e in
                        HStack {
                            Image(systemName: e.type == "path" ? "folder" : "app.badge")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                            Text(e.name)
                                .font(.system(size: 11.5, design: e.type == "path" ? .monospaced : .default))
                                .lineLimit(1).truncationMode(.middle)
                            Text("(\(e.n) 次)")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                            Spacer()
                            Button("删除") { EvolveStore.deleteEntity(e); refresh() }
                                .buttonStyle(.plain).font(.system(size: 11))
                                .foregroundStyle(.red.opacity(0.85))
                        }
                    }
                } header: {
                    Text("实体 — 你的常用路径与 App")
                } footer: {
                    dataDirFooter("只存名称和路径，不读内容。", EvolveStore.root)
                }
                .listRowBackground(Color.settingsCard)
            }

            // E5 每日回顾:daily.py 产出的 <date>.md,按日期倒序;可查看,叙事缺失的日子可重试
            // (成品在磁盘 ~/.wai/evolve/skysight/daily/,用户可自行改)。
            if !dailies.isEmpty {
                Section {
                    PagedList(data: dailies, perPage: 10) { day in
                        HStack {
                            Image(systemName: "calendar")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                            Text(day.id).font(.system(size: 12.5, design: .monospaced))
                            if day.timelineOnly {
                                Text("仅时间轴")
                                    .font(.system(size: 9.5, weight: .medium))
                                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                                    .background(Capsule().fill(.white.opacity(0.08)))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let note = redoNotes[day.id] {
                                Text(note)
                                    .font(.system(size: 10.5)).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.tail)
                                    .waiTooltip(note)
                            }
                            if redoing.contains(day.id) {
                                ProgressView().controlSize(.mini)
                                Text("重写中").font(.system(size: 11)).foregroundStyle(.secondary)
                            } else if day.canRedo {
                                Button("重试叙事") { redo(day) }
                                    .buttonStyle(.plain).font(.system(size: 11))
                                    .foregroundStyle(.blue.opacity(0.9))
                            }
                            Button("查看") { sheet = .daily(day) }
                                .buttonStyle(.plain).font(.system(size: 11))
                                .foregroundStyle(.blue.opacity(0.9))
                        }
                    }
                } header: {
                    Text("每日回顾 — 一天的时间轴与叙事")
                } footer: {
                    dataDirFooter("由被动活动记忆跨天自动生成(需开启 SkySight);保留一年。"
                                  + "叙事没写成的日子，两周内可以点「重试叙事」再写一次。",
                                  DailyEntry.directory)
                }
                .listRowBackground(Color.settingsCard)
            }

            if !skysightPreview.isEmpty {
                Section {
                    Text(skysightPreview)
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } header: {
                    Text("最近活动 — WAI 看到的")
                }
                .listRowBackground(Color.settingsCard)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onAppear {
            refresh()
            embed.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: .evolvePipelineDidFinish)) { _ in
            refresh()
        }
        // 单一 sheet 出口:同一视图上叠多个 .sheet 修饰符,关掉其中一个之后另一个会再也弹
        // 不出来(重复开关几次即复现)。三处弹窗合并成一个 enum 驱动的出口。
        .sheet(item: $sheet) { which in
            switch which {
            case .memoryGraph:
                MemoryGraphView(facts: profile).frame(width: 1_000, height: 660)
            case .daily(let day):
                DailyReviewSheet(day: day)
            case .skill(let skill):
                // 关闭不刷新:查看不改任何状态,而每次 dismiss 重建列表会让 sheet 绑定的
                // identity 在动画未结束时抖动,正是「点几次就失效」的另一半原因。
                SkillPreviewSheet(skill: skill) { sheet = nil }
            case .wikiConflict(let id):
                // 采用结果回来时这张面板可能已被关掉、换成了别的:只关自己这一张。
                WikiConflictSheet(id: id) { if sheet?.id == which.id { sheet = nil } }
            case .wikiHeld(let id):
                // 与技能查看同理:只读,关闭不刷新列表
                WikiHeldSheet(id: id) { sheet = nil }
            }
        }
    }

    private func redo(_ day: DailyEntry) {
        redoing.insert(day.id)
        redoNotes[day.id] = nil
        DailyRedo.run(day.id) { ok, message in
            redoing.remove(day.id)
            if !ok { redoNotes[day.id] = message }
            refresh()
        }
    }

    private func refresh() {
        // 自进化数据(事实/技能/CURRENT.md)随使用无界增长,同步读盘 + 正则替换会把
        // 主线程卡出可感知的页切换 hitch,且 onAppear 和每次删除都要跑 —— 扫描全部放后台,
        // 结果回主线程一次性回填(与 SessionsSettingsTab 的会话扫描同一模式)。
        refreshGeneration &+= 1
        let generation = refreshGeneration
        Task {
            typealias Snapshot = (profile: [EvolveProfileFact],
                                  routines: [EvolveStore.EvolveRoutine],
                                  entities: [EvolveStore.EvolveEntity],
                                  status: EvolveStatus, preview: String,
                                  dailies: [DailyEntry], skills: [LearnedSkill])
            let snap = await Task.detached(priority: .userInitiated) { () -> Snapshot in
                let current = AppPaths.skysightRoot.appendingPathComponent("CURRENT.md")
                let preview: String
                if let text = try? String(contentsOf: current, encoding: .utf8) {
                    // Drop the markdown heading + italic disclaimer; show just the prose.
                    preview = text
                        .replacingOccurrences(of: #"(?m)^##.*$"#, with: "", options: .regularExpression)
                        .replacingOccurrences(of: #"(?m)^_.*_$"#, with: "", options: .regularExpression)
                        .replacingOccurrences(of: #"\*\*"#, with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    preview = ""
                }
                return (EvolveStore.loadProfile(),
                        EvolveStore.loadRoutines(), EvolveStore.loadEntities(),
                        EvolveStore.loadStatus(), preview, DailyEntry.scan(),
                        SkillStore.loadEvolved())
            }.value
            guard generation == refreshGeneration else { return }
            profile = snap.profile
            routines = snap.routines
            entities = snap.entities
            status = snap.status
            skysightPreview = snap.preview
            dailies = snap.dailies
            evolvedSkills = snap.skills
            loaded = true
        }
    }

    /// 列表块统一页脚:左侧说明(空串则省略)+ 右下角「打开数据目录」。
    @ViewBuilder
    private func dataDirFooter(_ text: String, _ dir: URL) -> some View {
        HStack(alignment: .firstTextBaseline) {
            if !text.isEmpty {
                Text(text).font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button("打开数据目录") { NSWorkspace.shared.open(dir) }
        }
    }

    /// profile 事实的类别 → 面板短标签(与 render.py 的 _CAT_LABEL 对齐)。
    private static func categoryLabel(_ category: String) -> String {
        switch category {
        case "identity": return "身份"
        case "preference": return "偏好"
        case "communication": return "沟通"
        case "context": return "在做"
        case "tool": return "常用"
        case "decision": return "决定"
        case "person": return "人物"
        default: return "其他"
        }
    }

    // formatter 构造是出名的贵(ms 级),提为共享实例(仅主线程 body 调用,无并发访问)。
    private static let isoParser = ISO8601DateFormatter()
    private static let displayTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M月d日 HH:mm"
        return f
    }()

    static func prettyTime(_ iso: String) -> String {
        guard let date = isoParser.date(from: iso) else { return iso }
        return displayTime.string(from: date)
    }
}

// MARK: - 每日回顾(E5:查看与重试叙事,产物在 ~/.wai/evolve/skysight/daily/<date>.md)

struct DailyEntry: Identifiable, Equatable {
    let id: String            // YYYY-MM-DD(文件名去后缀)
    let path: String
    let timelineOnly: Bool    // 叙事缺席(模型不可用/校验未过的确定性降级版)

    static var directory: URL {
        AppPaths.skysightRoot.appendingPathComponent("daily", isDirectory: true)
    }

    /// 扫描 daily 目录(后台线程调用):日期倒序,默认近 60 天(列表有界,更早的在磁盘)。
    static func scan(limit: Int = 60) -> [DailyEntry] {
        let dir = directory
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return names.filter { $0.hasSuffix(".md") }.sorted(by: >).prefix(limit).map { name in
            let path = dir.appendingPathComponent(name).path
            // 只读文件头判断是否「仅时间轴」版,避免全量读 60 个文件。截断处常落在汉字中间,
            // 按 UTF-8 容错解码(半个字变成替换符),严格解码会整段返回 nil、漏判。
            let head = (try? FileHandle(forReadingAtPath: path)?.read(upToCount: 400))
                .flatMap { $0 }.map { String(decoding: $0, as: UTF8.self) } ?? ""
            return DailyEntry(id: String(name.dropLast(3)), path: path,
                              timelineOnly: head.contains("叙事暂缺"))
        }
    }

    /// 「重试叙事」只开给保留期内、已经过完的「仅时间轴」日子。rollup 的 10 分钟摘要与侧记留 14 天
    /// (KEEP_10MIN_S),更早的那天时间轴已缺，重写只会写残;判断与 daily.redo 一致。
    var canRedo: Bool {
        guard timelineOnly else { return false }
        let now = Date()
        guard let cutoff = Calendar.current.date(byAdding: .day, value: -14, to: now) else { return false }
        return id < HomeDigest.dayString(now) && id > HomeDigest.dayString(cutoff)
    }
}

/// 「重试叙事」:跑 rollup.py --redo-daily,环境与定时 rollup 同一套(同一个后台摘要模型)。
/// 脚本与定时那轮共用一把锁，会先等它跑完;结果取 stdout 的最后一行，回调在主线程。
enum DailyRedo {
    static func run(_ day: String, done: @escaping (_ ok: Bool, _ message: String) -> Void) {
        guard let script = AppPaths.toolScript("skysight/rollup.py") else {
            done(false, "找不到 rollup.py")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["python3", script, "--redo-daily", day]
            var env = AppPaths.toolEnvironment()
            ToolModelEnvironment.applyBackgroundSummary(to: &env)
            p.environment = env
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            var ok = false
            var message = "重试没能启动"
            if (try? p.run()) != nil {
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                message = String(decoding: data, as: UTF8.self)
                    .split(whereSeparator: \.isNewline).last.map(String.init) ?? "重试没有结果"
                ok = p.terminationStatus == 0
            }
            DispatchQueue.main.async { done(ok, message) }
        }
    }
}

private struct DailyReviewSheet: View {
    let day: DailyEntry
    @Environment(\.dismiss) private var dismiss
    @State private var content: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("每日回顾 \(day.id)").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button("在访达中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting(
                        [URL(fileURLWithPath: day.path)])
                }
                .controlSize(.small)
                Button("关闭") { dismiss() }.controlSize(.small)
            }
            .padding(14)
            Divider()
            ScrollView {
                if let content {
                    Text(content)
                        .font(.system(size: 12.5))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    SkeletonParagraph(lines: 8, title: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
            }
        }
        .frame(width: 560, height: 460)
        .task(id: day.path) {
            let path = day.path
            let loaded = await Task.detached(priority: .userInitiated) {
                (try? String(contentsOfFile: path, encoding: .utf8)) ?? "(读取失败)"
            }.value
            guard !Task.isCancelled else { return }
            content = loaded
        }
    }
}
