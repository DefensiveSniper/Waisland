<h1 align="center"><a name="waisland"></a><img src="media/waisland-banner.png" width="100%" alt="Waisland" /></h1>

<div align="center">

**A personal AI agent that lives in your Mac’s notch.**

It remembers your Wednesday swim and helps you find that trail you forgot to bookmark over lunch.

[**Quick Start**](#quick-start) · [Gallery](#gallery) · [Features](#features) · [Privacy](#permissions--privacy) · [中文](README.zh-CN.md)

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-00558C?logo=apple&logoColor=white&labelColor=13294B)](#requirements)
[![iOS 26 · watchOS 26](https://img.shields.io/badge/iOS%20%C2%B7%20watchOS-26-00558C?labelColor=13294B)](#mobile-apps-and-relay)
[![Alpha](https://img.shields.io/badge/status-alpha-FFA300?labelColor=13294B)](#quick-start)

</div>

## Gallery

### “Find an evening for the exhibition. Keep my swim night free.”

Press <kbd>⌥</kbd> <kbd>Space</kbd> to expand the notch, type your request and press <kbd>Return</kbd>. Waisland checks your calendar, keeps Wednesday free for your swim and adds the exhibition for Thursday at 6:30 pm. Press <kbd>Esc</kbd> to tuck Waisland away.

![The notch expands for a typed request. Waisland confirms the exhibition for Thursday at 6:30 pm, then Esc collapses the notch.](media/island-expanded.gif)

### “Build me an AI news Space and update it every weekday at 10 am.”

Send this in a new chat. WAI creates a Space and sets up a **scheduled task**. Click the link in the reply to open the dashboard. You can return to it anytime from **Spaces** in the sidebar.

WAI checks official updates from DeepSeek, Anthropic, OpenAI and Google, adds posts with Chinese summaries and only notifies you when there’s news. Click a company to filter the feed or a headline to read the original.

![A new chat shows the request and WAI’s confirmation of the schedule. A click on the link in the reply opens the AI news dashboard, then the view zooms in.](media/space-ai-news.gif)

### “What was that trail I looked at over lunch yesterday?”

With **SkySight** enabled, WAI can look through your daily recap. You read about two hikes over lunch, Nine Creeks and Baoshi Hill. A note about packing dry socks points to Nine Creeks. You confirm the guess and ask WAI to remind you to pack them at 8 am on Saturday.

![In a new chat, WAI checks yesterday’s activity, daily recap and notes one step at a time. After you confirm Nine Creeks, WAI checks existing reminders and adds one for Saturday at 8 am.](media/daily-recall.gif)

### “What do you remember about me?”

You plan your week on Sunday evenings, like the conclusion up front and keep ideas in Obsidian. Click a star in the **memory graph** to inspect a preference. Remove individual entries in Settings ▸ 学到的关于我, or start an incognito side chat for something personal.

![The memory graph connects your preferences, communication style, tools and current interests](media/memory-graph.png)

### “What needs a decision from me?”

Kawaramachi or Gion for your Kyoto stay? Save the spring travel checklist to your wiki? Home puts open questions first. Below them, one timeline shows your morning brief, a trail search in progress, film pickup and tonight’s swim.

![Deferring a Kyoto walking route and adding a travel checklist to the wiki from Home](media/desktop-home.gif)

### “Ask the pottery studio if they have two spots on Saturday.”

With an email tool connected, Waisland drafts the message on your Mac. Already out the door? Check the recipient and message on your iPhone, or send or decline it from your Apple Watch.

<p align="center">
  <img src="media/mobile-iphone.png" width="260" align="middle" alt="iPhone showing a pottery class email preview and two Kyoto accommodation options" />
  <img src="media/mobile-watch.png" width="272" align="middle" alt="Apple Watch showing the same recipient, message preview and approval buttons" />
</p>

<sub>The news dashboard shows public posts from a working Space. The sample conversations and personal data are fictional. SkySight is opt-in. Mobile access requires pairing and a [self-hosted relay](#mobile-apps-and-relay). [See what leaves your Mac](#what-leaves-the-mac).</sub>

## Quick Start

Waisland is in **alpha**. Bring your own model provider or compatible gateway. The app UI is currently in Chinese.

### Install

On an Apple Silicon Mac with macOS 14 or later, download the zip from [Releases](https://github.com/DefensiveSniper/Waisland/releases), unzip it and move `WAI.app` to Applications. If no release is listed yet, build from source with the steps below.

The app is signed with a self-signed certificate and is not notarized by Apple, so macOS blocks the first launch. Open it once, then go to **System Settings ▸ Privacy & Security** and click **Open Anyway**. Repeat this for each version you download.

### Requirements

- macOS 14 or later, the [Swift 6.1](https://swift.org) toolchain (Xcode command line tools) and [stable Rust](https://rustup.rs).
- An endpoint and API key for OpenAI Chat Completions, OpenAI Responses or Anthropic Messages.
- For the optional browser, an Apple Silicon Mac, the [GitHub CLI](https://cli.github.com) signed in, CMake and Ninja.

### Build and run

**1. Clone the repository and set the app identity.**

```bash
git clone https://github.com/DefensiveSniper/Waisland.git
cd Waisland
cp waisland.env.example waisland.env
```

Edit `waisland.env` and set `WAISLAND_BUNDLE_ID` to your own [reverse-domain identifier](#deployment-identity).

**2. Set up signing and the optional browser.**

Create a local signing identity once per Mac so permissions survive rebuilds.

```bash
./tools/make-signing-cert.sh
```

To enable the built-in browser, run `./tools/fetch-cef.sh` before building the app. It fetches [Chromium with media codecs](https://github.com/DefensiveSniper/wai-cef).

**3. Build the kernel and launch the app.**

```bash
(cd wai && cargo build --profile release-fast -p wai-app-server)
WAI_HELPER_PROFILE=release-fast ./run.sh
```

### First run

1. In *System Settings ▸ Privacy & Security*, grant **WAI** Accessibility and Screen Recording permissions, then restart the app.
2. Press <kbd>⌥</kbd> <kbd>Space</kbd> and type `/` to open Settings. Under **模型** (Models), add your provider, endpoint and API key. Waisland stores the key in the macOS Keychain.
3. Try “What’s left on my schedule today?” Grant access to Calendar and Reminders when prompted. Press <kbd>⌘</kbd> <kbd>0</kbd> to open the full conversation.

<p align="center">
  <img src="media/island-collapsed.gif" width="860" alt="WAI in the menu bar showing a schedule being organized and session status dots" />
  <br />
  <sub>Close the desktop window and WAI stays in the notch. Blue means running, amber needs your input, green means a new reply.</sub>
</p>

## Features

Waisland keeps personal memory, a project wiki and conversation history on your Mac. It can send clicks and keystrokes to background apps while you keep working, and browse in its own Chromium window through an in-process DevTools connection.

<details>
<summary><strong>The island · keyboard shortcuts</strong></summary>

| Feature | How it works |
|---|---|
| **Notch-docked shell** | Collapses to a pill in the notch, expands to a composer, expands again while answering — one window that resizes across three states |
| **Global summon** | `⌥Space` to summon, `Esc` to collapse, `⌘T` / `⌘W` to open and close sessions, `⌘1…⌘5` to jump between them — rebindable in Settings |

</details>

<details>
<summary><strong>Desktop · sessions, browser, files and terminal</strong></summary>

Press `⌘0` while the island is focused, or open Settings, to bring up the main window. While it is open,
Waisland shows a Dock icon; when you close it, the app goes back to the island alone.

| Feature | How it works |
|---|---|
| **Home** | A single timeline: what needs you (approvals, questions, failed runs), what is running, and the last seven days. Scheduled runs and background work open step by step in the right panel |
| **Main session & side chats** | One long-lived main session plus side chats you can pin, rename, archive and search. The main session hands over to a fresh thread after six idle hours |
| **Incognito** | A side chat that is not remembered; `/memories` turns memory off from that point in any chat |
| **[Right panel](media/desktop-session.png)** | Tabs for a built-in browser, files, and terminals. Drag to reorder, drag wider to take over the window, restored on relaunch |
| **[Built-in browser](media/panel-browser.png)** | Chromium (CEF), built with H.264/AAC/HEVC decoding in [DefensiveSniper/wai-cef](https://github.com/DefensiveSniper/wai-cef), with video playback, downloads, history and PDF reading. The agent drives it with `browser_*` tools and can fill saved credentials with your approval |
| **[Files](media/panel-documents.png)** | Preview and edit text files in their original encoding; render Markdown, HTML, Word and Excel. [Select cells](media/panel-marquee.gif) to ask about them |
| **Terminal** | Terminal tabs for you, which the agent can also open, read and type into |
| **[`@` mentions](media/desktop-mention.png)** | Point the composer at a browser tab, terminal, file, app window or Space page |
| **Knowledge base** | Read the wiki in the main window: search, filter by category, sort, and follow links between pages |
| **Spaces** | Small persistent web pages the agent builds and keeps updated (`space_*` tools), optionally refreshed by a scheduled task |
| **Themes** | Declarative theme packs (`theme.json` + assets) with hot reload; a Christmas theme ships built in |

</details>

<details>
<summary><strong>Kernel · models, tools and scheduled tasks</strong></summary>

| Feature | How it works |
|---|---|
| **Providers** | OpenAI Chat Completions, OpenAI Responses, and Anthropic Messages wire protocols — point `base_url` at the official API or any compatible gateway (Gemini, DeepSeek, Kimi, OpenRouter, Ollama, vLLM…). Each role (chat, background summaries, image generation, distillation) can use its own model |
| **Built-in tools** | `shell` · `unified_exec` · `apply_patch` · `computer` · `web_search` · `image_generation` · `view_image` · `send_image` · `plan` · `tool_search` · sub-agents |
| **Web search** | Native `web_search` routed to hosted search (including Gemini's Google Search) for models that support it, or a client-side backend otherwise |
| **Desktop tools** | Browser, terminal, credentials, scheduled tasks, tickets, Spaces, memory, skills, side chats, and `tell_user` — defined in the kernel, executed by the app |
| **Scheduled tasks** | A schedule plus constraints per task. Each run gets its own session and reports to the main session only when it has something to say or fails |
| **Tickets** | Hand a job to a dedicated bot session; it reports back, or hands the job back when blocked |
| **Code mode** | A QuickJS runtime lets the model orchestrate tool calls as JavaScript instead of one round trip per action; can be switched off in Settings |

</details>

<details>
<summary><strong>macOS · screen control, calendar and credentials</strong></summary>

| Feature | How it works |
|---|---|
| **Reminders & Calendar** | EventKit tools served over a loopback MCP endpoint **from inside the GUI process**, so TCC attributes the access to Waisland |
| **Screen control** | Accessibility-first element targeting, with process-level synthetic clicks and keys when AX can't do the job — never moves your cursor, never takes your foreground |
| **Credential vault** | Passwords and API keys stay in the Keychain. The model sees placeholders; the kernel swaps in the real value only when a tool runs, after you approve |
| **App compatibility** | Waisland can request accessibility trees from Electron, Chromium, CEF and Flutter apps. When a tree is unavailable, it can locate controls visually with YOLO and macOS Vision OCR |

</details>

<details>
<summary><strong>Memory · project wiki, skills and SkySight</strong></summary>

| Feature | How it works |
|---|---|
| **Long-term memory** | Facts about you, retrieved by embedding, curated instead of accumulated; extracted in the background every hour |
| **Wiki** | A Markdown wiki for projects, topics and sources — the things you work on, kept apart from the facts about you. WAI is its only writer: other agents such as Claude Code and Codex search it and submit pages over a local MCP endpoint, WAI checks and merges each submission on its own git branch, asks you on Home when a submission is held, and can withdraw a merged page later |
| **Skill distillation** | Real sessions become skills, and the agent revises a skill in the same session after using it |
| **Passive context** | Optional SkySight activity rollups and daily reviews, so the agent knows what you have been working on |

</details>

<details>
<summary><strong>Mobile · pairing, encryption and notifications</strong></summary>

| Feature | How it works |
|---|---|
| **Pairing** | Scan a one-time QR code (valid 60 seconds) in Settings ▸ 移动设备. Each device has its own keys and can be revoked alone |
| **End-to-end encryption** | X25519 + HKDF-SHA256 + ChaCha20-Poly1305. The relay forwards ciphertext and reads only routing fields |
| **iPhone** | Answer approval and question cards, follow and message the main session and side chats, dictate by voice, and page through history. Read state syncs across Mac, iPhone and Watch |
| **Live Activity** | The current task on the Lock Screen and in the Dynamic Island, with buttons to approve or answer |
| **Apple Watch** | Works through the iPhone, or directly over Wi-Fi or cellular when the iPhone is away. Voice input and watch-face complications |
| **Offline push** | Optional Bark or webhook alerts with sensitive text removed, mirrored to the Watch; can be limited to times when no device is online |
| **Relay** | A small Node.js WebSocket forwarder you host yourself — see [`relay/README.md`](relay/README.md) |

</details>

## Configuration

Models and providers are configured in Settings ▸ 模型, which writes through to
`~/.wai/config.toml`. Every endpoint follows your settings — there is no hardcoded
gateway anywhere in the codebase.

```toml
[model_providers.my-gateway]
name = "my-gateway"
base_url = "https://api.anthropic.com/v1"
wire_api = "anthropic"           # "chat" | "responses" | "anthropic"
env_key = "MY_GATEWAY_API_KEY"
```

Settings also covers permissions, notifications, the island's look, sounds, scheduled
tasks, credentials, shortcuts, extensions (MCP and skills), computer use, SkySight,
learned memory, external agents, and mobile devices.

Custom themes go in `~/.wai/themes/<id>/`; a theme with the same `id` as a built-in one
replaces it.

### Deployment identity

Build-time identifiers live in `waisland.env` (copied from `waisland.env.example`,
never committed). `build-app.sh` stamps the bundle id into `Info.plist` and the
helper's code signature.

```
WAISLAND_BUNDLE_ID=com.example.waisland
```

Use your own reverse-domain values. macOS attributes TCC grants, Keychain items and
UserDefaults by bundle id — sharing one with someone else's build makes them collide.

### Mobile apps and relay

The iPhone and Watch apps live in `app-ios/` and need Xcode with the iOS 26 and
watchOS 26 SDKs, plus [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
cd app-ios
cp LocalSigning.xcconfig.example LocalSigning.xcconfig   # your team id and bundle ids
xcodegen generate                                         # creates WaiMobile.xcodeproj
open WaiMobile.xcodeproj
./renew-signing.sh                                        # wireless re-sign & install to iPhone and Watch (free 7-day team)
./renew-signing.sh --install-schedule                     # optional: check every 6h and renew wirelessly 2 days before expiry
```

Deploy `relay/` on a server you control (see [`relay/README.md`](relay/README.md)), then
enter its address in Settings ▸ 移动设备, for example
`wss://relay.example.com/bridge?token=...`.

## Architecture

```mermaid
flowchart LR
    APP["WAI.app<br/>island · desktop window<br/>owner of every TCC grant"]
    K["wai-app-server<br/>bundled helper, co-signed<br/>one shared daemon"]
    PY["Python toolchain<br/>evolve · skysight · wiki"]
    GW["Model gateway"]
    R["relay<br/>ciphertext only"]
    M["iPhone · Apple Watch"]

    APP <-->|"JSON-RPC over stdio"| K
    K <-->|"HTTP streaming"| GW
    K -.->|"island/tool/call · loopback MCP"| APP
    APP -->|"spawns"| PY
    APP <-->|"end-to-end encrypted"| R
    R <--> M
```

All sessions — the main session, side chats, ticket bots, scheduled runs — share one
kernel daemon and talk to it through JSON-RPC `thread/*` calls.

| Design goal | Implementation |
|---|---|
| Input must not steal focus from the current app | A non-activating `NSPanel` overriding `canBecomeKey`, not a normal window |
| The kernel needs Accessibility and Screen Recording | The helper must be **bundled and co-signed**, or it inherits no TCC grant |
| Personal data stays local | Memory, evolution, activity and vectors all live in `~/.wai` |

The Mac app owns the windows and system permissions, so it runs the browser, terminal, credential and EventKit tools. The kernel calls them through `island/tool/call` or a loopback MCP endpoint.

Full write-ups live in [`docs/Architecture/`](docs/Architecture/) —
[overall](docs/Architecture/overall.html) ·
[kernel session](docs/Architecture/kernel-session.html) ·
[tool surface](docs/Architecture/tool-surface.html) ·
[context engineering](docs/Architecture/context-engineering.html) ·
[background execution](docs/Architecture/background-exec.html) ·
[knowledge wiki](docs/Architecture/knowledge-wiki.html) ·
[memory & evolve](docs/Architecture/memory-and-evolve.html).

## Permissions & Privacy

| Permission | Why | Without it |
|---|---|---|
| **Accessibility** | Read the UI tree and synthesize input for the `computer` tool | No screen control |
| **Screen Recording** | See what it is clicking | Vision fallback and screenshots unavailable |
| **Automation (Apple Events)** | Drive scriptable apps | Those actions fail |
| **Reminders / Calendars** | Native EventKit tools | Those tools return an error |
| **Microphone / Speech Recognition** | Voice input | Text only |

Accessibility and Screen Recording have no `Info.plist` string — they are granted by hand
in System Settings. Everything else is declared with usage strings.

### What leaves the Mac

Everything below goes only to endpoints you configure or pages you open:

- Model requests, including background summaries, SkySight frame summaries and image
  generation, go to the providers you set in Settings ▸ 模型.
- Web searches go to the search backend you enable.
- The built-in browser loads the pages you or the agent open.
- With a paired device, session data goes through your relay as end-to-end encrypted
  ciphertext.
- With offline push on, short alerts with sensitive text removed go to your Bark server or webhook.
- The knowledge base can sync to a folder you choose.

### Credentials and approvals

- API keys live in the **Keychain** and reach the kernel through an environment variable —
  never as a command-line argument. A key sent to a non-loopback host requires `https`.
- Saved passwords and keys are handed to tools only after you approve. The model works
  with placeholders, and real values in tool output are replaced again before the model sees them.
- Mobile devices can approve and answer cards, but cannot read or enter credential values.

## Development

The Mac app uses [SwiftPM](Package.swift). For local builds, `WAI_HELPER_PROFILE=release-fast ./build-app.sh` packages the kernel from [Quick Start](#quick-start) into `build/WAI.app` without launching it.

For distribution, build the [Rust kernel](wai/) with `(cd wai && cargo build --release -p wai-app-server)` and run `./build-app.sh` (thin LTO). Pushing a `v1.2.3` tag runs the [release workflow](.github/workflows/release.yml), which builds, signs and publishes the zip.

[Architecture](#architecture) · [Development guidelines](AGENTS.md) · [Contributing](#contributing)

### Repository layout

```
app-desktop/            Mac app
├── Waisland/App/       AppDelegate, notch NSPanel, main window, global hotkey
├── Waisland/Model/     Kernel bridge (JSON-RPC), sessions, desktop tools, mobile bridge
├── Waisland/Views/     AppKit + SwiftUI: island, desktop window, right panel, settings, cards
├── Waisland/Support/   Keychain, paths, themes, voice, embedding, browser runtime, snapshots
├── CEFBridge/          Objective-C++ bridge to the Chromium engine
├── WaiHook/            Status reporter installed into external agents' hooks
├── Resources/Themes/   Built-in theme packs
└── tools/              Python: evolve · skysight · wiki · runtime turn client · eval
app-ios/                iPhone app, Apple Watch app, Live Activity, shared WaiMobileCore package
relay/                  Self-hosted end-to-end encrypted WebSocket relay (Node.js)
wai/                    Rust agent kernel (monorepo); the only shipped binary is wai-app-server
tools/                  Repo-level dev tooling (signing cert, CEF fetch, icons, gallery capture)
media/                  Images and recordings used by this README
docs/                   Architecture write-ups and build logs for shipped work
```

Headless visual checks — no Screen Recording permission required:

```bash
WAI_RENDER_DIR=/tmp/shots   "$(swift build --show-bin-path)/Waisland"   # ImageRenderer PNGs
WAI_SNAPSHOT_DIR=/tmp/snaps "$(swift build --show-bin-path)/Waisland"   # real AppKit PNGs
WAI_SNAPSHOT_ONLY=settings-mobile WAI_SNAPSHOT_DIR=/tmp/snaps \
  "$(swift build --show-bin-path)/Waisland"                             # only matching snapshots
```

`WAI_THEME=<id>` renders the snapshots with a given theme.

### Tests

```bash
swift test                                                  # Mac app tests
swift test --package-path app-ios/WaiMobileCore             # shared mobile protocol and crypto
(cd wai && RUST_MIN_STACK=33554432 cargo test --profile release-fast -p wai-core --lib)   # kernel
```

> `swift build --target` does not relink the executable — always build with `--product`
> or you will run a stale binary.

## Contributing

Issues and pull requests are welcome. Before a substantial change, read the relevant [architecture notes](docs/Architecture/) and [development guidelines](AGENTS.md).

## License

[![Apache 2.0](https://img.shields.io/badge/license-Apache%202.0-00558C?labelColor=13294B)](LICENSE)

Apache License 2.0 — see [LICENSE](LICENSE) and [NOTICE](NOTICE).

## Acknowledgements

- [openai/codex](https://github.com/openai/codex) — the agent kernel in `wai/` is a deep
  fork of Codex, and remains under its Apache-2.0 terms.
- [Chromium Embedded Framework](https://bitbucket.org/chromiumembedded/cef) — the built-in browser.
- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) — the terminal tabs.

## Friendly Links

- [LINUX DO](https://linux.do/)

<p align="center"><a href="#waisland">↑ Back to top</a></p>
