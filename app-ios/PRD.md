# WAI Apple 全家桶联动客户端 PRD（iPhone + Apple Watch + 灵动岛/锁屏）

> 目标目录：`~/Project/mac-helper/app-ios/`（配套恢复并升级 `app-desktop/Waisland/Model/MobileBridge/` 与 `relay/`）
> 交付对象：开发智能体（Coding Agent）
> 基线对齐日期：2026-12-09

---

## 0. 一句话定位与核心场景

在 `~/Project/mac-helper` 中新建 `app-ios/`，打造一套原生 Swift / SwiftUI 的 **WAI Apple 全家桶遥控与第二块屏**（`WaiMobile` iOS App + `WaiActivityWidget` 锁屏/灵动岛实时活动 + `WaiWatch` Apple Watch App），让用户在离开 Mac 工位时，能通过 iPhone 和 Apple Watch Series 12（含蜂窝独立联网）：

1. **秒级处理「等你处理」**：在手表和手机上批准/拒绝 WAI 四类审批卡、回答 `request_user_input` 问答卡、裁决受阻工单与知识库待收录投稿，并与 Mac 桌面端幂等消解。
2. **实时追流与任务态势**：随时查看主会话、侧聊、工单（`BotCluster`）和定时任务（`LiveRun`）的进展；在 iPhone 锁屏/灵动岛与手表复杂功能上持续感知当前任务状态。
3. **随时发消息与腕上语音**：向指定会话或运行中的工单插话/派活，支持 Watch 抬腕语音输入。

---

## 1. 现状对齐与可复用资产（开发前必读）

### 1.1 本机硬件与工具链基线
- **主机与工具链**：macOS 27.2，已安装 **Xcode 27.2**（`27B52`），自带 `iphoneos27.2`、`watchos27.2`、`macosx27.2` SDK。
- **签名身份**：本机 `Apple Development` 证书，Team ID 与 bundle id 写在不入库的 `app-ios/LocalSigning.xcconfig`；桌面端 bundle id 写在不入库的 `waisland.env`。
- **目标真机**：
  - **iPhone 13 Pro**（iOS 27）：重点验证锁屏 Live Activity、动态交互 Intent、WatchConnectivity 桥接（注：iPhone 13 Pro 无灵动岛硬件挖孔，`ActivityWidget` 在该机型主要呈现为锁屏与通知中心 Live Activity，代码仍须完整实现 `DynamicIsland` 视图以兼容带灵动岛的 iPhone）。
  - **Apple Watch Series 12 蜂窝版**（watchOS 27）：支持 `WatchConnectivity` 近场桥接 + 脱离手机时走蜂窝 eSIM 的 `WatchDirectClient` 直连。

### 1.2 对 `mac-helper` 历史提交（`aa67e678^`）的参考策略
提交 `aa67e678`（`2026-10-08 refactor: 移除移动设备支持与 relay`）前的旧代码仅作算法与工程参考，**不做原样恢复，优先按当前 12 月代码协议重写，取其精华去其糟粕**：
- **吸收保留**：20 位无混淆 Base32 配对码（100-bit 熵）、X25519 + HKDF-SHA256 + ChaCha20-Poly1305 方向化计数器加密链路、出站 WSS + 指数退避、无源公网 `relay` 密文转发与 `verifyClient` 鉴权思路。
- **彻底抛弃的旧债**：单设备全局 `liveKey`、纯 `UUID` 的会话标识假定、`counter == 0` 首包可重放缺陷、旧版 `.formStyle(.grouped)` 设置页与围绕 `IslandViewModel` 零散硬编码的回调。
- **全新统一底座**：将密码学、线协议 v2 模型、状态归约（含终端墓碑表）与客户端 WS 状态机沉淀到跨端 Local Swift Package `app-ios/WaiMobileCore`（声明 `.macOS(.v14)` + iOS/watchOS），桌面端 `Waisland`、`WaiMobile` 与 `WaiWatch` 三端直接复用同一份协议与加密实现。

