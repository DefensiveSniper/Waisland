# 状态音效：逆向 Vibe Island 事件音并 fork 进 Waisland

> 目标：把 Vibe Island **实际的事件音效**复刻进 Waisland —— **不搬运 wav**，而是用
> Waisland 既有的合成流程重新谱写，让产物仍可被 SoundPlayer 的 `AVAudioUnitTimePitch`
> 图整体 ±12 半音变调。

日期：2026-07-24。改动：`tools/gen-sounds.py`（重写合成器）+
`Sources/Resources/Sounds/{submit,done,error,approval,summon}.wav`（重生成）。

---

## 0. 一个关键纠错

第一版误把 `onboarding-ceremony.wav`（6s 氛围 pad，F 大调 Fmaj9）当成了「Vibe Island
的音效」——**那只是开场一次性仪式曲，不是事件音效**。Vibe Island 真正的事件音是另一套
东西，靠它自己的运行时日志才定性对。

## 1. 逆向依据：Vibe Island 自己的运行时日志（ground truth）

`~/Library/Logs/VibeIsland/vibe-island.log*` 里每次播音都打 `synth.play.started`，字段
直接给出实情:

- **`source: "builtin8bit"`** —— 内建事件音是**芯片音（方波/脉冲波 chiptune）**，不是氛围
  pad。`synth.v2: "false"`（有个 v2 未启用）。
- **`buffer.format: 48000Hz/1ch`** —— 48kHz 单声道。
- **`buffer.frames` / `buffer.peak`** —— 每个事件的**精确时长与峰值**（下表）。
- **`variant`** —— `standard` 与 `question`（input.required 有专门的「问句」变体）。

Vibe Island 声音子系统全貌（二进制符号还原）：`SoundManager · SoundSynthesizer ·
SoundPackStore/SoundPackPlayer(CESP 声包) · CustomSoundStore · SoundSourceStore ·
SoundFilter`；声源可选 builtin8bit / 系统音(/System/Library/Sounds) / CESP 声包。
事件分类学 10 类:`sessionStart · taskAcknowledge · taskComplete · taskError ·
inputRequired · idleReminder · usageWarning · usageReset · resourceLimit · userSpam`。

### 实测事件规格（48kHz 单声道，取自日志）

| Vibe Island 事件 | frames | 时长 | peak | variant | → WAI |
|---|---|---|---|---|---|
| task.acknowledge | 10560 | 0.220s | 0.360 | standard | `submit` |
| task.complete    | 52800 | 1.100s | 0.480 | standard | `done` |
| task.error       | 24000 | 0.500s | 0.570 | standard | `error`（最响=强调）|
| input.required   | 28800 | 0.600s | 0.405 | standard | `approval` |
| input.required   | 19200 | 0.400s | 0.389 | question | （approval 的问句变体）|
| session.start    | 24000 | 0.500s | 0.465 | standard | `summon`（借「启动/唤醒」）|
| vibe.idle.reminder | 16800 | 0.350s | 0.186 | standard | —（最轻）|
| user.spam / resource.limit / app.launch | 16800 / 24000 / 91200 | … | | | — |

## 2. 音符序列：先「重编」，后用 process-tap 实录逆出

芯片音的旋律在 Vibe Island 二进制里由代码按 MIDI 实时算出，**没有可提取的常量音表**
（全二进制扫描:标准音频只以孤立常量散落在代码里——A4=440、G4=392 等，周围全是非 double
的代码字节，不存在连续音阶表；二进制也已 strip,无内部 Swift 符号可反汇编定位)。

**突破口 = Core Audio process-tap 直接实录它的输出**（macOS 14.4+,无需 BlackHole 等回环
驱动、非侵入）:`tools/capture-app-audio.swift` 用 `AudioHardwareCreateProcessTap` +
私有 aggregate device 抓某进程的音频输出写 WAV。让用户在录制窗口里逐个触发 Vibe Island 的
音效(设置▸声音里点各类试听),一次录到全部 5 个音,再 FFT 解码出**精确音符/时值/音色**。

