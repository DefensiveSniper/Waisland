import Foundation

/// UserDefaults keys shared between the settings UI (`@AppStorage`) and the
/// places that consume them (`AppServerBridge.Config.devDefault`, the view model,
/// the island geometry, the sound/notification managers). Keep the defaults here
/// in sync with the `@AppStorage` initial values in `SettingsView`.
enum SettingsKeys {
    // Model / provider
    static let model = "wai.model"
    static let baseURL = "wai.baseURL"
    static let apiKey = "wai.apiKey"
    /// 上游协议："chat"（OpenAI Chat Completions）、"responses"（OpenAI Responses API）
    /// 或 "anthropic"（Anthropic Messages）。
    /// 与 wai 内核 ModelProviderInfo.wire_api 的取值一一对应。
    static let wireApi = "wai.wireApi"
    /// 协议探测自动发现的网关兼容头（无 UI 字段，不让用户手填）：
    /// 官方 API 不需要任何 anthropic-beta；个别 new-api 系网关要求声明
    /// 1M 上下文才放行，探测重试发现后写入这里，运行时随启动参数注入。
    static let anthropicBeta = "wai.anthropicBeta"
    static let permission = "wai.permission"
    static let fetchedModels = "wai.fetchedModels"   // cached 获取模型 result (newline-joined ids)
    /// 推理强度（reasoning effort）。空串 = 不覆盖、用模型自带默认；否则按轮注入 turn/start。
    /// 取值随模型族而异，见 `EffortCatalog`。
    static let effort = "wai.effort"
    /// 四个用途各自选中的模型提供商 id(见 ModelRoles);生图留空=未配置,后台两个留空=跟随对话模型。
    static let chatProviderID = "wai.providerID"
    static let imageProviderID = "image.providerID"
    static let skysightProviderID = "skysight.providerID"
    static let distillProviderID = "distill.providerID"

    // 生图模型（由 ModelRoles.sync 从选定提供商回写）
    static let imageModel = "image.model"
    static let imageBaseURL = "image.baseURL"
    static let imageWireApi = "image.wireApi"

    static let defaultModel = "gpt-5.5"
    /// 仅作首装种子(历史上的本地 :8317 网关,现已迁云端)。运行时所有 LLM 调用一律
    /// 以设置中的值为准 —— 任何新代码不得直接引用本常量当作可用网关。
    static let defaultBaseURL = "http://localhost:8317/v1"
    static let defaultWireApi = "responses"

    // 显示 — island geometry offsets (px, signed). Baselines live in `Layout`.
    static let islandPosY = "island.posY"            // ±5  (downward nudge from the top edge)
    static let islandLeftDelta = "island.leftWingDelta"   // ±10
    static let islandRightDelta = "island.rightWingDelta" // ±10
    static let islandHeightDelta = "island.heightDelta"   // ±5

    // 通用 — system / show-hide behaviour
    static let hideInFullscreen = "island.hideInFullscreen"     // hide the island over fullscreen apps
    static let autoCollapseSeconds = "island.autoCollapseSeconds" // dwell before auto-collapsing (2/3/5/10)