### 1.3 必须对齐的 `mac-helper` 现状演进（2026-10-08 → 2026-12-09）
自 `aa67e678` 之后，`mac-helper` 发生过四项重大演进，新设计必须严格对齐现状：
1. **Rust 内核零改动原则**：提交 `602e0eba` 已删除内核远程监听与 `exec-server`，提交 `a5e18e8e` 改为全会话共享单一 `wai-app-server` 守护进程（`SharedAppServerDaemon.swift`）。移动端**绝不直连内核**，也不修改 `wai/` Rust 代码；全部事件与指令由桌面端 `Waisland` 的 `MobileBridgeHub` 在 `@MainActor` 内与 `SessionCenter` 对接。
2. **多角色会话模型（`ChatSession.swift`）**：桌面端已不再只有单聊天，而是包含 `.main`（主会话）、`.side`（侧聊）、`.bot`（工单，由 `BotCluster` 管理，阶段为 `working` / `needs_you/answer` / `needs_you/blocked` / `needs_you/failed` / `idle` / `ended`）、`.job`（定时任务单次运行，对应 `LiveRun`）。
3. **统一「等你处理」模型（`NeedsYou.swift`）**：移动端收件箱必须对齐桌面端 `NeedsYouItem` 的五类结构：
   - `approval`（`command` / `fileChange` / `permissions` / `mcp`，含 `EmailDraft` 邮件富预览，包含收件人、抄送/密送数、附件数、主题与正文节选）
   - `question`（`request_user_input`，含预设选项与自由文本；**安全红线：当 `UserInputRequest.credential != nil` 或含 `isSecret` 题项时，密码/API Key 绝不经 relay 传到手机或手表；移动端拆分提供「回 Mac 处理」（默认，仅本地静音/折叠，保留 Mac 端卡片不打断任务）与「拒绝提供」（二级破坏性按钮，显式回传 `CredentialDecision.decline`）**）
   - `ticket`（受阻或失败的工单，按稳定字符串 `ticketId` 寻址，支持移动端查看历史、直接插话追问、中止本轮或终止工单）
   - `held`（知识库待收录投稿，支持移动端「收录 / 不收录」）
   - `external`（外部智能体如 Claude Code via `wai-hook` 的等待通知，只读展示与跳转提示）
4. **桌面 UI 风格与声明式主题（`ThemeStore`）**：桌面端设置页采用 SwiftUI `SettingsInk` + `SettingsGroupCard` 自定义卡片风；全端遵守 Pantone 色卡基准与 `WaiInk` 真实四状态语义色（运行 `#418FDE` 279 C、等待 `#FFA300` 137 C、完成 `#26D07C` 7479 C、待命 `#21C45E`、异常 `#FF5F57`、窗口底 `#191919`），禁止修改 Mac 原生 Dock 图标；移动端共享同一套视觉语言与像素精灵形象。

### 1.4 从最新版 `openclaw`（2026-12-09 上游 `3c3dca656`）吸收的 Apple 端最佳实践
直接参照 `~/Project/openclaw/apps/ios` 及其 2026-11 至 2026-12 的最新演进（如 `2d17c8f69`），抽取以下已被验证的工程模式：
1. **Watch 双通道联动（`WatchConnectivity` + `WatchDirectNode`）**：
   - 近场默认走 `WatchConnectivityTransport`：即时到达走 `sendMessage`；不可达时，离散事件（审批请求、消解通知、结果通知）走 `transferUserInfo`（有序可靠队列），状态快照（会话/待决总览）走 `updateApplicationContext`（覆盖式防堆积）。
   - 离身（蜂窝版 S12 脱离 iPhone）走 `WatchDirectNode`：由 iPhone 在配对后通过 `WatchConnectivity` 下发加密引导配置（存入 Watch Keychain，带时间戳与时钟偏移校验），Watch 端用 `URLSessionWebSocketTask` 直连 `relay`，用户**无需在手表小屏幕上输入 20 位配对码**。
2. **Watch 审批防竞态与乱序墓碑（`WatchInboxStore` + `WatchExecApprovalTerminalTombstone`）**：
   - Watch 点击批准/拒绝后生成唯一 `attemptID`，在收到来自 Mac 的权威 `approvalSettled` 回执前先冻结该卡片按钮（`requiresCanonicalReadback`），避免 `WatchConnectivity` 报错回调与实际成功投递竞态导致重复点击。
   - 使用终端墓碑表记录已消解/已过期的 `approvalId`，防止延迟到达的 `transferUserInfo` 旧消息让已处理的卡片复活。
