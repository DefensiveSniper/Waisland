# 岛内语音转文字（麦克风按钮）问题交接

> 状态：done
> 立项日期：2026-08-25
> 改动日期：2026-08-25

## 终态摘要

### 目标形态（用户 2026-08-25 明确）

Waisland **不做语音交互产品线**。唯一需要的是岛上右下角麦克风按钮的**语音转文字**：
**语音输入 → 文字落在输入框里**，由人自己决定要不要发送。不需要语音回复。

### 已交付（2026-08-25，用户实机手测通过）

用户 2026-08-25 给出精确规格：**按麦克风（快捷键 Option，仅岛展开时生效）开始倾听，再按结束，
过程中把识别到的话写入输入框，与打字相同。** 四处改动已落地，`swift build` 通过、`swift test` 299/0。

| # | 改动 | 文件 |
|---|---|---|
| 1 | `VoiceController` 新增 `onPartial` 实时回调（原先只在结束时回调一次） | `Voice/VoiceController.swift` |
| 2 | 识别结果**实时写进输入框**，不再自动提交、不再朗读回复；开始听写时锁定已有文字作前缀，语音续在其后 | `Model/IslandViewModel.swift` |
| 3 | 撤掉听写覆盖层与 `opacity(listening ? 0 : 1)`——输入框全程可见可编辑，仅在无字时把占位文案换成「聆听中…」 | `Views/ComposerView.swift` |
| 4 | 裸 Option 轻拍监听，仅岛为 key 窗且展开时生效 | `App/IslandWindowController.swift` |

**Option 为何不走 `ShortcutManager`**：`KeyCombo.from()` 明确忽略单独的修饰键按下，表达不了裸 Option。
改用 `flagsChanged` 本地监听自行判定，与 `AppshotService` 的「双 ⌘」同构。**只挂本地监听**（不挂 global），
因而不需要辅助功能权限，也不会劫持别处输入。

**误触发防护**（这是该实现里最容易出错的一处）：按住 Option 期间若敲了任何键（`⌥C` 打特殊字符）
或同按了别的修饰键（`⌥⌘`），本次按住即作废；且只认「轻拍」——按住超过 0.6s 视为输入法/特殊字符意图，
不触发。判定发生在**松开**时刻，不是按下时刻。

### 原首要嫌疑（已证实并修复）：当前代码是「语音对话」而非「语音输入」

`IslandViewModel.swift:335-340` 的 transcript 回调直接把识别结果**自动提交**并**开启 TTS 朗读**：

```swift
voice.onTranscript = { [weak self] text in
    self.input = text
    self.speakNextReply = true   // ← 标记下一条回复要朗读
    self.submit()                // ← 立刻发起一轮 turn
}
```

配合 `ComposerView.swift:197` 的 `.opacity(listening ? 0 : 1)`——聆听期间输入框被隐藏、
只显示实时听写覆盖层——**用户从来没机会看到文字落在输入框里，更没机会修改**。
说完即发，且回复会被念出来。

这与目标形态直接冲突。**若用户报的「bug」正是这个体感，则修法是三行**：回调只写 `self.input = text`，
去掉 `speakNextReply` 与 `submit()`；并让聆听结束后输入框恢复可见可编辑。
`speak()` / `stopSpeaking()` / `speakNextReply` 与 `IslandViewModel.swift:958` 的 TTS 触发是否
一并移除，取决于用户是否想保留「朗读回复」作为可选项。

### 仍然未知（必须先向用户确认）

**用户只说「现在还存在 bug」，没有描述症状。** 上面是从代码推断出的最可能项，但在拿到实际症状前
不能当定论。需要问清：按下麦克风后发生了什么？是不认识话、不出字、出了字直接发出去了、
还是根本没反应？

### 其它候选原因（按可能性排序）

1. **语言写死 `zh-CN`**（`VoiceController.swift:21`）。`SFSpeechRecognizer(locale:)` 固定中文，
   说英文或中英混杂会识别很差或空转。无任何语言切换入口。
2. **本地识别能力不确定**（`VoiceController.swift:69`）：
   `request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition`。
   若系统未下载 zh-CN 离线语音模型，该值为 false → 走 Apple 服务器识别，**需要联网**，
   断网/网络差时表现为「没反应」。注意用户环境有 `HTTP_PROXY=127.0.0.1:7890`，代理是否影响
   系统级语音服务未验证。
3. **无输入设备时静默放弃**（`VoiceController.swift:62`）：格式为 0Hz/0ch 时直接 `return`，
   **不给任何提示**。若麦克风被别的 app 独占或聚合设备异常，表现为「点了没反应」。
   （这里的 guard 本身是对的——不加会因 ObjC 异常直接崩 app，Swift 的 do/catch 接不住。）
