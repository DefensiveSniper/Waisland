# Agent Note: 跨端共享包 WaiMobileCore 与多设备移动桥接协议 v2

Status: implemented

## Problem

WAI 桌面端（macOS）采用统一 `SessionCenter`、多角色会话（主会话 `.main`、侧聊 `.side`、工单 `.bot`、定时任务 `.job`、科研 `.research`）与统一「等你处理」（`NeedsYou`：审批、提问/凭证、受阻工单、知识库待收录投稿、外部智能体）。用户离开 Mac 工位时，需要通过 iPhone（iOS 27）与 Apple Watch Series 12（watchOS 27，支持蜂窝独立联网）实时处理待决事项、观察进展并插话派活。

此前已移除的单设备桥接模式依赖唯一 `liveKey` 与内存 `UUID` 寻址，无法覆盖跨重启的 `Ticket` / `LiveRun`、多设备独立密钥隔离与单独吊销、凭证卡安全拦截及 Watch 免手输引导，且存在首包（`counter == 0`）重放缺口。

## Decision

围绕当前桌面端代码协议落地三层结构，保持 Rust 内核零改动：

### 1. 跨端共享 Swift Package（`app-ios/WaiMobileCore`）
- 声明 `.macOS(.v14)`、`.iOS(.v18)`、`.watchOS(.v11)`，根 `Package.swift` 通过本地路径直接依赖 `WaiMobileCore`，桌面端 `Waisland`、iOS 与 watchOS 共享同一套密码学、扁平 JSON 线协议 DTO、状态归约（`BridgeInboxState` 与终态墓碑表）及 `BridgeWSClient`。
- 仅使用系统 `CryptoKit` / `Security` / `Foundation`，不引入第三方加密或 WebSocket 依赖。

### 2. 多设备端到端加密与严格单调反重放（v2）
- 20 位无混淆 Base32 配对码（100-bit 熵）派生握手保护密钥（`salt = "waisland.mobile.pairing.v2"`）。
- 每台设备持有独立 `deviceId`、长期 X25519 密钥对与独立长期 `staticKey`（`salt = "waisland.mobile.session.v2"`，`sharedInfo = "<deviceId>|<code>"`）；每次连接经临时 X25519 握手派生前向保密 `liveSessionKey`（`sharedInfo = "waisland.mobile.live.v2|<deviceId>"`）。
- 方向化计数器 `nonce = direction(4B) || counter(8B BE)` 由 `ReplayGuard` 维护 `nextExpectedCounter`（初值 `0`），仅放行同方向且 `counter >= nextExpectedCounter` 的数据包并推进至 `counter + 1`，拦截首包重放与乱序重放。
- 桌面端身份私钥与已配对设备台账复用 `KeychainStore`（合并条目 `vault.v1`），避免额外钥匙串授权弹窗。

### 3. 作用域寻址协议、桌面投影与凭证红线
- 线协议 v2 使用作用域字符串 `targetId`：`chat:<UUID>`、`ticket:<ticketId>`、`job:<runKey>`，支持重启后休眠工单的历史回填、追问（`userMessage`）、中止当前轮（`stopTurn`）与终止工单（`ticketEnd`）。
- 会话已读三端同步：iPhone 与 Watch 停留在会话页时发 `markRead(targetId)`（进入、该会话 `turnEnded`、重连收到 `snapshot` 三个时机），Mac 清掉 `ChatSession.unread` 并写 `SessionReadMarks`；`MobileBridgeService` 订阅全部会话的 `$unread`，任一端（含 Mac 本机）看过即重推 `sessionList`。iPhone 列表只给运行、待处理、未读画点，空闲不画。
- 历史侧聊：手机「会话与任务」页把已关闭侧聊排在开着的侧聊之后，数据与桌面侧边栏同源（`SideChatHistory.closed` 减去 `SessionCenter.nonSideChatThreadIDs()`、归档与开着的线程），工单、科研、主会话旧线程与任务报告线程不进列表。`archiveRequest` 按 `(updatedAtMs, threadId)` 游标翻页，首页 20 条、滚到底每次 10 条，`archiveList` 带 `firstPage` 与 `hasMore`。
- 中转预埋首页：侧聊列表变化或连上中转时，Mac 把首页 20 条用 `historyCacheKey(staticKey)` 加密，按 iPhone 设备发 `historyCache` 给中转；中转只在内存存每台设备一份密文、设备上线即下发，解绑时 Mac 发空载荷清除。缓存不走带计数器的会话密钥，以便断线重连后仍能解开；内含 `generatedAtMs`，手机只在它比已有首页新时采用，Mac 实时下发的首页总是更新。
- `MobileBridgeHub` 直接投影 `NeedsYou`、`BotCluster`、`WikiHeldQueue`、`LiveAgentRegistry` 与 `RunTracker`；远端审批/问答裁决调用 `SessionCenter.resolveCard`，自动补记 `CardReceipt` 并撤回所有会话上的副本，再向全部已配对端广播消解。
- `SessionCenter+Tickets.forwardBotUserInput` 透传 `request.credential`；`MobileBridgeHub` 对 `req.credential != nil || req.questions.contains(where: \.isSecret)` 双重拦截，下发脱敏卡片并标 `restrictedOnMobile = true`，仅允许显式 `decline = true` 映射为 `CredentialDecision.decline`，拒绝任何非拒绝的明文回传。