3. **全局唯一 Live Activity 与锁屏交互（原生 ActivityKit + AppIntents，借鉴 OpenClaw 仲裁与节流模式）**：
   - 整个 App 仅维护一个全局 `LiveActivity`，参考 OpenClaw `LiveActivityPresentationArbiter` 跟随当前最需关注的焦点任务（优先级：等待确认 `approval/question` > 正在运行 `working/thinking` > 语音中 `listening/speaking` > 终态滞留 `finished/failed`），并支持 `isStale` 过期降级。
   - **锁屏隐私分级**：`ContentState` 区分 `line`（灵动岛展开态，可显示命令或上下文）与 `lockLine`（锁屏界面专用脱敏摘要，不暴露本机路径、命令原文或邮箱正文）。
   - **直接交互 `LiveActivityIntent`**：批准/拒绝/二选一回答按钮按 Apple 原生 `LiveActivityIntent` 实现，配置 `authenticationPolicy = .requiresAuthentication`（需解锁 iPhone 才可执行）；`perform()` 默认在主 App 进程执行，Widget Extension 绝对不碰网络，也无需 App Group。
   - **终态滞留退场**：任务结束（`finished` / `failed`）在灵动岛保留 **120 秒** 后自动结束活动。

---

## 2. 产品目标与边界（Scope / Non-Goals）

### 2.1 目标（Must-Have）
- **G1 跨端审批与问答闭环**：Mac、iPhone、锁屏 Live Activity、Apple Watch 四端同步收到同一批待决卡，任意一端裁决后，其余各端秒级幂等消解；`CredentialPrompt` 在移动端严格脱敏并拦截真实密钥输入。
- **G2 「等你处理」与「正在进行」实时投影**：移动端随时看到当前有哪些会话、工单（`Ticket`）、定时任务（`LiveRun`）在跑、卡在哪一步。
- **G3 对话追流、发消息与工单插话**：在 iPhone 与 Watch 上可读取近期消息、向主会话/侧聊发文本或语音消息、向运行中/受阻的工单插话、停止当前轮、或新建/恢复历史会话。
- **G4 Apple Watch S12 双模运行**：在 iPhone 旁自动走 `WatchConnectivity` 省电联动；脱离 iPhone 后（蜂窝/独立 Wi-Fi）自动切换 `WatchDirectNode` 直连 `relay`，独立收发审批和语音指令。
- **G5 端到端加密与设备管理**：中转服务器全程零明文；桌面端支持多设备（iPhone + Watch）独立配对、独立密钥、随时单独吊销。

### 2.2 明确非目标（Non-Goals）
- **N1**：不在 iPhone / Watch 上运行大模型、本地 `wai-app-server` 或本地工具调用。
- **N2**：不在移动端做 Computer Use 遥控面、内置浏览器、终端面板、或桌面设置同步。
- **N3**：不在移动端实现 `CredentialPrompt` 的真值填写、查看与保存（敏感凭证留在本机完成）。
- **N4**：不强依赖付费 Apple Developer 账号才有的能力作为 MVP 阻塞项（APNs 远程唤醒与 App Group 跨进程扩展能力做可降级分层，见 §6）。

---

## 3. 系统架构与安全协议（v2 多设备升级）

### 3.1 总体拓扑
```
┌─────────────────────────────────────────┐
│ Mac (Waisland @MainActor)               │
│  SessionCenter / BotCluster / NeedsYou  │
│                 │                       │
│         MobileBridgeHub                 │
│     (按 deviceId 独立加密通道)            │
└─────────────────┬───────────────────────┘
                  │ 出站 WSS (role=island)
                  ▼
┌─────────────────────────────────────────┐
│ 公网 Relay (relay/relay.mjs + TLS)       │
│  仅见密文 + 路由元数据 (deviceId)          │
└───────┬─────────────────────────┬───────┘
        │ WSS (role=client,       │ WSS (role=client,
        │      deviceId=iphone)   │      deviceId=watch, 仅离身时启用)
        ▼                         ▼
┌───────────────────┐     ┌───────────────────────────┐
│ iPhone (WaiMobile)│◄───►│ Apple Watch S12 (WaiWatch)│
│  + ActivityWidget │ WC  │  WC 优先 / Direct 离身兜底  │
└───────────────────┘     └───────────────────────────┘
```

### 3.2 密码学与配对流程（v2）
- **配对码**：20 位无混淆 Base32（100-bit 熵，展示为 `XXXXX-XXXXX-XXXXX-XXXXX`），充当握手层预共享密钥（`pairingKey = HKDF(SHA256, code, salt="waisland.mobile.pairing.v2")`）：
  - Mac 交互式配对码（供 iPhone 扫码/手输）：**60 秒**一次性有效；
  - Watch 引导码（方案 A，经已认证 iPhone 向 Mac 请求签发）：**12 分钟**一次性有效且仅允许 `deviceKind == .watch` 完成握手。
- **二维码载荷（iPhone 扫码免手输）**：
  `waisland://pair?relay=<wss_url>&code=<20char>&fp=<island_pubkey_fingerprint>`