- 实测口径坑:tap 抓的是**过音量后**的输出(峰值被用户音量缩放,本次 peak≈0.13),故**峰值仍以
  日志的 buffer.peak 为准**,实录只用来定**旋律/音色/时值**。
- Vibe Island 合成器**整体偏 +9 音分**(参考音≈A442);复刻时用标准音准(±9c 不可闻)。

因此:`error` 与 `done` 已按实录**逐音复刻**(见下表);`submit`(用户已认可,不动)、
`approval`、`summon` 仍是同风格重编,未被要求对齐。实录已存,需要时可把 submit/approval
也逐音对齐。

## 3. Fork 设计:5 个事件音（`tools/gen-sounds.py`）

音色 = NES 脉冲声道式**方波 + 占空比 duty**（0.5 方波是主体）。`pulse` 包络 = 极快起音
attack → 恒幅保持 `hold` 秒 → 指数衰减 `dtau` → 尾端 `release` 淡出(逆向自 VI:done 的尾
高音正是「保持一段再指数衰减」;error 是纯恒幅方波)。每个音经 `fit()` 归一到 VI 的**实测
峰值**并补/裁到**实测精确帧数**。无混响、无低音层(实测 done 也没有低音层)。

| 音 | 序列 | 来源 | 时长 / peak |
|---|---|---|---|
| `submit`   | `C5→G5` 上行 blip | 重编（用户已认可,不动） | 0.220s / 0.360 |
| `done`     | **`E5→G5→C6`,C6 保持~0.28s 再指数衰减** 纯方波 | **实录逐音复刻** | 1.100s(可闻~0.9s) / 0.480 |
| `error`    | **`C4→A3→F3` 下行 F 大调琶音,纯 50% 方波** | **实录逐音复刻** | 0.500s / 0.570 |
| `approval` | `E5→A5` …停顿… `A5→C6` 上行悬停 | 重编（未要求对齐） | 0.600s / 0.405 |
| `summon`   | `C5-E5-G5→C6` 上行琶音 | 重编（≈VI sessionStart 的 C5-E5-G5） | 0.500s / 0.465 |

> Vibe Island 实录到的原版旋律(供后续对齐参考):submit=`B5→E6` 高音 blip;done=`E5-G5-C6`
> 上行;error=`C4→A3→F3`(已用);approval=`C5-F5…A5`+低音;sessionStart=`C5-E5-G5`。

`error` 生成校验:旋律 `C4→A3→F3`、谐波 `100/0/33/0/20`(完美方波,与实录奇次指纹吻合)、
0.500s/peak0.570——**与 Vibe Island 实录一致**。

## 4. 生产流程（未变，Waisland 既有链路）+ 顺手修的 bug

```
python3 tools/gen-sounds.py     # 合成 → Sources/Resources/Sounds/*.wav（48kHz/16-bit/mono）
   ↓  SoundPlayer.swift          # AVAudioEngine → AVAudioUnitTimePitch，「音调」滑杆 ±12 半音
   ↓  build-app.sh               # 拷 Sources/Resources/Sounds → App/Contents/Resources/Sounds
```

**bug 修复**:旧 `gen-sounds.py` 输出到仓库根 `Resources/Sounds`（不存在），而真正被读取/
打包的是 `Sources/Resources/Sounds`——旧脚本重跑其实写不到出货位置。已改为直接写对。
换采样率(22050→48000)安全:`SoundPlayer.setupGraph` 按 buffer.format 自动重连（注释已注明）。

## 5. 试听 / 若要「逐音符精确」

- 无需重编译:新 wav 已同步进 `build/Waisland.app`，启动它 → 设置「声音」页用**预览**按钮
  试听（走真实变调管线，可同时拖「音调」滑杆听 ±12 半音）。命令行原调快听:
  `afplay Sources/Resources/Sounds/done.wav`。出货跑 `build-app.sh` 自动重新打包。
- **若要逐音符 100% 照搬 Vibe Island**:需现场捕获它的合成输出——装一个回环音频设备
  (如 BlackHole)后触发各事件录音，再解码复刻。目前无该设备,故第 2 节的旋律是同风格重编。
- 想要之前那版氛围 pad(Fmaj9)音效:仍在 git 历史里（本次提交的父版本），可取回。
