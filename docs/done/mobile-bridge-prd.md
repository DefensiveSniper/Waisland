# Waisland 移动端桥接 PRD（Android）

> 状态：**removed**——2026-10-08 整体移除：`app-android/`、`relay/`、岛侧 `Model/MobileBridge/`、设置页「移动设备」与 `tools/mobile-bridge` 全部删除，内核未动。本文仅作存档，勿再当现状。
> 2026-08-10 v1 提案（未实现）。目标平台确定为 **Android**（用户手机），iOS 不在本期范围。
> 参照仓：`ref/happy`（slopus/happy，MIT，Expo 移动端 + 自托管 relay + E2E 同步，原生支持 Codex，与 wai 同源）。
> 前置事实来源：本轮对内核 `app-server-transport` 与岛 `AppServerBridge` 的源码勘察（见 §1）。

## 0. 一句话

手机不做第二个岛，只做**遥控器 + 第二块屏**：复用内核**已经存在**的 `remote_control` 传输层（配对码、多客户端、分段、ack、断线重传全现成），把 relay 从 ChatGPT 后端换成自建公网服务，让 Android 端在人离开电脑时能**批准审批卡**、追流、发消息。

## 1. 现状盘点：内核已经有什么

本轮勘察确认的既有能力，均为**已在仓内、有测试覆盖**的代码，不是设想：

| 能力 | 位置 | 状态 |
|---|---|---|
| 远程 WS 监听 | `wai-app-server --listen ws://IP:PORT` | 可用；非 loopback 无鉴权**拒绝启动** |
| WS 鉴权两档 | `transport/auth.rs`（751 行） | `capability-token`（token 文件 / sha256）、`signed-bearer-token`（含 issuer/audience/时钟偏移） |
| **relay 客户端全套** | `transport/remote_control/`（10600 行，其中测试 2227 行） | 配对码、多客户端管理、分段传输、seq/ack 游标、断线只重传未 ack 段、Ping/Pong |
| 配对与设备管理 RPC | `app-server-protocol` | `remoteControl/{enable,disable}`、`status/read`、`pairing/{start,status}`、`client/{list,revoke}`、通知 `status/changed` |
| relay 地址可配置 | `config_toml.rs` 的 `chatgpt_base_url` → `lib.rs` 传入 `RemoteControlStartConfig` | 配置项，非硬编码 |
| 岛端服务端先例 | `EventKitHTTPServer.swift`（NWListener / Network.framework） | 零第三方依赖，已跑通 |

**关键结构事实**（`app-server/src/lib.rs` 650–724）：stdio 连接与 remote_control 的 accept handle **push 进同一个 `transport_accept_handles`**，两者独立且可并存。即：岛 spawn 的那个 app-server 进程加上 `--remote-control` 后，**同一进程同时服务岛的 stdio 与手机经 relay 的连接**。

**为什么这条事实决定了整个架构**：岛的 provider 与 MCP 工具面是启动时用 `-c` 注入的，`config.toml` 里那份是死的（既有教训：离屏 app-server 与岛不等价）；而 thread 恢复不能走 `thread/resume`（内核对仍 loaded 且有订阅者的线程忽略 overrides，权限会静默失效）。**同进程并存把这两个坑一次性绕开**——手机看到的是同一批 thread、同一套注入。

**阻断点只有两个**：

1. `protocol.rs` 的 `normalize_remote_control_url` 白名单：`https` 仅放行 `chatgpt.com` / `chatgpt-staging.com` 系；**但 localhost 明确放行**（`http://localhost:8080/...` 在其单测中被接受）。
2. `enroll.rs` 的 enroll/refresh/pair 走 ChatGPT 后端，带 `chatgpt-account-id` / `x-codex-installation-id` header，依赖 `wai_login::AuthManager`——而本仓已删除 ChatGPT 云端集成（`docs/done/wai-chatgpt-cloudside-removal.md`）。

## 2. 目标 / 非目标

**目标**

- G1 **审批卡远程批准**：岛跑 CU / 长任务时人不在电脑前，手机收到卡片并可 approve/deny。这是移动端唯一不可替代的价值，也是 P0 唯一必须完成的功能。
- G2 会话追流：`item/*`、`turn/*`、`error` 事件镜像到手机，含流式 delta。
- G3 发消息 / steer：手机可向当前 thread 发用户消息。
- G4 会话列表与切换：映射既有「每会话一个 bridge 子进程」模型。
- G5 **配对码鉴权 + 设备吊销**：配对一次长期有效，岛上可随时踢掉某台设备。
- G6 **relay 零信任**：端到端加密，relay 只见密文与路由元数据，用谁的服务器不影响安全性。

**非目标**

- N1 手机端不做设置页、模型管理、文件浏览、Computer Use 操作面——手机上是负资产。
- N2 不做 iOS 本期版本。
- N3 不引入 Tailscale 等前置依赖作为**必需**路径（可作为可选直连模式，见 §4）。
- N4 不在手机上跑内核，不做离线模式。
- N5 不恢复 ChatGPT 账号体系来复用 remote_control 的鉴权——只借传输层，不借身份层。

## 3. 架构裁决

| 方案 | 做法 | 裁决 |
|---|---|---|
| A 岛做广播中枢 | 岛内 NWListener 起 WS，把 `AppServerBridge` 事件广播给手机，自定义协议 | ◐ **备选**（P0 验证失败时回退）。全部协议、分段、重连、配对要自己写 |
| B 内核 ws 直连 | 手机直连 `--listen ws://` | ✗ **否决**。是另一个 app-server 进程，与岛的会话/注入不等价 |
| C **复用 remote_control + 自建 relay** | 岛的内核进程加 `--remote-control`，relay 指向自建服务 | ✅ **选定** |

**C 的改造面（最小 diff）**：

1. **白名单**：`normalize_remote_control_url` 加入自有域名（一行）。或**零改内核**——relay 客户端侧走 `http://localhost:PORT`，本地起一个转发进程接到公网 relay（P0 验证阶段用这条，免 rebuild）。
2. **鉴权**：enroll/refresh 去掉 `chatgpt-account-id` 与 `AuthManager` 依赖，换自有设备 token。
3. **relay 服务端**：实现 5 个 HTTP 端点（enroll / refresh / pair / pair-status）+ 1 个 WS 端点，按 `ClientEnvelope` / `ServerEnvelope` 信封转发。
4. **岛端 UI**：设置页加「移动设备」区，调既有 RPC 显示配对码、轮询配对状态、列设备、吊销。注意这些方法带 `#[experimental]`，需在 initialize 时声明实验能力。

**内核 wire 协议（照用，不重新设计）**：

```
ClientEvent  := client_message | client_message_chunk | ack | ping | client_closed
ServerEvent  := server_message | server_message_chunk | ack | pong
Envelope     := { ...event, client_id, stream_id, seq_id, cursor? }
```

分段用 base64 chunk 带 `segment_id` / `segment_count` / `message_size_bytes`；ack 是 per-stream 游标，重连后只重传未 ack 的段。

## 4. 通讯与信任模型

### 4.1 relay 选型裁决：**用自己的公网服务器**

做了 E2E 之后，「relay 是谁的」这个问题在安全上就消解了——relay 只见密文和路由元数据，安全性由密码学保证，不由托管方保证。在此前提下选自建：

- Cloudflare Workers/DO 的强项是全球边缘 + 免运维，但本场景是**一台 Mac 常驻长连接 + 一台手机间歇连接**，DO 按连接时长计费对常驻长连接不友好，且 hibernation 语义要额外处理。
- 自建就是一个进程 + nginx TLS，可控、零增量成本，且已有现成基础设施习惯。
- Cloudflare 可放在前面做 TLS / DDoS / 防扫描，**relay 本体自建**。这是两者最优组合，不是二选一。

**可选直连模式**（不经 relay）：同一局域网或 Tailscale 下，手机直接连 Mac 的 `--listen ws://` + `capability-token`。作为 relay 不可用时的逃生通道，非主路径（参照 `ref/happy` 之外的 clawket direct 模式思路）。

### 4.2 密钥层次

| 层 | 材料 | 存储 | 生命周期 |
|---|---|---|---|
| 设备身份 | X25519 长期密钥对，两端各自生成，私钥永不离开设备 | Mac：Keychain（沿用 `vault.v1` 单条合并策略，避免重打包反复弹窗）；Android：Keystore（`StrongBox` 可用则用） | 长期，吊销即废 |
| 会话密钥 | 配对时协商的对称密钥 | 同上 | 随配对，吊销即废 |
| relay token | 短期 bearer，仅用于连 relay | 内存 + 加密落盘 | 短期，可刷新（`refresh` 端点） |

算法取 NaCl 一套（与 `ref/happy` 的 TweetNaCl 选型一致，跨端实现成熟）：X25519 密钥协商 + XSalsa20-Poly1305 认证加密。Mac 侧优先用 CryptoKit（系统原生、零依赖，符合项目「不新增第三方依赖」原则）；Android 侧用 Tink 或 lazysodium。

### 4.3 配对码鉴权流程

```
岛                          relay                        手机
 │  pairing/start ─────────────>│                          │
 │<──── code(6位) + expires ────│                          │
 │ 显示二维码：relay_url + code + 岛设备公钥指纹            │
 │                              │<───── 扫码 / 手输 ────────│
 │                              │<── claim{code, 手机公钥} ─│
 │<──── pairing/status: claimed ─│                          │
 │ 校验指纹 → 协商会话密钥 → 用手机公钥加密回传 ──────────>│
 │ 本地记录设备(名称/公钥/时间) │                          │
 │                              │<──── 密文长连接 ─────────>│
```

硬性约束：

- 配对码 **6 位数字、60 秒过期、一次性、单设备**；relay 侧对同一 IP 的 claim 限速（5 次/分钟），失败计数超限锁定配对窗口。
- 二维码里带**岛设备公钥指纹**，手机侧校验后才发送自己的公钥——防 relay 中间人。手输码降级路径同样要求人工核对指纹后 4 位。
- 会话密钥的协商结果**不经 relay 明文**，relay 全程只转发密文。
- 岛端「移动设备」列表可随时 `client/revoke`，吊销即刻断连并使该设备的所有密钥失效，需重新配对。

### 4.4 Android 后台送达（最大现实风险）

FCM 在国内不通，这是本项目 Android 端的头号风险，不能假装不存在。分层应对：

1. **默认路径**：前台服务（Foreground Service）+ WS 长连接保活 + 断线指数退避重连。首启引导用户加电池优化白名单。
2. **国产 ROM 兜底**：常见 ROM 会杀前台服务，需实测。可选接厂商推送（小米/华为/OPPO/vivo）——每家一套 SDK，工作量大，**放到 P3 视实测结果再定**。
3. **最低保证**：即使推送全挂，用户主动打开 app 也能立刻看到待批准的卡片队列（岛侧持久化 pending 审批，不因手机不在线而丢）。

审批卡有超时语义，送达延迟直接等于审批失败，所以 P0 验收必须包含**息屏 30 分钟后仍能收到卡片**这一条。

## 5. 里程碑

**P0 — 关键假设验证（阻塞全部后续工作）**

唯一目标：验证 §6-A1。起一个桩 relay（localhost，免改内核白名单），岛照常 spawn 内核并加 `--remote-control`，观察桩收到的信封，判定手机端能否看到岛正在跑的 thread 的事件。**A1 不成立则整个 C 方案作废，回退 A 方案。**

**P1 — relay + 配对链路**

自建 relay 服务上线（enroll/refresh/pair/pair-status + WS 转发）；内核 enroll 鉴权改造；岛端设置页「移动设备」区（配对码二维码 / 设备列表 / 吊销）；一个命令行假客户端完成端到端配对 + 收发一轮消息。

**P2 — Android MVP**

只做 G1 + G2 + G3：审批卡（四类：命令执行 / 文件变更 / 权限 / MCP elicitation）、会话追流（含流式 delta）、发消息。前台服务保活。**此时项目已经有用**。

**P3 — 完整化**

会话列表与切换（G4）、厂商推送（视 P2 实测）、直连模式逃生通道、Markdown / 工具调用块的完整渲染。

## 6. 关键未验证假设

**A1（阻塞级）：手机 client 能否订阅到岛正在跑的 thread 的事件？**

`ServerEnvelope` 带 `client_id`，事件看起来是**按 client 定向**而非广播的。若确为定向，则手机连上的是同一进程但拿不到岛那条流的事件，G2 需要额外机制（岛侧转发，或手机侧订阅同一 thread）。

验证方法：桩 relay 落全量信封 → 岛发起一轮对话 → 检查桩是否收到该 thread 的 `item/*` 与 `turn/*`。**这是 P0 唯一任务，不要在它之前写任何 Android 代码。**

**A2**：`#[experimental]` RPC 的开启方式与副作用（是否影响岛现有连接）。

**A3**：`--remote-control` 要求 `state_db.is_some()`（`lib.rs` 696），需确认岛 spawn 的进程满足该条件。

**A4**：国产 ROM 前台服务存活率——只能真机实测，无法从文档推断。

## 7. 决策记录

- **D1**：手机连岛的内核进程，不另起进程，不走 `thread/resume`。理由：provider/MCP 注入等价性 + 已知的 resume overrides 失效坑。
- **D2**：借内核 remote_control 的**传输层**，不借它的**身份层**。ChatGPT 账号体系不恢复。
- **D3**：relay 自建，Cloudflare 只做前置。理由见 §4.1——E2E 之后托管方不在信任链里。
- **D4**：手机端功能面**刻意做窄**。审批卡是主线，其余是附赠。
- **D5**：P0 验证未过不写客户端代码。A1 决定架构生死。
- **D6**：Android 客户端用 **Kotlin + Jetpack Compose 原生**，而非照抄 `ref/happy` 的 Expo 工程。理由：手机端功能面很窄（三个界面），原生的包体、保活能力、Keystore 集成都更好，且与产品的原生调性一致；`ref/happy` 照抄的是**协议与密钥模型**，不是 UI 代码。

## 8. 参照仓照抄清单

`ref/happy`（MIT）——按包定位可复用面：

| 包 | 用途 | 照抄程度 |
|---|---|---|
| `packages/happy-server-self-host` | 自托管 relay 服务端 | **高**：部署形态、鉴权中间件、连接管理直接参考 |
| `packages/happy-wire` | 线协议定义 | **高**：信封设计、加密封装的工程化做法 |
| `packages/happy-server` | 云端 relay | 中：路由与存储模型 |
| `packages/happy-app` | Expo 移动端（iOS/Android 均上架） | 中：交互流程与状态模型参考，**代码不抄**（见 D6） |
| `packages/happy-cli` | 本机 wrapper | 低：它包 PTY/wrapper，与 wai 的 app-server JSON-RPC 路线不同 |

注意其 `PRIVACY.md` 对加密的描述停留在「TweetNaCl，零知识」的市场话术层，**未给出密钥长度、认证方式、配对握手细节**——落地时以其代码为准，不以其文档为准。

---

## 变更记录

**2026-08-10 v1 提案**
完成：内核桥接面全面勘察（§1 表格中 6 项能力逐一在源码中定位确认）；三方案对比与裁决（§3，选定复用 remote_control）；relay 选型裁决（§4.1，自建 + CF 前置）；配对码鉴权流程与硬性约束设计（§4.3）；Android 后台送达风险分层（§4.4）；参照仓 `ref/happy` 已 clone 入库并完成包级照抄清单（§8）。
验证：`app-server/src/lib.rs` 650–724 实证 stdio 与 remote_control 的 accept handle 并存于同一 `transport_accept_handles`；`protocol.rs` 单测实证 localhost URL 被白名单放行（免改内核即可验证）；`app-server-protocol/protocol/common.rs` 实证配对与设备管理 RPC 齐备。
未验证：§6 的 A1–A4 全部未验证，其中 **A1 为阻塞级**，P0 阶段唯一任务。