    // 多会话并行的两个呈现开关(设置 ▸ 显示,默认开;方案 A/D,docs/done/multi-session-plan.md §4)
    static let sessionStripEnabled = "island.sessionStrip"      // 展开态标题栏下的会话条(多会话时)
    static let pillSessionDotsEnabled = "island.pillSessionDots" // 收束态右翼眼旁的后台会话状态点
    // 并行会话上限(设置 ▸ 通用 ▸ 运行,1–5,默认 3;每会话一个独立 wai 内核进程)
    static let maxParallelSessions = "island.maxParallelSessions"
    /// 主会话当前线程 id:启动即 resume;空 = 首轮 turn 新建后写回。静置轮换时换成新线程(见 `mainThreadHistory`)。
    static let mainThreadID = "island.mainThreadID"
    /// 主会话静置轮换换下来的旧线程 id,旧 → 新(会话区接着显示,不算侧聊)。
    static let mainThreadHistory = "island.mainThreadHistory"
    /// 上一次轮换的时刻;之后用户说过话、再静置满 6 小时才会再换。
    static let mainRotatedAt = "island.mainRotatedAt"
    /// 收尾或交接失败后,下一次再试的时刻。
    static let mainRotateRetryAt = "island.mainRotateRetryAt"
    /// 换线程后还没投进新线程的交接(投完清掉;重启后接着投)。
    static let mainHandoff = "island.mainHandoff"
    /// 主动性档位:off 不跑任何定时任务、low 只跑用户自建的任务、high 连内置「主动检查」一起跑。
    static let proactivity = "island.proactivity"
    /// 知识库事件流已读到的 seq(水位);缺省 = 首次启用,只记当前最大值不回放。
    static let wikiEventSeq = "island.wikiEventSeq"
    /// 观察信号账本(skysight/signals.jsonl)已读到的 seq,只前进;首次只记当前最大值不回放。
    static let signalSeq = "island.signalSeq"
    /// 上次离开主窗口首页的时刻,时间线据此标出之后才发生的事
    static let homeLastVisit = "desktop.homeLastVisit"
    /// 首页上点过「重试」的没跑成的任务(`JobRetryLog`),时间线原位留灰色记录
    static let homeJobRetries = "desktop.homeJobRetries"
    /// 首页派活栏上次选的工作目录;空串 = 不指定目录,没有这个键 = 还没选过
    static let dispatchProjectPath = "desktop.dispatchProjectPath"
    /// 凭证存储的列表(`CredentialStore`);密码与 Key 不在这里,在钥匙串。
    static let credentials = "island.credentials"
    /// 静默时段:时段内定时任务不触发(HH:MM,可跨午夜)。
    static let quietHoursEnabled = "island.quietHoursEnabled"
    static let quietHoursStart = "island.quietHoursStart"
    static let quietHoursEnd = "island.quietHoursEnd"
    // 空闲会话档位:true=闲置超时自动收起(默认);false=常驻不收,仅新建超上限时回收最旧空闲
    static let idleSuspendEnabled = "island.idleSuspendEnabled"
    // 后台会话空闲多久回收其内核进程(分钟,5/10/15/30,默认 15;仅 idleSuspendEnabled 时生效)
    static let idleSuspendMinutes = "island.idleSuspendMinutes"

    // 快捷键 — user-rebindable combos (encoded "carbonMods:keyCode", see KeyCombo)
    static let shortcutSummon = "shortcut.summon"
    static let shortcutCollapse = "shortcut.collapse"
    static let shortcutQuit = "shortcut.quit"
    static let shortcutNewSession = "shortcut.newSession"
    static let shortcutCloseSession = "shortcut.closeSession"

    // 通知 — system notifications
    static let notifEnabled = "notif.enabled"
    static let notifOnDone = "notif.onDone"
    static let notifOnError = "notif.onError"
    static let notifOnApproval = "notif.onApproval"
    static let notifOnUserInput = "notif.onUserInput"   // agent 用 request_user_input 提问时
    static let notifOnlyWhenBackground = "notif.onlyWhenBackground"

    // 声音 — 8-bit status effects
    static let soundEnabled = "sound.enabled"
    static let soundVolume = "sound.volume"          // 0…1
    static let soundSubmit = "sound.submit"
    static let soundDone = "sound.done"
    static let soundError = "sound.error"
    static let soundSummon = "sound.summon"      // ⌥Space「唤起 WAI」的音效开关
    static let soundPitch = "sound.pitch"        // semitone offset, -12…+12 (0 = original)
    static let soundBackgroundSessions = "sound.backgroundSessions" // 后台会话的提示音总闸(多会话,默认开)

