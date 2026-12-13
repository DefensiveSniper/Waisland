# computer 工具 runtime 化 BUILDLOG

> 依据:`~/Desktop/wai-computer-use-app-treasure-map.md` 与
> `~/Desktop/wai-computer-use-app-vs-wai-computer-tool.md`(2026-06-12 对 Computer Use.app
> 的 clean-room 分析)。本次落地宝藏图的 Phase 0 三件快赢 + 金矿1(RefetchableAXTree)+
> 事件流 MVP + 策略层第一片 + 光标拖拽反馈。

## 2026-06-12 第一批落地

### 新增模块(`wai/core/src/tools/handlers/computer/`)

| 模块 | 对应金矿 | 作用 |
|---|---|---|
| `paths.rs` | — | 本地数据统一路径(wai home 下,见下)+ ISO 时间戳 |
| `flags.rs` | 金矿5 | 运行时 feature flags:`~/.wai/computer-flags.toml`,mtime 自动重载(≤2s),无需重启 |
| `settle_budget.rs` | 金矿2 | per-app UI settle 预算上限(Music 2500ms / Settings 1500 / Notion 1500 / 浏览器 600 / 默认 700),可被 flags `[settle_budget_ms]` 覆盖 |
| `policy.rs` | 策略层 | `~/.wai/computer-policy.json` 的 `denied_apps` 用户追加拒绝名单(只能追加,不能削弱 hard_deny 基线;不可被 confirm 绕过) |
| `event_stream.rs` | 最大金矿·阶段1 | 每个 computer 动作(含被让位/闸门拦下的)写 `events.jsonl` + `metadata.json`;**只记 wai 自身动作**,不做全局监听、不录用户输入 |
| `session_meta.rs` | 金矿3 | 会话元数据持久化:活跃 app、动作/变更/错误计数、最后错误、事件流路径 |
| `refetch.rs` | 金矿1 | 元素失效自愈:动作前验活,失效则按特征(AXIdentifier>title>label>位置)在 key window 重寻等价元素,原地换 ref 继续;重寻无果才报错 |

### 改动的既有文件

- `computer.rs`
  - 模块声明 + `settle_budget::budget_ms` 取代原 2 档写死预算;
  - `with_entry` 集成失效自愈(走 `session_store::active_mut`);
  - `run` → `dispatch` + `observe` 包裹:动作后统一旁路记录事件流与会话元数据
    (batch 子步经递归各自记录;find/inspect/zoom/list_apps 纯读不记);
  - `drag` 成功后补发 `drag_end`(终点)给岛叠层。
- `session_store.rs`:加 `active_mut`(refetch 原地替换 ref 用)。
- `hard_deny.rs`:拒绝链第三层接入 policy 文件。
- `Sources/Waisland/Support/AgentCursorOverlay.swift`:`drag_end` 计入 click-like
  → 拖拽叠层呈现「起点滑到终点 + 落点涟漪」完整轨迹。

### 本地数据布局(wai home,默认 `~/.wai`,尊重 `WAI_HOME`)

```text
~/.wai/computer-flags.toml              # 可选;不存在则全默认
~/.wai/computer-policy.json             # 可选;denied_apps 追加拒绝名单
~/.wai/computer-events/<session>/       # metadata.json + events.jsonl
~/.wai/computer-sessions/<session>/     # metadata.json(动作/错误计数等)
```

flags 示例(全部默认开,文件用于关闭或调参):

```toml
[feature]
refetch = true
event_stream = true
session_meta = true

[settle_budget_ms]
"WeChat" = 1200

[meta]
default_settle_budget_ms = 700
```

事件行示例:

```json
{"ts":"2026-06-12T14:00:00.000+08:00","seq":3,"type":"mouse.click","source":"wai.computer",
 "session":"…","thread":"…","turn":"…","app":"Music","pid":1234,"element_index":42,
 "role":"AXButton","label":"播放","x":null,"y":null,"detail":null,
 "ok":true,"result":"activated element 42 via AX (AXPress)","duration_ms":86}
```

### 设计要点

- **记录永远是旁路**:event_stream / session_meta 全部 best-effort,失败只 eprintln
  一次,绝不影响动作结果。