**2026-08-10 v1.1 —— A1/A2/A3 三条假设当日解除，P0 重定义**

继续勘察内核后，§6 的三条假设全部有了源码答案，**§3 的 C 方案由「有风险的选择」升格为「内核本来就是这么设计的」**。以下结论均有代码位置支撑：

- **A1 成立（阻塞解除）**。内核是**原生多监听者模型**，不是单 client 定向：
  - `thread_state.rs` 每个 thread entry 持有 `connection_ids: HashSet<ConnectionId>`（250 行）——一个 thread 天然可挂多个订阅连接，并有 `subscribed_connection_ids()` / `try_attach_thread_listener()` 现成 API。
  - `lib.rs` 1015–1030：thread 创建事件到达时，内核把**当时所有已 initialized 的连接**批量 attach 成该 thread 的 listener。
  - `outgoing_message.rs` 133–144：审批请求经 `send_request` → `send_request_to_connections(Some(connection_ids))`，即**发给该 thread 的全部监听连接**；thread 通知（160–170）同理。
  - 结论：手机 client 连上同一进程并完成 initialize 后，此后新建的每个 thread 都会自动把手机加入监听列表，**审批卡与事件流同时抵达岛和手机**。G1/G2 不需要任何转发层。
  - 剩余边界：手机连上**之前**就已存在的 thread 不会自动 attach，需手机侧主动订阅（`try_attach_thread_listener` 已具备，缺一个对外 RPC）。
- **A2 解除**：experimental RPC 由 `initialize` 的 `capabilities.experimental_api` 开启（`initialize_processor.rs` 63–99）。注意其 TODO 注明当前是 instance-global first-write-wins 语义，**岛先 initialize 就定了全局值**，手机后连不能翻转——岛侧必须默认带上该能力位。
- **A3 排除（非风险）**：`lib.rs` 529–537，`state_db` 初始化失败会让整个进程启动失败返回 `Err`，因此只要 app-server 起得来 `state_db.is_some()` 恒真，`--remote-control` 的这个前置条件恒满足。`lib.rs` 696–703 的 `is_none()` 分支在当前代码里是死路径。
- **A4 仍未验证**（国产 ROM 前台服务存活率），只能真机实测，维持 P2 风险项。

**新增设计点 D7（由 A1 结论衍生）**：审批请求同时抵达岛与手机，而回调是单个 oneshot（`outgoing_message.rs` 286–297），即**谁先响应谁算数**。两端 UI 必须处理「同一张卡已被另一端裁决」的竞态：卡片需要能被远端裁决结果**主动消解**，而不是留在界面上等一个永远不会到的响应。这条直接影响岛既有的四类审批卡组件，不是纯手机端工作。

**P0 重定义**：原 P0（验证 A1）已完成，取消。新 P0 = **relay 打通**——桩 relay 走 localhost（免改内核白名单）+ 内核 enroll 鉴权改造 + 一个命令行假客户端完成配对并收到一张真实审批卡。P1 起顺延不变。

**2026-08-10 v1.2 —— 客户端框架定案与开发验证链路**

前提变更：开发者不写 Android，客户端全部由 agent 实现，开发者只提供真机（USB + adb）。选型依据因此从「哪个更原生」换成「**哪个能被命令行全自动构建、安装、抓日志**」。

**D6 修订（覆盖 v1 版 D6，理由重写，结论不变）**：Android 客户端用 **Kotlin + Jetpack Compose**。

| 维度 | Kotlin + Compose | Expo / React Native |
|---|---|---|
| 构建链 | `./gradlew assembleDebug`，纯 CLI，**不需要 Android Studio** | Metro 打包器 + Node 生态；本地构建仍需同一套 Android SDK，等于多一层 |
| 包体 | 单 activity 的小应用可控在个位数 MB | JS 运行时基线即 20MB+ |
| 前台服务 / Keystore / 保活 | 直接调系统 API | 需 native module 或自写桥接——**一出问题仍要落到 Kotlin**，等于两套都要懂 |
| 调试回路 | `adb logcat` 直接看崩溃栈 | 崩溃可能落在 JS 层、native 层或桥接层，定位路径更长 |

决定性理由是第三行：本项目最难的部分（§4.4 后台送达、Keystore 密钥、长连接保活）全部是原生能力。用 RN 只是把这些工作推迟到调试阶段再以更难的形式出现。**§8 照抄清单相应收窄——`ref/happy` 只抄协议与密钥模型，其 Expo 工程不作为实现参照。**

**§9 开发与验证链路**

本机现状（2026-08-10 实测）：`adb` 已装（homebrew，1.0.41 / 37.0.1）；**JDK、Android SDK、Gradle 均无**；无 Android Studio，且**不需要装**。

需补的工具链（全部命令行，无 GUI）：

| 组件 | 获取方式 | 用途 |
|---|---|---|
| JDK 21 | `brew install openjdk@21` | AGP 8.x 要求 JDK 17+ |
| cmdline-tools | `brew install --cask android-commandlinetools` | 提供 `sdkmanager` |
| platform-tools / platforms / build-tools | `sdkmanager` 拉取 | 编译与打包 |
| Gradle | **项目自带 wrapper**，不全局安装 | 版本随项目锁定 |

验证闭环（全程无人值守）：

```
./gradlew assembleDebug          # 构建
adb install -r app-debug.apk     # 装机
adb shell am start -n <pkg>/.MainActivity
adb logcat -s Waisland:V AndroidRuntime:E   # 抓日志与崩溃栈
```

开发者需要做的事只有三件，一次性：手机「关于本机」连点版本号 7 次开开发者模式 → 开启 USB 调试 → USB 接上后在手机上授权本机 RSA 指纹。之后 agent 可全自动构建装机。

**不使用模拟器**。§4.4 的核心风险（国产 ROM 杀前台服务、厂商推送行为）在 AVD 上测不出来，模拟器通过不构成任何证据——A4 只认真机结果。

**2026-08-10 v1.3 —— 参照仓入库核实，§8 修正一条**

`ref/happy` 已完整入库（249M，8 个包，与 §8 记录一致）。逐包核实后，**§8 有一条判断是错的，在此修正**：

- **修正：`packages/happy-cli` 不是 PTY wrapper**。v1 版 §8 判定它「包 PTY/wrapper，与 wai 的 app-server JSON-RPC 路线不同，照抄程度低」——实际它走 SDK 集成：依赖 `@anthropic-ai/claude-agent-sdk`、`@agentclientprotocol/sdk`（ACP）、`@modelcontextprotocol/sdk`。照抄价值**由低上调为中**：它的会话生命周期管理与守护进程（`src/daemon/run.ts`）形态可参考，但协议层仍不通用（wai 走自己的 app-server JSON-RPC）。
- **`packages/happy-server-self-host` 部署形态确认（利好）**：用嵌入式 PGlite + 本地文件系统，**不需要 Postgres、Redis、S3**，单进程 `happy-server serve` 即可跑。这对「自建 relay 放公网服务器」是理想形态——P1 的 relay 可以照这个思路做成单进程无外部依赖。注意其 README 声明 `packages/happy-server` 是 private，self-host 包只是发布壳，**真正的服务端逻辑不完整开源**，所以是形态参考而非代码直取。
- **加密原语已取到具体线格式**（`packages/happy-cli/src/api/encryption.ts`，247 行），可直接在 Kotlin 侧对齐：

| 用途 | 原语 | 线格式 |
|---|---|---|
| 给对方公钥加密（配对时投递会话密钥） | `tweetnacl.box`（X25519 + XSalsa20-Poly1305），每次生成临时密钥对 | 临时公钥(32) ‖ nonce(24) ‖ 密文 |
| 会话数据对称加密 | `secretbox`（XSalsa20-Poly1305） | nonce(24) ‖ 密文+tag(16) |
| 较新的一层 | AES-256-GCM | 版本(1) ‖ nonce(12) ‖ 密文 ‖ tag(16) |

  **跨端实现坑（必须对齐）**：其 `libsodiumPublicKeyFromSecretKey` 把 seed 先做 SHA-512 再取前 32 字节才导出公钥——这是 libsodium 与 tweetnacl 的行为差异，两端实现不一致会导致公钥对不上、配对静默失败。Kotlin 侧实现时必须复刻这一步。

  同时印证 v1 版 §8 末尾的判断：其 `PRIVACY.md` 只说「TweetNaCl，零知识」，而代码里实际是**三套加密并存**（legacy secretbox / blob secretbox / AES-GCM dataKey）的版本演进现场——**以代码为准，不以文档为准**这条成立。
- **推送侧旁证**：happy-cli 依赖 `expo-server-sdk`，即其推送走 Expo Push Service。该路径在国内 Android 不可用，**§4.4 的风险判断得到旁证——参照仓在这一项上帮不了我们，必须自己解**。

**环境进度（2026-08-10）**：`adb` 已在（homebrew 1.0.41 / 37.0.1）；**JDK 21.0.12 已装**（`brew install openjdk@21`，实测 `java -version` 通过）；Android cmdline-tools 安装进行中。Android Studio 不装。

**2026-08-10 v1.4 —— P0 实测：A1 结论被推翻一半，方案 C 需要修正**

P0 起步没有直接做 relay，而是先用最小代价把 A1 的**端到端行为**测掉：起一个 `--listen ws://127.0.0.1:PORT` 的 app-server，用两个客户端分别扮演 ISLAND 与 PHONE。工具已落 `tools/mobile-bridge/`（Node 24 内置 WebSocket，零依赖）：

- `probe-multiclient.mjs` —— 多客户端扇出探针
- `fake-gateway.mjs` —— 假 Responses 网关，按上行标记确定性下发一次 shell 工具调用；SSE 事件格式与内核测试支持库 `core_test_support::responses` 同源。**零 token、不依赖真网关**，P1/P2 回归可复用

**实测结果（与 v1.1 的代码推断冲突，以实测为准）**：

| 判据 | 结果 |
|---|---|
| PHONE 收到 thread 级事件（`thread/started`、`thread/status/changed`） | ✅ 成立 |
| PHONE 收到 turn 级事件（`item/*`、`turn/*`） | ❌ **收不到** |
| PHONE 自己发一轮 turn 后收到**自己那轮**的 turn 级事件 | ❌ **仍收不到** |
| `thread/resume` 订阅刚建的 thread | ❌ 失败：`no rollout found for thread id`（新 thread 尚未落 rollout） |
| 审批请求扇出 | ⚠️ 未测到 —— `echo` 命中内核安全命令白名单，压根没弹审批，两端 server-request 均为 0 |

**结论修正**：v1.1 断言的「内核是原生多监听者模型，手机连上同一进程即可收到审批卡与事件流」**不成立**。数据结构确实支持多监听者（`thread_state.rs` 的 `connection_ids: HashSet`），事件分发也确实每次重查 `subscribed_connection_ids`（`thread_lifecycle.rs` 318），但实际 attach 只发生在**发起请求的那个连接**上（`thread/start`、`turn/start`、`thread/fork`、冷 `resume` 全部传 `request_id.connection_id`），没有任何生效路径把第二个客户端加进某个 thread 的监听集合。`lib.rs` 1015 那条「thread 创建时 attach 所有已 initialized 连接」的自动路径，实测未对 PHONE 生效（已排除时序因素：PHONE 先连、先 initialize、并留了 1.5s 落定时间；也已排除 attach 显式失败：debug 日志中无 `skipping auto-attach` 与 `failed to attach listener`）。根因尚未定位到具体那一行，**需要给内核加临时日志打印 `subscribed_connection_ids` 才能收口**。

**这条实测直接动摇 §3 的方案 C**：手机经 relay 连上来，本质仍是「第二个客户端」，因此同样收不到岛那条会话的 turn 级事件与审批请求。remote_control 只是换了一层传输，不改变订阅语义。

**两条出路（待裁决）**：

1. **回到方案 A（岛做转发中枢）**：岛本来就持有完整事件流，把它广播给手机即可。代价是要自己写协议、分段、重连、配对——即 v1 版 §3 中列为「备选」的那套工作量。G1/G2 都能保证。
2. **改成「接管」语义**：手机不镜像岛的会话，而是接管——由手机自己 `thread/resume` 一个已落 rollout 的 thread 成为其监听者，岛侧退出该 thread。这与 Codex/Claude Code 官方 remote control 的产品形态一致（扫码后手机接管会话），改动比方案 A 小，但**做不到「岛在跑、手机同时看着」**，审批卡只在手机接管后才到手机。

**新增待验证 A5**：内核安全命令白名单会吞掉一部分审批。P0 收尾需换一条必然触发审批的命令（写文件 / 联网），才能把审批链路真正测到。

**2026-08-10 v1.5 —— D8 裁决方案 A，岛侧转发中枢落地**

**D8（用户拍板）**：采用**方案 A —— 岛做转发中枢**。方案 C（复用内核 remote_control）与「接管」语义均否决。理由：核心诉求是人不在电脑前时能批准审批卡，这要求岛正在跑、手机同时收到；接管语义做不到（得先接管才有卡，而人不在电脑前根本不知道要接管），而 v1.4 实测已证明「第二个客户端」拿不到 turn 级事件与审批。**§3 的方案 C 与 §1 中围绕 remote_control 的改造计划全部作废**；内核零改动，手机不直连内核。

**架构定型**：内核 ←stdio→ 岛（唯一内核客户端，持有完整事件流与待决审批）←出站 WS→ relay（公网，只转密文）←→ Android。岛主动出站，Mac 无需暴露任何端口。

**本轮已落地（编译通过 + 测试全绿）**：

- `MobileBridgeHub`（`Sources/Waisland/Model/MobileBridge/`）—— 转发中枢：待决审批登记、向手机镜像、接受远程裁决、重连补发。网络层经 `MobileBridgeTransport` 协议注入，本地桩与远端 relay 可互换。
- 两个挂钩点，均为**单点收口**：审批卡弹出处（与本机通知同源，手机镜像即本机通知的延伸）；`ChatSession.pendingApproval` 的 `didSet`（本机裁决 / 中止 / 被顶替都从这里通知手机消解）。
- **D7 竞态已实现并测掉**：`ApprovalRequest.respond` 本就自带 `answered` 幂等锁，Hub 在其上补足两侧消解。回归 6 项全绿，覆盖：镜像下发、远程裁决生效、**本机先答后远程迟到不得二次应答内核**、远程先答后本机置空不重复下发 settled、重连只补发未答卡、无 transport（未配对）时不崩且本机照常可答。

**P1 重新定义（方案 A 下）**：

- **P1-a 本地闭环**（进行中）：Hub ✅ → 岛侧出站 WS transport → relay 桩（本地）→ 命令行假手机客户端跑通「弹卡 → 手机批准 → 内核继续」。**此阶段不碰公网服务器、不做加密**，先证明转发语义成立。
- **P1-b 事件流**（G2）：把 turn 级事件流镜像给手机。挂钩点在内核消息分发单一入口，与审批分属两类数据。
- **P1-c 配对与加密**：X25519 + XSalsa20-Poly1305（岛侧 CryptoKit，零依赖），配对码流程见 §4.3。
- **P1-d relay 上公网**：部署到自建服务器，形态参考 `ref/happy` 的 self-host 包（单进程、无外部依赖）。