    // 自进化 — 学到的关于我 (docs/done/self-evolution.md)
    static let evolveEnabled = "evolve.enabled"          // master kill switch: injection + pipeline kickoff
    static let evolveAutomationEnabled = "evolve.automationEnabled" // App 运行期间每 6 小时固结
    static let evolveAutomationMigrated = "evolve.automationMigrated" // 旧 LaunchAgent 一次性迁移标记
    // 蒸馏模型:技能蒸馏、知识库合并与会话记忆抽取用(留空 = 跟随对话模型);
    // 独立配置后不受主会话临时切模型影响。
    static let distillModel = "distill.model"
    static let distillBaseURL = "distill.baseURL"
    static let distillWireApi = "distill.wireApi"
    static let distillFetchedModels = "distill.fetchedModels"
    static let distillAnthropicBeta = "distill.anthropicBeta"
    static let distillEffort = "distill.effort"          // 空 = 不覆盖,用模型自带默认
    static let skysightEnabled = "skysight.enabled"      // L3 被动活动记忆:观察前台 app/标题 → 被动上下文 (默认关,隐私)
    static let skysightModel = "skysight.model"          // 后台归纳用的模型;空 = 用该 Provider/内核默认
    static let skysightIntervalMinutes = "skysight.intervalMinutes" // 触发频率(分钟):10/30/45/60,默认10
    // 后台摘要模型的独立 Provider(与对话模型分开;Key 走钥匙串 ProviderSecret.skysight*)。
    // baseURL 留空 = 跟随内核默认(~/.wai/config.toml),不另起 provider。
    static let skysightBaseURL = "skysight.baseURL"
    static let skysightWireApi = "skysight.wireApi"
    static let skysightFetchedModels = "skysight.fetchedModels"
    static let skysightAnthropicBeta = "skysight.anthropicBeta"
    static let skysightEffort = "skysight.effort"        // 空 = 不覆盖,用模型自带默认
    static let skysightExcludedApps = "skysight.excludedApps" // 观察排除名单(逗号/顿号分隔的 app 名;密码管理器内置排除,无需配置)
    // P0 原生传感器(PRD P0-A/P0-B,默认关 = 逐传感器 opt-in 的隐私线)
    static let skysightAudioEnabled = "skysight.audioEnabled"   // 声音传感器:系统音频 tap→设备端转写→speech.jsonl(永不采麦克风、永不上云)
    static let skysightFramesEnabled = "skysight.framesEnabled" // 画面帧传感器:焦点窗口缩略帧→OCR 补位+dHash 关键帧(即弃)
    static let skysightFramesUpload = "skysight.framesUpload"   // 随 10min 摘要上行关键帧给后台摘要模型(P1-A;默认开,仅 framesEnabled 时生效)
    static let skysightSpeechLocale = "skysight.speechLocale"   // 转写语言(空 = 跟随系统)
    static let skysightAudioTapGranted = "skysight.audioTapGranted" // 系统音频录制 TCC 无查询 API:记录最近一次建 tap 的成败供权限面展示
    static let skysightSignals = "skysight.signals"   // 把屏幕上值得注意的事经研判后告诉主会话(默认开,主动性「关」时不跑)
    static let recordingEnabled = "record.enabled"       // L2 演示录制:允许"教我做"录制用户操作 (默认关,隐私)
    static let memoriesSensorEnabled = "memories.sensor" // 记忆传感器:Codex memories 写管线(Phase1 逐会话抽 raw_memory)喂 evolve 大脑;读路径永远关。默认关(Phase C 接消费后再常开)

    // 屏幕操作(computer 工具)— 可见性 & 顺手入口
    static let agentCursorEnabled = "computer.agentCursor"   // 可见虚拟光标叠层:wai 操作处显示发光指针(含镜环+光标先行节拍)
    static let computerStatusItemEnabled = "computer.statusItem" // CU 期间的菜单栏状态项(含停止入口)

    // 移动设备桥接（中转 WS 地址；留空表示未启用）
    static let mobileRelayURL = "mobile.relayURL"
    static let defaultRelayURL = ""
    // 移动端离线推送（Bark / 飞书或通用 Webhook，移动端锁屏挂起时经 APNs 唤醒通知）
    static let mobilePushEnabled = "mobile.pushEnabled"
    static let mobilePushURL = "mobile.pushURL"
    static let mobilePushOnlyWhenOffline = "mobile.pushOnlyWhenOffline"
    static let mobilePushNotifyReplies = "mobile.pushNotifyReplies"
    static let computerSharingEnabled = "computer.sharing"   // CU 期间保持捕获流,让系统的共享指示器稳定亮着(可从系统 UI 看画面)
    static let appshotEnabled = "computer.appshotHotkey"     // 双 ⌘ 抓取前台 app 截图塞进输入框
    // Computer Use 视觉兜底(OmniParser sidecar)— 无 AX app 的 Set-of-Marks 传感器替换
    static let computerUseEnabled = "computer.omniparser.enabled"    // 总开关:启用视觉兜底(默认关,需先装环境+下模型)
    static let computerUseAutoStart = "computer.omniparser.autoStart" // 随 Waisland 启动自动拉起 sidecar
    static let computerUseOCR = "computer.omniparser.ocr"            // sidecar 是否开 easyocr 文本框检测
    static let computerUsePort = "computer.omniparser.port"          // sidecar 端口,默认 8791
    static let computerUsePythonPath = "computer.omniparser.python"  // 手填 venv python(空=自动探测)
    static let computerUseVisionLevel = "computer.omniparser.visionLevel"  // Vision 识别档:"accurate"|"fast"(热切)
    static let teachOmniHintEnabled = "teach.omniparser.hint.enabled"      // 教我做:蒸馏期给非 AX 帧附 OmniParser 候选文字(可选,默认关)
    static let teachOmniHintCount = "teach.omniparser.hint.count"          // 候选文字数量阈值(取点击点最近的 N 个),默认 8