- **设备密钥与前向保密**：
  - 每台客户端（iPhone、独立直连的 Watch）在本地 Keychain 生成独立 X25519 长期密钥对（`kSecAttrAccessibleAfterFirstUnlock`）。
  - 配对时双方派生长期 `staticKey`（`salt="waisland.mobile.session.v2"`，`sharedInfo="<deviceId>|<code>"`）；每次 WS 重连必须执行 `sessionHello` / `sessionAck` 临时 X25519 握手派生 `liveSessionKey`（`sharedInfo="waisland.mobile.live.v2|<deviceId>"`）。
  - **nonce 与严格单调防重放**：维持 `direction(4B) || counter(8B big-endian)`（`island = 0`，`client = 1`），接收端维护 `nextExpectedCounter`（初始 `0`），仅接受 `counter >= nextExpectedCounter` 并推进至 `counter + 1`，彻底杜绝 `counter == 0` 重放；禁止跨连接、跨设备复用计数器。

### 3.3 多设备路由升级（`relay.mjs` + `MobileBridgeWebSocketTransport`）
1. **Relay 路由协议（明文信封头，业务载荷全密文）**：
   - 客户端连入携带查询参数：`?role=island&token=...` 或 `?role=client&deviceId=<id>&token=...`。`relay` 为每条客户端连接分配临时 `connId`，并把客户端连接上限放宽至 16 以容纳多设备与重连重叠。
   - 上行到岛：`{ "type": "pairHello" | "sessionHello" | "enc", "deviceId": "<id>", "connId": "<conn>", "payload": "<base64>" }`，`relay` 透传给 `island`。
   - 下行到客户端：`{ "type": "pairAck" | "sessionAck" | "enc", "targetDeviceId": "<id>", "connId"?: "<conn>", "payload": "<base64>" }`；携带 `connId` 时精确回传至该连接（保证并发配对不串包），否则投递给匹配的 `targetDeviceId` 连接。
   - 在线状态帧：`{ "type": "peerStatus", "islandOnline": true, "onlineDevices": ["<id>"] }`。
2. **Watch 零输入配对引导（方案 A，已认证 iPhone 代理申请）**：
   - iPhone 与 Mac 完成配对并建立前向保密 `liveSessionKey` 后，在 iPhone「设置 → Watch 直连」发起引导：iPhone 经加密通道向 Mac 发送 `requestWatchBootstrap`。
   - Mac 校验请求方为已配对的 `.iphone` 设备，签发一枚 **12 分钟**一次性、仅限 `.watch` 使用的引导码，经 `watchBootstrapIssued` 回传给 iPhone（含 `code`、`relayURL`、`islandFingerprint`、`issuedAtMs`、`expiresAtMs`）。
   - iPhone 通过 `WatchConnectivity` 把引导载荷下发给 Watch；Watch 校验 `issuedAtMs`（距今 ≤ 12 分钟、超前时钟偏差 ≤ 2 分钟且严格单调递增防重放）后，用自己的 X25519 公钥与 `deviceId` 直连 `relay` 完成 `pairHello` 握手并获得独立 `staticKey`。

---

## 4. 线协议 v2 详表（JSON 明文内层，经 `enc` 加密传输）

为保证 Watch 内存与 `WatchConnectivity` 载荷可控（单包严格 < 32KB），协议保持扁平 JSON，长文本由桌面端在发出前按上限截断。所有会话/工单/任务寻址统一使用带作用域的字符串 `targetId`：
- 主会话 / 侧聊：`chat:<UUID>`
- 工单（`BotCluster`）：`ticket:<ticketId>`（跨重启稳定，不依赖懒创建的内存 `ChatSession.id`）
- 定时任务运行（`LiveRun`）：`job:<runKey>`