**2026-08-10 v1.6 —— P1-a 本地闭环打通**

「弹卡 → 手机批准 → 岛收到裁决」全链路跑通，批准与拒绝两条路径均验证。

新增件：

| 件 | 位置 | 职责 |
|---|---|---|
| `MobileBridgeWebSocketTransport` | 岛侧 `MobileBridge/` | 出站 WS 连接。**岛主动连 relay，Mac 不监听任何端口、不需要打洞**；断线指数退避重连（上限 30s），重连与手机 `hello` 都触发未裁决卡补发 |
| `MobileBridgeSelfCheck` | 岛侧 `MobileBridge/` | 无头自检：连 relay → 发卡 → 等裁决。经 `WAI_MOBILE_BRIDGE_CHECK=ws://…` 入口，**不起 UI、不需要真实内核** |
| `relay/relay.mjs` | `tools/mobile-bridge/` | relay 桩，按 `?role=island\|phone` 分组转发 |
| `fake-phone.mjs` | `tools/mobile-bridge/` | 命令行假手机，`--approve` / `--deny` / `--ask` 三种裁决模式 |
| `e2e.sh` | `tools/mobile-bridge/` | 一键回归：起 relay + 假手机 + 岛自检，返回自检退出码 |

验证：`tools/mobile-bridge/e2e.sh approve` 与 `deny` 均通过（自检 exit 0）；relay 日志可见完整往返 `island → phone: approvalRequested` / `phone → island: approvalDecision`；假手机侧正确渲染出卡片的会话名、种类、命令、目录、理由五个字段。Hub 单测 6 项持续全绿。

**安全状态（务必在 P1-c 前保持仅本地）**：当前 relay **明文、无鉴权**，任何能连上该端口的人都能批准审批。这是刻意的阶段性取舍——先证明转发语义。**上公网前必须先完成 P1-c 的配对鉴权与端到端加密**，此约束已写进 relay 桩的文件头注释。

**下一步**：P1-b（turn 级事件流镜像）与 P1-c（配对 + 加密）。P1-c 完成前 relay 不上公网。

**2026-08-10 v1.7 —— P1-c 配对与端到端加密完成**

「配对 → 端到端加密 → 弹卡 → 手机裁决」全链路跑通，批准与拒绝两条路径均验证，relay 全程只见密文信封。

**两处对 §4.2 / §4.3 的设计修正（以本条为准）**：

1. **算法改为 X25519 + ChaCha20-Poly1305(IETF)**，取代原定的 XSalsa20-Poly1305（NaCl secretbox）。原选型是为了跟 `ref/happy` 的 TweetNaCl 对齐，但那是 JS 生态的约束；改用后**两端都是系统库**——岛侧 CryptoKit，Android 侧 `javax.crypto` + XDH——符合「不新增第三方依赖」，且 IETF ChaCha20-Poly1305 是标准算法。
2. **配对码改为 20 字符 Base32（≈100 bit 熵）**，取代原定的 6 位数字。原因是配对码在本设计里**同时充当握手层的预共享密钥**（用它加密公钥交换，从而排除 relay 中间人）；6 位数字仅 20 bit，relay 侧一旦被监听即可离线暴力破解，服务端限流对离线爆破无效。字母表去掉易混的 I/O/0/1，展示时按 5 字符分 4 组，可扫码也可手输。

**配对协议（已实现）**：岛生成一次性配对码（60 秒窗口）→ 手机用码派生的握手密钥加密自己的公钥与设备名发出 → 岛解密验证后登记设备、回传自己的公钥与指纹 → 双方各自用「自己的私钥 + 对端公钥 + 配对码」算出同一把会话密钥。握手成功即作废配对码，重放拿不到第二把密钥。握手失败一律静默不回，不向对端泄露失败原因（否则配对码可被探测）。

**新增件**：`MobileBridgeCrypto`（原语与配对码）、`MobileBridgeIdentity`（长期身份密钥 + 设备台账，复用既有 `KeychainStore` 的单条 vault，不额外增加钥匙串弹窗）、`MobileBridgePairing`（配对状态机）；传输层接入加密——**未配对时不发送任何业务消息**，宁可不发也不把审批内容明文过 relay；`tools/mobile-bridge/crypto.mjs` 为假手机实现同格式对端加密，文件头记录了三条跨语言对齐要点（公钥 raw↔DER、combined 布局、HKDF salt/info 逐字节一致）。

**本轮实测暴露并修掉的三个真实缺陷**（都不是测试脚手架问题，Android 端同样会遇到）：

- relay 不留存消息，手机在岛上线前发的握手会石沉大海 → 握手改为**重发到收到应答为止**。
- 重连补发的卡片丢失会话信息 → Hub 改为**连同下发时的完整正文一起留存**，补发与首发长得一样。
- 补发与首发竞态导致同一张卡弹两次 → 接收端按「**见过的 id**」去重；按待决集合判重是错的，卡答完就出待决，补发会再弹一次。

验证：`e2e.sh approve` / `deny` 均通过；relay 日志只见 `pairHello` / `pairAck` / `enc`；Swift 侧单测 12 项全绿（Hub 6 + 加密 6，含会话密钥双向一致、错码解不开、换配对即换密钥、指纹稳定且绑定公钥）。

**安全状态更新**：v1.6 的「明文、任何人连上即可批准」风险**已消除**——业务消息全程 E2E 加密，没有配对码就拿不到会话密钥，relay 看不到也伪造不了审批。剩余的是**可用性风险而非机密性风险**：relay 目前仍无接入鉴权，任何人可连上占用连接。上公网时应补一层接入 token 与连接数限制防滥用，但这不再是上线的阻塞项。

**2026-08-10 v1.8 —— P2 Android 客户端真机跑通（小米 15 / Android 16 / HyperOS V816）**

Android 客户端已落 `app-android/`，在真机上完成「配对 → 收卡 → 批准 → 岛收到裁决」全链路，并验证了 app 切后台后的通知送达。

**工程与选型**：Kotlin + Jetpack Compose（AGP 8.7.3 / Kotlin 2.0.21 / compileSdk 35 / minSdk 26），依赖只有三样——Compose、OkHttp（WebSocket，Android 无可用系统实现）、Tink（X25519 与 ChaCha20-Poly1305 的 subtle 原语直接吃裸字节，与岛侧 CryptoKit 线格式天然一致）。**国内网络必配镜像**：Maven 走阿里云、Gradle 发行版走腾讯云，否则首次构建会卡死在官方源（实测卡到超时）。

**已验证（真机）**：

| 环节 | 结果 |
|---|---|
| 配对握手（20 位码 → X25519 → 会话密钥） | ✅ 岛侧「配对完成」，relay 只见 `pairHello`/`pairAck`/`enc` |
| 审批卡渲染（种类/会话名/命令/目录/理由） | ✅ 五个字段齐全，命令等宽字体 |
| 点「批准」→ 岛收到裁决 | ✅ 岛侧自检 EXIT=0，裁决 = 批准 |
| app 切后台后通知送达 | ✅ 通知栏正常显示「执行命令　等待批准」+ 命令原文 |
| 前台服务存活 | ✅ `FOREGROUND_SERVICE` 常驻通知在，进程未被杀 |

**真机暴露并修掉的两个缺陷**：

- **配对成功后界面卡在配对页**：`store.isPaired` 是非响应式读取，握手在后台线程完成不会触发重组。改为观察连接状态的响应式标志。
- **顶部状态行被系统状态栏压住**：Android 15+ 默认 edge-to-edge，补 `statusBarsPadding()` / `navigationBarsPadding()`。

**联调工具**：`tools/mobile-bridge/device-check.sh` —— 起 relay + 岛自检并打印配对码，手机上手动完成配对与裁决；用 `adb reverse` 把手机的 `127.0.0.1:8787` 指到本机 relay，**USB 直连即可联调，不需要公网 relay**。可选参数为发卡前的等待秒数，用来把 app 切后台验证通知。

**仍未验证 A4（长时存活）**：本轮只验证了「切后台十几秒内」通知正常。MIUI/HyperOS 真正的考验是**锁屏后长时间**（分钟到小时级）长连接是否被杀，需要给应用开「自启动」并把省电策略设为「无限制」后做长时观察。这仍是 P2 的头号风险。

**安全待加固（不影响链路正确性）**：Android 侧私钥与会话密钥当前落在应用私有 SharedPreferences，未 root 设备上其他应用读不到，root 后可读。加固方向是用 Android Keystore 生成 AES 密钥再包一层。

**2026-08-10 v1.9 —— P1-b 事件流镜像落地**

手机上不再只有审批卡，还能看到「会话在做什么、说了什么」。

**镜像什么、不镜像什么**（这是本轮唯一的设计取舍）：挂钩点选在岛**已解析好的语义事件**上（与审批卡同一处），而不是内核原始 JSON——手机端因此不需要复刻任何解析逻辑。镜像三类：

| 事件 | 来源 | 手机上的呈现 |
|---|---|---|
| `activity` | 活动标签（执行命令 / 思考中 / 读文件…） | 会话卡上的一行状态 + 转圈 |
| `assistantText` | 权威正文（item 完成时的全文） | 会话卡上的回复正文 |
| `turnEnded` | 本轮结束或出错 | 转圈消失，出错则红字 |

**刻意不镜像逐字 token 流**：岛内流式是 80ms 合并的高频事件，镜像出去每轮要多几十条消息，而手机上看的是「做到哪了」，逐字与整段的信息价值几乎相同。活动标签本身已经是实时的，够用。若日后确有需求，再单独加一档节流后的流式。

`activity` 复用岛侧既有的**按值去重**（同值不重复发），所以镜像天然只在状态真正变化时发送。

**Android 侧**：`SessionActivity` 按 sessionId 汇总，UI 上「待批准」永远排在「会话动态」之前——审批有时限，动态只是背景信息。

**本轮修掉的顺序缺陷**：自检里 `transport.stop()` 原本在收尾镜像之前，导致裁决后的正文与结束事件发在连接已关闭之后、静默丢失。**镜像必须发在断连之前**。这类"发了但没到"的问题不会报错，只能靠对端实证发现——本地假手机因此加上了三类事件的显示。

验证：本地 `fake-phone` 完整收到 `活动 → 审批卡 → 正文 → 本轮结束` 四段，岛侧自检 EXIT=0。

**2026-08-10 v1.10 —— 岛端配对入口与启动接入（补上「真实可用」的最后一环）**

此前配对码只能由自检生成，真实使用没有入口——岛跑起来根本不会连中转，前面所有能力在日常使用中都用不上。本轮补齐：

- **设置页新增「移动设备」分区**：中转地址、本机指纹（供手机核对，排除中转方冒充）、「配对新设备」按钮（显示分组配对码 + 60 秒倒计时，配对成功或超时自动收起）、已配对设备列表与逐台吊销。
- **`MobileBridgeService`**：岛启动时若已有配对设备就自动连回中转；**没有配对设备则完全不建连接**，不给没用这功能的用户任何开销。配对与改地址时重连。

回归：全量 139 项测试全绿。

**仍待用户手测**：该分区是 UI 改动，需重新打包后在真实岛上确认排版与交互（本轮只做了编译与逻辑验证）。

**2026-08-10 v1.11 —— A4 长时存活（部分结论）与重连风暴修复**

**A4 部分成立**：小米 15 / HyperOS 上开启「自启动」+ 省电策略「无限制」后，**锁屏 32 分钟，app 进程未被杀**（前后同一 pid），前台服务常驻通知仍在。这是 §4.4 最担心的一条，先站住了。

但**本轮没有测到「30 分钟后卡片送达」**：中途我用 `pkill -f "relay/relay.mjs"` 做另一项验证时匹配过宽，把长时测试用的那个 relay 一并杀了，等到发卡时对端已断。**这条仍待重测**。

**意外收获——抓到一个真实的严重缺陷（已修）**：relay 恢复瞬间，岛侧在几百毫秒内建立 **20+ 条连接**并重复推送。三处根因叠加：

1. 退避在**发起连接**处清零，而不是在连接确认之后 —— 等于没有退避，失败会以固定 1s 无限重试；
2. 重连时旧 task 只置 `nil` 未 `cancel`，它仍在后台重试，relay 恢复时**全部同时连上**；
3. 多条失败路径各自排一次重连，没有防重入。

修法：`openSocket` 增加「已有在途连接则不再开」的守卫；`scheduleReconnect` 显式 cancel 旧 task 并加防重入标志；退避只在**收到对端首条消息**（连接确实可用）时清零，补发也挂在同一时点。

验证：调试日志实证退避序列为 1→2→4→8→16s（修复前恒为 1s）；relay 杀掉 35s 后恢复，**island 连接数 = 1**（修复前 20+）。本地 e2e（含 P1-b 四段事件）通过，MobileBridge 单测 12 项全绿。

**这个缺陷只有真机长时断连才暴露**——短连接的 e2e 全程绿灯。它若上线，会在中转服务重启或网络切换时打爆 relay 并耗电。

**2026-08-10 v1.12 —— 真机手测暴露两个缺陷（一修一记）**

用户在 Ask 档发起对话并从手机批准两次，暴露：

**缺陷一（已修）：手机批准后，岛上的审批卡不消失。** 岛界面停在「待你确认」，而内核那边其实已经收到裁决并继续执行——relay 日志实证两次裁决岛都收到（间隔 9ms 就回了 settled），第二次之后内核仍在推送事件。根因是 `applyRemoteDecision` 只调用了 `ApprovalRequest.respond()`（应答内核），**没有清岛的 `ChatSession.pendingApproval`**，那张卡就留在界面上等一个永远不会来的本地点击。

这正是 D7 说的「卡片要能被远端裁决主动消解」，但 v1.5 只实现了**岛→手机**方向（`approvalSettled`），漏了**手机→岛**方向。双向消解必须成对实现，只做一半比不做更迷惑——用户会以为链路断了，实际内核在正常跑。

修法：Hub 新增 `onRemoteDecision` 回调，UI 层据 approvalID 收走对应会话的卡。新增回归测试锁住两条语义：手机裁决必须回调收卡；本机先答的卡不重复回调。全量 140 项测试通过。

**缺陷二（待查）：第一次批准后岛侧约 2 秒才有反应。** relay 侧实测「手机上行 → 岛回 settled」只有 9ms，所以延迟不在传输层。待查方向：手机点击到发出的耗时、或内核收到裁决后继续执行的固有延迟（后者不算缺陷）。需要在手机侧加发送时间戳才能分辨。

**新增需求（记录，未做）**：会话动态希望常驻在系统下拉通知里，而不是只在 app 内可见。可行做法是把当前活动写进前台服务那条常驻通知的正文（该通知本来就必须存在），代价为零。

**2026-08-10 v1.13 —— relay 生产化，为上公网做准备**

- **relay 提为顶层 `relay/`**：它是要部署到用户服务器的**产品组件**，按项目约定不该待在 `tools/`（那里放开发工具）。测试脚本改为调用同一份实现，避免两套代码分叉。
- **接入令牌**：`WAISLAND_RELAY_TOKEN`。它**不是机密性防线**（那由端到端加密负责），而是可用性防线，挡住随意连上来占用连接的人。**未配置令牌时只接受本机回环连接**——这条是刻意的：避免「本地跑通后顺手丢上公网」。
- **令牌必须在握手阶段判决**：最初实现放在 `connection` 事件里再 `close`，实测客户端会先看到 `onopen` 再被踢——反复重连时等于给未授权方一个免费重试循环。改用 `verifyClient` 后握手直接返回 401。带 `Origin` 头的连接一律拒（浏览器页面不该连它）。
- 心跳清理半开连接（手机切网/断电时 TCP 可能长时间不报错，僵尸连接会占满上限）、每角色连接数上限、`maxPayload` 限制。
- 随附 `README.md`（含 nginx 反代片段，**`proxy_read_timeout` 必须放大**，默认 60s 会掐断空闲长连接）与 `waisland-relay.service`（systemd，带 `ProtectSystem=strict` 等加固）。

