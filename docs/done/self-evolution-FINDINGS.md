# wai 自进化 — 发现报告

- 扫描会话/episode:**75**   刘海真实 63
- outcome 分布:struggle_success **21** · struggle_fail **20** · clean_success **19** · minor **15**
- **挣扎→成功(可蒸馏)episode:21**

## 挣扎→成功 — 按 App
| App | episode 数 | 累计失败 | 主要失败原因 | 系统App? |
|---|--:|--:|---|:--:|
| Music | 11 | 84 | AppleScript语法,其它/未归类 | ✅ |
| Reminders | 2 | 37 | AppleScript语法,App找不到/未运行 | ✅ |
| Google Chrome | 2 | 17 | AX/可访问性/录屏,其它/未归类 |  |
| Microsoft Edge | 4 | 14 | 其它/未归类,AppleScript语法 |  |
| System Settings | 1 | 8 | AppleScript语法,其它/未归类 | ✅ |
| System Events | 1 | 2 | AX/可访问性/录屏,其它/未归类 |  |

## Top 12 挣扎→成功(= wai 最该学的 recipe)
| # | 价值 | App | 失败 | 慢路 | 失败原因 | 胜出路径 | 意图 |
|--:|--:|---|--:|--:|---|---|---|
| 1 | 1573.0 | Music | 24 | 63 | AppleScript语法,App找不到/未运行,元素/UI错误,其它/未归类,对象/属性取不到 | slow/click | 打开Apple，播放晴天 |
| 2 | 1079.0 | Music | 15 | 45 | AppleScript语法,App找不到/未运行,其它/未归类,对象/属性取不到 | slow/click | 打开Apple music，搜索以父之名并播放 |
| 3 | 585.0 | Music | 7 | 27 | AppleScript语法,其它/未归类 | slow/perform_secondary_action | 打开Apple music，搜索并播放晴天 |
| 4 | 559.0 | Music | 11 | 13 | AppleScript语法,App找不到/未运行,其它/未归类,对象/属性取不到 | fast/other | 打开Apple music播放晴天 |
| 5 | 455.0 | Music | 5 | 19 | AppleScript语法,其它/未归类,对象/属性取不到 | slow/click | 打开Apple music，搜索晴天并播放 |
| 6 | 390.0 | Music | 5 | 14 | AppleScript语法,其它/未归类,对象/属性取不到 | fast/other | 打开Apple music，播放以父之名 |
| 7 | 338.0 | Music | 2 | 18 | AppleScript语法,对象/属性取不到 | slow/click | 播放周杰伦的晴天 |
| 8 | 338.0 | Music | 3 | 16 | AppleScript语法,对象/属性取不到 | slow/press_key | 播放周杰伦的晴天 |
| 9 | 156.0 | Music | 3 | 2 | AppleScript语法,其它/未归类 | slow/list_apps | 打开Apple music，搜索晴天并播放 |
| 10 | 143.0 | Music | 3 | 1 | AppleScript语法,其它/未归类 | slow/get_app_state | 打开 Apple music，搜索晴天并播放 |
| 11 | 85.5 | Reminders | 22 | 1 | AppleScript语法,App找不到/未运行,元素/UI错误,其它/未归类,对象/属性取不到,权限/沙箱 | fast/other | 晚上十点半提醒我看天禄比赛 |
| 12 | 42.0 | Google Chrome | 13 | 8 | AX/可访问性/录屏,AppleScript语法,其它/未归类,对象/属性取不到 | slow/list_apps | 打开chrome |

## 样例:一条自动蒸馏的 candidate recipe(确定性骨架,无需模型)
> 来自 episode `ep_019ea26c` — 意图「打开Apple music播放晴天」

```toml
# candidate recipe — 由 tools/evolve 从挣扎→成功轨迹自动蒸馏
# ⚠️ trust=candidate:未经 verify 闸门,勿裸用。补 [verify].cmd 后过 run.py。
[meta]
slug = "music.play"
name = "play"
intent = "打开Apple music播放晴天"
app = "Music"
reversibility = "reversible"
trust = "candidate"
source = "learned"
created_from = ["ep_019ea26c"]
version = 1

[run]
kind = "shell"
script = "sdef /System/Applications/Music.app | head -80"

[verify]
cmd = ""   # ← 待补:一条 echo PASS/FAIL 的只读校验

[[anti]]
tried = "osascript"
fails_with = "AppleScript语法"
note = "ce. 58:63: syntax error: 预期是类名称，却找到标识符。 (-2741)"

[[anti]]
tried = "osascript"
fails_with = "其它/未归类"
note = "eply handler: Connection invalid 20:24: execution error: 变量“play”没有定义。 (-2753)"

[[anti]]
tried = "osascript"
fails_with = "对象/属性取不到"
note = "不能获得“application id \"com.apple.Music\"”。 (-1728)"

[[anti]]
tried = "osascript"
fails_with = "App找不到/未运行"
note = "code 1 Original token count: 17 Output: execution error: Error: Error: Application can't be found. ("

[[anti]]
tried = "open-app"
fails_with = "其它/未归类"
note = "Unable to find application named 'Music'"
```

_注:`trust=candidate`、`[verify].cmd` 待补——补一条 echo PASS/FAIL 的校验后,过 `tools/eval` 的 run.py 重放,PASS 才升 verified。`anti[]` 是从失败分支自动攒的负知识。_