### 4.1 Island → Client（下行状态与事件）
| `type` | 关键字段 | 说明 |
|---|---|---|
| `snapshot` | `sessions: [BridgeSessionInfo]`, `needsYou: BridgeNeedsYouSnapshot`, `liveRuns: [BridgeLiveRunDTO]`, `serverTimeMs` | 连接就绪 / `hello` 触发的全量同步，移动端据此幂等对齐全量状态 |
| `sessionList` | `sessions: [{targetId, role, title, busy, phase, preview, ticketId?, ticketStage?, unread, updatedAtMs}]` | 会话与活跃工单列表快照；`role` 为 `main \| side \| bot \| job` |
| `approvalRequested` | `id, kind, command, cwd?, reason?, subject?, emailPreview?, targetId?, sourceName, createdAtMs` | 审批卡弹出（`emailPreview` 含 `to, ccCount, bccCount, subject, bodyExcerpt(<=500字), attachmentCount, isDraft`） |
| `approvalSettled` | `id, approved?, settledBy` | 任一端裁决或会话结束/中止时广播给全部已配对端，触发卡片消解并写入墓碑 |
| `userInputRequested` | `id, targetId?, sourceName, restrictedOnMobile, restrictedReason?, questions: [{id, header, question, secret, options: [{label, description}]}]` | 问答卡；当 `CredentialPrompt` 或含 `isSecret` 题项时 `restrictedOnMobile=true`，脱敏不传敏感内容；移动端默认提供「回 Mac 处理」（仅本地折叠）及二级「拒绝提供」按钮 |
| `userInputSettled` | `id` | 问答卡消解通知 |
| `wikiHeldUpdated` | `items: [{id, target, title, agent, summaryExcerpt, changedLater, createdAtMs?}]` | 知识库待收录投稿变更 |
| `externalUpdated` | `items: [{id, source, agentName, place, waitingFor?}]` | 外部智能体等待状态变更 |
| `liveRunsUpdated` | `runs: [{key, title, outcome, line, lockLine, stepCount, startedAtMs, stalled}]` | 定时任务实时运行态变更 |
| `activity` | `targetId, title?, phase, text?, lockText?` | 当前活跃步骤（`text` 给 App/灵动岛，`lockText` 为锁屏脱敏版） |
| `step` | `targetId, id, title, state, detail?, note?` | 工具步骤状态更新（同 `id` 覆盖） |
| `userText` / `assistantText` | `targetId, text, truncated?, createdAtMs` | 轮次级对话正文（单条超过 8000 字截断并标记 `truncated: true`） |
| `turnEnded` | `targetId, error?` | 本轮结束，触发 Live Activity 进入 120 秒终态滞留 |
| `history` | `targetId, messages: [{role, text, createdAtMs}]` | 最近 30 条历史对话（单条 <= 2000 字） |
| `archiveList` | `sessions: [{threadId, title, updatedAtMs}], firstPage, hasMore` | 已关闭侧聊的一页（与桌面侧边栏同源），首页替换开头 |
| `sessionCreated` / `sessionCreateFailed` | `targetId` / `reason` | 新建或恢复会话结果 |
| `userMessageRejected` | `targetId, reason` | 投递失败回执，防止移动端一直停在发送中 |
| `watchBootstrapIssued` / `watchBootstrapDenied` | `code, relayURL, islandFingerprint, issuedAtMs, expiresAtMs` / `reason` | 方案 A：仅向已认证的 iPhone 签发 12 分钟一次性 Watch 引导载荷 |

### 4.2 Client → Island（上行控制指令）
| `type` | 关键字段 | 说明 |
|---|---|---|
| `hello` | `clientVersion, deviceKind, capabilities: [string]` | 客户端握手就绪后发送，请求 `snapshot` |
| `approvalDecision` | `id, approve: Bool, attemptId` | 审批裁决；`Hub` 校验幂等后调用 `SessionCenter.resolveCard` |
| `userInputAnswer` | `id, answers: [String: [String]], decline?: Bool` | 问答回复；`restrictedOnMobile` 卡片只接受 `decline: true`（映射为 `CredentialDecision.decline`） |
| `wikiHeldDecision` | `id, approve: Bool` | 收录 / 不收录知识库投稿（复用 `WikiHeldQueue` 逻辑） |
| `userMessage` | `targetId, text` | 向主会话、侧聊或工单发消息（忙时自动走 `sendWhileBusy` / `interjectTicket` 插话或排队） |
| `stopTurn` | `targetId` | 中止指定会话、工单或定时任务当前正在跑的一轮 |
| `ticketEnd` | `ticketId` | 结束指定工单（对应 `SessionCenter.endTicket`，中止当前轮并收掉 bot 进程） |
| `historyRequest` | `targetId, limit` | 拉取指定会话或工单近期消息（休眠工单自动按需读盘回填） |
| `newSession` | — | 后台新建一条侧聊（不抢 Mac 前台） |
| `archiveRequest` / `resumeRequest` | `before?: {updatedAtMs, threadId}, limit` / `threadId` | 游标翻页（首页 20 条、之后每页 10 条）并恢复已关闭侧聊 |
| `requestWatchBootstrap` | — | 方案 A：已认证 iPhone 申请一枚 12 分钟一次性 Watch 引导码 |