**两端 URL 拼接修正**：原本硬拼 `"$url?role=..."`，地址一旦带 `?token=` 就会拼出两个 `?`。改为按分隔符追加——这个问题只有上公网才会踩到。

**会话动态进常驻通知**（用户提的需求，已做）：前台服务那条常驻通知本来就必须存在，把当前活动写进它的正文即可，不打开 app 也能看到 WAI 在干什么；无活动时退回连接状态。

验证：无 token 连接握手即被拒（返回 401），带正确 token 连接成功；本地 e2e 与四段事件流回归通过。

**2026-08-10 v1.14 —— P1-d relay 上公网，全链路脱离 USB**

`relay.example.com` 已上线，手机不再需要连着数据线。

**部署实况**（LA VPS，Ubuntu 24.04）：机器上跑的是 **Caddy 不是 nginx**，且域名走 Cloudflare（CF 到源站用 HTTP）。Caddy 原生支持 WebSocket 升级、自动证书，配置比 nginx 简单得多，也不存在 nginx 那个 `proxy_read_timeout` 默认 60s 掐断长连接的坑。按仓库既有的 snippet + `http://`/`https://` 双声明模式追加，**不加 `encode`**——转发的是 WebSocket 密文帧，压缩无收益且徒增干扰面。改前备份 Caddyfile、`caddy validate` 通过后才 reload，reload 后确认既有站点仍 200。

relay 以 systemd 服务运行（独立 `waisland` 系统用户、`ProtectSystem=strict`），令牌落 `/etc/waisland-relay.env`（0600）。

**Cloudflare 的两个约束**（已覆盖）：CF 对 WebSocket 有 **100 秒空闲超时**——relay 的 30s 心跳与 Android 的 20s ping 覆盖得住，岛侧由 URLSession 自动回 pong；CF→源站是明文 HTTP，**令牌在那一段可见**，但业务内容端到端加密不受影响，令牌本就只是可用性防线。

**验证**：无令牌握手即被拒（401），带令牌连接成功；岛经公网配对 → 下发审批卡 → 手机批准 → 岛收到裁决，自检 EXIT=0；手机上同时正确呈现审批卡与「会话动态」两栏。**跨太平洋往返实测 369ms**，与选型时的预估一致。

**过程中踩的一个坑**：用 `adb shell input text` 往 Compose 的 TextField 里填长 URL 不可靠——`MOVE_END`+`DEL` 清空无效，新文本插到了旧文本前面，拼出 `新URL+旧URL`，表现为 relay 侧持续「token 不符」。改为直接写 app 的 SharedPreferences。**给机器填配置不要走输入法**。

**遗留**：岛侧地址已写入偏好设置，但运行中的岛需重启才生效；且此前配对绑定的是自检用的临时身份（`WAI_NO_KEYCHAIN`），重启后需按真实身份重新配对一次。

**2026-08-10 v1.15 —— 端到端协议加固：前向保密 + 重放防护 + 计数器 nonce**

用户在开双向会话交互前提出安全审视，据此做了三项加固。**密码学原语层本无问题**（X25519 / ChaCha20-Poly1305 / HKDF 均为标准算法，实现取自 Apple CryptoKit 与 Google Tink）；风险全在协议设计，即先前为跑通链路而省略的部分。

**1. 前向保密（原先完全没有）**

原设计的会话密钥由两端**长期身份密钥**直接派生，一旦任一端长期私钥泄露，此前录下的全部密文都可解密。现改为两层：

- 配对得到的共享密钥降级为**静态密钥**，只用于认证每次连接的临时密钥协商；
- 每次连接双方各生成一对临时 X25519 密钥，交换公钥（用静态密钥加密，即认证），数据密钥 = `HKDF(ikm=临时共享, salt=静态密钥, info="…live.v1")`；
- 临时私钥随连接结束丢弃，断线重连必重新协商。

日后即使长期私钥泄露，也算不出任何一次连接的临时共享密钥，历史流量仍不可解。

**2. 计数器 nonce（消除 nonce 复用风险）**

原先每条消息用随机 12 字节 nonce，靠生日界撑着；会话密钥长期不变时，消息量一大就危险。现改为 `nonce = 方向(4B) ‖ 计数器(8B 大端)`，两端各占一半 nonce 空间，同一密钥下永不复用；计数器随每次连接的新密钥归零，因此不会耗尽。

**3. 重放防护**

计数器天然兼作序号：接收端只接受**方向为对端且严格递增**的计数器，重放与乱序一律丢弃。原先没有任何重放防线——当前消息类型恰好不敏感（审批 id 一次性、卡片有 seen 去重），但那是运气；一旦手机能给 Mac 发指令，重放一条"执行 xxx"就是真实攻击。

**Android 侧的实现约束**：Tink 的 `ChaCha20Poly1305` 强制内部随机 nonce，无法注入计数器，故 AEAD 改用 `javax.crypto`（X25519 与 HKDF 仍用 Tink）。**minSdk 因此从 26 提到 28**（Android 9，`javax.crypto` 自该版本起支持 ChaCha20-Poly1305）。

**加固过程中引入并修掉的缺陷**：新增握手往返后，岛在会话密钥就绪**之前**产生的事件会被静默丢弃——审批卡有补发机制所以没露馅，但活动/正文类事件直接丢失（e2e 中表现为「活动」那一段消失）。补了发送队列：未就绪时排队（上限 64，超出丢最旧），握手完成后先放行队列再补发待决卡。**这类"发了但没到"的问题不会报错，只能靠对端实证发现。**

验证：本地 e2e 四段事件流（活动 → 审批卡 → 正文 → 结束）完整通过，假手机日志确认「会话密钥已现协商（本次连接专用）」；单测 146 项全绿，新增 6 项覆盖 nonce 方向隔离、计数器往返、200 条消息无 nonce 重复、临时密钥双向一致、每连接密钥不同、数据密钥绑定静态密钥。

**仍未做（原审视清单中的中等项）**：Android 侧私钥仍存于应用私有 SharedPreferences（未 root 不可读，root 后可读），应以 Android Keystore 包一层；配对时的指纹核对仍是可选的，应改为强制确认才算配对完成。

**2026-08-10 v1.16 —— G3 双向会话交互**

手机不再只能批准，可以直接对某个会话说话。

**关键设计：走 `runAgentTurn(on:)` 而不是 `submit()`。** 后者绑定前台会话，手机发消息会把开发者在 Mac 上正看着的会话**抢走**；前者本就是会话参数化的（多会话改造时留下的入口，注释写明「后台会话改为置未读 + 通知/音效」），手机投递因此天然落在指定会话上，不干扰前台。**这是复用既有正确抽象，而不是新造一条提交路径。**

**新增两条协议消息**：

- `sessionList`（岛→手机）：手机要能对着一个具体会话说话，而不是只能干看着。列表只带 id/标题/忙闲，动态字段（活动、正文）在手机侧保留，合并而非覆盖；岛上已关闭的会话从列表消失。在手机上线（`hello`）与会话增删时推送。
- `userMessage`（手机→岛）：带 sessionId 与文本。空白消息在 Hub 侧丢弃；找不到对应会话也丢弃——**宁可不发，也不能落到错误的会话里**。

**手机端交互**：每张会话卡片底部一个输入框加发送键。**会话忙时禁用发送**——内核那轮还没结束，发过去只会排队；点发送后本地立刻置忙并显示「已发送，等待响应…」，不等岛回推，避免点了没反应的错觉。

验证：本地 e2e 全链路通过——手机收到会话列表 → 发送消息 → 岛侧回调收到并确认「双向会话：手机 → 岛 通路成立」；配对、前向保密握手、审批裁决、四段事件流均照常。单测 146 项全绿。

**待用户手测**：自检没有真实内核，因此「手机发消息 → 岛投进会话 → 内核真的跑起来 → 结果流回手机」这一整圈只在协议层验证过，需要在真岛上确认一次。

**2026-08-10 v1.17 —— 手机端改造为聊天客户端（方案 A + 系统返回手势）**

用户裁决：采用 mockup 方案 **A（会话列表 → 对话页）**，并要求对话页可右滑回列表。四版方案存于 `docs/mockups/mobile-chat-ui.html`。

**返回手势不自造**：用 back stack 语义 + `BackHandler`，HyperOS 的全面屏右滑天然映射过来。自己实现滑动交互既多余又难与系统一致。

**岛侧补齐三样此前缺失的数据能力**（没有它们，UI 做出来也是空的）：

- `sessionList` 扩充：除 id/标题/忙闲外，补 **preview（最后一条消息摘要）与 updatedAt**，列表页的第二行与时间列全靠它；在手机上线、turn 开始、turn 结束时推送。列表用 `displayTitle` 而非通知用的标题（后者单会话时故意返回 nil）。
- `historyRequest` / `history`：进入对话页时回填最近 50 条。**只带角色与正文**——附件、步骤树手机上不渲染，推过去纯属浪费带宽；单条截断 4000 字符。
- `newSession` / `sessionCreated`：手机新建会话走 `newBackgroundSession()`，**只建不切前台**——你在 Mac 上正看的会话不该被远程操作抢走。岛确认后手机直接跳进去。

**「发了看不到」已修**：手机发送后本地乐观上屏，不等岛回推；`history` 是权威快照，回填时整体覆盖本地（含此前乐观插入的），因此不会重复。助手正文按**全量覆盖**语义处理——岛推的是权威全文而非增量，追加会把同一段正文重复上屏。

**真机验证过程中发现并修掉的两个 Android 缺陷**：

1. **键盘弹出后顶栏消失、消息区被挤没。** 根因是 `AndroidManifest` 未声明 `windowSoftInputMode="adjustResize"`，系统默认整体上移窗口（adjustPan），此模式下 `imePadding` 不可能正确工作。补上后布局正常：顶栏在顶、消息区居中、输入框贴键盘。**这类问题在模拟器与不弹键盘的截图里都看不出来。**
2. 自动滚动用了 item **数量**而非**最后索引**，越界。

真机验证（连的是用户的真实岛，经公网 relay）：列表页状态点与预览、进入对话页、系统返回回列表、键盘布局，均正常。

**仍待手测**：发消息后「岛真的跑起来 → 正文流回手机 → 历史回填」这一整圈。我在验证时向真实岛发过一条 `hello`，未跟踪其结果。

**2026-08-10 v1.18 —— 「手机发消息无响应」根因：岛重启后会话密钥静默失效**

用户报手机发消息后一直「等待响应」、Mac 端毫无反应。诊断过程与结论：

**根因**：**一端重启后，另一端不知道。** 岛重启后其 `liveKey` 为空，而手机到中转的连接并未断开——它继续用重启前协商的密钥加密发送，岛解不开就**静默丢弃**。前向保密改造把会话密钥变成「每连接一份」，这条失效路径是随之而来的，只是当时没意识到：**连接活着不代表会话活着**。

**修法**：利用新加的 `peerStatus`——手机看到岛上线（或本地 `liveKey` 为空）就重新发起会话握手。这样任一端重启都能自动恢复，不需要用户干预。

**诊断中修掉的一个可观测性缺陷（它让我误判了一轮）**：relay 原先**先打印 `A → B` 再转发**，因此**一个对端都没有时也照样打印**，日志看起来像转发成功。改为打印实际送达数并在为 0 时标注「⚠ 无对端，已丢弃」。诊断工具说谎比没有工具更糟。

**新增 `peerStatus` 控制帧**：中转在任一角色上下线时向对端广播在线数。这是明文控制帧，不含任何业务内容，只回答「对面连着吗」，与端到端加密无关。手机据此：
- 列表页顶部区分「已连接」与「**中转已连，Mac 未上线**」——连上中转 ≠ Mac 在线，混为一谈会让岛掉线看着像一切正常；
- 对话页显示红色横幅「Mac 上的岛未连接，消息不会送达」并禁用发送，把静默失败变成明确提示。

**另一条运维教训**：开发用的自检进程（`WAI_NO_KEYCHAIN` 临时身份）会与真岛**同时占据中转的 island 角色**。中转转发给所有 island 是对的（解不开的自然忽略），但排障时会造成困惑——看到 `island=2` 要先想清楚哪个是真岛。

验证：本地 e2e 全链路通过；真机上手机显示「已连接」并正确拉到真岛的会话列表（会话名、时间均来自岛）。

**2026-08-10 v1.19 —— 消息投递改为有回执；实时刷新缺陷修复**

**1. 回复不实时刷新（已修）**：现象是「退出会话回首页、再进来过一会才出现回复气泡」。根因在 `LazyColumn` 用了 `items(count)` 重载——它**只依赖条数**。而助手正文是全量覆盖语义（替换最后一条），条数不变，列表就不重新生成 item，新内容不上屏；退出再进触发历史回填、整体替换，才让它重组。改为 `items(items = messages)` 按元素出项。滚动的 `LaunchedEffect` 同样不能只看条数，补上末条内容作为 key。

**2. 消息投递改为有回执**：此前 `onUserMessage` 找不到会话、会话忙、或回调未设置时**静默 return**，手机永远停在「等待响应」。现在回调返回失败原因，Hub 原样回执 `userMessageRejected`，手机据此恢复可发送并把原因显示出来（会话已关闭 / 正在重连内核 / 还在处理上一轮 / 岛尚未就绪）。**静默丢弃是这套链路反复出现的同一类问题**——前有审批卡不消解、后有会话密钥失效，共同点都是"发出去了但没人告诉你没到"。

**当前未决**：真机上从手机发出的 `1+1` 岛侧无产出——中转日志显示岛在收到后回了几条（活动/列表类）便静默，4 分钟无正文。已排除：会话不存在（历史回填正常，说明 id 匹配）、会话忙（列表状态点为空闲）。回执机制上线后可直接区分「岛拒收」与「岛收下但内核没产出」，下一轮据此定位。

**2026-08-10 v1.20 —— v1.19「未决」结案：助手正文挂在了一个只在例外情况下才触发的事件上**

v1.19 记的「岛收下了但没产出正文」不成立——岛一直在正常跑，**只是从来没把正文推给手机**。

**根因**：`AgentTurnTextAssembler.updateForRenderedText` 在「权威正文 == 已上屏流式文本」时返回 `nil`，因此 `item/completed` 在正常情况下**不产生 `.replaceText`**——该事件只在两者不一致时才发（引用链接解析、内容修正等）。而岛把 `publishAssistantText` 唯一地挂在 `.replaceText` 上，于是**一次正常问答，手机一个正文帧都收不到**。中转日志里那一轮的 4 帧（列表转忙、活动、turnEnded、列表转闲）正好没有正文，与现象完全吻合。退出重进能看到，是因为那条路径走的是 `historyRequest` → `history`，与实时通道无关。

**教训**：**镜像通道不能挂在优化过的"差异事件"上**。`.replaceText` 语义是"和你已经有的不一样"，只对本来就持有流式文本的岛成立；手机没有 token 流，对它而言这个事件等于随机丢帧。

**修法**：正文镜像改为从气泡读**当前全文**，挂在三个必然发生的点上——`.replaceText`（保留）、`.segmentSealed`（每封一段推一次，长回答不必等整轮结束）、`.done`（收尾，且排在 `turnEnded` 之前，保证手机先拿到正文再看到结束）。

