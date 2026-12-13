# Computer-Use 无 AX 应用支持 — 构建日志

> 记录 wai computer-use 在**无障碍(AX)树为空/过稀的自绘应用**(微信、QQ、网易云、Claude 桌面版等)上从「几乎不可用」到「可用」的一整轮改造。
> 时间跨度:**2026-07-09 ~ 2026-07-10**。
> 背景与逆向依据见 [`codex-computer-use-reverse-engineering.md`](codex-computer-use-reverse-engineering.md)。

## 问题(2026-07-09 诊断)

实测把 23 个真实会话按 app 拉开,**落点精度 = AX 树质量的函数**:
- AX 好(Chrome/Apple Music):走 Set-of-Marks「点几号」,0% 坐标回退、点得准;
- AX 空/烂(微信/QQ/网易云/Claude 桌面版):`get_app_state` 拿不到可标号元素,退回「让主模型从截图瞪像素」,通用模型不擅长 → 漏点/错点/死循环。坐标回退率:Chrome 0% vs 微信/QQ/Claude 桌面版 ~100%。

拆成两层,分别解决:
1. **感知/落点**:无 AX 时怎么知道「哪里能点」——视觉解析补出可点区域;
2. **执行/actuation**:知道坐标后,合成点击怎么真正落到这类 app 上。

---

## 阶段 1 · 视觉落点兜底(OmniParser)— 2026-07-09

**思路**(设计 B「传感器替换」):AX 稀疏时,把截图发给本地视觉解析器,拿「可点区域框」,合成为**纯坐标点击元素**注入快照 → 复用 wai 已有的 Set-of-Marks「点几号」链;有 AX 时行为不变。

- 新增 `wai/core/src/tools/handlers/computer/omniparser.rs`:手写最小 HTTP/1.1 客户端(std TcpStream,零新依赖),POST 截图 → 归一化框;`enabled()`/`parse()`,150ms 连接超时(sidecar 没起立即回退)。
- `computer.rs`:`get_app_state` 重构 capture→视觉注入→marks→annotate;`inject_vision_elements`(null-ax + 屏幕中心点的合成元素);do_click 三处 null-ax 守卫;`with_entry` refetch 加 null 守卫(否则击穿)。
- `shot.rs`:`rgba_to_png`。
- 新增 `Sources/tools/omniparser/`:`server.py`(stdlib http.server + YOLO 图标检测 + OCR)+ requirements/README/start.sh。
- 门控:仅 `AX 可标号元素 < 阈值`(或无 key window)且 sidecar 可达时才走;best-effort。

## 阶段 2 · Waisland 集成 — 2026-07-09

- `Support/ComputerUseSidecar.swift`(仿 EmbeddingService):检测/启停/健康探测/随启动自启;模型下载;环境准备(建 venv + 装依赖)。
- `Views/ComputerUseSettingsTab.swift` + 设置 → 高级 → **「Computer Use」**面板(icon cursorarrow.rays)。屏幕操作三开关(光标/光幕/双⌘截图)迁入此页。
- `AppServerBridge`:按开关给内核注入 `WAI_OMNIPARSER_URL` / `WAI_OMNIPARSER_MODELS`。
- 环境统一物化在 `~/.wai/omniparser/`(启动 bootstrap 写目录 + server.py;venv/模型不入本体、手动获取)。

## 阶段 3 · 实测诊断与关键修复 — 2026-07-09

真机测试暴露一串问题,逐个修:

- **OmniParser 静默空转(头号)**:sidecar OCR(easyocr CPU)6-16s,而内核读超时 4s → parse 每次读超时 → 从不注入。**修:默认超时 4s→20s**(`omniparser.rs`)。
- **门槛太严**:`omniparser_min_marks` 8→**30**(源码默认 + `~/.wai/computer-flags.toml` 热生效),提高视觉使用频率。
- **「未观察到界面变化」误报**:`observe_state` 只看焦点/标题,自绘 app 上点成功也报「没变化」逼重试。**修:加 key window 结构指纹 `tree_fp`**(复用 settle fingerprint),导航/菜单/按钮态变化都识别为「界面内容有更新」。
- (更早)用户已修 `user_yield` 相关误停,并加了雾幕/光标叠层。

## 阶段 4 · 真实点击(执行层)— 2026-07-09

**微信实测:定位准了但坐标点击不生效。** 根因:wai 合成点击走 `CGEvent::post_to_pid`(静默、不动真光标),微信这类自绘 app 无视它(它们靠窗口服务器命中/真光标位置)。

- **修:`real_click`(`computer.rs`)** —— 经 **Session tap** 投递(`CGWarpMouseCursorPosition` 效果由 MouseMoved 达成:移真光标+激活 hover → down/up → 光标移回原位)。真实点击、经窗口服务器,微信/QQ 就吃。
- **门控 `use_real_click`**:仅本快照触发过视觉兜底(= 无 AX)的 app 才用;有 AX 的仍走静默 post_to_pid。env `WAI_COMPUTER_REAL_CLICK=1/0` 可强制。`Snapshot.vision_active` 记录。
- (参考 Codex 逆向:它不用 CGEvent,用 dlsym 私有 CGS/SLPS 往 PSN 投事件记录 + CPS 焦点管理;wai 选公有 API 的等价物 Session tap,避开私有 API 脆性。)
- **文本输入改默认剪贴板**(`do_type`):Cmd+V 经应用 Edit▸Paste 菜单 AXPress 解析,后台/无 AX 可靠;逐字合成键(post_to_pid,微信会丢)降为最后兜底。

