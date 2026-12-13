---
name: "ax-wake"
description: "Inspect and maintain how WAI asks each macOS app to expose its accessibility (AX) tree for computer use. Use when the user asks which apps WAI can read precisely, why an app only works by screenshot, wants WAI to scan installed apps, wants WAI to stop (or resume) waking a specific app, or when computer use keeps falling back to visual targets on an app that might be Electron, Chromium, CEF or Flutter. Requires the waisland MCP tools ax_wake_list / ax_wake_scan / ax_wake_set / ax_wake_verify."
---

# AX wake list

Some UI frameworks build their accessibility tree only after an assistive technology asks for it. WAI's computer tool asks automatically, per framework, the first time it reads an app:

| Framework | How WAI asks |
|---|---|
| Electron (incl. renamed builds such as QQ) | sets `AXManualAccessibility` |
| Chromium browsers / shells (Chrome, Edge, Lark) | sets `AXEnhancedUserInterface` |
| CEF (NetEase Cloud Music, OBS…) | `AXEnhancedUserInterface`; if that fails, relaunching with `--force-renderer-accessibility` (only with the user's consent, asked on a card) |
| Flutter | sets `AXEnhancedUserInterface` |
| Qt / native AppKit | nothing needed — they expose a tree on their own |
| Self-drawn UIs (WeChat 4.x, games) | cannot be woken — marked `wake: none`, WAI goes straight to visual targets |

The per-app facts live in a list kept by the WAI app (`~/.wai/ax-wake/list.json`). Do not edit that file directly; use the tools below.

## Tools (waisland MCP)

- `ax_wake_list` — show the list (optionally one app). Each entry has framework, wake method, last verification (`ok` / `failed`, element counts before → after), app version, and the user's policy.
- `ax_wake_scan` — statically scan installed apps (all of `/Applications`, or the named ones) and record their framework. Cheap and safe: it only reads bundles, never touches running apps.
- `ax_wake_set` — change an app's policy: `enabled` (whether WAI may wake it at all) and `cef_relaunch` (`ask` / `always` / `never`). Only call this when the user asked for it in words.
- `ax_wake_verify` — actually wake one **running** app and report element counts before and after. Setting the attribute cannot be undone for that process (it stays until the app quits), so run it only on an app the user named.

## When to use

- "Which of my apps can WAI operate precisely?" → `ax_wake_scan`, then summarize `ax_wake_list` by framework (wakeable / native / self-drawn).
- "Why does WAI only click by screenshot in <app>?" → `ax_wake_list` for that app; if it is unknown or stale, `ax_wake_scan` it; if the user agrees, `ax_wake_verify` it.
- "Don't touch <app>'s accessibility" / "stop restarting <app>" → `ax_wake_set` with `enabled: false` or `cef_relaunch: "never"`.
- The computer tool's state shows `(note: asked <app> to expose its accessibility tree … stayed sparse …)` repeatedly for an app the list says is wakeable → tell the user; offer `ax_wake_verify`.

Report results in the user's language, with the before → after element counts — they are the evidence.