**同时补上用户气泡镜像（新增 `userText` 线协议）**：此前在 Mac 上发起的轮次，手机侧只会出现一条没有提问的回答。手机自己发的那条已本地乐观上屏，按「末条为 user 且同文」去重。

**刻意不做逐字流式**：token 以 80ms 批次上屏，整轮镜像过去是几十帧，每帧还要单独加密过公网。手机看的是"做到哪了"和"答完了什么"，按段推全文已经够用。

验证：`swift test` 146 例全绿；两端已重新打包安装（岛需重启生效）。**待真机手测**：手机发消息 → 正文实时上屏，以及 Mac 上发起的轮次在手机侧同框显示提问与回答。

**2026-08-11 v1.21 —— 会话列表实时性、「＋新建」静默失败、状态镜像不全**

三个问题各有根因，共同点仍是**静默**。

**1. 手机列表不跟岛同步**：`publishSessionList()` 只挂在 turn 开始/结束、手机连上、手机新建这四处，**岛上自己新建/关闭/切换会话时一次都不推**。补到 `makeSession` / `closeSession` / `switchTo` 三个变更点（回收空闲会话走的也是 `closeSession`，一并覆盖）。另把 `publishSessionList` 的 `!sessions.isEmpty` 拦截去掉——岛上会话被回收光时，手机那边就该跟着空。

**2. 「＋新建」点了没反应 / 进去发消息报「不存在」**：并行会话上限默认 **3**，`makeSession()` 满员时**驱逐最久未动的空闲会话**。于是手机连点几次新建，先建的那个被挤掉，再进去发消息就撞上「该会话在 Mac 上已关闭」；而 3 个全忙时 `makeSession` 返回 nil，`createSession()` 里 `guard let id = onNewSession?() else { return }` 直接静默——就是「点了没任何反应」。

修法：`onNewSession` 改为返回 `MobileSessionCreation`（`.created(id)` / `.rejected(reason)`），新增 `sessionCreateFailed` 线协议，手机列表页弹出可关闭的提示条，写明「并行会话已达上限（N 个都在忙）」或「岛正在重连内核」。手机侧还补了一条：**会话已从列表消失时不再伪造一个 `ChatSessionInfo`**，改为显示「该会话已在 Mac 上关闭」并禁用发送——此前那行 `sessions[id] ?: ChatSessionInfo(id, null)` 让人可以对着一个已经不存在的会话一直打字。

**3. 状态比岛上少**：岛把工具动作渲染成处理过程树（`.step`，含 running→done/failed 与参数摘要），镜像给手机的只有 `.status` 那一行文案。新增 `step` 线协议逐行镜像（同 id 覆盖，与岛上同一套语义），对话页在正文下方画成单列过程；`userText` 兼作「新一轮开始」信号清掉上一轮的过程行。

`reasoning`/`agentMessage` 这类不属于 `stepTypes`，本来就不产生步骤行，两端一致。

验证：`swift test` 146 例全绿；两端已重新打包安装（岛需重启生效）。**待真机手测**：岛上新建会话手机是否立刻出现、手机「＋新建」满员时是否给出原因、处理过程是否与岛上逐行对齐。

**2026-08-11 v1.22 —— 手机历史会话列表**

并行会话上限（默认 3）撞满时 `makeSession()` 会驱逐最久未动的空闲会话，被驱逐的会话在盘上还有 rollout，但手机此前没有恢复入口——只能看见活着的那几个。补上历史列表后，「驱逐」不再等于「丢失」。

**岛侧**：新增 `archiveRequest` / `archiveList` 与 `resumeRequest` 两对线协议。

- 列表走 `SessionStore.listMeta()` 浅扫排序 + 只对要显示的那几十条 `enrich` 补标题。全量深扫 1.3s，绝大部分是为看不见的行付的；浅扫 0.12s。行里带 `live` 标记（该线程已在岛上打开着），手机点它是切过去而不是重复恢复。
- 恢复走新增的 `resumeBackgroundSession`。它与既有的 `importSession` 的关键区别是**全程不切前台、不展开岛**——远程操作不该抢走你在 Mac 上正看的会话（与「手机新建会话只建不切前台」同一条原则）。命中活动会话直接返回其 id；否则开新槽 `thread/resume` 转后台 + 填入解析好的记录。
- 成功后复用新建会话的回程（`sessionList` + `sessionCreated`），手机据此跳进去；失败复用 `sessionCreateFailed` 给出原因（找不到 / 上限满 / 正在重连内核）。

**手机侧**：列表页分「进行中 / 历史」两栏，历史按需拉取（不进这一栏不扫盘）。`sendEncrypted` 改为返回是否真的发出去了——密钥未就绪时此前静默丢弃，会让「加载中」永远转下去。`sessionCreated` 的处理补上 `requestHistory`：恢复回来的会话带着记录，不拉一次历史进去是空的。

**新增 10 例单测**，全部钉的是同一件事：**每条手机请求都必须有回音**。含回调未挂上时也要回话（`createSession` / `sendArchive` 无 handler 仍发失败/空列表）、拒绝要带原因、接受则不发回执。156 例全绿。

**待真机手测**：历史栏能否列出岛上的存档会话、点一条能否恢复并带着记录进对话页、已打开的那些是否直接切过去。

**2026-08-11 —— v1.20 ~ v1.22 真机验证通过**

开发者在真机上确认：

- **正文实时上屏**（v1.20）：手机发消息后回复即时出现，不再需要退出会话重进。
- **历史会话列表**（v1.22）：岛上的存档会话能列在手机「历史」栏，点击可恢复并进入会话详情。

v1.21 的会话列表实时性、「＋新建」失败回执、处理过程镜像随同一版本交付。

**2026-08-11 v1.23 —— 手机侧重连对齐岛侧：指数退避 + 唤醒触发**

手机侧原本是固定 3s 重连，岛侧是 1→2→4→8→16→30 指数退避，两边不对称。

**裁决：手机也退避，但补唤醒触发**。岛侧的退避是为一次真实事故加的（中转恢复时同时涌入 20+ 条岛连接），改回固定 3s 等于把坑重新挖开；而手机固定 3s 的代价在自己身上——没信号时每 3 秒唤醒一次射频是移动端最典型的耗电模式。退避在用户面前的副作用（打开 app 卡在 30s 那一档干等）由两个即时触发消掉：**切回前台**（`Activity.onStart`）与**网络恢复**（`ConnectivityManager.registerDefaultNetworkCallback`）。语义因此对齐：两边都靠事件抢时间，不靠轮询。

退避只在**确认连通**（收到对端消息）后清零——与岛侧同一条教训：在发起连接处清零等于没有退避。`wake()` 只在「正等着退避」时提前重连，连接在飞时不动，否则 WiFi/蜂窝切换会把它反复打断。

**过程中引入并修掉的一个回归（值得记）**：给 `openSocket` 加了 `socket?.cancel()` 之后，真机上出现 90ms 级的反复上下线。根因是**取消旧连接会触发旧 socket 自己的 `onFailure`**，而手机侧 `Listener` 没有身份校验，把它当成断线又排一次重连——重连再 cancel，自我延续。岛侧一直有 `self.task === task` 这道校验，手机侧没有；以前不 cancel 所以没暴露。改法是给连接编代次，被取代的那条连接的回调一律丢弃。

**顺带治掉每次连接握手两次**：`peerStatus` 到达时握手还在途中（`liveKey` 尚为空），于是又发一次。除了浪费一个往返，还有一段密钥算错的窗口——手机拿 ack#1 配的却是第二次的临时私钥，期间岛发来的帧全部解不开被丢。加 `handshakeInFlight` 后每次连接只握一次手。

真机验证：新版本连上后 60 秒内 `phone` 上下线事件 **0 次**（此前每次连接都有churn），中转日志显示单次 `sessionHello` → 单次 `sessionAck`。

**2026-08-11 v1.24 —— 源码目录扁平化 + 应用图标与应用信息**

**目录**：`app/src/main/kotlin/<反写域名>/waisland/` → `app/src/main/kotlin/waisland/`，Kotlin `package` 同步改为 `waisland`（目录与包名保持一致，避免 IDE 的不匹配告警）。

**`namespace` 与 `applicationId` 刻意保持反写域名形态不变**，原因有二：一是 Android 要求 applicationId 至少两段，`waisland` 单段非法；二是**改它等于换一个 app**——配对得来的静态密钥存在应用私有目录，换 id 会一并作废，得重新配对。代价是清单里的组件名要写全限定（`waisland.MainActivity`），以 `.` 开头会拼成不存在的类；`R` 随 namespace 生成，用到的地方显式 import。

**资源**：`app/src/main/res/` → `app-android/resources/`，`sourceSets["main"].res.srcDirs("../resources")` 指过去。

**图标**：minSdk 是 28（≥26），因此**只用自适应图标的矢量形态，零 PNG**。前景是刘海岛本体——黑色胶囊、右翼一只眼，用 `fillType="evenOdd"` 把眼睛做成真镂空，缩到最小尺寸也不糊；内容收在中心 72dp 安全区内。另附 `<monochrome>` 层，Android 13+/HyperOS 的图标主题化会用它。取色按 Pantone：岛体 Black 6 C `#101820`，底色 Cool Gray 1 C `#D9D9D6`。

**应用信息**：`android:label` 与通知渠道名改走 `strings.xml`（渠道名会出现在系统「通知管理」里，要能独立看懂）。

验证：`aapt2 dump badging` 显示全密度 `application-icon-*` 均指向 `mipmap-anydpi-v26/ic_launcher.xml`、label 为 Waisland；真机上应用信息页渲染正确（眼睛在右翼）。**配对完好**——重装后重连直接走 `sessionHello` 而非 `pairHello`，密钥未丢。

**一个自摆的乌龙**：`mv` 用了相对路径而当时 cwd 在 `app-android/`，把 `themes.xml` 与 `network_security_config.xml` 挪到了仓库根的 `resources/`，AAPT 立刻报资源找不到。已收回并删除误建目录。

**2026-08-11 v1.25 —— 安卓图标改为复用 Mac 端 wai-icon.svg**

原来那版胶囊图标是现画的，现改为直接复用 `Sources/Resources/wai-icon.svg`。

**必须栅格化**：该 SVG 用了 `feDropShadow`、`feGaussianBlur`、`<text>` 与多层径向渐变叠加，Android VectorDrawable 一个都不支持。本机可用的渲染器里只有 Chrome 无头能完整吃下它（`rsvg-convert`/`cairosvg`/ImageMagick 均未安装）。转换脚本 `tools/gen-android-icon.py`，改了 SVG 重跑即可。

**必须拆两层，不能整张塞进去**：自适应图标的遮罩会裁边角，整张进去会变成「圆里套一个圆角方」。背景层用原图的四层渐变矩形出血铺满（圆角交给系统遮罩），前景层把内容（胶囊 + WAI 本体 + WAI 字 + For You 药丸）等比缩进中心 72/108 安全区。脚本按注释标记从原 SVG 切片并复用其 `<defs>`，颜色不重复定义；标记消失时直接报错，不静默产出错图。出 5 档密度（108/162/216/324/432 px）。

**monochrome 层单独画**：主题图标要被系统单色重绘，渐变位图在那里没有意义。改用 WAI 本体的矢量剪影（水滴身 + 镂空面罩 + 两根触角），坐标直接取自原 SVG。**这意味着开着「统一图标样式」的机器上看到的是剪影而非完整画面**——关掉才会显示原图。

版本号推到 `versionCode=2 / versionName=0.2`（顺带让系统图标缓存失效）。

验证：`aapt2 dump badging` 显示 `application-icon-*` 全密度指向 `mipmap-anydpi-v26/ic_launcher.xml`、label `Waisland`、版本 0.2；本地把两层按圆形遮罩合成预览，与 Mac 端图标一致。**未做**：真机上的最终观感——设备当时停在锁屏，没有去解锁。

**2026-08-11 —— v1.24 / v1.25 真机验证通过**

开发者确认：源码扁平化与资源迁移后应用运行正常（配对未丢），桌面已显示复用自 `wai-icon.svg` 的新图标。

**2026-08-11 —— 路径修订：`Sources/` 已整体搬进 `app-desktop/`**

本文档正文写于搬迁之前，其中所有 `Sources/...` 字面量（`MobileBridgeHub` 所在目录、`wai-icon.svg` 等）
按「`docs/` 仅追加、严禁修改」原样保留，阅读时按 `Sources/` → `app-desktop/` 映射。代码与打包侧的引用
已全量同步，映射表与验证记录见 `docs/repo-layout-app-desktop.md`。

**2026-08-11 v1.26 —— 安卓侧两项安全加固：Keystore 包裹密钥 + 指纹核对改为强制**

清掉 v1.15 遗留的两条中等安全项，均在安卓端，岛侧零改动。

**1. 私钥落盘改经 Android Keystore 包裹**（此前是明文 Base64 进应用私有 SharedPreferences，root 后可读）：

- `BridgeStore` 新增 `KeyVault`：在 AndroidKeyStore 里生成不可导出的 AES-256 包裹密钥（**先试 StrongBox，缺席回退 TEE**），身份私钥、静态会话密钥、岛公钥一律 AES-GCM 包裹后才落盘，线格式 `iv(12) ‖ ciphertext ‖ tag(16)`，前缀 `ks1:` 区分新旧格式。
- **迁移对上层透明**：读到旧明文条目即原地换成包裹格式，已配对设备升级后不丢配对。
- **解不开视同未配对**：换机还原、清 Keystore 后包裹密钥已失，条目直接作废走重新配对——这正是想要的语义（身份密钥不该随云备份克隆到第二台设备），Android 默认 allowBackup 的风险随之消解。

**2. 指纹核对由摆设改为强制闸**：此前 `pairAck` 一到就落盘完成配对，`islandFingerprint` 算出来了但 UI 根本没用它。现改为：

- 收到 `pairAck` 只解密**不落盘**，配对材料挂在内存里，界面进「核对指纹」页——指纹据岛公钥现算，不信 ack 里自带的字符串。
- 用户比对 Mac 设置「移动设备」里的本机指纹（两端格式同为 4 组 4 hex），点「一致」密钥才落盘、配对才算完成；点「不一致」全部弃掉且提示去 Mac 吊销刚出现的设备。
- 防的是**配对码泄露后的中间人**：码本身是 ~100 bit 预共享密钥，正常时中转伪造不了 `pairAck`；但码被偷拍/旁窥后，持码者可对两头分别完成握手，此时两端指纹必然对不上——这道人工闸拦的正是这个场景。岛侧本来就是「先登记设备、手机侧把关」，协议零改动。

版本推到 `versionCode=3 / versionName=0.3`。

验证（2026-08-11）：`./gradlew assembleDebug` 通过，`aapt2 dump badging` 确认 0.3 出包；两项均无法在本机运行验证（AndroidKeyStore 只在真机上有）。**待真机手测**：旧版升级后配对不丢（明文条目迁移）、解除配对后重新配对会先进指纹确认页、确认后链路照常。

**2026-08-11 v1.27 —— v1.26 真机验证：按读迁移有死角，已修**

手机开无线调试后可远程 `adb connect`，本轮验证全程无 USB。

**实测抓到一个真缺陷**：装上 0.3 首次启动后检查存储，三个密钥条目只有 `sessionKey` 换成了 `ks1:` 包裹格式——迁移是**按读触发**的，而已配对设备的正常路径只读 `sessionKey`（`isPaired` 判断），`privateKey` 只在配对握手时才读、`islandPublicKey` 落盘后根本没人读。结果就是**最该保护的长期私钥恰好永远轮不到迁移**。修法：`BridgeStore` 初始化时主动把三个条目各 decode 一遍，借既有的读时迁移路径完成包裹。