---

## 5. 客户端与目录结构设计（`app-ios/`）

### 5.1 工程与目录布局
```text
~/Project/mac-helper/
├── app-desktop/Waisland/Model/MobileBridge/   # 恢复并升级的桌面中枢
├── relay/                                     # 恢复并升级的公网 WS 中转
└── app-ios/
    ├── PRD.md                                 # 本设计文档
    ├── project.yml                            # XcodeGen 工程描述（或对应 .xcodeproj）
    ├── LocalSigning.xcconfig.example          # 个人签名 Team / BundleID 覆写模板
    ├── WaiMobileCore/                         # Local Swift Package (macOS 14+ / iOS 27 / watchOS 27)
    │   ├── Package.swift                      # 支持 macOS swift test 跑纯逻辑单测
    │   ├── Sources/WaiMobileCore/
    │   │   ├── Crypto/MobileBridgeCrypto.swift
    │   │   ├── Protocol/BridgeMessages.swift
    │   │   ├── State/InboxStore.swift         # NeedsYou、墓碑表、去重与状态归约
    │   │   ├── State/TranscriptReducer.swift
    │   │   └── Transport/BridgeWSClient.swift # URLSessionWebSocketTask + E2EE 状态机
    │   └── Tests/WaiMobileCoreTests/
    ├── WaiMobile/                             # iOS 主 App
    │   ├── App/WaiMobileApp.swift
    │   ├── Bridge/WatchConnectivityBridge.swift
    │   ├── LiveActivity/
    │   │   ├── WaiActivityAttributes.swift
    │   │   ├── WaiActivityIntents.swift
    │   │   └── LiveActivityCoordinator.swift
    │   └── Views/
    │       ├── NeedsYouTabView.swift          # 「等你处理」收件箱（默认首页）
    │       ├── SessionsTabView.swift          # 主会话 / 侧聊 / 工单 / 正在运行
    │       ├── ChatDetailView.swift           # 追流对话 + 语音输入 + 卡片内联
    │       └── SettingsPairingView.swift      # 扫码配对、指纹核对、Watch 直连引导
    ├── WaiActivityWidget/                     # WidgetKit + ActivityKit Extension
    │   ├── WaiActivityWidgetBundle.swift
    │   └── WaiLiveActivityView.swift
    ├── WaiWatch/                              # watchOS App (Series 12)
    │   ├── App/WaiWatchApp.swift
    │   ├── Sync/WatchConnectivityReceiver.swift
    │   ├── Sync/WatchDirectClient.swift       # 离身直连（复用 WaiMobileCore.BridgeWSClient）
    │   ├── Voice/WatchVoiceInputView.swift    # 表端语音听写 / 发送给主会话或当前工单
    │   └── Views/
    │       ├── WatchInboxView.swift           # 审批卡、问答卡与「等你处理」列表
    │       ├── WatchLiveStatusView.swift      # 当前在跑任务摘要与停止按钮
    │       └── WatchChatQuickView.swift       # 最近回复浏览 + 快捷/语音回复
    └── WaiWatchWidgets/                       # 表盘复杂功能（WidgetKit）
        └── WaiComplicationWidget.swift        # 显示 WAI 四状态语义色点 + 待决数量
```

### 5.2 UI 与交互规范
1. **iPhone（`WaiMobile`）**：
   - **首屏默认进入「等你处理（NeedsYou）」**：按优先级置顶「待审批 > 待回答 > 受阻工单 > 待收录投稿」，同时顶部常驻一条「正在进行（LiveRun / 运行中会话）」状态条。
   - **审批卡**：展示来源（如 `[工单: 升级 web-1 CPA]`）、类型标签、命令/摘要全文（邮件类展示收件人、主题与正文节选）；点击「允许 / 拒绝」后进入「等待确认」态直到收到 `approvalSettled`。
   - **对话页**：支持切换到主会话、侧聊或任意活跃工单；工具步骤折叠为单行摘要；支持系统语音听写输入和停止生成按钮。
   - **视觉风格**：主色盘严格对齐 `mac-helper` 真实 `WaiInk` / `DeskInk` Pantone 色值（运行 `#418FDE` 279 C / 等待 `#FFA300` 137 C / 完成 `#26D07C` 7479 C / 待命 `#21C45E` / 异常 `#FF5F57` / 底色 `#191919` / 卡片 `#2B2B2D`），加载占位使用骨架屏（Shimmer），禁止文字转圈提示。