### 4. Watch 零输入引导（方案 A）、TN3135 HTTPS 长轮询与多设备 Relay
- `MobileBridgePairing` 同时维护交互式配对槽（60 秒）与 Watch 引导槽（12 分钟、仅限 `.watch` 消费）。已认证的 `.iphone` 设备发送 `requestWatchBootstrap` 后，Mac 签发一次性 Watch 引导载荷（`watchBootstrapIssued`），经 iPhone 转交 Watch 校验时间戳（≤ 12 分钟、超前 ≤ 2 分钟、单调递增）并完成独立 `pairHello`。
- 遵循 Apple TN3135（watchOS 真机拦截低层 `URLSessionWebSocketTask`），`relay/relay.mjs` 在同端口同时暴露标准 HTTPS 长轮询端点（`/http/send`、`/http/poll`、`/http/close`）并与 WebSocket 共享统一客户端路由表与在线状态；`BridgeWSClient.TransportMode.httpLongPoll` 以 FIFO 串行上行保障 E2EE 计数器严格单调递增。
- **Watch 1-RTT 握手聚合与热连接**：`POST /http/send?waitMs=...` 对握手帧先转发给 Mac 再广播在线态（消除误发 `sessionReset`）并在 45ms 窗口内聚合回包；Mac 在 `handleSessionHello` 发出 `sessionAck` 后同毫秒调用 `sendInitialSync` 主动下发 `.snapshot`（Watch 附带主会话最近 24 条 `.history`）并对 2 秒内重复 `.hello` 去重。`WaiWatch` 启动即连、使用 `URLSessionConfiguration.default`（禁 HTTP 缓存）复用 TLS 1.3 会话票据、退后台保留 10 秒热连接宽限期并缓存上次主会话记录实现 0ms 首屏。
- `WaiWatch` 完成引导后在前台默认走标准 HTTPS 长轮询直连 Mac（自动经锁屏 iPhone 蓝牙代理、Watch Wi-Fi 或蜂窝出网，无需保持 iPhone App 前台），退回后台立即调用 `/http/close` 断开省电；`WatchConnectivity` 保留用于方案 A 引导、近场回退与墓碑同步。
- 表端主会话采用原生 `AVAudioRecorder`（16kHz 单声道 AAC `.m4a`）采集语音并经 `ClientCommand.voiceMessage` 端到端加密送往 Mac，由 `MobileVoiceTranscriber` 优先调用 macOS 26+ 设备端 `SpeechAnalyzer`（回退本机 `SFSpeechRecognizer`）离线转写后送入主会话。
- 桌面端 `MobileBridgeService` 的 Combine `@Published` 监听统一经 `.receive(on: DispatchQueue.main)` 切到值提交后广播，避免 `willSet` 阶段广播旧列表（如待收录 Wiki 投稿）；桌面设置页 `MobileSettingsTab` 按 `SettingsGroupCard` / `SettingsInk` / `WaiInk` Pantone 规范提供中转地址、本机指纹、原生 `CIQRCodeGenerator` 二维码、设备列表与单独吊销。