检查存储格式用的是「只匹配条目名与 `ks1:` 前缀、不输出值」的 grep——迁移前的条目还是明文密钥，整文件 cat 出来等于把私钥打进终端日志。

**真机验证结果（小米 15，升级安装不清数据）**：修复后三个条目全部 `ks1:` 包裹；无崩溃、无「会话握手应答解不开」告警；常驻通知显示「已连接到 Mac」——证明包裹密钥 wrap/unwrap 往返无损，且与真岛经公网中转完成了会话握手。**明文迁移这条验收通过，配对未丢。**

**仍待开发者手测**：指纹确认页。验它必须解除现有配对再重配（要动真实配对关系，且需在 Mac 上生成配对码），不适合远程代做。

**2026-08-11 —— v1.26 指纹确认页真机验证通过，两项加固验收全部收口**

开发者手测：解除配对 → 重配 → **先弹「核对指纹」页** → 与 Mac 设置页比对一致 → 确认后配对完成，链路照常。adb 侧复核：重配后三个密钥条目均为 `ks1:` 包裹（新写入走的直接是包裹路径），常驻通知「已连接到 Mac」，logcat 无告警。

**顺带解释一个观察**：重配后 Mac 设备列表没有出现旧设备——`register` 按**公钥**去重覆盖，而手机解除配对只清会话密钥、长期身份私钥保留，公钥不变，旧条目被原地替换。这是设计行为，同一台手机重配永远只占一行，也省掉手动吊销死条目。

v1.26 的两项验收（明文迁移不丢配对、指纹强制确认）至此全部真机通过。移动桥接安全面剩余遗留仅 A4（锁屏 30 分钟送达重测）与 v1.12 缺陷二（首次批准 ~2s 延迟定位）。

**2026-08-11 v1.28 —— 锁屏送达实证 + 可复用送达测试钩子，A4 收口**

用户裁决：锁屏连接存活已由 v1.11 证明（32 分钟不掉），不必重复等 30 分钟；未验证的只剩「**卡片能否送达锁屏中的手机**」。本轮把它测掉。

**先排除了一条歧路**：想给锁屏手机发合成测试卡，自检机制（`WAI_MOBILE_BRIDGE_CHECK`）走不通——它要求手机重新配对，会顶掉与真岛的静态密钥，且手机锁着没法点配对。更根本的：前向保密下手机只认与真岛当前连接现协商的 liveKey，**任何第三方进程都伪造不了卡**——安全设计在正确工作，测试只能从真岛进程内部发起。

**新增测试钩子**（岛侧，复用既有 `waisland://` URL scheme 路由）：`open "waisland://mobile-bridge-test-card"` 让正在跑的岛向已配对手机镜像一张合成审批卡。三条安全约束：内容**固定不吃参数**（不许成为向手机塞任意文本的通道）；裁决回调只记日志、不执行任何东西；**120 秒无人裁决自动 `settleApproval` 收回**，不留悬挂卡。这是长期可复用的送达回归工具，后续厂商推送（P3）调优也用它。

**实测（小米 15，锁屏 20 分钟后触发，经公网中转）**：

| 时刻 | 事件 |
|---|---|
| 15:59 | adb 熄屏（Dozing），通知基线干净 |
| 16:19:58 | Mac 上 `open waisland://mobile-bridge-test-card` |
| 16:19:59 | **锁屏手机通知落地**（dumpsys `when=` 取证，标题「执行命令　等待批准」、正文为测试命令原文） |

**岛 → LA 中转 → 锁屏手机全程约 1 秒**。结合 v1.11 的 32 分钟存活，「息屏后长时仍能收到审批卡」的 A4 验收闭环。剩余 A4 尾巴仅厂商推送兜底（P3，视更长时间尺度的实测再定）。

**新增需求（用户提出，记录未做）**：
1. **锁屏界面显示进行中会话的状态**——前台服务常驻通知已承载活动文案（v1.13），待确认其锁屏可见性与样式（渠道锁屏设置 / `setVisibility`），必要时升格为进度样式通知。
2. **审批卡在通知上直接批准/拒绝、无需解锁**——加通知 action 按钮直达裁决。安全取舍要想清楚：不解锁即可批准意味着拿到手机的人就能批卡，应做成可选项，或对高危种类要求先解锁（`setAuthenticationRequired`，API 31+）。

**补充验证（同日）**：120 秒超时自动收回同样实证通过——超时后锁屏手机活跃通知列表里审批通知消失、仅剩常驻连接通知（dumpsys 取证），钩子「下发 → 1s 送达 → 超时收回」全生命周期闭环，全程手机未解锁。

**2026-08-11 v1.29 —— D9 裁决：锁屏仅展示、不可审批；锁屏状态效果图出稿**

**D9（用户拍板）**：锁屏界面**不提供任何审批入口**，只展示进行中会话的工作状态——v1.28 记录的「通知上直接批/拒」需求否决，安全取舍（拿到手机 ≠ 有权批准）压过便利性。审批必须解锁进应用。

效果图落 `docs/mockups/lockscreen-status.html`，四状态帧覆盖完整生命周期：

| 状态 | 锁屏表现 |
|---|---|
| ① 空闲 | **零打扰**：常驻通知维持 MIN，锁屏完全不出现 |
| ② 进行中 | 一条实况通知，**每个进行中会话一行**（会话名 + 当前活动，与岛内活动标签同源），原地刷新不响铃 |
| ③ 等待批准 | 审批卡照常送达（命令原文可见），**刻意无按钮**；实况里该会话行转「等待批准」 |
| ④ 完成后 | 终态各一条摘要（成功 ✓ / 出错 ✕），点按解锁直达会话；无会话在跑则回到 ① |

实现注记（写进 mockup）：四渠道拓扑 `ongoing(MIN)/live(LOW,新增)/approval(HIGH,不加 action)/done(DEFAULT)`；实况数据全部来自岛已镜像的 sessionList/activity 流，**安卓侧零新协议**；渠道重要级建好后 app 不可改，实况必须独立新渠道；Android 16 Live Updates 留作增强不作依赖。

完成：效果图 + 渠道设计（2026-08-11）。验证：待用户过目效果图定稿后进入实现。

**2026-08-11 v1.30 —— 锁屏设计返工：多通知方案否决，改为「单卡演进」**

用户否定 v1.29 的设计（空闲零打扰 + 实况/审批/终态各自独立通知）。明确要求：**空闲态也要有设计过的常驻卡片，后三个状态全部基于这张基准卡做加法与变形**（不新弹、不增删卡片），且**状态栏样式随状态联动**。

效果图已重写（同文件 `docs/mockups/lockscreen-status.html`）：

- **① 空闲 = 基准卡**：一行连接状态（Waisland · 已连接到 Mac），收成最薄的一条；状态栏一枚灰色岛标胶囊。
- **② 进行中**：同一张卡头部换色、身体长出会话行（每个进行中会话一行：会话名 + 当前活动）；胶囊转蓝色转圈 + 会话数。
- **③ 等待批准**：卡顶插入琥珀审批段（命令原文 + 「解锁后批准」提示，无按钮），对应会话行转橙；胶囊转琥珀「等待批准」。响铃由既有 HIGH 渠道的瞬态横幅负责，settle 即撤。
- **④ 完成后**：会话行换成终态行（绿 ✓ / 红 ✕ + 一句摘要），头部与胶囊回落连接态；解锁查看或超时后收回基准形态。

实现映射：常驻通知升 LOW · VISIBILITY_PUBLIC + 自定义 RemoteViews 同 id 原地更新；渠道重要级不可改，需换渠道 id 重建；状态栏基础版 = smallIcon 随状态换，HyperOS 焦点通知胶囊留作增强。数据源仍是岛已镜像的事件流，零新协议。

完成：单卡演进版效果图（2026-08-11）。验证：待用户过目定稿。

**2026-08-11 v1.31 —— 锁屏状态实现落地；HyperOS 平台约束实证，「常驻卡上锁屏」封死，超级岛列为后续计划**

样式定稿（配色全部换 Pantone 基准：279C/137C/7479C/178C/Black 6 C）后按单卡演进实现，安卓 0.5。**实机逐档排除后确认平台硬约束，据此调整落地形态。**

**实证过程（小米 15 / HyperOS，全程 adb 截图取证）**：

1. 单卡（自定义 RemoteViews + FOREGROUND_SERVICE 常驻）以 LOW 发布——锁屏不显示；
2. 升 DEFAULT 并静音——仍不显示，且被 MIUI 归入「更多通知」；
3. 用户开启 per-app「锁屏通知」权限——**HIGH 审批横幅立刻可上锁屏**，常驻卡仍不显示；
4. 锁屏期间全新发布（排除「只显示新到」机制）——仍不显示；
5. 补 contentTitle/Text 标准字段兜底——仍不显示；
6. 注入 `miui.focus.param`（实况窗裸参数）——被忽略。查官方文档定案：**焦点通知/超级岛需邮件申请 + 场景审核 + 设备白名单**（dev.mi.com pId=2132/2146），侧装应用无路。网易云的锁屏常驻卡是 MediaStyle 媒体特权，伪装成播放器不可取。

**结论：HyperOS 不给第三方常驻通知上锁屏，锁屏只认「事件通知」。** 落地形态调整（0.5 已实现并装机）：

| 面 | 最终方案 |
|---|---|
| 下拉通知栏 | 单卡演进完整保留（状态行 + 审批段 + 会话/终态行，Pantone 四色，状态栏小图标四态换装） |
| 锁屏 · 等待批准 | HIGH 横幅**持续到裁决**（撤掉 15s 自撤；它就是锁屏上的审批呈现）。实测：T+8 送达显示、T+90 仍在、120s settle 后消失 |
| 锁屏 · 完成/出错 | 新增 `bridge.done` 渠道发普通事件通知（✓/✕ + 一句摘要，点按/打开应用即清），与卡内终态行同源同清 |
| 锁屏 · 进行中常驻 | **待超级岛/实况窗接入**（用户裁决列为后续开发计划：需向小米申请，材料含完整上岛方案与各节点效果图） |

常驻卡渠道回安静档（`bridge.card.v3`，历代渠道 id 已清理）。遗留一项：MIUI 智能归类仍把常驻卡折进「更多通知」（与旧版 MIN 渠道行为不一致），app 侧无公开 API 可控，需用户在系统通知设置里对 Waisland 关闭智能归类/设为重要——已告知操作路径，若系统无此开关则接受现状（下拉可见性不受影响）。

验证：0.5 真机装机；审批横幅锁屏三点计时实证（上、在、消失）；渠道拓扑 dumpsys 核对；终态通知待真实会话首次跑完后顺带验证。

**2026-08-11 v1.32 —— v1.31 结论修正：不是平台封死，是「更多通知」智能归类；单卡演进在锁屏完整成立**

用户在系统里把 Waisland **移出「更多通知」归类**后，常驻卡直接出现在锁屏——v1.31「HyperOS 不给第三方常驻通知上锁屏」的结论**错误**，真正的拦截者是 MIUI 智能归类（归入「更多通知」的通知同时被锁屏隐藏，两者同源）。此前 6 步逐档排查全部做在归类未解除的前提下，所以每档都"实证失败"——**变量没隔离干净：漏排了归类这一层**。教训：系统行为排查前先把用户可见的分类/权限面全部枚举掉，再谈平台机制。

**0.6 随之回归原设计**：撤销 v1.31 的妥协——删除 `bridge.done` 独立终态通知（用户实测反馈它破坏单卡语义），终态回到卡内 ✓/✕ 行；审批横幅恢复 15 秒瞬态（响铃归横幅、持续展示归卡，卡在锁屏可见后横幅长挂只是重复）。

**锁屏实测闭环（0.6，全程截图取证）**：

| 状态 | 锁屏表现 | 结果 |
|---|---|---|
| ① 空闲 | 卡显示「已连接到 Mac」 | ✅ |
| ③ 等待批准 T+8 | 卡变形为琥珀「1 张卡等待批准」+ 瞬态横幅（命令原文） | ✅ |
| ③ T+33 | 横幅已自撤，卡仍持续「等待批准」 | ✅ |
| settle 后 | 卡回落基准形态 | ✅（沿用 v1.31 计时法） |

锁屏渲染用的是系统简化行（title/text 兜底字段），完整自定义卡在下拉通知栏——这正是设计稿「单卡演进」的锁屏形态。**② 进行中与 ④ 终态行待真实会话顺带验证**（协议路径与 ③ 同源，风险低）。超级岛适配维持后续开发计划（能给状态栏胶囊与更富的锁屏卡）。

**需要用户做的一次性设置**（新装机时）：通知权限 + 锁屏通知允许 + 移出「更多通知」归类。这三步 app 侧均无 API 可代劳，应写进配对完成后的引导页——记录为待做项。

**2026-08-12 v1.33 —— 通知改版：接入 Android 16 Live Updates，常驻卡永久展开 + 状态栏胶囊，安卓 0.7**

用户两点需求：① 通知栏/锁屏的常驻卡改为**永久展开态**，且尽量不用默认通知卡样式；② 状态栏（未下拉）在应用 icon 右侧加状态——空闲「已连接」、有会话按状态给彩色圆点。

**前提变化：手机已从 HyperOS 2（Android 15）升级 HyperOS 3（Android 16 / SDK 36）**，AOSP 16 原生带 Live Updates（提升常驻通知 + 状态栏胶囊），不再依赖小米超级岛白名单申请。实测 `canPostPromotedNotifications()=true`——HyperOS 3 默认放行第三方 Live Updates。

**提升资格是实机反编译定的案**（SDK android.jar 与实机框架行为不一致；拉 `/system/framework/framework.jar` 反编译 `hasPromotableCharacteristics`）：

1. **自定义 RemoteViews 与提升互斥**（`containsCustomViews()` 一票否决）→ 撤掉全部自定义布局，卡体改用系统模板 + BigText 着色行（ForegroundColorSpan/等宽 span 在锁屏与下拉都保留渲染）；
2. 实机走 `ui_rich_ongoing` 新判定（aconfig 解码确认两个 flag 均 ENABLED）：必须显式放 extra `android.requestPromotedOngoing=true`（SDK 36 jar 尚无此方法，直接放同名 extra），且**不能 setColorized**——与 AOSP r02 源码的旧判定（要求 colorized）恰好相反；
3. style 白名单：null / BigTextStyle / CallStyle / ProgressStyle。

**0.7 落地**：渠道 `bridge.card.v4`（LOW；MIN 不够格提升且渲染被压缩）；`setShortCriticalText` 四态胶囊文案（已连接 / N 进行中 / 待批准 / 已完成，混合态「◍N ✓M」）；smallIcon 四态换装保留；36 以下设备回退 colorized 状态色卡。审批 HIGH 横幅瞬态、终态卡内行、120s settle 均不变。

**实测闭环（小米 15 / HyperOS 3，全程截图取证）**：