- **refetch 宁缺毋滥**:role 必须相等;有强文本特征时必须至少命中一个
  (identifier +100 / title +50 / label +30),全弱特征(无名图标按钮)只接受
  同 role 且位置 ≤40pt——宁可报错让模型重读,不可张冠李戴。评分纯函数带单测。
- **隐私边界不变**:第一阶段不录任何用户输入;密码框/敏感 app 的动作本就被
  hard_deny 拦截,不会出现在事件流里(被拦截这件事本身会留痕,这正是复盘要的)。
- **refetch 的语义对齐**:候选元素的 title/label/identifier 提取与主 walk 逐字段
  一致(同样的 truncate 80/60、同样的 AXTitle→AXDescription 回退),否则评分永远对不上。

### 验证

- `cargo test -p wai-core --lib computer`:33 通过(新增 flags/policy/refetch/
  event_stream/settle_budget/paths 单测 + 既有 tree_diff/sensitivity/hard_deny/cursor_sink)。
- `cargo check -p wai-core`:新模块零 warning。

## 2026-06-12 追加:Edge code-sign-clone 识别修复(事件流首战立功)

**现象**:用户要求「用 Edge 从收藏栏打开 b 站」,wai 两次报 "no app matching 'Microsoft
Edge' is running or installed"(每次还白等 6 秒拉起轮询),list_apps 里也没有 Edge,
随后错误地降级到 Chrome——而 Edge 明明一直在运行。

**定位过程**:直接读新落地的 `~/.wai/computer-events/<session>/events.jsonl`,三行事件
完整还原失败链(两次 `state.read app="Microsoft Edge" ok=false` + 一次 Chrome 成功)。
再用 ctypes 实测 `proc_pidpath(1423)`,拿到 Edge 主进程的真实执行路径:

```text
…/com.microsoft.edgemac.code_sign_clone/code_sign_clone.Td9PBa/Microsoft Edge.app.bundle/Contents/MacOS/Microsoft Edge
```

**根因**:Edge(Chromium 系)启动时把自己克隆到临时目录运行(code-sign clone,使磁盘
.app 可在运行期间被自动更新;实测运行中 148.x、磁盘已 149.x)。克隆目录后缀是
**`.app.bundle`**,而 `pid_of_app` / `list_apps` / `bundle_name_for_pid` 都按
`.app/Contents/MacOS/` 硬子串匹配 → Edge 在运行枚举里彻底隐身。`ps` 看着正常是因为
它显示内核缓存的 spawn 路径,而 libproc 解析的是真实 exec vnode(克隆)。

**修复**:新增 `app_path.rs` 纯函数模块(带真实路径回归测试):取路径中最后一个以
`.app` **或 `.app.bundle`** 结尾、后接 `Contents/MacOS/` 的目录段为包名;三处统一换用。
顺带消灭了旧实现「小写化字节偏移切原串」的潜在非 ASCII bug。`bundle_name_for_pid`
修复同时让 Edge 绑定后能正确注入 browser.md instructions、命中浏览器 settle 预算。

## 2026-06-12 追加②:浏览器点击假成功修复(事件流再次立功)

**现象**:「用 Edge 打开 b 站点第一个视频」全程瘫痪——模型三次不同坐标的 click 全部
返回 "activated element at **(1010, 612)** via AX (AXFocused)",AX 树每次 "No change",
模型疯狂自救(cliclick/Quartz/shell 截图算坐标)直到用户亲手接管。

**复盘路径**:`computer-events/<session>/events.jsonl` 9 行事件 + rollout 还原全链:
`find_elements "大爆冷"` 在 **44 个元素**里搜不到屏幕上可见的视频标题 → 盲点坐标 →
全部命中同一巨型容器 → AXFocused 假成功。

**根因(两个,复合)**:
1. **Chromium 系网页内容默认不进 AX 树**——要等「辅助技术宣告自己」。实测置位
   `AXEnhancedUserInterface=true` 于 app 元素后,同一 b 站页从 71 节点/0 链接 →
   **698 节点/85 链接**。注意:Edge 对该置位**虚报 -25208 错误但实际生效**(回读为
   true),必须忽略返回值。
2. **坐标点击命中大容器时假成功**:`ax_activate` 兜底到 AXFocused——对 AXWebArea
   「聚焦」≠点击,却报 success;且合成点击路径把落点吸附到命中元素**中心**,容器中心
   =页面正中,比模型原坐标更错。