    // Embedding — 个人向量库的 embedding 端点
    static let embedEnabled = "embed.enabled"            // 总开关:是否启用 embedding(默认开)
    static let embedMode = "embed.mode"                  // "local"(llama-server) / "remote"(OpenAI 兼容 /v1/embeddings)
    static let embedModelPath = "embed.modelPath"        // 本地 .gguf 路径(空 → 自动扫 ~/Downloads)
    static let embedPort = "embed.port"                  // 本地服务端口,默认 8318
    static let embedAutoStart = "embed.autoStart"        // 本地模式:随 Waisland 启动
    static let embedRemoteURL = "embed.remoteURL"        // 远程 base(如 https://api.openai.com/v1)
    static let embedRemoteModel = "embed.remoteModel"    // 远程 embedding 模型 id(如 text-embedding-3-small)

    // 联网搜索 — 客户端 web_search 工具配置（配置 Google 后可优先覆盖 hosted）
    static let webSearchEnabled = "webSearch.enabled"     // 总开关:是否启用客户端联网搜索(默认开)
    static let webSearchProviders = "webSearch.providers" // 逗号分隔,顺序即首选→回退,如 "google,brave,doubao"
    static let webSearchGoogleURL = "webSearch.googleURL"     // 可选:覆盖 Google Gemini 端点(空=用官方默认)
    static let webSearchGoogleModel = "webSearch.googleModel" // 可选:覆盖 Google 搜索模型(空=用默认)
    static let webSearchBraveURL = "webSearch.braveURL"   // 可选:覆盖 Brave 端点(空=用官方默认)
    static let webSearchDoubaoURL = "webSearch.doubaoURL" // 可选:覆盖豆包端点(空=用官方默认)
    static let webSearchHostedModels = "webSearch.hostedModels" // 可选:强制走 hosted 搜索的模型 slug/前缀

    static let defaultWebSearchProviders = "google,brave,doubao"

    // 网络代理 — wai 内核出站请求的 HTTP/HTTPS 代理(注入 WAI_HTTP_PROXY 给内核进程)
    static let proxyEnabled = "net.proxyEnabled"         // 启用网络代理(默认关)
    static let proxyURL = "net.proxyURL"                 // 代理地址,如 http://127.0.0.1:7890

    // 主题 — 激活的主题包 ID
    static let themeID = "wai.theme.id"

    // 运行 — Code Mode 开关（开启时同步启用 code_mode 与 code_mode_only，全通道生效）
    static let codeModeEnabled = "runtime.codeMode"