| 面 | 表现 | 结果 |
|---|---|---|
| 状态栏胶囊 | 超级岛位白胶囊「✓ 已完成」；dumpsys 确认文案随态切换 已连接→待批准→已完成 | ✅ |
| 下拉通知栏 | 卡被置顶且**默认全展开（无折叠箭头）**，卡底为超级岛专属深色样式，绿 ✓ span 保留 | ✅ |
| 锁屏 · 完成态 | 卡第一位、BigText 全文展开（不再是旧版单行精简） | ✅ |
| 锁屏 · 审批变形 | 琥珀 ●「执行命令 · 送达测试」+ 等宽命令 + 🔒 提示 + 绿 ✓ 终态行同卡共存；瞬态横幅伴发 | ✅ |
| 横幅自撤 | T+85s 横幅消失、卡持续 | ✅ |
| settle 回落 | 120s 后卡回「1 个会话完成」、胶囊「已完成」 | ✅ |
| 空闲态 | 锁屏卡「已连接到 Mac」、胶囊「已连接」 | ✅ |

**限制与裁决**：胶囊由系统渲染（白底黑字单色），**逐会话彩色圆点进不了状态栏**——一条通知一个胶囊，文案是纯 String；要逐会话彩点只能一态一通知，破坏单卡设计，不做。彩色语义保留在卡内字形位与胶囊文案计数。v1.32 的「移出更多通知」一次性设置在提升通知上是否仍必要待观察（提升通知有独立的 Live Updates 面板开关，用户可在系统里关）。

完成：安卓 0.7 装机 + 上表实测（2026-08-12）。验证：胶囊/下拉/锁屏三面截图 + dumpsys `PROMOTED_ONGOING` flag 核对。遗留：② 进行中会话行待真实会话顺带验证；解锁态主屏胶囊「已连接」待用户过目。

**2026-08-12 v1.34 —— 超级岛五态设计稿：摘要态 + 展开态，按小米官方规范排版**

用户启动超级岛消息提示优化：为五个状态（空闲/进行中/等待批准/完成/混合态）分别设计未展开（摘要态）与展开两种形态。排版依据 dev.mi.com 官方规范（摘要态设计规范 pId=2143：大岛以摄像头分 A/B 区、A 区方图标+大字≤4 中文字、B 区≤2 段文本、超长变小字→裁切；展开态设计规范 pId=2142：模板制不许自行拼接、圆角=尺寸 1/4、富文本可变色、识别图形≥96×96px）。

设计要点：五态模板映射＝空闲(摘1/展2)、进行(摘5+进度文本/展6+进度2 不定条)、待批准(摘2/展10+按钮3)、完成(摘2/展2)、混合(摘2 富文本两段/展6 富文本主文本)；大字五个全部≤4 字（已连接/进行中/待批准/已完成/2 会话）；命令原文只进展开态；**展开态按钮只做深链进应用审批卡，不在岛上直接批/拒**（延续 D9）；优先级 待批准＞进行＞混合＞完成＞空闲；另附小岛降级五形态（图标/图标+数字）。落地两级：目标=焦点通知正式接入（场景提报→方案审核→测试包→权限），过渡=现行 Live Updates 字段一一对应（A 区大字≈shortCriticalText）。

完成：设计稿 `docs/mockups/superisland-status.html`（2026-08-12）。验证：排版逐条对照官方规范；待用户过目定稿。

**2026-08-12 v1.35 —— 超级岛五态设计定稿并落地过渡形态，安卓 0.8**

v1.34 设计经两轮迭代定稿（①空闲/混合 A 区与展开态识别图形统一换应用 icon；②进行中动态图标定为 aicss.dev orbs 的 C2 环形点阵——8 点环亮点逆序巡回 2s 周期，选它兼因亮点巡回天然分解为 8 帧、与超级岛「原地更新换帧」通道对齐）。用户批准后按注记的字段映射落地 Live Updates 过渡形态：

- 胶囊文案（≈A 区大字）：混合态「◍N ✓M」改为「N 会话」，终态数排除again-busy会话防双计；
- smallIcon：进行中换 C2 环静帧（帧动画留给正式通道）；混合态改应用字形（与空闲同岛标）；
- 审批态加「去批准」action——**实测 action 不破坏提升资格**（`PROMOTED_ONGOING` 与 `actions=1` 共存），且 HyperOS 自动把按钮染成通知主色琥珀（正好是设计稿 137C 按钮效果）；按钮只深链进应用审批卡，不直接批/拒（D9 延续）；
- 空闲卡补次文本「端到端加密 · 中转在线」（设计稿展开态①的次文本）。

完成：安卓 0.8 装机 + 实测（2026-08-12）。验证：审批触发→卡带琥珀「去批准」+ 胶囊「待批准」截图取证；120s settle 回落后 dumpsys 核对胶囊「已连接」+ 次文本上卡。遗留：进行中 C2 环静帧与混合态「N 会话」待真实会话顺带过目；超级岛正式接入（A/B 区模板/帧动画/彩色 B 区）待小米申请通道，设计稿 `docs/mockups/superisland-status.html` 即提报素材。

**2026-08-12 v1.36 —— 超级岛图标实证补丁：真彩 app icon 上岛，空闲态大胶囊为系统策略不画**

用户指出超级岛中的图标没换成应用 icon（v1.35 只换了单色岛标字形——当时按 AOSP 惯例假设 smallIcon 必被单色蒙版）。三组实机对照定案：

1. **彩色位图 smallIcon 在 HyperOS 状态栏真彩存活**（不套单色蒙版），运行时用 PackageManager 取自适应图标合成 96px 圆角 1/4 位图即可；
2. **空闲态不出「图标+文字」大胶囊是 HyperOS 展示策略**：提升资格与 PROMOTED_ONGOING flag 都在、shortCriticalText 就位，但 SystemUI 只在活动态（审批/完成等）画大胶囊——resource 图标对照组同样无胶囊，与图标类型无关；
3. 恢复位图后空闲态呈现为**摄像头小岛 + 真彩 app icon**（截图取证），恰好等于设计稿的「小岛降级」形态。

落地（0.8 补丁）：空闲/混合态 smallIcon=真彩 app icon 位图（缓存合成）；审批/进行/完成维持语义字形（挂锁/C2 环/对勾）。完成并实测 2026-08-12。验证：位图/resource 两组对照截图 + dumpsys flag 核对。

**2026-08-12 v1.37 —— 展开态右侧识别图形补上：largeIcon=真彩 app icon**

用户指出展开态（下拉/锁屏的 promoted 卡）没有 icon——v1.36 只改了 smallIcon（状态栏位），设计稿的「展开态右侧识别图形」对应的是通知 largeIcon 槽位。补上 `setLargeIcon(真彩 app icon)`（合成位图提到 192px 兼顾 3x 密度），五态统一。实测：卡右侧出现圆角真彩 WAI 图，与设计稿展开态一比一；largeIcon 不影响提升资格（PROMOTED_ONGOING 保持）。完成并截图取证 2026-08-12。

**2026-08-12 v1.38 —— 卡头图标溯源定案：HyperOS 用启动器图标再加工，smallIcon 影响不了；通知位换圆形机器人徽标**

用户反馈展开卡头部图标丑且非真实 icon。两轮对照定案：smallIcon 从全图位图换为专制徽标后**卡头纹丝不动**——**HyperOS 通知卡头图标=启动器图标的系统再加工**（自动取色浅垫底+圆形裁切），与 smallIcon/largeIcon 无关，app 侧无 API 可改。卡头观感差的根因是**启动器图标前景层构图**：整套品牌排版（岛条+机器人+WAI 大字+For You 胶囊）被圆裁缩小后糊成一团。

顺带完成：新增 `drawable-nodpi/ic_stat_wai.png`——从前景层高清抠出 WAI 机器人水滴合成的**圆形通知徽标**（深空底+机器人+光晕，无文字，抗缩小抗圆裁），空闲/混合态 smallIcon 换用之（状态栏小岛位比整图缩小清晰得多）；largeIcon 维持全图。完成并实拍 2026-08-12。待决：卡头要好看只剩一条路——重构启动器图标前景层（机器人放大居中、去小字），会改变桌面图标外观，属品牌决定，待用户裁决。

**2026-08-12 v1.39 —— 手机端图标改版：去机器人，岛条+WAI+For You 紧凑重排；全链路图标身份统一**

用户裁决手机侧启动器图标构图：去掉机器人水滴，保留岛条+「WAI」大字+「For You」胶囊。落地：

1. `tools/gen-android-icon.py` 重构手机前景构图——从 wai-icon.svg 剔除机器人段，WAI/For You 上移补位（包围盒 108–638），缩放增加宽度约束防岛条出安全区；实测 56px 下「WAI」仍清晰（旧版机器人海报构图在此尺寸糊成一团）。Mac 端 SVG 不动。
2. monochrome 主题化剪影层同步换身份：岛条+三点（evenOdd 镂空）。
3. 通知圆徽 `ic_stat_wai.png` 重做为新身份：深空底+岛条+大 WAI（For You 在 24px 不可辨，刻意不进徽标）。
4. **largeIcon 弃用 `getApplicationIcon`**——实证 HyperOS 主题引擎会把它替换成「粉底+圆裁」的主题化版本；改用自有圆徽资产，展开卡识别图形终于干净（实拍：圆徽完整上卡，无系统再加工）。runtime 合成函数删除。

另记一条系统时序：force-stop 重启后 SystemUI 对 promoted 卡有分钟级的「重挂延迟」（通知与 flag 都在、下拉暂不画、稍后自愈）——排障时先等再查，别误判丢卡。完成并实拍 2026-08-12。验证：新桌面图标五档尺寸预览、下拉卡头/识别图形放大截图、PROMOTED flag 核对。

**2026-08-12 v1.40 —— 桌面图标与圆徽同构图定稿；主题图标包双重圆裁实证**

用户裁决：桌面图标改成与通知圆徽相同样式。落地：生成脚本前景直接改用圆徽同源构图（岛条+大字 WAI，去 For You；背景滤掉金色光斑与圆徽同底）。实测踩到新约束：**HyperOS 主题图标包会在自适应遮罩之外再做一次圆形裁切**（双重裁切），占满安全区的内容会被切边——前景缩放再收 0.8 让内容内切进圆后完整。最终三个位置身份统一：桌面（主题包粉底圆内岛条+WAI）、通知卡头（同款圆裁内容，蓝色空环消失）、展开卡识别图形（自有圆徽原样）。完成并实拍 2026-08-12。验证：桌面/卡头/识别图形三处放大截图。

**2026-08-12 v1.41 —— 展开超级岛左图标破案并修复：它是 smallIcon 的剪影，镂空字形显形**

用户追问展开超级岛左侧图标（蓝环黑饼）能否改。对比两轮截图定案：图标中心形状随 smallIcon 从方形位图→圆徽同步由「圆角方」变「圆」——**展开超级岛左图 = smallIcon 的 alpha 剪影**（深色化+垫蓝底），实心圆盘剪影自然是饼。修法：smallIcon 改为**透明底字形**（岛条+渐变 WAI，无底盘）——剪影面显形状、真彩面显彩色，一张资产两面成立。资产拆分：`ic_stat_wai.png`=字形（smallIcon 空闲/混合），新增 `ic_badge_wai.png`=圆盘徽（largeIcon 识别图形）。

实拍闭环：小岛降级位（大岛被他应用占位时）= 黑圆内真彩「岛条+WAI」；展开超级岛左图 = 蓝底深色字形剪影清晰；右侧识别图形圆徽照旧。至此手机端图标四个表面（桌面/卡头/超级岛小岛/展开左图+识别图形）全部有形有款。完成并实拍 2026-08-12。

**2026-08-12 v1.42 —— 卡内会话/终态行改两行排版，内容截 18 字**

用户指定新行式：`字形+标题`（粗体大字）一行，内容缩进小一号（RelativeSizeSpan 0.85）一行，内容最多 18 字（超长截断加省略号；单行兜底面同步截断）。适用进行中/等待批准/终态全部行；审批段与总标题不变。若系统剥掉字号 span 则退化为同字号两行，不破版。完成 2026-08-12；验证：构建装机，行式待下次真实会话上屏过目。

**2026-08-12 v1.43 —— 终态已读同步（Mac 读过=手机静默退场）+ 标题/正文截断调参，安卓 0.9**

用户两点：①卡内标题只显示 8 字（岛侧 displayTitle 截断）→ 放宽 14 字；正文 18 字略多 → 16 字。②终态行堆叠问题：Mac 读过的完成会话手机仍挂着；且手机打开 app 就把全部终态一键清空（0.6 起的 onStart 清空过于粗暴——没点进详情也算读，语义错）。

落地：

- **岛→手机新事件 `sessionRead`**：三个信源——ChatSession.unread 未读→已读的 didSet（切到该会话/关闭后接管）、前台完成即已读分支（与 SessionReadMarks 同点）。手机收到即撤对应终态行。
- **手机侧读语义对齐 Mac 未读点**：删除 onStart 全量清空；点进会话详情（含新建直进）才 markSessionRead 那一条。30min TTL 仍兜底。
- **标题 14 字走独立字段**：ChatSession.mobileTitle（14 字）供 sessionList/activity/审批卡镜像；Mac 岛上 chip 的 displayTitle 维持 8 字排版不动。正文截断 StatusCard.clip 18→16。

完成：安卓 0.9 装机、岛 release 重打包（2026-08-12）。验证：双端编译过；已读链路待岛重启后真实会话验证（Mac 切进完成会话→手机终态行应即时消失）。

**2026-08-12 v1.44 —— 问答卡（request_user_input）镜像到手机，与审批卡同级，安卓 0.10**

用户指出问答卡（WAI 想了解一些信息）没进手机侧。全链路落地，语义与审批卡完全对齐（先答者生效）：

- **岛侧**：Hub 新增 `pendingInputs` 登记 + `userInputRequested/userInputSettled` 事件 + `applyRemoteUserInput`（respond 幂等，本机先答则手机收 settled 消卡）；`ChatSession.pendingUserInput` 加 didSet 单点收口（照抄 pendingApproval 的设计——本机答完/中止/被顶替都自动通知手机消解）；重连 resendPending 连问答卡一起补发；transport 收 `userInputAnswer`。
- **手机侧**：`InputCard/InputQuestion/InputOption` 数据类；对话页 `InputCardView`（单选选项行=RadioButton+label+描述，无选项=自由文本框、secret 走密码输入；全部答完才可提交）；HIGH 瞬态横幅「{header}　等你回答」；状态卡新态「N 个问题等你回答」/胶囊「待回答」（优先级在待批准之后）、问答段与审批段同槽、深链按钮「去回答」。
- **测试钩子**：`open "waisland://mobile-bridge-test-input"`（固定两选项、答案只记日志、120s 自动收回），与审批测试钩子同款约束。

完成：双端构建，安卓 0.10 装机，岛 release 重打包（2026-08-12）。验证：待岛重启后用测试钩子走通（横幅/状态卡/应用内作答/岛侧日志收到答案），及真实会话计划模式问答。

**2026-08-13 v1.45 —— 手机端 UI 整体黑色系改版启动：三方向效果图出稿**

用户裁决：现浅紫版六屏（配对/核对指纹/列表进行中/历史/会话/审批）整体重设计为黑色系，参照 `docs/UI/apple-DESIGN.md`（Apple 暗色面法则）与 `docs/UI/vercel-DESIGN.md`（工程黑白/等宽技术层），配色继续锚定 Pantone。三方向各出全六屏：

- **A 墨紫 Ink Violet**：Black 6 C 蓝黑三阶面（无描边、面色差分层）+ 265 C 主紫 + 2635 C 文链，胶囊按钮、气泡对话——现品牌直接入夜，认知连续。
- **B 碳黑 Carbon Mono**：OLED 纯黑 + 发丝线分层 + 白底黑字主按钮（黑白极性翻转），品牌色退场只留语义四色；命令/指纹/relay/元数据全等宽字。
- **C 岛屿玻璃 Island Glass**：深空黑 + 顶部连接蓝微光 + 暗玻璃卡 + 全胶囊形制，唯一主色 279 C 连接蓝（与通知胶囊同源）+ 2975 C 冰蓝文链。