**实测:微信可正常点动、文字可粘贴。**

## 阶段 5 · 读屏延迟优化 — 2026-07-10

`state.read` 初版 ~2.2s(几乎全是 OCR)。多管齐下:
- **A** OCR 输入降采样(easyocr 期)1024→920;
- **B** settle 上限对聊天 app 700→400ms(`computer-flags.toml [settle_budget_ms]`,热生效);
- **C** **OmniParser 结果缓存**(`omniparser.rs`):截图**字节完全一致**就复用上次解析、跳过 OCR;精确哈希无假命中;
- **E** 发给模型/OmniParser 的图 1400→**1100px**、JPEG 50→**35KB**(`shot.rs`)。

`state.read` 数列:`[2091,2242,1501,177,1971,1436]`(avg 1569,含一次 177ms 缓存命中)。但实时聊天里画面每读都变,缓存命中率低,OCR 仍是大头。

## 阶段 6 · Vision OCR 替换 easyocr — 2026-07-10

逆向发现:除 OCR 外一次读屏才 ~177ms,~1.5s 全是 easyocr(CPU)。改用 **macOS 原生 Vision `VNRecognizeTextRequest`**(神经引擎、中文 zh-Hans、系统自带零权重)。

- `server.py`:文字 OCR 从 easyocr → Vision(pyobjc `Vision`+`Quartz`);Vision 不可用则退化为只图标框。
- **实测(1100px 内核路径)**:YOLO+Vision 全量 **~0.74-0.92s**(Vision OCR ~0.6s),纯 YOLO 0.13s。**比 easyocr 快 ~7-8×。**
- `state.read` 数列:`[967,723,640,645,696,636]`,**avg 717**(vs easyocr 初版 2204,**−67%**),且稳定亚秒。
- **彻底移除 easyocr**:删三权重(释放 115M)、venv 卸载 easyocr/python-bidi/pyclipper、requirements/代码清干净。
- **Vision 档位**(Accurate/Fast)设进「Computer Use」面板,**热更新**:切换即写 `~/.wai/omniparser/ocr_level`,sidecar 每次 parse 读一次 → 即时切档,无需重启。

## 阶段 7 · 干净退出 & 收尾 — 2026-07-10

- **不留孤儿进程**:sidecar 加**父进程守望**(`WAI_PARENT_PID`,父死自杀,覆盖强退/崩溃);`applicationWillTerminate` 显式停 sidecar + wai helper;embedding 加 **PID 落盘 + 启动 reapOrphan**(清崩溃遗留的 llama-server)。
- **修 pip 坑**:`ComputerUseSidecar.setupEnvironment` 改 `python -m pip`(venv 被挪到 ~/.wai 后 `bin/pip` 的 shebang 失效)。
- **build-app.sh**:打包排除 `tools/omniparser/.venv` 与 `*.pt/*.pth`(重资产不入包)。
- 设置页 caption/footer 全部精简为「一眼看懂」,去掉实现细节。

---

## 最终形态(2026-07-10)

**一次「读屏 + 动作」回合:~2.7s → ~1.1-1.2s。** 微信/QQ 等无 AX app 可用。

流程:`get_app_state` → AX 稀疏则截图发 sidecar → **YOLO 图标 + macOS Vision 文字** → 合成坐标点击元素注入(Set-of-Marks)→ 模型「点几号」→ **无 AX app 走 Session-tap 真实点击**(真光标动、雾幕/光标叠层跟随),有 AX app 走静默 AXPress/post_to_pid → `observe` 结构指纹判生效。

### 关键开关 / 配置
| 位置 | 键 | 默认 | 作用 |
|---|---|---|---|
| 设置面板 | 视觉辅助点击 / 识别文字 / 文字识别精度 | 关 / 开 / 精确 | 主开关 / OCR / Vision 档(热切) |
| env(内核) | `WAI_OMNIPARSER` `_URL` `_TIMEOUT_MS`(20000) | | 视觉兜底连接 |
| env(内核) | `WAI_COMPUTER_REAL_CLICK` | (视 vision_active) | 强制/禁真实点击 |
| `~/.wai/computer-flags.toml` | `[meta] omniparser_min_marks`(30) · `[settle_budget_ms]` | | 热调参 |
| `~/.wai/omniparser/ocr_level` | accurate\|fast | accurate | Vision 档(设置页写,sidecar 热读) |
| env(sidecar) | `OMNIPARSER_OCR` `OMNIPARSER_VISION_LEVEL` `WAI_PARENT_PID` | | OCR 开关 / 档 / 父守望 |

### 主要文件
- 内核:`wai/core/src/tools/handlers/computer/{omniparser.rs, computer.rs, shot.rs, settle_budget.rs}`
- sidecar:`Sources/tools/omniparser/{server.py, requirements.txt, README.md, start.sh, capture_windows.py}`
- 岛:`Sources/Waisland/Support/{ComputerUseSidecar.swift, EmbeddingService.swift}`、`Views/ComputerUseSettingsTab.swift`、`Support/SettingsStore.swift`、`App/AppDelegate.swift`、`Model/AppServerBridge.swift`、`build-app.sh`

### 已知遗留 / 可继续
- 缓存对实时聊天命中率低(画面每读都变);感知哈希能提命中但有假命中风险,当前用精确哈希。
- 叠层「双光标」观感(真实点击时真光标 + 虚拟光标叠层同处)未精修——功能不受影响。
- OmniParser 图标检测仍依赖 torch/ultralytics(~GB venv);仅文字侧去了 easyocr。