4. **权限**：`requestAuthorization()` 同时要 `SFSpeechRecognizer` 与 `AVCaptureDevice` 两项，
   任一被拒则 `authorized=false`，`toggleVoice()` 静默 return。**注意 macOS 26 的已知坑：
   通知类权限按进程冻结，系统设置里改完已运行的 app 查不到，需重启 app**；语音/麦克风权限
   是否同样冻结未验证，排查时先重启 app 再下结论。
5. **700ms 兜底与代数校验**（`VoiceController.swift:99-111`）：`stopListening()` 后若最终结果
   没及时到，用 partial 收尾。已有 `generation` 代数校验防止旧会话回调污染新会话（注释写明了
   历史事故：旧兜底会拆掉新会话的 tap 并重复提交旧文本）。**这块看起来是修过的，不要重复怀疑**，
   除非症状明确指向「重复发送」或「说完没反应但过一会儿突然发出去」。

## 过程日志

**2026-08-25 建档**：完成语音链路全量代码走查，产出上述嫌疑排序。

代码地图（共 150 行，`app-desktop/Waisland/Voice/VoiceController.swift` 是全部实现）：

| 位置 | 职责 |
|---|---|
| `VoiceController.swift` | 全部：`SFSpeechRecognizer` + `AVAudioEngine` 做 STT，`AVSpeechSynthesizer` 做 TTS |
| `IslandViewModel.swift:301` | 持有单例 `let voice = VoiceController()` |
| `IslandViewModel.swift:335` | `onTranscript` 回调——**首要嫌疑点** |
| `IslandViewModel.swift:517` | `toggleVoice()`：先要权限，再 `expand()`，再 `voice.toggle()` |
| `IslandViewModel.swift:958` | 回复完成时若 `speak` 为真则 `voice.speak(reply)` |
| `Components.swift:311` | `MicButton`：聆听时红色 `mic.fill` + 红晕背景 |
| `ComposerView.swift:179` | 聆听时用覆盖层显示 `partialTranscript`，输入框 `opacity(0)` |
| `AppDelegate.swift:130` | 退出时停掉监听与朗读 |

**架构确认**：这条链**全本地**（macOS `Speech framework`），与内核零交互。同日删除的内核
realtime 语音会话线（commit `c8ee599`，OpenAI `/v1/realtime` 的 WebRTC/WS 双向语音）与它
**架构上完全不相交**，那一刀不影响本功能。

**验证**：本次为纯代码走查，未运行、未改动任何文件。嫌疑项 1–5 均未经实测证实。

### 下一步

1. 先问用户实际症状（见「仍然未知」）
2. 若症状是「说完直接发出去了」→ 首要嫌疑成立，改 `onTranscript` 三行
3. 若症状是「没反应/不出字」→ 按候选 2/3/4 逐个排除，建议先在 `startListening()` 的两处
   静默 `return`（`recognizer.isAvailable` 与 0Hz 格式）加临时日志，把「静默失败」变成可观测

**2026-08-25 实现**：按用户规格落地上述四处改动。首要嫌疑经代码走查证实——`onTranscript` 确实
`submit()` + `speakNextReply = true`，配合聆听期间输入框 `opacity(0)`，用户从来看不到也改不了文字。

**验证**：`swift build` 通过；`swift test` 299 例 0 失败；`build-app.sh` 重打包签名通过；
**用户实机手测通过**（Option 轻拍开关、听写实时上屏、展开态门控、以及 `⌥C` 与长按两项防误触发——
键盘事件与 TCC 授权无法在单测里覆盖，只能真机验）。

**TTS 已按用户裁决删除（同日）**：`VoiceController` 的 `speak()`/`stopSpeaking()`/`synthesizer`/
`AVSpeechSynthesizerDelegate` 扩展、`State.speaking` 变体、`IslandViewModel` 的 `speakNextReply`
与 `runAgentTurn(speak:)` 形参、`AppDelegate` 的 `stopSpeaking()` 全部摘除；`VoiceController`
不再需要 `NSObject` 继承（它只为 delegate 而存在）与自定义 `init`。`startListening` 里
「先停 TTS 免得录到自己声音」的两行随之消失。语音链现在是纯粹的输入法：麦克风 → 文字 → 输入框。
`swift build` 通过，`swift test` 299/0。注意 `speaker.wave.*` 那批 SF Symbol 属**音效**功能，不是 TTS，未动。