2. **Apple Watch Series 12（`WaiWatch`）**：
   - **一屏一件事原则**：手表首页直出最紧急的待决卡（或当前正在运行的任务摘要 + 语音提问入口），表冠滚动切换其它待决卡与最近回复。
   - **强触觉反馈（`WKInterfaceDevice.current().play(...)`）**：新审批卡抵达时触发 `.notification` 震动；批准/发送成功后触发 `.success` 震动；失败触发 `.failure` 震动。
   - **双模无缝切换（前台按需直连防抖）**：当 `WCSession.default.isReachable` 为真时默认通过 iPhone 转发指令与同步状态；仅在 **Watch App 位于前台** 且 `!isReachable`（或短探活超时）且已持有 Watch 直连密钥时，才按需拉起 `WatchDirectClient` 走蜂窝/Wi-Fi 直连 `relay`，退后台自动断开以防口袋旁误连耗电；双通道共享同一份 `InboxStore` 与终端墓碑表。
3. **锁屏 / 灵动岛（`WaiActivityWidget`）**：
   - 遵循 OpenClaw `2d17c8f69` 架构：主 App 内由 `LiveActivityCoordinator` 统一监听状态变化并节流更新 `Activity<WaiActivityAttributes>`；Widget Extension 零网络依赖。
   - 锁屏视图仅展示 `caption`（会话/工单名）与 `lockLine`（如「正在等待命令审批」「第 3 步：运行检查」），不暴露具体路径与命令行；解锁后可直接点 Live Activity 上的「允许 / 拒绝」或二选一答案（`authenticationPolicy = .requiresAuthentication`）。

---

## 6. 苹果签名、后台保活与能力边界矩阵（开发智能体必读）

开发智能体必须在工程配置（`LocalSigning.xcconfig`）中把基础功能与付费能力解耦，**禁止把 APNs 证书当作编译或 MVP 运行的硬前提**：

| 能力 | 免费个人 Apple ID（7 天签名） | 付费 Apple Developer（$99/年） | PRD 处理策略 |
|---|---|---|---|
| 真机安装 iOS + watchOS App | 支持（每 7 天需 Xcode 重签） | 支持（1 年有效 + TestFlight） | **MVP 默认支持个人签名**，Bundle ID 由 `LocalSigning.xcconfig` 参数化 |
| `WatchConnectivity` 与 `WatchDirectClient` WS | 支持 | 支持 | **核心链路，不依赖付费账号** |
| 前台 / 后台短驻更新 `ActivityKit` Live Activity | 支持（主 App 存活期间更新） | 支持（可配合 APNs Push-to-Update） | **MVP 由主 App WS 驱动更新**；无付费账号时做优雅降级 |
| **App Groups**（主 App ↔ Widget Extension 共享头像/状态） | **受限/常需付费 Team 签 Profile** | 完全支持 | `WaiActivityWidget` 数据通过 `Activity.ContentState` 传递，**不强依赖 App Group 共享文件**；头像降级使用 Bundle 内置像素图标 |
| **APNs 远程推送**（App 被系统杀死后推送唤醒审批） | **不支持**（无 `aps-environment` 权限） | 支持（需配合 relay 持有 APNs Key） | **列为 P3 可选增强**；工程通过 `ENABLE_APNS` 编译条件隔离 |

---

## 7. 分阶段实施里程碑与验收标准

### P0 — `WaiMobileCore` 协议底座、桌面中枢与多设备 E2EE Relay v2
- **交付内容**：
  1. 新建跨端 Local Swift Package `app-ios/WaiMobileCore`（支持 `.macOS(.v14)` + iOS/watchOS），实现 v2 密码学（含严格单调反重放 `ReplayGuard`）、作用域 `targetId` 线协议、状态归约 `InboxStore`（含终端墓碑表与 Watch 引导校验）及 `BridgeWSClient`。
  2. 基于当前 12 月桌面端模型全新实现 `app-desktop/Waisland/Model/MobileBridge/`（复用 `WaiMobileCore`、`KeychainStore` `vault.v1`、`NeedsYou`、`SessionCenter.resolveCard`、`BotCluster`、`WikiHeldQueue`、`RunTracker`），补齐 `forwardBotUserInput` 的 `credential` 透传，并按 `SettingsGroupCard` / `SettingsInk` 风格新增设置页「移动设备」分区（二维码、指纹、多设备列表与单独吊销、离屏快照）。
  3. 实现多设备路由 `relay/` v2 与 `tools/mobile-bridge/` 双客户端联调脚本（模拟 iPhone + Watch 并发、方案 A 引导签发、审批幂等广播、凭证阻断与重放攻击拦截）。