### 5. 锁屏实时活动、iOS 本地通知镜像与 Mac 离线推送（P3）
- **锁屏与灵动岛实时活动（`WaiActivityWidget`）**：`WaiMobileCore` 提供 `WaiLiveActivitySnapshot` 优先级仲裁与锁屏脱敏（严格剥离原始命令、本机路径、命令行参数与凭证内容，凭证卡绝不下发快捷按钮）；宿主 App 通过单实例 `LiveActivityCoordinator` 节流同步（400ms，紧急态直推，终态滞留 120 秒后自动撤下）。锁屏快捷操作（审批、非敏感二选一、Wiki 收录）走 `LiveActivityIntent`（`authenticationPolicy = .requiresAuthentication`），由系统在主 App 进程内执行，零 App Groups 依赖，兼容免费个人签名。
- **iOS 本地通知与 Watch 镜像**：`WaiNotificationPlanner` 负责基线去重、脱敏与自动撤回；`LocalNotificationCoordinator` 在启动期（`WaiMobileAppDelegate`）注册 `UNUserNotificationCenterDelegate` 与交互分类（审批「允许/拒绝」、投稿「收录/拒绝」、回复 `UNTextInputNotificationAction`），并结合锁屏后短暂 `beginBackgroundTask` 宽限期与 `BGAppRefreshTask` 在 App 存活或系统唤醒时同步提醒与撤回。
- **Mac 端离线推送（`MobileOfflinePushService`）**：当移动端锁屏被系统挂起（无活跃在线设备，或用户关闭「仅不在线时推送」）时，Mac 直接向用户配置的自建/官方 Bark、飞书或通用 Webhook 发送脱敏提醒（审批/提问/凭证/异常带 `timeSensitive` 级别与 `waisland://inbox` / `waisland://chat` 深度链接，由 APNs 秒达锁屏 iPhone 并自动镜像至 Apple Watch）；审批/提问/投稿在 Mac 消解后向 Bark 发送静默撤回（`id` + `delete=1`）。原生 `WaiMobile` APNs 通道通过 `#if ENABLE_APNS` 脚手架（`APNsPushCoordinator`）隔离，待升级付费开发者账号后即可无缝启用。

## Alternatives considered

- **原样恢复 `aa67e678^` 历史代码再修补**：最强理由是可以直接复用旧代码与旧单测。不采用是因为旧设计绑定单设备与内存 `UUID`，无法寻址 `BotCluster` 工单与 `LiveRun`，且包含首包重放缺陷与旧版设置页样式，按现行桌面模型以 `WaiMobileCore` 统一重写边界更清晰。
- **在 `wai-app-server` 内核开放远程监听让移动端直连**：最强理由是减少桌面端转发层。不采用是因为桌面端已收敛为本机单一守护进程（见 [shared-app-server-daemon](./2026-12-08-shared-app-server-daemon.md)），且工单、知识库待收录、凭证卡红线与外部智能体状态全部驻留在桌面端 `SessionCenter` / `DesktopServices`。
- **把 `historyRequest` 当作已读信号**：最强理由是不用新增指令。不采用是因为拉历史只发生在进入页面时，人停在页面里期间跑完的新一轮仍会被 Mac 记成未读；显式 `markRead` 能在 `turnEnded` 与重连时补报。
- **把历史首页当普通 `enc` 帧存进中转**：最强理由是不用另派密钥。不采用是因为会话密钥每次连接重新协商且有防重放计数器，存下来的帧重连后既解不开也会被当成重放丢弃。
- **历史继续读 `SessionStore.list()` 全量**：最强理由是能列出所有类型的线程。不采用是因为每次请求都要全盘扫描，且混入任务报告、主会话旧线程等桌面侧边栏不显示的线程，两端看到的列表不一致。
- **Watch 配对由用户在 Mac 设置页单独发起（方案 B）**：最强理由是省去 `requestWatchBootstrap` 协议指令。不采用是因为用户刚配完 iPhone 或离开工位时体验割裂；方案 A 将签发权限限定在已认证 `.iphone` 加密通道且限制 12 分钟单次消费，兼顾安全性与零输入体验。
- **Watch 直连继续使用 `URLSessionWebSocketTask`**：最强理由是与 iOS 端复用单一传输实现。不采用是因为 Apple TN3135 在 watchOS 真机内核层拦截非音视频会话的低层 WebSocket，改为标准 HTTPS `URLSessionDataTask` 长轮询后可在蓝牙代理、Wi-Fi 与蜂窝三通道稳定通行。
- **Watch 端打包开源离线模型（如 `whisper.cpp`）本地转写语音**：最强理由是断网时也能先行转出文字。不采用是因为 watchOS 内存与续航受限，且指令最终必须抵达 Mac 上的 WAI，将 16kHz `.m4a` 密文发往 Mac 用原生 `SpeechAnalyzer` 离线转写更快、更准且零表端包体开销。
- **在免费个人签名下用静默音频/定位保活 iOS 后台 WebSocket**：最强理由是不依赖外部通知客户端也能维持长连接。不采用是因为这违背 iOS 后台规范、显著耗电且会干扰系统音频播放；改用 Mac 端可选私有 Bark / Webhook 离线推送走官方 APNs 通道，既合规省电又能 1 秒震动推到锁屏与手表。
- **实时活动快捷按钮依赖 App Groups 共享队列**：最强理由是扩展与宿主可通过共享目录交换指令。不采用是因为免费个人 Apple ID 不支持 App Groups entitlement；采用 `LiveActivityIntent` 在主 App 进程内直接执行并触发 `BridgeWSClient` 唤醒/出队，零额外签名权限即可闭环。