三方向共用裁决：语义四色（279 C/137 C/7479 C/178 C）不动与通知锁屏体系同源；列表升级状态点+活动行；会话详情渲染 Markdown、工具调用做步骤行（参照 aicss.dev agent 组件模式）；审批卡琥珀描边。

完成：效果图 `docs/mockups/mobile-dark-redesign.html`（2026-08-13）。验证：待用户过目选定方向（或指定杂交）后落地 Compose 主题与六屏改版。

**2026-08-13 v1.46 —— 用户定案 B「碳黑」（主按钮/气泡降灰）并落地，安卓 0.11**

用户裁决：选 B，明确**不喜欢紫色**；追加修订——白色大按钮与用户气泡突兀，收进灰阶（主按钮 Cool Gray 11 C #53565A 白字、用户气泡 Neutral Black C #222223 加发丝线）。效果图同步改版后落地：

- **Theme.kt（新增）**：`Wai` 色表（OLED 纯黑底 / #0A0A0A 卡面 / #141414 内衬 / 232323·2E2E2E 双档发丝线 / Cool Gray 7C·9C 文字阶 / 语义四色 279C·137C·7479C·178C 与通知锁屏同源）+ `WaislandTheme` darkColorScheme 映射 + 按钮 9dp / 输入 11dp 圆角（弃 M3 全胶囊）+ `mdInline` 轻量行内 Markdown（粗体/行内代码/链接 LinkAnnotation 可点）。
- **六屏改版**：配对页 RELAY/PAIRING CODE 等宽眉标+等宽值；指纹块描边+字距；列表 tab 白色下划线（indicator 弃 primary——主按钮灰之后 primary 不再是高亮）、状态点蓝=进行/琥珀=待批/灰=闲、历史元数据行等宽、「已在 Mac 上打开」蓝；会话页助手正文**去气泡纯文本+行内 Markdown 渲染**（旧版 `**` 裸露顺带解决）、用户气泡深灰；审批卡琥珀描边+「等待批准」徽章+命令黑底码块+拒绝红字；步骤行灰阶重排。
- **主题 XML**：Light→暗色 parent + 纯黑 windowBackground（防启动白闪）+ 状态栏图标转白。

完成：安卓 0.11 构建并经无线调试装机实测（2026-08-13）。验证：列表/历史两屏实机截图核对（纯黑底/绿已连接/灰新建/白下划线/蓝 spinner 全符合 B 案）；**实测插曲：截图左缘竖白条最初疑为渲染 bug，桌面对比截图证实是 HyperOS 侧边栏手势把手，与 app 无关**。遗留：对话页气泡/Markdown/审批卡待真实会话手测；息屏时 screencap 全黑（Dozing），排障先查 mWakefulness。

**2026-08-13 v1.47 —— 品牌注入：岛胶囊上手机（会眨眼的眼睛=状态灯），安卓 0.12**

用户反馈碳黑版「干净但普通、没有品牌效应」。裁决：品牌的魂=刘海里那颗会看你的岛（Mac 岛右翼有眼睛），把岛本体搬进手机，做成活的品牌件而不是贴标：

- **`Island.kt`（新增）**：`IslandCapsule`（黑胶囊+状态文案+右翼眼睛，与 Mac 岛同构；文案变化 animateContentSize 平滑变宽）+ `IslandEye`（Canvas 手绘）。**眼睛就是状态灯**：绿=已连接（4.6s 周期慢眨眼）、蓝=进行中（眼珠左右扫视）、琥珀=待批准（瞳孔脉动发光）、闭眼=沉睡/断线，语义色沿用四色体系。
- **接入点**：列表页顶部正中悬岛胶囊（替代原状态文字行，含「中转已连 · Mac 未上线」拆分显示）；配对页岛闭眼「未配对」，指纹页岛睁琥珀眼「等你核对」（叙事：配对完成它才醒）；对话页忙态加载圈换成扫视的眼睛；空列表态=眼睛+「岛在 Mac 上待命，点『＋ 新建』派活」。
- **字标**：Waisland 拆双色 **Wai**（白）+sland（灰），收紧字距——内核名藏进字标。

完成：安卓 0.12 构建装机（无线调试 IP:端口失效后经既有 mDNS 通道 `adb -t <transport>` 直装），force-stop 重启后实机两屏截图取证：重连中=琥珀「连接中…」胶囊，连上=绿「已连接」+发光眼，快照恢复正常（2026-08-13）。验证：眨眼/扫视/脉动动画与配对两屏待用户手测过目。

**2026-08-13 v1.48 —— 列表页去 tab 合并总列表 + 头部重排，安卓 0.13**

用户裁决：布局仍单调——舍弃「进行中/历史」分栏，直接一张总列表（历史含进行中，状态点已能区分）；Waisland 标题与两个按钮的排版重做。落地：

- **统一列表**：进行中置顶（实心状态点+活动行），归档随后（**空心环占点位**对齐网格、标题降一档灰、等宽元数据行）；去重不靠 id 对齐（live 会话 id ≠ 归档 threadId，对不上号）而是**滤掉归档中 live=true 的条目**——那正是岛上打开着的那批，与 sessions 快照同一集合。拉取时机=READY+岛在线+会话增减，三键 LaunchedEffect。
- **头部三层化**：岛胶囊居中（刘海位）→ 大字标 Waisland 独占一行（headlineMedium、Wai 白/sland 灰、-1sp 字距）→ `SESSIONS · N` 等宽眉标（含 12dp 静默加载圈）。「解除配对」收进胶囊右侧 ⋯ 下拉菜单（低频危险操作不占常驻排版，红字）；「＋ 新建」下沉为右下角悬浮按钮（灰 FAB, 14dp 圆角）。
- **两处非显然修复**：①冷启动弹「还没接上 Mac」——`islandOnline` 初始值是**乐观 true**，只看它会在 WS 就绪前空发 archiveRequest，须加 `state==READY` 门槛；②M3 baseline 的 surfaceContainer 族带紫调，DropdownMenu 弹出会露馅，Carbon 主题里全族显式钉灰。

完成：安卓 0.13 三轮构建装机，冷启动实机截图取证（无横幅、绿胶囊、SESSIONS·50 统一列表、悬浮新建）（2026-08-13）。验证：⋯ 菜单解除配对、归档行点击恢复待用户手测。

**2026-08-13 v1.49 —— 头部收成单行：大字标左 · 胶囊中 · ⋯ 右，安卓 0.14**

用户指定：Waisland 大字上移到顶行，胶囊居中、三点居右，`SESSIONS · N` 直接跟在大字下方。落地：三行头压成单行 Box（字标 CenterStart / 胶囊真居中 Center / ⋯ CenterEnd），字标 headlineSmall 收一号防撞；胶囊长文案同步压短——「已断开，重连中…」→「重连中…」、「中转已连 · Mac 未上线」→「Mac 未上线」（Mac 未上线时中转必然已连，语义不丢）。完成：安卓 0.14 装机冷启动截图取证（2026-08-13）。验证：待用户过目。

**2026-08-13 v1.50 —— 新建按钮改圆形纯「＋」，安卓 0.15**

用户指定：右下角按钮缩小、改圆形、删「新建」二字。落地：ExtendedFAB → 52dp 圆形 FloatingActionButton，灰底白「＋」。完成：安卓 0.15 装机截图取证（2026-08-13）。

**2026-08-13 v1.51 —— 对话页输入区改 aicss「AI Agent Input」卡式，安卓 0.16**

用户指定：输入框照 aicss.dev/components/ai-agent-input 改——整卡容器（上=输入区，下=控制行），左下角按钮预留不接功能，占位文字维持「说点什么…」。落地：OutlinedTextField+FilledIconButton 单行 → 18dp 圆角描边卡（Wai.surface 底），内含无边框 BasicTextField（多行、蓝 cursor、decorationBox 自绘占位）+ 控制行（左 30dp 空心 ＋ 圆钮占位、右 30dp 圆形 ↑ 发送，enabled=灰亮/禁=深灰）；发送门槛逻辑不变，输入卡上方分隔线撤销（卡自带边界）。完成：安卓 0.16 装机，进会话详情实机截图取证（2026-08-13）。验证：发送激活态与键盘弹起避让待用户手测。

**2026-08-13 v1.52 —— 输入卡字形手绘化 + 键盘弹起消息钉底，安卓 0.17**

用户反馈三处：＋ 太小、↑ 尾巴太长要短粗、键盘顶起输入卡时消息被遮挡。落地：①两个圆钮字形弃字体改 Canvas 手绘——＋ 14dp/2dp 圆头笔画，↑ 12dp/2.6dp 短粗三笔（字体字形比例调不准）；②键盘避让：监听 `WindowInsets.ime.getBottom` 逐帧 `scrollToItem` 钉底——列表高度随键盘动画逐帧缩短，只在弹起瞬间滚一次会停在半程。完成：安卓 0.17 装机，键盘弹起态实机截图取证（输入卡完整浮于键盘上方、两字形成形）（2026-08-13）。验证：带消息会话的钉底跟手感待用户手测。

**2026-08-13 v1.53 —— Mac 岛像素精灵「WAI 小机」进手机胶囊，安卓 0.18**

用户为 Mac 岛设计了像素精灵（app-desktop `PixelArt.swift`：8×8 小机 + 13×8 W 眼，`#`机体/`@`高亮字符画），指定加入手机胶囊。落地：帧画逐字符同源移植为 Compose `PixelSprite`（Island.kt），节律与 Mac 对齐——蓝=0.22s 两帧踏步、绿=待命 0.42 暗档+3.2s 偶发眨眼、琥珀=1.1s 慢闪、沉睡/断线=常闭眼压暗；CONNECTING 也走踏步（在赶路）。精灵放胶囊**左翼**（与 Mac 岛小机同位）继承状态灯职责，原手绘圆点眼（IslandEye）删除，空列表态与对话页忙态两处同步换精灵，全 app 单一形象。渲染=produceState+withFrameMillis 12.5fps 节流。完成：安卓 0.18 装机实机截图取证（胶囊内绿色小机成形）（2026-08-13）。验证：踏步/眨眼/慢闪动态待用户手测。

**2026-08-13 v1.54 —— 像素小机进超级岛左图（身份位 smallIcon），安卓 0.19**

用户指定：精灵搬到超级岛左上角图文区图标。按 v1.41 实证约束设计——**展开超级岛左图=smallIcon 的 alpha 剪影**（垫蓝底深色化，只认形状不认色），所以位图做成「实心机体+**双眼镂空**」：剪影下双眼是两个洞才认得出是它；触角尖照画（镂空会断触角）。落地：空闲/混合态 smallIcon 由 `ic_stat_wai` 字形换成**运行时合成的像素小机位图**（StatusCard.spriteIcon，站立帧与 Island.kt/Mac PixelArt 同源，机体待命绿+触角尖亮绿，四周留 1 格空防小岛圆裁切角，进程内缓存）；审批/进行/完成三态维持挂锁/C2环/对勾（状态快扫语义不让位）。完成：安卓 0.19 装机，dumpsys 取证 `icon=BITMAP 120x120` + `PROMOTED_ONGOING` 保持（位图不破坏提升资格）（2026-08-13）。验证：超级岛展开左图剪影观感需长按胶囊，待用户手测；下拉暂不画为已知 SystemUI 重挂延迟。

**2026-08-13 v1.55 —— 精灵四态换色 + 展开位识别图形改黑底状态色，安卓 0.21**

用户实测反馈：展开态左图呈「灰蓝圆底 + 黑精灵」（证实 v1.41 结论——展开位只取 smallIcon 的 alpha 剪影由系统着色），要求改黑底 + 状态色精灵且不掺第三色；摘要态图标维持真彩不动。

**约束**：摘要态（状态栏小岛，吃真彩）与展开位（吃 alpha 剪影）**共用同一份 smallIcon**——前者要求精灵不透明、后者要求精灵透明才能透出色，同一份 alpha 无解。0.20 曾试反相位图（不透明圆盘+镂空精灵），实测摘要态劣化为深蓝盘+黑点，已否决回退。

落地：①**smallIcon 回真彩**（透明底 + 单色精灵，机体与触角尖同档、眼位留空当脸），并按状态换色换帧——琥珀等待/蓝进行（踏步帧）/绿完成/待命绿空闲，四态与 Mac 岛同语义（原挂锁·C2环·对勾三张字形退役）；②**展开位改走 largeIcon 独立槽位**：真彩黑圆底 + 状态色精灵，只此两色。完成：安卓 0.21 装机（2026-08-13）。验证：下拉卡右侧识别图形实拍=黑圆底+绿精灵+黑眼洞，两色成立；摘要态胶囊实拍=黑胶囊+真彩绿精灵，与改前一致。**待用户手测**：超级岛展开态左上角图标是否取 largeIcon（若仍取 smallIcon 剪影，则需反编译 SystemUI 定位真实槽位）。

**2026-08-13 v1.56 —— 反编译定位超级岛图标契约，展开位改黑底状态色精灵，安卓 0.25**

用户实测：largeIcon 无效，展开位仍是蓝底黑精灵。遂反编译 MiuiSystemUI.apk + MIUISystemUIPlugin.apk（jadx 单类模式）定案三条契约：

- **`miui.systemui.util.liveupdate.PromotedNotificationParamUtils`**：MIUI 把 AOSP promoted 通知转成自家焦点参数，JSON 里**大岛左图（`bigIslandArea.imageTextInfoLeft.picInfo`）与小岛图（`smallIslandArea.picInfo`）写死同一个 `miui.focus.pic_liveupdate` = `notification.getSmallIcon()`**——largeIcon 与超级岛无关（只喂下拉卡右侧识别图形），且该方法**无条件覆盖 `miui.focus.param.custom` 与 `miui.focus.pics`**，app 自备 focus 参数在 promoted 路径下会被冲掉。
- **两处渲染机制不同**（四轮实拍对照 0.21→0.24 反推）：小岛位真彩直出；**大岛位 = accent 提亮色的圆形容器 + icon 不透明处涂深色、透明处透出容器色**，icon 略小于容器故外圈恒有一道 accent 色环（无法消除）。
- **accent 提亮规律实测**：`#101820` → `#7094B7`，色相 210°→209.4°、饱和度 0.333→0.330 不变，仅明度 0.094→0.578——即**展开位的颜色完全由 `setColor` 控制**。

落地：一张图喂两处，靠 alpha 分工——黑圆底不透明，精灵**先 CLEAR 挖空再刷 alpha=128 的提亮色**（直接在黑底上刷半透明会被垫成 alpha=255，大岛位整片变深色）。结果：大岛位=深色底 + accent 色精灵、摘要位=黑底 + 状态色精灵（黑底在黑胶囊里隐形）。精灵 RGB 提亮 1.6 倍补偿半透明的亮度损失（只影响真彩的小岛位）。accent 同步按状态给色（空闲改待命绿 `island_standby #21C45E`、连接/配对中琥珀），故精灵色恒等于状态色。

完成：安卓 0.25 装机（2026-08-13）。验证：**本轮起可自主展开超级岛取证**（解锁态 `input tap` 胶囊即展开，长按无效），大岛位实拍=绿环+深色底+绿精灵、摘要位实拍=黑底绿精灵、下拉卡右图=黑底亮绿精灵，三处同构。遗留：外圈 accent 环是系统容器，不可去；半透明使摘要位精灵较纯色版略暗。