- **验收标准**：
  - `swift test --package-path ~/Project/mac-helper/app-ios/WaiMobileCore` 全绿。
  - `(cd ~/Project/mac-helper && swift test)` 全部通过（含多设备加解密、反重放、幂等审批、凭证安全阻断与方案 A Watch 引导单测）。
  - 桌面端编译通过且 `WAI_SNAPSHOT_ONLY=settings-mobile` 离屏截图验收通过；两个假客户端同时连 `relay`，完成 iPhone 扫码配对 → 方案 A 签发 Watch 引导码 → Watch 独立配对 → 并发审批消解全闭环。

### P1 — `WaiMobileCore` 共享包与 `WaiMobile` iOS MVP
- **交付内容**：
  1. 建立 `app-ios/WaiMobileCore` Swift Package，实现与桌面端逐字节对齐的 `MobileBridgeCrypto`、`BridgeMessages`、`InboxStore`（含墓碑去重）和 `BridgeWSClient`，编写完整 XCTest / Swift Testing 单测。
  2. 建立 `WaiMobile` iOS 工程（可由 XcodeGen `project.yml` 生成），实现：扫码/手输配对、`NeedsYou` 收件箱、会话/工单列表与追流发消息、iOS 语音听写。
- **验收标准**：
  - `swift test --package-path ~/Project/mac-helper/app-ios/WaiMobileCore` 全绿。
  - `xcodebuild build -scheme WaiMobile -destination 'generic/platform=iOS'` 零错误零警告。
  - iPhone 13 Pro 真机扫码配对成功后，可远程批准真实命令审批卡、回答 `request_user_input`、向主会话发消息并收到回复。

### P2 — `WaiWatch` Apple Watch S12 双模联动
- **交付内容**：
  1. 实现 `WaiWatch` watchOS App：`WatchConnectivityReceiver`（近场即时消息 + `transferUserInfo` + `updateApplicationContext`）、`WatchInboxView`（防重复点击锁 + 墓碑表）、`WatchVoiceInputView`（腕上语音输入）。
  2. 实现 iPhone → Watch 的免输入引导（`watchSetupToken`，12 分钟有效期），并启用 `WatchDirectClient` 离身直连 `relay`。
  3. 实现 `WaiWatchWidgets` 表盘复杂功能（状态点 + 待决数）。
- **验收标准**：
  - `xcodebuild build -scheme WaiWatch -destination 'generic/platform=watchOS'` 零错误零警告。
  - 真机测试：手机在旁时 Watch 3 秒内弹出审批卡并震动，腕上点击「允许」后手机与 Mac 同步消解；关闭手机蓝牙/模拟离身后，Watch S12 通过蜂窝/Wi-Fi 自动切到 `WatchDirectClient` 成功与 WAI 对话并审批。

### P3 — `WaiActivityWidget` 锁屏/灵动岛交互与 APNs 可选唤醒
- **交付内容**：
  1. 接入 `WaiActivityWidget`（参考 `openclaw` `2d17c8f69`），实现全局单实例 Live Activity、锁屏隐私 `lockLine`、120 秒终态滞留，以及带 `requiresAuthentication` 的 `LiveActivityIntent`（锁屏直接审批/二选一回答）。
  2. （若已启用付费开发者账号）增加 `ENABLE_APNS` 编译开关下的 APNs Token 上报与 `relay` 唤醒推送通道。
- **验收标准**：
  - 真机锁屏态可见实时任务步骤（脱敏），等待审批时锁屏与灵动岛出现操作按钮；解锁后点击一次即可完成远端审批并自动消解。

---

## 8. 开发智能体交付检查清单（对齐 `AGENTS.md`）
1. **工程决策留档**：恢复 `MobileBridge` 与新建 `app-ios/` 前，须按 `AGENTS.md` 在 `.agents/notes/proposed/` 建档，落地时转入 `implemented/`。
2. **代码边界**：单文件不超过 3000 行；新增注释不超过 2 行且只写结论与风险，严禁出现过程叙事或路径引用。
3. **依赖克制**：加解密一律使用 Apple 系统 `CryptoKit` / `Security`，网络一律使用 `URLSessionWebSocketTask`，不引入第三方加密或 WebSocket 库。
4. **验证闭环**：每个里程碑交付前必须给出 `swift test` 与 `xcodebuild` 实测结果（或明确标注真机待测项），不得未验证即宣称完成。
