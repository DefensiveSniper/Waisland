<h1 align="center"><a name="waisland"></a><img src="media/waisland-banner.png" width="100%" alt="Waisland" /></h1>

<div align="center">

**住在 Mac 刘海里的私人智能体**

它记得你周三要游泳，也能帮你找回昨天午休时看过、却忘了收藏的那条徒步路线。

[**快速开始**](#快速开始) · [日常场景](#日常场景) · [功能](#功能) · [隐私](#权限与隐私) · [English](README.md)

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-00558C?logo=apple&logoColor=white&labelColor=13294B)](#环境要求)
[![iOS 26 · watchOS 26](https://img.shields.io/badge/iOS%20%C2%B7%20watchOS-26-00558C?labelColor=13294B)](#移动端与中转)
[![Alpha](https://img.shields.io/badge/status-alpha-FFA300?labelColor=13294B)](#快速开始)

</div>

## 日常场景

### 「下周找个晚上看展，别撞上游泳课。」

按 <kbd>⌥</kbd> <kbd>Space</kbd> 展开刘海，输入请求，按 <kbd>Return</kbd> 发送。Waisland 查过日历，避开周三的游泳课，把看展安排在周四 18:30。看完回复，按 <kbd>Esc</kbd> 收起。

![用快捷键展开刘海，输入看展请求。Waisland 回复已将看展安排在周四 18:30，随后按 Esc 收起刘海。](media/island-expanded.gif)

### 「帮我建个 AI 新闻空间，每个工作日上午 10 点更新。」

在新会话里发出这条消息，WAI 就会创建「AI 厂商动态日报」，配好**定时任务**。点回复里的链接就能打开日报，以后也能从侧栏的「空间」找到它。

WAI 按时检查 DeepSeek、Anthropic、OpenAI 和 Google 的官方动态，把新文章和中文摘要放进日报，有更新才提醒你。点厂商卡片筛选，点标题读原文。

![在新会话里输入需求，WAI 确认已设置定时任务。点击回复里的链接，放大查看「AI 厂商动态日报」面板。](media/space-ai-news.gif)

### 「昨天午休看的那条徒步路线叫什么？」

开启 **SkySight** 后，WAI 可以从每日回顾里找线索。昨天午休你看过九溪和宝石山，哪条才是你想走的？备忘录里的「带双干袜子」让 WAI 猜到了九溪。你确认后，顺口让它周六早上 8 点提醒你带上。

![在新会话里询问徒步路线，WAI 逐步查找昨天的活动、查看每日回顾并核对备忘录。确认是九溪后，WAI 检查已有提醒，再添加周六早上 8 点带干袜子的提醒。](media/daily-recall.gif)

### 「你还记得我哪些习惯？」

你习惯周日晚安排下周，喜欢先看结论，常用 Obsidian 记灵感。打开**记忆图谱**，点开星点就能查看这些偏好。想删掉某一条，可以去「设置 ▸ 学到的关于我」。临时想聊件私事，也可以开无痕侧聊。

![记忆图谱以你为中心，连接身份、偏好、沟通、常用工具和正在做的事](media/memory-graph.png)

### 「现在有什么事等我拿主意？」

京都住河原町还是祇园？那份春季旅行清单要不要收进知识库？首页把等你决定的事放在最上面。往下看，早报、正在查的徒步路线、傍晚取胶卷和晚上的游泳课都在同一条时间线上。

![在首页暂缓一条京都散步路线投稿，再收录春季旅行清单](media/desktop-home.gif)

### 「帮我问问周六的陶艺课还有两个名额吗？」

接入邮件工具后，Waisland 可以在 Mac 上拟好邮件。出门后，你可以在 iPhone 上核对收件人和正文，也可以直接在 Apple Watch 上点「发出」或「拒绝」。

<p align="center">
  <img src="media/mobile-iphone.png" width="260" align="middle" alt="iPhone 显示陶艺课邮件预览和京都住宿选项" />
  <img src="media/mobile-watch.png" width="272" align="middle" alt="Apple Watch 显示同一封邮件的收件人、摘要和审批按钮" />
</p>

<sub>AI 日报面板展示实际空间中的公开新闻。示例对话和个人数据均为虚构。SkySight 需自行开启，移动端需配对并配置[中转服务](#移动端与中转)。[了解数据如何使用](#哪些数据会出网)</sub>

## 快速开始

Waisland 目前处于 **Alpha** 阶段，需要使用你自己的模型服务或兼容网关。

### 安装

需要 Apple 芯片的 Mac 和 macOS 14 或更高版本。从 [Releases](https://github.com/DefensiveSniper/Waisland/releases) 下载 zip，解压后把 `WAI.app` 拖进「应用程序」。列表里还没有版本时，按下面的步骤从源码构建。

应用使用自签名证书，未经 Apple 公证，首次打开会被 macOS 拦下。先双击打开一次，再到「系统设置 ▸ 隐私与安全性」点「仍要打开」。每次下载新版本都要放行一次。

### 环境要求

- macOS 14 及以上、[Swift 6.1](https://swift.org) 工具链（Xcode 命令行工具）、[Rust stable](https://rustup.rs)。
- 支持 OpenAI Chat Completions、OpenAI Responses 或 Anthropic Messages 的服务地址与 API Key。
- 内置浏览器可选。下载和编译浏览器组件需要 Apple Silicon Mac、已登录的 [GitHub CLI](https://cli.github.com)、CMake 和 Ninja。

### 构建与运行

**1. 获取源码，设置应用标识。**

```bash
git clone https://github.com/DefensiveSniper/Waisland.git
cd Waisland
cp waisland.env.example waisland.env
```

编辑 `waisland.env`，把 `WAISLAND_BUNDLE_ID` 改成你自己的[反向域名标识](#部署标识)。

**2. 准备本机签名和浏览器。**

每台 Mac 创建一次自签名证书，重新构建时可沿用系统授权。

```bash
./tools/make-signing-cert.sh
```

要使用内置浏览器，在构建应用前运行 `./tools/fetch-cef.sh`，获取[带媒体解码的 Chromium 内核](https://github.com/DefensiveSniper/wai-cef)。

**3. 构建内核并启动应用。**

```bash
(cd wai && cargo build --profile release-fast -p wai-app-server)
WAI_HELPER_PROFILE=release-fast ./run.sh
```

### 首次运行

1. 在「系统设置 ▸ 隐私与安全性」里为 **WAI** 开启辅助功能与屏幕录制，然后重启应用。
2. 按 <kbd>⌥</kbd> <kbd>Space</kbd> 展开刘海，输入 `/` 打开设置。在「模型」里添加提供商，填写服务地址和 API Key。密钥保存在 macOS 钥匙串里。
3. 试试问「今天还有哪些安排？」按提示授予日历和提醒事项访问权限。按 <kbd>⌘</kbd> <kbd>0</kbd> 打开主窗口，可以查看完整对话。

<p align="center">
  <img src="media/island-collapsed.gif" width="860" alt="收起后的 WAI 在菜单栏中显示正在整理的日程和各会话状态" />
  <br />
  <sub>主窗口关闭后，WAI 留在刘海里。蓝点表示运行中，橙点表示等你处理，绿点表示有新回复。</sub>
</p>

## 功能

Waisland 把个人记忆、项目知识库和会话记录保存在 Mac 上。它能把点击和按键直接发给后台应用，也能通过进程内的 DevTools 通道操作自己的 Chromium 浏览器。

<details>
<summary><strong>刘海与快捷键</strong></summary>

| 功能 | 说明 |
|---|---|
| **嵌进刘海** | 折叠成药丸，展开成输入面，回答时再展开——一个窗口在三种形态间变形 |
| **全局唤起** | `⌥Space` 唤起、`Esc` 收起，`⌘T` / `⌘W` 开关会话，`⌘1…⌘5` 直达会话，均可在设置里改 |

</details>

<details>
<summary><strong>桌面窗口 · 会话、浏览器、文件与终端</strong></summary>

岛获得焦点时按 `⌘0`，或打开设置，就会出现主窗口。主窗口开着时有 Dock 图标，关掉后回到
只有岛的形态。

| 功能 | 说明 |
|---|---|
| **首页** | 一条时间线：等你处理的事（审批、提问、没跑成的任务）、正在跑的事、最近七天。定时任务和后台工作可以在右侧面板里逐步查看 |
| **主会话与侧聊** | 一个常驻的主会话，加上可置顶、改名、归档、搜索的侧聊。主会话静置满 6 小时后交接到新线程 |
| **无痕** | 不被记忆的侧聊。在任意会话里执行 `/memories`，从这一刻起不再记忆 |
| **[右侧面板](media/desktop-session.png)** | 浏览器、文件、终端三类标签。可拖动排序，拖宽可占满窗口，重启后复原 |
| **[内置浏览器](media/panel-browser.png)** | Chromium（CEF），用 [DefensiveSniper/wai-cef](https://github.com/DefensiveSniper/wai-cef) 自编带 H.264/AAC/HEVC 解码的版本，支持视频播放、下载、历史记录与 PDF 阅读。智能体用 `browser_*` 工具操作它，经你同意后可填写已保存的凭证 |
| **[文件](media/panel-documents.png)** | 按原编码预览和编辑文本文件。渲染 Markdown、HTML、Word、Excel。[框选表格区域](media/panel-marquee.gif)即可提问 |
| **终端** | 给你用的终端标签，智能体也能打开、读取和输入 |
| **[`@` 引用](media/desktop-mention.png)** | 在输入框里引用浏览器标签、终端、文件、应用窗口或空间页面 |
| **知识库** | 在主窗口里读 wiki：搜索、按分类筛选、排序，页面之间的链接可以点 |
| **空间** | 智能体搭建并持续维护的常驻小网页（`space_*` 工具），可由定时任务刷新 |
| **主题** | 声明式主题包（`theme.json` + 资源），支持热重载。内置一套圣诞主题 |

</details>

<details>
<summary><strong>智能体内核 · 模型、工具与定时任务</strong></summary>

| 功能 | 说明 |
|---|---|
| **模型协议** | OpenAI Chat Completions、OpenAI Responses、Anthropic Messages 三套协议，`base_url` 指向官方或任意兼容网关（Gemini、DeepSeek、Kimi、OpenRouter、Ollama、vLLM 等）。对话、后台摘要、生图、蒸馏各用途可分别选模型 |
| **内建工具** | `shell` · `unified_exec` · `apply_patch` · `computer` · `web_search` · `image_generation` · `view_image` · `send_image` · `plan` · `tool_search` · 子智能体 |
| **联网搜索** | 原生 `web_search` 按模型能力分流到 hosted 搜索（含 Gemini 自带的 Google Search）或客户端后端 |
| **桌面工具** | 浏览器、终端、凭证、定时任务、工单、空间、记忆、技能、侧聊和 `tell_user`——定义在内核里，由 app 执行 |
| **定时任务** | 为任务设置执行时间和约束。每次运行使用独立会话，有结果需要汇报或运行失败时通知主会话 |
| **工单** | 把一件事交给专门的 bot 会话，它跑完汇报，卡住时交回 |
| **Code mode** | QuickJS 运行时让模型用 JavaScript 编排工具调用，而不是一个动作一次往返。可在设置里关掉 |

</details>

<details>
<summary><strong>macOS 集成 · 屏幕控制、日历与凭证</strong></summary>

| 功能 | 说明 |
|---|---|
| **提醒事项与日历** | EventKit 工具由 **GUI 进程自己**经回环 MCP 端点对外提供，TCC 才会归属到 Waisland |
| **屏幕控制** | 优先走辅助功能定位元素，AX 干不了的动作再向目标进程投递合成点击与按键。不动你的光标，不抢你的前台 |
| **凭证存储** | 密码与 API Key 留在钥匙串。模型只看到占位符，经你批准后，内核在工具执行时才换成真值 |
| **应用支持** | Waisland 可以请求 Electron、Chromium、CEF 和 Flutter 应用提供辅助功能树。缺少可用的树时，可用 YOLO 和 macOS Vision OCR 定位控件 |

</details>

<details>
<summary><strong>记忆与学习 · 项目知识库、技能与 SkySight</strong></summary>

| 功能 | 说明 |
|---|---|
| **长期记忆** | 关于你的事实，按 embedding 检索，定期整理。后台每小时抽取一次 |
| **Wiki** | 记录项目、主题与资料的 Markdown wiki——记「事」，与关于你的画像分开。WAI 是唯一写者：Claude Code、Codex 等其他智能体经本机 MCP 端点检索和投稿，WAI 校验后在各自的 git 分支上合并，被暂扣的投稿在首页问你，已收录的页面也能撤回 |
| **技能蒸馏** | 真实会话沉淀成技能，智能体用过之后在同一会话里修订 |
| **被动上下文** | 可选的 SkySight 活动固结与每日回顾，让智能体知道你最近在做什么 |

</details>

<details>
<summary><strong>移动端 · 配对、加密与通知</strong></summary>

| 功能 | 说明 |
|---|---|
| **配对** | 在「设置 ▸ 移动设备」扫一次性二维码（60 秒有效）。每台设备独立密钥，可单独吊销 |
| **端到端加密** | X25519 + HKDF-SHA256 + ChaCha20-Poly1305。中转只转发密文，只读路由字段 |
| **iPhone** | 处理审批卡与问答卡，查看主会话与侧聊并发消息，语音输入，翻阅历史。Mac、iPhone、Watch 三端已读同步 |
| **实时活动** | 当前任务显示在锁屏和灵动岛上，带批准与作答按钮 |
| **Apple Watch** | 经 iPhone 联动，iPhone 不在身边时直接走 Wi-Fi 或蜂窝网络。支持语音输入与表盘复杂功能 |
| **离线推送** | 可选的 Bark 或 Webhook 提醒，敏感内容已去掉，并镜像到手表。可设为只在没有设备在线时推送 |
| **中转服务** | 一个自己部署的小型 Node.js WebSocket 转发器，见 [`relay/README.md`](relay/README.md) |

</details>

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
./renew-signing.sh                                        # 免费 7 天签名一键无线重装到 iPhone 与 Watch
./renew-signing.sh --install-schedule                     # 可选：每 6 小时后台检查并在到期前 2 天自动无线续签
```

把 `relay/` 部署到你自己的服务器（见 [`relay/README.md`](relay/README.md)），再把地址填进
「设置 ▸ 移动设备」，例如 `wss://relay.example.com/bridge?token=...`。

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
    APP -->|"启动"| PY
    APP <-->|"端到端加密"| R
    R <--> M
```

主会话、侧聊、工单 bot、定时任务运行都共用一个内核守护进程，经 JSON-RPC `thread/*` 调用与它通信。

| 设计目标 | 实现方式 |
|---|---|
| 输入不能抢当前 app 的焦点 | 非激活 `NSPanel` + `canBecomeKey` 覆写，而非普通窗口 |
| 内核要用辅助功能与屏幕录制 | helper 必须**内嵌 + 共签**，否则继承不到任何 TCC 授权 |
| 个人数据留在本机 | 记忆、进化、活动、向量库全落 `~/.wai` |

浏览器、终端、凭证和 EventKit 工具由持有窗口及系统授权的 Mac 应用进程执行。内核通过 `island/tool/call` 或本机 MCP 端点调用这些工具。

完整设计见 [`docs/Architecture/`](docs/Architecture/)：
[总体](docs/Architecture/overall.html) ·
[内核会话](docs/Architecture/kernel-session.html) ·
[工具面](docs/Architecture/tool-surface.html) ·
[上下文工程](docs/Architecture/context-engineering.html) ·
[后台执行](docs/Architecture/background-exec.html) ·
[知识库](docs/Architecture/knowledge-wiki.html) ·
[记忆与进化](docs/Architecture/memory-and-evolve.html)。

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

### 凭证与审批

- API Key 存在**钥匙串**，以环境变量交给内核，**绝不**作为命令行参数出现。
  带 Key 的请求发往非回环地址时强制要求 `https`。
- 已保存的密码与 Key 要经你批准才交给工具。模型拿到的是占位符，工具输出里的真值
  在交给模型前再换回占位符。
- 移动设备可以处理审批卡与问答卡，但看不到、也不能填写凭证真值。

## 开发

Mac 应用使用 [SwiftPM](Package.swift) 构建。日常开发时，`WAI_HELPER_PROFILE=release-fast ./build-app.sh` 会把[快速开始](#快速开始)中编好的内核打包进 `build/WAI.app`，不启动应用。

分发时，先用 `(cd wai && cargo build --release -p wai-app-server)` 构建 [Rust 内核](wai/)，再执行 `./build-app.sh`（thin LTO）。推送 `v1.2.3` 形式的 tag 会触发[发布流程](.github/workflows/release.yml)，自动编译、签名并发布安装包。

[架构概览](#架构) · [开发约定](AGENTS.md) · [参与贡献](#参与贡献)

### 仓库结构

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
wai/                    Rust agent 内核（monorepo），随应用打包的可执行文件为 wai-app-server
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

### 测试

```bash
swift test                                                  # Mac app 测试
swift test --package-path app-ios/WaiMobileCore             # 移动端共享协议与加密
(cd wai && RUST_MIN_STACK=33554432 cargo test --profile release-fast -p wai-core --lib)   # 内核
```

> `swift build --target` 不会重新链接可执行文件——务必用 `--product` 构建，否则你跑的是旧二进制。

## 参与贡献

欢迎提交 Issue 和 PR。开始较大改动前，请先阅读相关的[架构文档](docs/Architecture/)和[开发约定](AGENTS.md)。

## 许可

[![Apache 2.0](https://img.shields.io/badge/license-Apache%202.0-00558C?labelColor=13294B)](LICENSE)

Apache License 2.0，见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)。

## 致谢

- [openai/codex](https://github.com/openai/codex)——`wai/` 里的 agent 内核是 Codex 的深度
  fork，继续遵循其 Apache-2.0 条款。
- [Chromium Embedded Framework](https://bitbucket.org/chromiumembedded/cef)——内置浏览器。
- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)——终端标签。

## 友情链接

- [LINUX DO](https://linux.do/)

<p align="center"><a href="#waisland">↑ 回到顶部</a></p>