## Consequences

- **收益**：桌面端、iOS 与 watchOS 共用单一 `WaiMobileCore` 源码，杜绝跨端协议漂移；多设备独立密钥支持单独吊销 iPhone 或 Watch 而不影响另一台；工单、知识库待收录与凭证卡均与桌面首页模型保持一致。
- **代价与约束**：中转内存里存有用长期子密钥加密的会话标题，没有前向保密；旧版中转不认 `historyCache`，会把它直接转给在线设备、不做存储。根仓库 `Package.swift` 新增对 `app-ios/WaiMobileCore` 的本地包依赖；免费个人签名下 `WaiMobile` 原生 APNs 通过 `ENABLE_APNS` 编译开关隔离，离线秒推需在 Mac 设置页填写自建/官方 Bark 或 Webhook 地址（不填时零外部网络请求）。

## Testing

- `swift test --package-path app-ios/WaiMobileCore`：覆盖 v2 密钥协商、首包/乱序重放拦截、作用域 `targetId` 与扁平 JSON 编解码、`BridgeInboxState` 墓碑防复活与凭证本地静默、`WatchBootstrapValidator`、`BridgeTranscriptReducer`、`WaiLiveActivitySnapshot` 脱敏仲裁与 `WaiNotificationPlanner` 去重/后台唤醒/自动撤回（11/11）。
- `swift test --filter MobileBridgeV2Tests`：覆盖双槽配对隔离、多设备独立加密通道与吊销隔离、邮件预览与凭证红线、`forwardBotUserInput` 凭证透传、方案 A 权限校验与 `MobileOfflinePushService` 端点识别/Bark 载荷/静默撤回（6/6）。
- `node tools/mobile-bridge/dual-client-e2e.mjs`：驱动真实 `relay/relay.mjs` 与实编 `Waisland` 二进制（`WAI_MOBILE_BRIDGE_E2E`），端到端验证 iPhone（WebSocket）配对 → 首包重放拦截 → 方案 A Watch 引导 → Watch（HTTP 长轮询）独立配对与会话 → 双端并发审批消解 → 凭证卡脱敏与显式拒绝闭环。
- `xcodebuild -project app-ios/WaiMobile.xcodeproj -scheme WaiMobile -destination 'generic/platform=iOS' build` 与 `WaiWatch` 构建：零警告编过 `WaiMobile`、`WaiActivityWidget`、`WaiWatch` 与 `WaiWatchWidgets`，并在 iPhone 13 Pro（iOS 27.3）与 Apple Watch Series 12（watchOS 27.2.1）真机验收锁屏实时活动、本地通知镜像、私有 Bark 离线秒达手表、离线语音转写、左右滑页与动态底栏交互。
- `WAI_SNAPSHOT_ONLY=settings-mobile`：离屏验证设置页「移动设备」布局、二维码、多设备在线状态、离线推送卡片与 Pantone 配色。