    /// Register the non-false / non-zero defaults so direct UserDefaults reads
    /// (managers, geometry) and `@AppStorage` initial values agree. Call once at
    /// launch, before anything reads these.
    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            notifEnabled: true,
            notifOnDone: true,
            notifOnError: true,
            notifOnApproval: true,
            notifOnUserInput: true,
            notifOnlyWhenBackground: true,
            soundEnabled: true,
            soundVolume: 0.6,
            soundSubmit: true,
            soundDone: true,
            soundError: true,
            soundSummon: true,             // 唤起 WAI 的音效:默认开(原先随总开关,现给独立开关)
            soundBackgroundSessions: true, // 后台会话提示音:默认开(声音▸提示音可关)
            hideInFullscreen: true,
            autoCollapseSeconds: 5,
            sessionStripEnabled: true,     // 多会话会话条:默认开(单会话时自动隐藏)
            pillSessionDotsEnabled: true,  // 胶囊后台会话状态点:默认开
            maxParallelSessions: 3,        // 并行会话上限:默认 3(1–5,通用▸运行可调)
            idleSuspendEnabled: true,      // 空闲会话档位:默认自动收起(关掉=常驻,满员才回收)
            idleSuspendMinutes: 15,        // 后台会话空闲回收阈值:默认 15 分钟
            proactivity: "low",            // 主动性:默认低(只跑用户自建任务,不开内置主动检查)
            quietHoursEnabled: false,
            quietHoursStart: "23:00",
            quietHoursEnd: "08:00",
            evolveEnabled: true,
            skysightIntervalMinutes: 10,   // 被动活动记忆默认每 10 分钟归纳一次(开关默认关)
            skysightFramesUpload: true,    // 帧上行默认开(仅 framesEnabled 时生效;传感器本身默认关)
            skysightSignals: true,         // 观察信号默认开;只在 SkySight 观察开着、主动性不是「关」时才有东西可投
            memoriesSensorEnabled: true,   // 长期记忆传感器:默认开(用户拍板「硬启」);读路径恒关,只喂大脑
            computerUseAutoStart: true,    // 视觉兜底总开关一旦开启,默认随 Waisland 自启 sidecar
            computerUseOCR: true,          // 默认开 OCR(文字按钮/联系人名靠它)
            computerUsePort: 8791,
            teachOmniHintEnabled: false,   // 教我做候选文字辅助:默认关(可选/锦上添花,开着每帧加一次 OmniParser)
            teachOmniHintCount: 8,         // 候选数量阈值默认 8
            agentCursorEnabled: true,    // 默认开:让用户看见 wai 在哪操作
            computerStatusItemEnabled: true, // 默认开:菜单栏是「告知」这件事的正解
            computerSharingEnabled: true,    // 默认开:借系统自带的共享指示器,不自己做画中画
            appshotEnabled: true,        // 默认开:双 ⌘ 抓前台 app
            embedEnabled: true,          // embedding 总开关默认开(保持原行为:本地自启即用)
            embedMode: "local",          // 默认本地 llama-server
            embedAutoStart: true,
            webSearchEnabled: true,      // 客户端联网搜索默认开;未填 Key 时工具仍在,只是明确报不可用
            webSearchProviders: defaultWebSearchProviders,
            themeID: "default",
            codeModeEnabled: false,
            // geometry offsets default to 0 → handled by .integer(forKey:) naturally
        ])
    }
}

/// 推理强度档位目录：输入框的档位条、设置页与 AppServerBridge 共用。
enum EffortCatalog {
    /// 所有模型同一套档位,不再按模型映射。存空串 = default:不下发推理强度,
    /// 由上游用模型自己的默认深度(内核同样原样透传,不按模型目录钳制或补默认档)。
    static let levels = ["low", "medium", "high", "xhigh", "max"]
    /// 界面上 default 档的名字
    static let defaultLabel = "default"

    /// 存储值是否为一个具体档位(空串与未知值都不是)。
    static func isValid(_ effort: String) -> Bool {
        levels.contains(effort)
    }

    /// 生效档位:具体档位原样用,其余一律视为 default(空串)。
    static func effective(_ stored: String) -> String {
        isValid(stored) ? stored : ""
    }
}

/// 一个会话选定的模型姿态（模型 / 推理强度 / 上游协议）。**会话作用域**：岛上三个下拉
/// 只改当前会话，别的会话不受影响；设置页里的值是新会话起步用的模板。
struct ModelPosture: Equatable {
    var model: String
    var effort: String
    var wireApi: String
    /// 模型所属的提供商;会话据此取地址与 Key,别的会话换提供商不会串过来。nil = 用设置页那套。
    var providerID: UUID? = nil

    /// 主会话的姿态 = 设置页当前值（主会话上切换会回写它）；新侧聊照主会话起步。
    static func template() -> ModelPosture {
        let d = UserDefaults.standard
        let model = d.nonEmpty(SettingsKeys.model) ?? SettingsKeys.defaultModel
        return ModelPosture(
            model: model,
            effort: EffortCatalog.effective(d.string(forKey: SettingsKeys.effort) ?? ""),
            wireApi: d.nonEmpty(SettingsKeys.wireApi) ?? SettingsKeys.defaultWireApi,
            providerID: ModelRoles.providerID(.chat, defaults: d))
    }