**修复**:
- 新增 `web_content_ax.rs`:Chromium 名单(每次 get_app_state 置位续命,防 Chromium
  空闲自关 a11y)+ 裸树兜底(有 AXWebArea 无 AXLink → 置位+重 settle ≥1200ms+重走,
  每 pid 一次,覆盖 Electron);`computer.rs::set_web_ax_attrs` 同时设
  AXEnhancedUserInterface(Chromium 惯例)与 AXManualAccessibility(Electron 专设)。
  flags 开关 `web_ax_enable`(默认开)。
- `do_click` 坐标路径重构:① 命中元素**自身/近祖先(≤3 层)**找 AXPress(网页命中的
  常是链接里的叶子文本,可按的 AXLink 在父链上)→ 真 AXPress;② 非容器才允许
  ax_activate(保留 AXSelected 选侧栏行/AXFocused 聚焦文本框的既有正确场景);
  ③ 容器一律落到合成点击,且 `snap_or_exact` 只对小控件(≤1000×500)吸附中心,
  容器/大块元素保持模型给的精确坐标。

**实证**:对运行中的 Edge(pid 1423)用独立 Swift 探针验证置位前后树规模
(71/0 → 698/85);42 个单测全过。

## 2026-06-12 追加③:Music 搜索碰壁 + 让位三连误停修复

