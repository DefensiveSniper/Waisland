<div align="center">

<img src="media/logo.png" width="112" alt="Waisland" />

# Waisland

**A Spotlight-style AI agent in your Mac's notch that uses your apps and your browser for you.**

Press `⌥Space` and Waisland drops out of the notch. Say what you want in one line, and the agent does the work.

**Computer use that leaves your Mac to you.** The agent drives native apps through the accessibility tree.
It wakes the hidden AX tree of Electron, Chromium, CEF and Flutter apps, so chat clients and editors become
readable too. Clicks and keys go to the target app in the background. Your cursor and your front app stay
where they are. Apps without a usable tree fall back to vision grounding.

**Browser use on a self-built Chromium.** The built-in browser is CEF, compiled with H.264/AAC decoding.
The agent drives it through an in-process DevTools channel, with no extension and no debugging port. It reads
page snapshots, clicks, fills forms, and fills saved logins after you approve.

**It knows you.** Long-term memory with embedding search, a wiki of your projects, SkySight activity rollups
and session logs give the agent context about you. A Finder-like file panel, terminals, scheduled tasks, an
iPhone app and an Apple Watch app share the same sessions.

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000?logo=apple&logoColor=white)](#requirements)
[![iOS 26 · watchOS 26](https://img.shields.io/badge/iOS%20%C2%B7%20watchOS-26-000?logo=apple&logoColor=white)](#iphone-and-apple-watch)
[![Swift 6.1](https://img.shields.io/badge/Swift-6.1-F05138?logo=swift&logoColor=white)](Package.swift)
[![Rust kernel](https://img.shields.io/badge/kernel-Rust-CE422B?logo=rust&logoColor=white)](wai/)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE)
[![Status](https://img.shields.io/badge/status-alpha-orange)](#status)

[Quick Start](#quick-start) · [Gallery](#gallery) · [Architecture](#architecture) · [Privacy](#permissions--privacy) · [中文文档](README.zh-CN.md)

<br />

<img src="media/island-collapsed.gif" width="760" alt="The island collapsed in the notch, with background session dots" />

<img src="media/island-expanded.gif" width="760" alt="The island expanded: session strip, streaming reply, composer" />

</div>

---

## Why Waisland

**It doesn't steal focus.** The island is a non-activating `NSPanel` that overrides
`canBecomeKey`. You type into it while your current app stays frontmost and keeps its
cursor — no window switch, no lost context.

**The kernel is bundled, not remote.** `wai-app-server` ships inside the app bundle and is co-signed with it, so it inherits Waisland's TCC grants. That is the only way an agent can genuinely
use Accessibility and Screen Recording on macOS.

**It has hands.** Beyond `shell` and file patching, the `computer` tool moves the mouse,
types keys, and reads the accessibility tree. Apps without a usable AX tree fall back to
vision-based grounding (YOLO + macOS Vision OCR). The agent also drives its own Chromium
browser and terminal tabs in the desktop window.

**Your data lives on the machine.** Memory, skills, activity rollups and the vector store
are stored in `~/.wai`. Data leaves the Mac only for endpoints you configure — see
[what goes out](#what-leaves-the-mac).

---

## Features

### The island

| | |
|---|---|
| **Notch-docked shell** | Collapses to a pill in the notch, expands to a composer, expands again while answering — one window that resizes across three states |
| **Global summon** | `⌥Space` to summon, `Esc` to collapse, `⌘T` / `⌘W` to open and close sessions, `⌘1…⌘5` to jump between them — rebindable in Settings |

### Desktop window

Press `⌘0` while the island is focused, or open Settings, to bring up the main window. While it is open,
Waisland shows a Dock icon; when you close it, the app goes back to the island alone.

| | |
|---|---|
| **Home** | A single timeline: what needs you (approvals, questions, failed runs), what is running, and the last seven days. Scheduled runs and background work open step by step in the right panel |
| **Main session & side chats** | One long-lived main session plus side chats you can pin, rename, archive and search. The main session hands over to a fresh thread after six idle hours |
| **Incognito** | A side chat that is not remembered; `/memories` turns memory off from that point in any chat |
| **Right panel** | Tabs for a built-in browser, files, and terminals. Drag to reorder, drag wider to take over the window, restored on relaunch |
| **Built-in browser** | Chromium (CEF), built with H.264/AAC decoding in [DefensiveSniper/wai-cef](https://github.com/DefensiveSniper/wai-cef), with video playback, downloads, history and PDF reading. The agent drives it with `browser_*` tools and can fill saved credentials |
| **Files** | Preview and edit text files in their original encoding; render Markdown, HTML, Word and Excel. Select any passage to reply about it |
| **Terminal** | Terminal tabs for you, which the agent can also open, read and type into |
| **`@` mentions** | Point the composer at a browser tab, a file, an app window or a Space page |
| **Knowledge base** | Read the wiki in the main window: search, filter by category, sort, and follow links between pages |
| **Spaces** | Small persistent web pages the agent builds and keeps updated (`space_*` tools), optionally refreshed by a scheduled task |
| **Themes** | Declarative theme packs (`theme.json` + assets) with hot reload; a Christmas theme ships built in |

### Agent kernel & tools

| | |
|---|---|
| **Providers** | OpenAI Chat Completions, OpenAI Responses, and Anthropic Messages wire protocols — point `base_url` at the official API or any compatible gateway (Gemini, DeepSeek, Kimi, OpenRouter, Ollama, vLLM…). Each role (chat, background summaries, image generation, distillation) can use its own model |
| **Built-in tools** | `shell` · `unified_exec` · `apply_patch` · `computer` · `web_search` · `image_generation` · `view_image` · `send_image` · `plan` · `tool_search` · sub-agents |
| **Web search** | Native `web_search` routed to hosted search (including Gemini's Google Search) for models that support it, or a client-side backend otherwise |
| **Desktop tools** | Browser, terminal, credentials, scheduled tasks, tickets, Spaces, memory, skills, side chats, and `tell_user` — defined in the kernel, executed by the app |
| **Scheduled tasks** | A schedule plus constraints per task. Each run gets its own session and reports to the main session only when it has something to say or fails |
| **Tickets** | Hand a job to a dedicated bot session; it reports back, or hands the job back when blocked |
| **Code mode** | A QuickJS runtime lets the model orchestrate tool calls as JavaScript instead of one round trip per action; can be switched off in Settings |

### Native macOS integration

| | |
|---|---|
| **Reminders & Calendar** | EventKit tools served over a loopback MCP endpoint **from inside the GUI process**, so TCC attributes the access to Waisland |
| **Screen control** | Accessibility-first element targeting, with process-level synthetic clicks and keys when AX can't do the job — never moves your cursor, never takes your foreground |
| **Credential vault** | Passwords and API keys stay in the Keychain. The model sees placeholders; the kernel swaps in the real value only when a tool runs, after you approve |

### Memory & self-evolution

| | |
|---|---|
| **Long-term memory** | Facts about you, retrieved by embedding, curated instead of accumulated; extracted in the background every hour |
| **Wiki** | A Markdown wiki for projects, topics and sources — the things you work on, kept apart from the facts about you. WAI is its only writer: other agents such as Claude Code and Codex search it and submit pages over a local MCP endpoint, WAI checks and merges each submission on its own git branch, asks you on Home when a submission is held, and can withdraw a merged page later |
| **Skill distillation** | Real sessions become skills, and the agent revises a skill in the same session after using it |
| **Passive context** | Optional SkySight activity rollups and daily reviews, so the agent knows what you have been working on |

### iPhone and Apple Watch

| | |
|---|---|
| **Pairing** | Scan a one-time QR code (valid 60 seconds) in Settings ▸ 移动设备. Each device has its own keys and can be revoked alone |
| **End-to-end encryption** | X25519 + HKDF-SHA256 + ChaCha20-Poly1305. The relay forwards ciphertext and reads only routing fields |
| **iPhone** | Answer approval and question cards, follow and message the main session and side chats, dictate by voice, and page through history. Read state syncs across Mac, iPhone and Watch |
| **Live Activity** | The current task on the Lock Screen and in the Dynamic Island, with buttons to approve or answer |
| **Apple Watch** | Works through the iPhone, or directly over Wi-Fi or cellular when the iPhone is away. Voice input and watch-face complications |
| **Offline push** | Optional Bark or webhook alerts with sensitive text removed, mirrored to the Watch; can be limited to times when no device is online |
| **Relay** | A small Node.js WebSocket forwarder you host yourself — see [`relay/README.md`](relay/README.md) |

---

## Gallery

<img src="media/desktop-home.gif" alt="Home: answering held wiki submissions with Later and Merge" />
<sub><b>Home</b> — what needs you, what is running and what comes next. <i>Later</i> sets a held wiki submission aside; <i>Merge</i> approves it into the wiki</sub>

<img src="media/desktop-session.png" alt="Main session with a file open in the right panel" />
<sub><b>Main session + right panel</b> — the agent fixes a bug, commits, and opens the changed file next to the chat</sub>

<img src="media/panel-browser.png" alt="The built-in browser next to the main session" />
<sub><b>Built-in browser</b> — a real Chromium tab in the right panel. The agent opens a local preview, reads the page and compares it with the design doc</sub>

<img src="media/panel-documents.png" alt="A Word document and an Excel workbook previewed in the right panel" />
<sub><b>Work documents</b> — Word and Excel files open as formatted pages and sheets, right next to the chat</sub>

<img src="media/panel-marquee.gif" width="560" alt="Drag a box over spreadsheet cells and reply about them" />
<sub><b>Marquee reply</b> — drag a box over any preview, then ask about just that part. The question goes to the main session with the cell range attached</sub>

<img src="media/desktop-mention.png" width="600" alt="The @ menu with an open file and app windows" />
<sub><b>@ mentions</b> — type <code>@</code> to hand the agent an open file or any app window on the Mac</sub>

<img src="media/mobile-iphone.png" width="760" alt="iPhone: needs-you cards, sessions and tasks, and the main session" />
<sub><b>iPhone</b> — answer approvals and questions, see what is running, and follow or message any session</sub>

<img src="media/mobile-watch.png" width="436" alt="Apple Watch: an approval card and the main session" />
<sub><b>Apple Watch</b> — approve from the wrist, and reply to the main session by voice or keyboard</sub>


---

## Quick Start

### Requirements

- macOS 14 or later (developed on macOS 26)
- [Swift 6.1](https://swift.org) toolchain (Xcode command line tools) — the Mac app builds with SwiftPM, there is no `.xcodeproj`
- [Rust](https://rustup.rs) stable — for the `wai` kernel
- An API key for a Chat Completions-, OpenAI Responses-, or Anthropic-compatible endpoint
- Optional: the [GitHub CLI](https://cli.github.com) signed in, to download the browser engine

### Build and run

```bash
git clone https://github.com/DefensiveSniper/Waisland.git
cd Waisland

# Pick your own bundle id (this file stays out of git).
cp waisland.env.example waisland.env

# Once per machine: a stable self-signed identity, so Accessibility and
# Automation grants survive rebuilds instead of being revoked every time.
./tools/make-signing-cert.sh

# Optional: the Chromium engine for the built-in browser, built with H.264/AAC
# decoding by https://github.com/DefensiveSniper/wai-cef. Without it the app
# still builds; the browser tab just says the engine is missing.
./tools/fetch-cef.sh

# Build the kernel helper (first build takes a while).
(cd wai && cargo build -p wai-app-server)

# Build the app, package build/WAI.app, and launch it.
./run.sh
```

`./build-app.sh` builds and packages without launching. With no argument it builds the
release configuration (thin LTO) for distribution. For daily work,
`WAI_HELPER_PROFILE=release-fast ./build-app.sh` reuses a fast, incremental kernel profile
built with `(cd wai && cargo build --profile release-fast -p wai-app-server)`.

### First run

1. The app starts as **WAI**, an accessory app — no Dock icon until you open the main window. Look at the notch.
2. Grant **Accessibility** and **Screen Recording** in *System Settings ▸ Privacy & Security*.
   macOS freezes notification authorization per process, so **restart the app** after granting.
3. Press `⌥Space`. The pill expands into the composer.
4. Open Settings from the island's `/` palette. In Settings ▸ 模型, add a provider with its
   endpoint and API key (stored in the **Keychain**, never in a plist and never on a command line).

> The UI currently ships in Chinese.

---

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
```

Deploy `relay/` on a server you control (see [`relay/README.md`](relay/README.md)), then
enter its address in Settings ▸ 移动设备, for example
`wss://relay.example.com/bridge?token=...`.

---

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

Three constraints shape everything:

| Constraint | Consequence |
|---|---|
| Input must not steal focus from the current app | A non-activating `NSPanel` overriding `canBecomeKey`, not a normal window |
| The kernel needs Accessibility and Screen Recording | The helper must be **bundled and co-signed**, or it inherits no TCC grant |
| Personal data stays local | Memory, evolution, activity and vectors all live in `~/.wai` |

Native capabilities are exposed **backwards**: tools that need the GUI process (browser,
terminal, credentials, EventKit) run there, because that is where the TCC grant and the
windows live. The kernel reaches them through `island/tool/call` or a loopback MCP endpoint.

Full write-ups live in [`docs/Architecture/`](docs/Architecture/) —
[overall](docs/Architecture/overall.html) ·
[kernel session](docs/Architecture/kernel-session.html) ·
[tool surface](docs/Architecture/tool-surface.html) ·
[context engineering](docs/Architecture/context-engineering.html) ·
[information flow](docs/Architecture/information-flow.html) ·
[knowledge wiki](docs/Architecture/knowledge-wiki.html) ·
[memory & evolve](docs/Architecture/memory-and-evolve.html).

---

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

**Security posture**

- API keys live in the **Keychain** and reach the kernel through an environment variable —
  never as a command-line argument. A key sent to a non-loopback host requires `https`.
- Saved passwords and keys are handed to tools only after you approve. The model works
  with placeholders, and real values in tool output are replaced again before the model sees them.
- Mobile devices can approve and answer cards, but cannot read or enter credential values.

---

## Development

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

Tests:

```bash
swift test                                                  # Mac app tests
swift test --package-path app-ios/WaiMobileCore             # shared mobile protocol and crypto
(cd wai && RUST_MIN_STACK=33554432 cargo test --profile release-fast -p wai-core --lib)   # kernel
```

> `swift build --target` does not relink the executable — always build with `--product`
> or you will run a stale binary.

---

## Status

Working and used daily: the island and desktop window, token streaming, interactive
approvals, side chats, the built-in browser, file and terminal tabs, scheduled tasks,
tickets, Spaces, the knowledge base, native Reminders/Calendar tools, on-device voice,
screen control, web search, the self-evolution loop, and the iPhone and Watch apps.

There are no signed release builds yet — build from source.

---

## Contributing

Issues and pull requests are welcome. Before a substantial change, read the relevant
document in [`docs/Architecture/`](docs/Architecture/) — the design constraints there
are load-bearing, and most of them were paid for in debugging. Development conventions
for this repository are in [`AGENTS.md`](AGENTS.md).

## License

Apache License 2.0 — see [LICENSE](LICENSE) and [NOTICE](NOTICE).

## Acknowledgements

- [openai/codex](https://github.com/openai/codex) — the agent kernel in `wai/` is a deep
  fork of Codex, and remains under its Apache-2.0 terms.
- [Chromium Embedded Framework](https://bitbucket.org/chromiumembedded/cef) — the built-in browser.
- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) — the terminal tabs.

## Friendly Links

- [LINUX DO](https://linux.do/)