    /// 蒸馏模型姿态（自主科研默认模型）；未单独配置蒸馏提供商时回退到对话模型姿态。
    static func distillTemplate(fallback: ModelPosture? = nil,
                                defaults: UserDefaults = .standard) -> ModelPosture {
        let base = fallback ?? template()
        let effort = EffortCatalog.effective(defaults.string(forKey: SettingsKeys.distillEffort) ?? "")
        if let providerID = ModelRoles.providerID(.distill, defaults: defaults),
           let provider = ModelProviderStore.provider(id: providerID, defaults: defaults) {
            let model = defaults.nonEmpty(SettingsKeys.distillModel)
                ?? provider.enabledModels.first
                ?? provider.models.first
                ?? base.model
            let wire = defaults.nonEmpty(SettingsKeys.distillWireApi)
                ?? provider.resolvedWire(for: model)
            return ModelPosture(
                model: model,
                effort: effort,
                wireApi: wire,
                providerID: providerID
            )
        }
        if let distillBase = defaults.nonEmpty(SettingsKeys.distillBaseURL),
           !distillBase.isEmpty,
           let distillModel = defaults.nonEmpty(SettingsKeys.distillModel) {
            let wire = defaults.nonEmpty(SettingsKeys.distillWireApi)
                ?? WireRouting.autoWire(forModel: distillModel)
            return ModelPosture(
                model: distillModel,
                effort: effort,
                wireApi: wire,
                providerID: nil
            )
        }
        return base
    }
}

/// 上游协议路由：按模型名自动选协议、协议展示名。
/// 岛 composer 协议下拉与设置页协议选择共用此处逻辑，保证两处行为一致（CLAUDE.md：能复用则复用）。
enum WireRouting {
    /// 全部协议（下拉项顺序）。chat 是 OpenAI 兼容的通用协议：Gemini、DeepSeek、Kimi、通义、
    /// Ollama 等只开 `/chat/completions` 的上游都走它。
    static let all = ["chat", "responses", "anthropic"]

    /// 按模型 id（关键字/正则）推断协议：claude→anthropic，gemini→chat（Gemini 走 OpenAI 兼容层），
    /// 其余→responses。
    static func autoWire(forModel model: String) -> String {
        let m = model.lowercased()
        if m.contains("claude") { return "anthropic" }
        if m.contains("gemini") { return "chat" }
        return "responses"
    }

    /// 协议的用户可读名（Pill / 菜单 / 徽记展示）。
    static func label(_ wireApi: String) -> String {
        switch wireApi {
        case "anthropic": return "Anthropic"
        case "chat":      return "Chat Completions"
        default:          return "Responses"
        }
    }

    /// 协议的分段滑块:「自动」加全部协议,Chat Completions 简写成 Chat,四段并排放得下
    static var segments: [(value: String, label: String)] {
        [(ModelProvider.autoWire, "自动")] + all.map { ($0, $0 == "chat" ? "Chat" : label($0)) }
    }
}

extension UserDefaults {
    /// The trimmed, non-empty string stored for `key`, or nil — so a blank field
    /// falls back to the built-in default instead of overriding it with "".
    func nonEmpty(_ key: String) -> String? {
        guard let value = string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }
}

/// 网络代理设置 → 注入 wai 内核进程的环境变量。
///
/// 启用且地址非空时,`url()` 返回代理地址;`AppServerBridge` 在 spawn 时把它写入
/// `WAI_HTTP_PROXY`,内核(`wai_login::default_client`)据此让所有出站模型/API
/// 请求走代理。本地网关(localhost/127.0.0.1)由内核侧规则始终直连,无需在此排除。
enum ProxySettings {
    /// 内核读取的环境变量名,须与 `wai_login::default_client::WAI_HTTP_PROXY_ENV_VAR` 一致。
    static let envVar = "WAI_HTTP_PROXY"

    /// 当前生效的代理地址,未启用或留空时为 nil。
    static func url() -> String? {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: SettingsKeys.proxyEnabled) else { return nil }
        return defaults.nonEmpty(SettingsKeys.proxyURL)
    }
}