**现象**(events.jsonl #9–#20 完整还原):模型按手册操作 Music 搜索——聚焦搜索框 ✓、
set_value 回读一致 ✓、Return 走 AXConfirm「成功」✓、搜索按钮 AXPress「成功」✓——
**但搜索从未提交**(树三读无结果页,焦点跳回 Window)。同会话「物理鼠标输入」让位
误触发 3 次:岛是非激活面板,用户点过一次目标 app 后系统焦点一直挂在它身上,此后
用户挪动鼠标看屏幕/点岛上的发送,位移 >8pt 即误停。

**修复**:
1. **Music 搜索快路(URL scheme)**:`open -g "music://music.apple.com/cn/search?term=…"`
   实测直达结果页(后台、零 TCC)。apple_music.md 重写:URL 为主路,在 app 内搜索框
   死磕被明令禁止("第二次想点搜索框/搜索按钮时就停,改走 URL");结果页选歌双击
   播放的既有流程保留。
2. **user_yield v2**:鼠标信号从「光标位移 >8pt」改为「真实交互事件」——
   左/右/中键按下、滚轮(CGEventSourceSecondsSinceLastEventType,HID 计数器),
   悬停/路过不再算;新增 `WAI_COMPUTER_MOUSE_YIELD=0` 开关(与键盘路对称)。
   computer.rs 预检再加**空间闸**:鼠标信号还须光标此刻悬在目标窗口区域内
   (snapshot.view 几何 ±8pt),点岛/点别处不算抢;键盘不加空间闸(焦点在目标 app
   时真实击键就是打进它)。判定持续性不变:一旦命中,直到下次 get_app_state 重新
   arm 才解除。

## 2026-06-13 第二批:Record→Replay + Skysight-lite 补缺口

**关键发现**:这两条链其实**早已存在**于 self-evolution 系统,本批是补质量/打通缺口,非从零造:
- Record→Replay = `RecordingService.swift`(listen-only CGEventTap 录用户演示,已做 AX 富化)
  + `Sources/tools/skysight/record_distill.py`(蒸馏成 skill) + `SkillStore.swift`(adopt→TRUSTED.md 注入)。
- Skysight = `ActivityObserver.swift`(采样前台 app+窗口标题) + `Sources/tools/skysight/rollup.py`
  (10min/6h 滚动摘要 → CURRENT.md passive context)。

### A. Skysight-lite:把 WAI 自己的动作纳入活动记忆(核心缺口)
此前 `rollup.py` 只读 `skysight/events.jsonl`(用户前台活动),完全不知道 `computer-events/`
(wai 自己的动作)。改动(纯 Python,`rollup.py`):
- 新增 `read_computer_events()` 扫 `~/.wai/computer-events/*/events.jsonl`,只纳入会改变状态的
  动作(`COMPUTER_VERBS`;`state.read`/`element.refetched` 噪声排除);`read_events()` 合并两源、
  每条带 `_src`;`compact_events()` 按源区分渲染(用户 `HH:MM app — title` vs WAI
  `HH:MM ▸WAI clicked 「x」 in app ✓`);确定性 digest 分类列出;`SUMMARIZER_RULES` taint 分流
  (WAI 动作可信、观察内容 untrusted 且 sticky);`CURRENT.md` 措辞容纳两者。
- watermark 沿用 `last_10min_end`(时间),天然支持多源合并,**无需** per-file offset。
  `WAI_SKYSIGHT_INCLUDE_COMPUTER=0` 可关。
- 实证:真实 6 session / 26 wai-action,确定性路径正确摘出 WAI 点 B 站视频、搜「跨时代 周杰伦」、
  点搜索;混合渲染 + ✓/✗ + 分类 digest 全对。

### B. Record→Replay:蒸馏质量根治
**根因**:`RecordingService.elementUnder` 只取 hit-test 最深节点,命中容器→无语义 `click AXGroup`
(旧 `b.md` 全貌:一堆 `click AXGroup` + 误录的 `type "zuohao"`)。改动:
- `RecordingService.swift`:`elementUnder` 命中容器/无 label 时沿 `AXParent` 上溯(≤4 层)找首个
  可交互角色(`interactiveRoles`)+label,命中的原始 role 留作 `hit_role`;补 `window` 字段
  (`kAXWindowAttribute`);`record()` 跳过 frontmost=自己(`selfAppName`)的事件(消除用户在岛内
  跟 wai 对话的 `type "zuohao"` 噪声)。**网页内容 AX 录制时常未展开 → 仍可能只命中容器,那部分
  语义靠 replay 阶段 computer 工具置位 AXEnhancedUserInterface 后的 get_app_state 补回。**
- `record_distill.py`:确定性骨架不再叫 "raw skeleton",富化后直接转写成语义步骤;`status` 区分
  `skeleton`(离线)/`draft`(在线),写入 index;中文 goal 挤不出 ascii slug 时兜底 source id
  (不再是无意义的 "b");`compact_trace` app 段带 window;`skeleton_verify` 从轨迹末步推断 Verify 落点。
- 实证(模拟富化数据):产出 `[Music — 音乐]` / `click AXTextField "搜索"` / `type "周杰伦"` /
  `click AXRow "跨时代"`(hit_role=AXStaticText 上溯到 AXRow)/ `click AXButton "播放"` + 带 app 的 Verify。

### C. 打通打包后的在线模型(b.md「model offline」的另一半根因)
> 本节记录 2026-06-12 的历史实现；`wai-exec`/`WAI_EXEC` 已由
> `docs/background-app-server-runtime.md` 所述的单 `wai-app-server` 架构替代。

`record_distill`/`rollup` 的 `find_wai_exec` 优先读 `WAI_EXEC` env;`AppPaths.waiExec()` 定位
bundle `Contents/Helpers/wai-exec`(dev 树回退);`RecordingService.kickoffDistill` 与
`ActivityObserver.maybeRollup` spawn 时注入 → 打包后脚本也能调本地模型精炼(否则只在开发树
相对路径找 wai-exec,打包即 dead,永远走确定性降级)。

### D. 当时未动:注入架构(已被第三批推翻,见下)
第二批保留了 `draft→adopt→TRUSTED.md` 旁路。第三批按用户要求改为标准 SKILL.md + wai 原生加载。

## 2026-06-13 第三批:learned skill 标准化 + 两层自动晋升

推翻第二批 D 节决定 —— learned skill 改为**主流 Agent Skills 格式**,被 wai 内核原生加载。

**格式标准化**:从扁平 `~/.wai/skills/<slug>.md`(无 frontmatter,wai loader 扫不到,只能走
TRUSTED.md 注入旁路)改为:
- 草稿 `~/.wai/skills/.drafts/<slug>/SKILL.md`(`.` 开头 → loader 不扫,不污染)
- 采纳 `~/.wai/skills/<slug>/SKILL.md` + 旁挂 `meta.json`(wai 状态机,不污染标准 SKILL.md)
- **退役 TRUSTED.md 注入** → adopted skill 由 wai core-skills **原生加载**(渐进式披露/按需 mention)。
- 新建共享库 `Sources/tools/skysight/skill_store.py`(格式渲染/破坏性词表/信任阶梯/索引/墓碑),
  record_distill 与 skill_score 共用;`SkillStore.swift` 重写(读子目录+meta、adopt=移目录、
  迁移旧扁平 b.md + 清 TRUSTED.md/adopted.json);`AppServerBridge` 删 TRUSTED 注入段。

**信任阶梯**:skeleton(离线骨架)→ draft(在线精炼)→ adopted(采纳)→ verified(成效达标);banned 墓碑。

**第一层·置信晋升(record_distill,即时)**:status=draft + confidence=high + 演示≥4 步 +
**非破坏性**(词表对齐 sensitivity.rs)+ 未墓碑 → 自动采纳。模型蒸馏多输出 CONFIDENCE 行;
破坏性(删除/发送/支付/授权)**永不自动**,强制人工。

**第二层·成效校验(skill_score.py,观察期)**:弱归因(adopted skill 的 app + goal 关键词
[中文 bigram]命中 computer-events 动作 label/detail)算实战 ok 率;样本足(≥2 会话/≥4 动作)
且 ok≥80% → verified,ok<50% → 标记 needs_refine(默认只标记,`WAI_SKILL_SCORE_AUTODEMOTE=1`
才移回草稿)。island(AppDelegate)启动后台跑一轮。归因弱是 MVP 妥协(精确归因需注入时落
thread_id→slugs,后续增强)。该 app 唯一 adopted skill 时退化按 app 归因。

**用户 👍/👎(第三维,2026-06-13 追加)**:岛大拇指原只喂 evolve recipe 子系统;现 `skill_score`
也读 `~/.wai/evolve/feedback.jsonl`,按 intent 关键词命中 skill goal 弱归因(intent 与 goal 都是
用户原话,比拿 computer-events label 去猜更准)。**三维统一判据,优先级 用户👎 > 用户👍 > 执行率**:
任何 👎→needs_refine(压倒再高的 ok 率 —— 用户说不行就压过机器判断);👎≥2 或纯👎 + autodemote→
降回草稿;👍 且无👎→助推 verified(有用户背书,执行率门槛放宽 0.6、无执行数据也认);无 thumb→
退回纯执行率。`SkillStore.LearnedSkill` 加 thumbsUp/Down,UI skill 行显示 👍N/👎M。
实证:① 100% ok+1👎→needs_refine ② 无执行数据+1👍→verified(promoted_by=feedback)
③ 无 thumb+高 ok→verified(promoted_by=score)。

**晋升后完善**:同 slug 重蒸馏 → version+1 并**降回 draft 重新晋升**(修「重蒸馏覆盖正文但
adopted 不重置」绕过 review 的 bug,对齐 evolve「改了重过闸」)。

**实证**:① 离线 skeleton/low 留 .drafts 不晋升;② 高置信 draft 自动晋升到采纳区;
③ 破坏性被硬闸挡;④ 高 ok 率→verified(promoted_by=score);⑤ 低 ok 率+autodemote→降回草稿。
Python 全过 + swift build 通过。
**端到端待验(重启后)**:问 wai「列出你可用的 skills」或直接让它做某 adopted skill 的任务,
确认 wai 原生加载了 `~/.wai/skills/<slug>/SKILL.md`(退役 TRUSTED.md 后改走原生,这步只能在
真实 wai 运行时确认)。

### 后续(宝藏图既定路线,未在本批)

1. ~~Record→Replay~~ ✅ 2026-06-13(质量根治 + 打通在线模型;后续可加 replay 执行器 + 成功率回流)。
2. ~~Skysight-lite~~ ✅ 2026-06-13(WAI 动作已纳入活动记忆;后续可吞 session metadata.json 做 6h 层)。
3. ScreenCaptureKit sidecar + 截图持久化 raw/annotated(阶段4)。
4. AppInstructions 扩容:Finder/Preview/Notes/Mail/微信/QQ/钉钉/VS Code(阶段5)。
5. MCP Elicitation 结构化确认(金矿4,需动 app-server 协议,单独立项)。
6. Error Fallback chain(金矿6):click/type 关键动作的多路径容错(AXPress→CGEvent→提示手动)。
