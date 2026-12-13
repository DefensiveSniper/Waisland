<div align="center">

<img src="media/logo.png" width="112" alt="Waisland" />

# Waisland

**住在 Mac 刘海里的 Spotlight 式智能体，替你操作应用和浏览器**

按 `⌥Space`，Waisland 从刘海里落下来。一句话说清要做什么，剩下的交给智能体。

**Computer use，不抢你的电脑。** 智能体通过辅助功能树操作原生应用。它会唤醒 Electron、Chromium、
CEF 和 Flutter 应用藏起来的 AX 树，聊天软件和编辑器也读得懂。点击和按键在后台直接发给目标应用，
你的鼠标和前台应用都不动。拿不到可用 AX 树的应用，改用视觉定位。

**Browser use，跑在自编的 Chromium 上。** 内置浏览器是自己编译的 CEF，带 H.264/AAC 解码。智能体通过
进程内的 DevTools 通道操作它，不装扩展，也不开调试端口。它能读页面快照、点击、填表，经你同意后填入
保存的登录信息。

**它了解你。** 向量检索的长期记忆、记录你各个项目的 wiki、SkySight 活动汇总和会话日志，让智能体知道
你在做什么。类 Finder 的文件面板、终端、定时任务，以及 iPhone 和 Apple Watch 应用，都跟着同一批会话走。

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000?logo=apple&logoColor=white)](#环境要求)
[![iOS 26 · watchOS 26](https://img.shields.io/badge/iOS%20%C2%B7%20watchOS-26-000?logo=apple&logoColor=white)](#iphone-与-apple-watch)
[![Swift 6.1](https://img.shields.io/badge/Swift-6.1-F05138?logo=swift&logoColor=white)](Package.swift)
[![Rust kernel](https://img.shields.io/badge/kernel-Rust-CE422B?logo=rust&logoColor=white)](wai/)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE)
[![Status](https://img.shields.io/badge/status-alpha-orange)](#项目状态)

[快速开始](#快速开始) · [图集](#图集) · [架构](#架构) · [隐私](#权限与隐私) · [English](README.md)

<br />

<img src="media/island-collapsed.gif" width="760" alt="收束态的岛：像素眼与后台会话状态点" />

<img src="media/island-expanded.gif" width="760" alt="展开态的岛：会话条、流式回答、输入面" />

</div>

---

## 为什么是这个形态

**它不抢焦点。** 岛是一个非激活 `NSPanel`，覆写了 `canBecomeKey`。你在它上面打字时，
当前 app 仍是前台、光标仍在原处——不切窗口，不断上下文。

**内核内嵌，不是远端。** `wai-app-server` 以 helper 身份装在 app bundle 里、与 app 共签，因此继承 Waisland 的 TCC 授权。
在 macOS 上，这是让智能体真正用上辅助功能与屏幕录制的唯一走法。

**它有手。** 除了 `shell` 和文件补丁，`computer` 工具会移动鼠标、敲键、读辅助功能树；
拿不到可用 AX 树的 app 走视觉定位兜底（YOLO + macOS Vision OCR）。智能体还能操作桌面
主窗口里它自己的 Chromium 浏览器和终端标签。

**数据存在这台机器上。** 记忆、技能、活动固结、向量库全落 `~/.wai`。数据只发往你自己
配置的端点，详见[哪些数据会出网](#哪些数据会出网)。

---

## 功能

### 岛

| | |
|---|---|
| **嵌进刘海** | 折叠成药丸，展开成输入面，回答时再展开——一个窗口在三种形态间变形 |
| **全局唤起** | `⌥Space` 唤起、`Esc` 收起，`⌘T` / `⌘W` 开关会话，`⌘1…⌘5` 直达会话，均可在设置里改 |

### 桌面主窗口

岛获得焦点时按 `⌘0`，或打开设置，就会出现主窗口。主窗口开着时有 Dock 图标，关掉后回到
只有岛的形态。

| | |
|---|---|
| **首页** | 一条时间线：等你处理的事（审批、提问、没跑成的任务）、正在跑的事、最近七天。定时任务和后台工作可以在右侧面板里逐步查看 |
| **主会话与侧聊** | 一个常驻的主会话，加上可置顶、改名、归档、搜索的侧聊。主会话静置满 6 小时后交接到新线程 |
| **无痕** | 不被记忆的侧聊；在任意会话里执行 `/memories`，从这一刻起不再记忆 |
| **右侧面板** | 浏览器、文件、终端三类标签。可拖动排序，拖宽可占满窗口，重启后复原 |
| **内置浏览器** | Chromium（CEF），用 [DefensiveSniper/wai-cef](https://github.com/DefensiveSniper/wai-cef) 自编带 H.264/AAC 解码的版本，支持视频播放、下载、历史记录与 PDF 阅读。智能体用 `browser_*` 工具操作它，并能填写已保存的凭证 |
| **文件** | 按原编码预览和编辑文本文件；渲染 Markdown、HTML、Word、Excel。选中任意一段即可就此回复 |
| **终端** | 给你用的终端标签，智能体也能打开、读取和输入 |
| **`@` 引用** | 在输入框里引用浏览器标签、文件、应用窗口或空间页面 |
| **知识库** | 在主窗口里读 wiki：搜索、按分类筛选、排序，页面之间的链接可以点 |
| **空间** | 智能体搭建并持续维护的常驻小网页（`space_*` 工具），可由定时任务刷新 |
| **主题** | 声明式主题包（`theme.json` + 资源），支持热重载；内置一套圣诞主题 |

### 内核与工具面

| | |
|---|---|
| **模型协议** | OpenAI Chat Completions、OpenAI Responses、Anthropic Messages 三套协议，`base_url` 指向官方或任意兼容网关（Gemini、DeepSeek、Kimi、OpenRouter、Ollama、vLLM 等）。对话、后台摘要、生图、蒸馏各用途可分别选模型 |
| **内建工具** | `shell` · `unified_exec` · `apply_patch` · `computer` · `web_search` · `image_generation` · `view_image` · `send_image` · `plan` · `tool_search` · 子智能体 |
| **联网搜索** | 原生 `web_search` 按模型能力分流到 hosted 搜索（含 Gemini 自带的 Google Search）或客户端后端 |
| **桌面工具** | 浏览器、终端、凭证、定时任务、工单、空间、记忆、技能、侧聊和 `tell_user`——定义在内核里，由 app 执行 |
| **定时任务** | 每个任务有节奏规则和约束条件。每次运行开自己的会话，只有有话要说或没跑成时才交给主会话 |
| **工单** | 把一件事交给专门的 bot 会话，它跑完汇报，卡住时交回 |
| **Code mode** | QuickJS 运行时让模型用 JavaScript 编排工具调用，而不是一个动作一次往返；可在设置里关掉 |

### 原生 macOS 能力

| | |
|---|---|
| **提醒事项与日历** | EventKit 工具由 **GUI 进程自己**经回环 MCP 端点对外提供，TCC 才会归属到 Waisland |
| **屏幕控制** | 优先走辅助功能定位元素，AX 干不了的动作再向目标进程投递合成点击与按键；不动你的光标，不抢你的前台 |
| **凭证存储** | 密码与 API Key 留在钥匙串。模型只看到占位符，经你批准后，内核在工具执行时才换成真值 |

### 记忆与自进化

| | |
|---|---|
| **长期记忆** | 关于你的事实，按 embedding 检索，做治理而不是无脑堆积；后台每小时抽取一次 |
| **Wiki** | 记录项目、主题与资料的 Markdown wiki——记「事」，与关于你的画像分开。WAI 是唯一写者：Claude Code、Codex 等其他智能体经本机 MCP 端点检索和投稿，WAI 校验后在各自的 git 分支上合并，被暂扣的投稿在首页问你，已收录的页面也能撤回 |
| **技能蒸馏** | 真实会话沉淀成技能，智能体用过之后在同一会话里修订 |
| **被动上下文** | 可选的 SkySight 活动固结与每日回顾，让智能体知道你最近在做什么 |

### iPhone 与 Apple Watch

| | |
|---|---|
| **配对** | 在「设置 ▸ 移动设备」扫一次性二维码（60 秒有效）。每台设备独立密钥，可单独吊销 |
| **端到端加密** | X25519 + HKDF-SHA256 + ChaCha20-Poly1305。中转只转发密文，只读路由字段 |
| **iPhone** | 处理审批卡与问答卡，查看主会话与侧聊并发消息，语音输入，翻阅历史。Mac、iPhone、Watch 三端已读同步 |
| **实时活动** | 当前任务显示在锁屏和灵动岛上，带批准与作答按钮 |
| **Apple Watch** | 经 iPhone 联动，iPhone 不在身边时直接走 Wi-Fi 或蜂窝网络。支持语音输入与表盘复杂功能 |
| **离线推送** | 可选的 Bark 或 Webhook 提醒，敏感内容已去掉，并镜像到手表；可设为只在没有设备在线时推送 |
| **中转服务** | 一个自己部署的小型 Node.js WebSocket 转发器，见 [`relay/README.md`](relay/README.md) |

---

## 图集

<img src="media/desktop-home.gif" alt="首页：对暂扣的 wiki 投稿点「先放着」和「收录」" />
<sub><b>首页</b>——等你处理的事、正在跑的事和接下来的安排。暂扣的 wiki 投稿点「先放着」就先收起来，点「收录」就批准并入 wiki</sub>

<img src="media/desktop-session.png" alt="主会话与右侧面板里打开的文件" />
<sub><b>主会话 + 右侧面板</b>——智能体修完问题、提交，再把改过的文件在会话旁边打开</sub>

<img src="media/panel-browser.png" alt="主会话旁边的内置浏览器" />
<sub><b>内置浏览器</b>——右侧面板里是真的 Chromium 标签。智能体打开本地预览页，读完网页再和设计稿对照</sub>

<img src="media/panel-documents.png" alt="右侧面板里预览 Word 文档和 Excel 表格" />
<sub><b>工作文档</b>——Word 和 Excel 文件按原样式分页、分表显示，就在会话旁边</sub>

<img src="media/panel-marquee.gif" width="560" alt="在表格上框选单元格并就这部分回复" />
<sub><b>框选回复</b>——在任意预览上拖一个框，只问框里那部分。问题带着单元格范围发到主会话</sub>

<img src="media/desktop-mention.png" width="600" alt="「@」菜单里的打开文件和应用窗口" />
<sub><b>@ 引用</b>——输入 <code>@</code>，把打开的文件或 Mac 上任意应用窗口交给智能体</sub>

<img src="media/mobile-iphone.png" width="760" alt="iPhone：等你处理的卡片、会话与任务、主会话" />
<sub><b>iPhone</b>——回答审批和提问，看哪些事在跑，跟进任意会话或直接发消息</sub>

<img src="media/mobile-watch.png" width="436" alt="Apple Watch：审批卡与主会话" />
<sub><b>Apple Watch</b>——抬手就能审批，用语音或键盘回复主会话</sub>


---

## 快速开始

### 环境要求

- macOS 14 及以上（开发环境为 macOS 26）
- [Swift 6.1](https://swift.org) 工具链（Xcode 命令行工具）——Mac app 用 SwiftPM 构建，没有 `.xcodeproj`
- [Rust](https://rustup.rs) stable——构建 `wai` 内核
- 一个 Chat Completions / OpenAI Responses / Anthropic 兼容端点的 API Key
- 可选：已登录的 [GitHub CLI](https://cli.github.com)，用来下载浏览器内核

### 构建与运行

```bash
git clone https://github.com/DefensiveSniper/Waisland.git
cd Waisland

# 填上你自己的 bundle id（此文件不入库）。
cp waisland.env.example waisland.env

# 每台机器执行一次：生成稳定的自签名身份，
# 让辅助功能与自动化授权在重新打包后仍然有效，而不是每次重签都被吊销。
./tools/make-signing-cert.sh

# 可选：内置浏览器用的 Chromium 内核，带 H.264/AAC 解码，由 https://github.com/DefensiveSniper/wai-cef 编译。
# 不取也能编译，浏览器标签会提示没有内核。
./tools/fetch-cef.sh

# 构建内核 helper（首次编译较久）。
(cd wai && cargo build -p wai-app-server)

# 构建 app、打包 build/WAI.app 并启动。
./run.sh
```

`./build-app.sh` 只构建打包不启动。不带参数时出 release 档（thin LTO），用于分发。
日常开发可以用 `WAI_HELPER_PROFILE=release-fast ./build-app.sh`，配合
`(cd wai && cargo build --profile release-fast -p wai-app-server)` 走快速增量的内核档。

### 首次运行

1. app 以 **WAI** 的名字、accessory 身份启动——打开主窗口之前没有 Dock 图标。看刘海。
2. 在 *系统设置 ▸ 隐私与安全性* 里授予**辅助功能**与**屏幕录制**。
   macOS 的通知授权按进程冻结，授权后请**重启 app**。
3. 按 `⌥Space`，药丸展开成输入面。
4. 从岛内 `/` 面板打开设置，在「设置 ▸ 模型」里添加提供商，填端点与 API Key
   （存进 **钥匙串**，不进 plist，也绝不出现在命令行参数里）。

---

## 配置

模型与提供商在「设置 ▸ 模型」里配置，写入 `~/.wai/config.toml`。
所有端点都跟随设置——代码里没有任何写死的网关。

```toml
[model_providers.my-gateway]
name = "my-gateway"
base_url = "https://api.anthropic.com/v1"
wire_api = "anthropic"           # "chat" | "responses" | "anthropic"
env_key = "MY_GATEWAY_API_KEY"
```

设置还包括权限、通知、灵动岛外观、声音、任务、凭证存储、快捷键、扩展（MCP 与技能）、
屏幕控制、SkySight、学到的关于我、外部智能体与移动设备。

自定义主题放在 `~/.wai/themes/<id>/`；与内置主题同 `id` 时覆盖内置那份。

### 部署标识

构建期的标识写在 `waisland.env`（从 `waisland.env.example` 复制，不入库）。
`build-app.sh` 把 bundle id 写进 `Info.plist` 与 helper 的签名。

```
WAISLAND_BUNDLE_ID=com.example.waisland
```

换成你自己的反向域名。macOS 的 TCC 授权、钥匙串条目与 UserDefaults 都按 bundle id
归属，与别人的构建共用同一个值会互相覆盖。

### 移动端与中转

iPhone 与 Watch 应用在 `app-ios/`，需要带 iOS 26 与 watchOS 26 SDK 的 Xcode，
以及 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。

```bash
cd app-ios
cp LocalSigning.xcconfig.example LocalSigning.xcconfig   # 填你的 Team ID 与 bundle id
xcodegen generate                                         # 生成 WaiMobile.xcodeproj
open WaiMobile.xcodeproj
```

把 `relay/` 部署到你自己的服务器（见 [`relay/README.md`](relay/README.md)），再把地址填进
「设置 ▸ 移动设备」，例如 `wss://relay.example.com/bridge?token=...`。

---

## 架构

```mermaid
flowchart LR
    APP["WAI.app<br/>岛 · 桌面主窗口<br/>TCC 授权的唯一归属"]
    K["wai-app-server<br/>内嵌 helper · 与 app 共签<br/>一个共享守护进程"]
    PY["Python 工具链<br/>evolve · skysight · wiki"]
    GW["模型网关"]
    R["relay<br/>只转发密文"]
    M["iPhone · Apple Watch"]

    APP <-->|"JSON-RPC over stdio"| K
    K <-->|"HTTP 流式"| GW
    K -.->|"island/tool/call · 回环 MCP"| APP
    APP -->|"起进程"| PY
    APP <-->|"端到端加密"| R
    R <--> M
```

主会话、侧聊、工单 bot、定时任务运行都共用一个内核守护进程，经 JSON-RPC `thread/*` 调用与它通信。

三条硬约束决定了其余全部结构：

| 约束 | 后果 |
|---|---|
| 输入不能抢当前 app 的焦点 | 非激活 `NSPanel` + `canBecomeKey` 覆写，而非普通窗口 |
| 内核要用辅助功能与屏幕录制 | helper 必须**内嵌 + 共签**，否则继承不到任何 TCC 授权 |
| 个人数据留在本机 | 记忆、进化、活动、向量库全落 `~/.wai` |

原生能力是**反向暴露**的：需要 GUI 进程的工具（浏览器、终端、凭证、EventKit）在 GUI 进程里执行，
因为授权和窗口都在那里。内核经 `island/tool/call` 或回环 MCP 端点调用它们。

完整设计见 [`docs/Architecture/`](docs/Architecture/)：
[总体](docs/Architecture/overall.html) ·
[内核会话](docs/Architecture/kernel-session.html) ·
[工具面](docs/Architecture/tool-surface.html) ·
[上下文工程](docs/Architecture/context-engineering.html) ·
[信息流](docs/Architecture/information-flow.html) ·
[知识库](docs/Architecture/knowledge-wiki.html) ·
[记忆与进化](docs/Architecture/memory-and-evolve.html)。

---

## 权限与隐私

| 权限 | 用来做什么 | 不给会怎样 |
|---|---|---|
| **辅助功能** | 读 UI 树、为 `computer` 工具合成输入 | 没有屏幕控制 |
| **屏幕录制** | 看见自己在点什么 | 视觉兜底与截图不可用 |
| **自动化（Apple Events）** | 驱动可脚本化的 app | 这类动作失败 |
| **提醒事项 / 日历** | 原生 EventKit 工具 | 这些工具直接报错 |
| **麦克风 / 语音识别** | 语音输入 | 只能打字 |

辅助功能与屏幕录制没有 `Info.plist` 声明串，只能在系统设置里手动授予；其余均以用途串声明。

### 哪些数据会出网

以下数据只发往你配置的端点或你打开的网页：

- 模型请求，包括后台摘要、SkySight 画面摘要与生图，发往「设置 ▸ 模型」里配置的提供商。
- 联网搜索发往你启用的搜索后端。
- 内置浏览器加载你或智能体打开的网页。
- 配对了移动设备时，会话数据以端到端加密的密文经过你的中转服务。
- 开启离线推送时，去掉敏感内容的简短提醒发往你的 Bark 服务器或 Webhook。
- 知识库可以同步到你选定的文件夹。

**安全姿态**

- API Key 存在**钥匙串**，以环境变量交给内核，**绝不**作为命令行参数出现。
  带 Key 的请求发往非回环地址时强制要求 `https`。
- 已保存的密码与 Key 要经你批准才交给工具。模型拿到的是占位符，工具输出里的真值
  在交给模型前再换回占位符。
- 移动设备可以处理审批卡与问答卡，但看不到、也不能填写凭证真值。

---

## 开发

```
app-desktop/            Mac app
├── Waisland/App/       AppDelegate、刘海 NSPanel、主窗口、全局热键
├── Waisland/Model/     内核桥接（JSON-RPC）、会话、桌面工具、移动端桥接
├── Waisland/Views/     AppKit + SwiftUI：岛、桌面主窗口、右侧面板、设置、卡片
├── Waisland/Support/   钥匙串、路径、主题、语音、embedding、浏览器运行时、快照
├── CEFBridge/          通往 Chromium 内核的 Objective-C++ 桥
├── WaiHook/            装进外部智能体 hook 的状态上报程序
├── Resources/Themes/   内置主题包
└── tools/              Python：evolve · skysight · wiki · 隔离 turn 客户端 · eval
app-ios/                iPhone 应用、Apple Watch 应用、实时活动、共享包 WaiMobileCore
relay/                  自部署的端到端加密 WebSocket 中转（Node.js）
wai/                    Rust agent 内核（monorepo），唯一出货二进制是 wai-app-server
tools/                  仓库级开发工具（签名证书、CEF 下载、图标生成、图集出图）
media/                  本 README 用到的图片与录屏
docs/                   架构说明与已交付功能的建设记录
```

离屏可视化自检，不需要屏幕录制权限：

```bash
WAI_RENDER_DIR=/tmp/shots   "$(swift build --show-bin-path)/Waisland"   # ImageRenderer 出图
WAI_SNAPSHOT_DIR=/tmp/snaps "$(swift build --show-bin-path)/Waisland"   # 真实 AppKit 出图
WAI_SNAPSHOT_ONLY=settings-mobile WAI_SNAPSHOT_DIR=/tmp/snaps \
  "$(swift build --show-bin-path)/Waisland"                             # 只出名字匹配的图
```

`WAI_THEME=<id>` 用指定主题出图。

测试：

```bash
swift test                                                  # Mac app 测试
swift test --package-path app-ios/WaiMobileCore             # 移动端共享协议与加密
(cd wai && RUST_MIN_STACK=33554432 cargo test --profile release-fast -p wai-core --lib)   # 内核
```

> `swift build --target` 不会重新链接可执行文件——务必用 `--product` 构建，否则你跑的是旧二进制。

---

## 项目状态

已在日常使用中跑通：岛与桌面主窗口、token 流式、交互审批、侧聊、内置浏览器、文件与终端标签、
定时任务、工单、空间、知识库、原生提醒/日历工具、端上语音、屏幕控制、联网搜索、自进化闭环，
以及 iPhone 与 Watch 应用。

目前还没有签名的发行版，请从源码构建。

---

## 参与贡献

欢迎 issue 与 PR。动较大的改动之前，请先读 [`docs/Architecture/`](docs/Architecture/)
里对应的那份文档——那里的设计约束是承重的，多数是调试换来的。本仓库的开发约定
见 [`AGENTS.md`](AGENTS.md)。

## 许可

Apache License 2.0，见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)。

## 致谢

- [openai/codex](https://github.com/openai/codex)——`wai/` 里的 agent 内核是 Codex 的深度
  fork，继续遵循其 Apache-2.0 条款。
- [Chromium Embedded Framework](https://bitbucket.org/chromiumembedded/cef)——内置浏览器。
- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)——终端标签。

## 友情链接

- [LINUX DO](https://linux.do/)