/// 客户端联网搜索的下发。模型不支持服务端 hosted 搜索时,内核的 `web_search` 工具
/// 用这里下发的 provider 检索(见 wai/ext/web-search)。
///
/// 全部走环境变量而非 `-c` 参数:API Key 进命令行会被 `ps` 看到;顺序与端点跟 Key 同处
/// 一套前缀也比一半参数一半环境变量易懂。改设置会重启内核,故无需热更新通道。
enum WebSearchSettings {
    /// 内核 feature flag:关掉它则完全回到「只有 hosted 搜索」的旧行为。
    static let featureOverride = "features.standalone_web_search"
    static let canonicalProviders = ["google", "brave", "doubao"]

    static func enabled() -> Bool {
        UserDefaults.standard.bool(forKey: SettingsKeys.webSearchEnabled)
    }

    /// 规范化三家 provider 顺序；旧版两家配置缺 `google` 时自动补在首位，保留其余相对顺序。
    static func normalizedOrder(_ raw: String?) -> [String] {
        var seen = Set<String>()
        var parsed: [String] = []
        if let raw {
            for token in raw.split(separator: ",") {
                let id = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if canonicalProviders.contains(id), seen.insert(id).inserted {
                    parsed.append(id)
                }
            }
        }
        if !seen.contains("google") {
            parsed.insert("google", at: 0)
            seen.insert("google")
        }
        for id in canonicalProviders where seen.insert(id).inserted {
            parsed.append(id)
        }
        return parsed
    }

    static func apply(to env: inout [String: String]) {
        guard enabled() else { return }
        let defaults = UserDefaults.standard
        env["WAI_WEB_SEARCH_PROVIDERS"] =
            defaults.nonEmpty(SettingsKeys.webSearchProviders) ?? SettingsKeys.defaultWebSearchProviders
        if let key = ProviderSecret.webSearchApiKey(provider: "google"), !key.isEmpty {
            env["WAI_WEB_SEARCH_GOOGLE_KEY"] = key
        }
        if let key = ProviderSecret.webSearchApiKey(provider: "brave"), !key.isEmpty {
            env["WAI_WEB_SEARCH_BRAVE_KEY"] = key
        }
        if let key = ProviderSecret.webSearchApiKey(provider: "doubao"), !key.isEmpty {
            env["WAI_WEB_SEARCH_DOUBAO_KEY"] = key
        }
        if let url = defaults.nonEmpty(SettingsKeys.webSearchGoogleURL) {
            env["WAI_WEB_SEARCH_GOOGLE_ENDPOINT"] = url
        }
        if let model = defaults.nonEmpty(SettingsKeys.webSearchGoogleModel) {
            env["WAI_WEB_SEARCH_GOOGLE_MODEL"] = model
        }
        if let url = defaults.nonEmpty(SettingsKeys.webSearchBraveURL) {
            env["WAI_WEB_SEARCH_BRAVE_ENDPOINT"] = url
        }
        if let url = defaults.nonEmpty(SettingsKeys.webSearchDoubaoURL) {
            env["WAI_WEB_SEARCH_DOUBAO_ENDPOINT"] = url
        }
        if let models = defaults.nonEmpty(SettingsKeys.webSearchHostedModels) {
            env["WAI_WEB_SEARCH_HOSTED_MODELS"] = models
        }
    }
}

/// 独立生图模型下发：内核 `generate_image` 工具按模型族自动走 Google (Nano Banana) 或 OpenAI (GPT Image)。
/// 凭据经环境变量注入内核子进程，不进命令行参数。
enum ImageGenSettings {
    static let envModel = "WAI_IMAGE_GEN_MODEL"
    static let envBaseURL = "WAI_IMAGE_GEN_BASE_URL"
    static let envApiKey = "WAI_IMAGE_GEN_API_KEY"

    static func apply(to env: inout [String: String], defaults: UserDefaults = .standard) {
        env.removeValue(forKey: envModel)
        env.removeValue(forKey: envBaseURL)
        env.removeValue(forKey: envApiKey)
        guard let model = defaults.nonEmpty(SettingsKeys.imageModel),
              let baseURL = defaults.nonEmpty(SettingsKeys.imageBaseURL) else { return }
        env[envModel] = model
        env[envBaseURL] = baseURL
        if let key = ModelRoles.ownKey(.image, defaults: defaults), !key.isEmpty {
            env[envApiKey] = key
        }
    }
}
