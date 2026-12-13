# macOS 系统级命令能力清单（GUI-MCP 工具化蓝图）

> 2026-07-23 盘点。本文档是把 macOS 系统级 CLI 能力经 **Waisland GUI 进程的 MCP 桥**暴露给 wai 内核的总清单与进度看板。
>
> **为什么走 GUI**：与 EventKit 同理——TCC（Automation / 屏幕录制 / 日历等）归因到 Waisland 主 app 才能授权成功，后台 helper 里直接跑 osascript 会被 TCC 拦。现有通道：`EventKitHTTPServer`（loopback `127.0.0.1:8731`，`POST /mcp`，StreamableHttp，由 wai-app-server 的 MCP client 直连，不经模型沙箱）。系统工具沿用该桥或同构新桥。
>
> **状态图例**：⬜ 未开始 · 🚧 开发中 · ✅ 已完成 · ❌ 红线（永不暴露）
>
> **来源验证（2026-07-24 本机逐条确认）**：全部 80 条命令齐全，均位于系统路径（`/usr/bin`、`/usr/sbin`、`/bin`、`/sbin`），零第三方依赖。两个例外注记：`sdef`、`stapler` 实为 Xcode CLT 转发壳（xcrun shim，未装开发者工具的机器不可用）；§6 的「音量」「Music」两条是 osascript 承载的 AppleScript 能力，非独立命令。另：盘点口径是"系统命令面"，实现口径是"同能力有原生 Framework 时优先原生"（NSWorkspace/NSPasteboard/Security.framework），CLI 是能力地图与兜底，不是每条都真的 spawn。

## 总览

| # | 域 | 进度 |
|---|---|---|
| 1 | 应用与 GUI 自动化 | ⬜ |
| 2 | 系统设置与系统信息 | ⬜ |
| 3 | 电源、睡眠与用户会话 | ⬜ |
| 4 | 网络 | ⬜ |
| 5 | 文件、Spotlight 与剪贴板 | ⬜ |
| 6 | 截图、语音、声音和媒体 | ⬜ |
| 7 | 磁盘、镜像与归档 | ⬜ |
| 8 | 安全、隐私与代码签名 | ⬜ |
| 9 | 日志、性能与故障诊断 | ⬜ |

## 设计总则

- **读写拆分**：查询与修改必须是独立工具，禁止一个工具同时承担两者。
- **高风险动作独立成工具**：睡眠/注销/重启/关机、断网类修改等各自独立，且需明确确认。
- **秘密不进 argv/stdout/日志**：Wi-Fi 密码、钥匙串项等一律不落命令行参数；剪贴板用 `NSPasteboard`、钥匙串用 `Security.framework` 原生实现，不经 shell。
- **网络类写操作先存档**：改 DNS/代理/Wi-Fi/DHCP 前必须先保存旧状态，可回滚。
- **版本敏感标识维护白名单**：System Settings pane/anchor 不是 Apple 承诺的稳定接口，按 macOS 版本维护白名单。
- **禁止通用参数直通**：不提供"任意 AppleScript / 任意 diskutil 参数 / 任意进程强杀"这类透传入口。

---

## 1. 应用与 GUI 自动化

| 命令 | 主要能力 | 权限/风险 | 状态 |
|---|---|---|---|
| `open` | 打开 App、文件、目录、URL；Finder 定位；后台启动 App | 低风险，适合 MCP | ⬜ |
| `osascript` | 执行 AppleScript/JXA，控制 Finder、Music、System Settings 等 | Apple Events 需要 Automation TCC | ⬜ |
| `shortcuts` | 列出、查看、执行系统快捷指令 | 快捷指令内部副作用未知，需白名单 | ⬜ |
| `automator` | 执行 Automator Workflow | 遗留技术，只适合可信工作流 | ⬜ |
| `lsappinfo` | 查询前台、可见、运行中的 App | 查询可用；不建议用它强杀 App | ⬜ |
| `pgrep` / `ps` | 查询进程状态 | 只读 | ⬜ |
| `pkill` / `killall` | 终止进程 | 可能丢失未保存内容 | ⬜ |
| `sdef` | 读取 App 支持的 AppleScript 能力字典 | 适合开发期能力发现；CLT 转发壳，依赖开发者工具 | ⬜ |

**拟封装工具**

- [ ] `open_app`
- [ ] `open_url`
- [ ] `open_file`
- [ ] `reveal_in_finder`
- [ ] `get_frontmost_app`
- [ ] `list_running_apps`
- [ ] `quit_app`
- [ ] `run_shortcut`

**红线** ❌：`run_raw_applescript`、任意 JXA、任意进程强杀。

## 2. 系统设置与系统信息

| 命令 | 主要能力 | 权限/风险 | 状态 |
|---|---|---|---|
| `sw_vers` | macOS 版本和构建号 | 只读 | ⬜ |
| `system_profiler` | 硬件、显示器、网络、USB、蓝牙、电源等完整信息 | 只读，但输出可能很大 | ⬜ |
| `sysctl` | 内核、CPU、内存等信息 | 查询安全，禁止任意写入 | ⬜ |
| `ioreg` | IOKit 硬件设备树、电池、显示器、USB 等信息 | 只读，接口偏底层 | ⬜ |
| `defaults` | 读取或写入用户偏好域 | 写错 key/type 可能破坏应用设置 | ⬜ |
| `plutil` | 查询、校验、转换、修改 plist | 读写必须拆分 | ⬜ |
| `systemsetup` | 时区、网络时间、电脑名、睡眠、远程登录等 | 修改通常需要管理员权限 | ⬜ |
| `scutil` | 电脑名、DNS、代理、网络可达性、VPN | 修改名称/网络需管理员权限 | ⬜ |
| `softwareupdate` | 查询、下载、安装系统更新 | 安装可能重启 | ⬜ |
| `profiles` | 查询 MDM 和配置描述文件 | 删除配置风险高 | ⬜ |

系统设置页面经 `open "x-apple.systempreferences:<pane>"` 打开。当前系统确认存在隐私、网络、声音、显示器、电池、共享、软件更新等页面标识，但 pane/anchor **不是稳定接口，须按 macOS 版本维护白名单**。

**拟封装工具（草案，实现前定稿）**

- [ ] `get_macos_version`
- [ ] `get_hardware_info`（system_profiler 指定 dataType，防全量爆输出）
- [ ] `open_settings_pane`（白名单内 pane）
- [ ] `read_defaults` / `write_defaults`（读写拆分，写限白名单域）

## 3. 电源、睡眠与用户会话

| 命令 | 主要能力 | 权限/风险 | 状态 |
|---|---|---|---|
| `pmset -g` | 查询电池、充电、睡眠策略、唤醒计划和睡眠阻止项 | 只读 | ⬜ |
| `pmset` 写操作 | 设置睡眠、显示器关闭、Power Nap、定时唤醒/关机 | 通常需要 root | ⬜ |
| `caffeinate` | 临时防止系统或显示器睡眠 | 结束进程即可恢复，非常适合 MCP | ⬜ |
| `shutdown` | 关机、重启或定时关机 | 高风险，需明确确认 | ⬜ |
| `launchctl` | 查询、加载、停止 launchd 服务 | 只适合管理 Waisland 自有服务 | ⬜ |
| `id` / `who` / `w` / `last` | 当前用户、登录会话、登录历史 | 只读，但涉及隐私 | ⬜ |
| `dscl` | 查询或修改用户、组、密码 | 修改风险很高 | ⬜ |

**拟封装工具（优先能力）**

- [ ] `get_battery_status`
- [ ] `get_power_settings`
- [ ] `prevent_sleep`
- [ ] `stop_prevent_sleep`
- [ ] `sleep_display`
- [ ] `schedule_wake`
- [ ] `get_current_user`

立即睡眠、注销、重启、关机**必须是独立高风险工具**（各自确认，不与查询类混用）。

## 4. 网络

| 命令 | 主要能力 | 权限/风险 | 状态 |
|---|---|---|---|
| `networksetup` | Wi-Fi、DNS、代理、DHCP、静态 IP、网络服务和网络位置 | 写操作可能立即断网 | ⬜ |
| `scutil --dns/--proxy` | 查询系统实际生效的 DNS 和代理 | 只读 | ⬜ |
| `scutil -r` | 检查目标地址的系统级可达性 | 只读 | ⬜ |
| `scutil --nc` | 查询、连接、断开系统 VPN | 会改变网络出口 | ⬜ |
| `ipconfig` / `ifconfig` | 查询接口、IP 和链路状态 | 查询安全 | ⬜ |
| `route` | 查询或修改路由 | 修改需要严格限制 | ⬜ |
| `dns-sd` | Bonjour 服务发现 | 只读发现 | ⬜ |
| `dscacheutil` | DNS、目录服务查询和缓存处理 | 刷新缓存需受控 | ⬜ |
| `nettop` / `tcpdump` | 网络连接和数据包诊断 | tcpdump 通常需要管理员权限 | ⬜ |

**拟封装工具**

- [ ] `get_network_status`
- [ ] `get_wifi_status`
- [ ] `list_network_services`
- [ ] `get_dns`
- [ ] `get_proxy`
- [ ] `check_reachability`
- [ ] `list_vpn`
- [ ] `connect_vpn`
- [ ] `disconnect_vpn`

设置 DNS、代理、Wi-Fi、DHCP 前**必须先保存旧状态**；密码不能进命令行参数或日志。

## 5. 文件、Spotlight 与剪贴板

| 命令 | 主要能力 | 权限/风险 | 状态 |
|---|---|---|---|
| `mdfind` | 使用 Spotlight 搜索文件和内容 | 快速，结果受索引和 TCC 影响 | ⬜ |
| `mdls` | 读取文件 Spotlight 元数据 | 只读 | ⬜ |
| `mdutil` | 查询、启停或重建 Spotlight 索引 | 初期只适合查询状态 | ⬜ |
| `stat` / `file` | 文件状态和类型 | 只读 | ⬜ |
| `xattr` | 查询或修改扩展属性、隔离属性 | 删除 quarantine 风险高 | ⬜ |
| `plutil` | 读取和修改 plist | 写操作需要原子替换 | ⬜ |
| `pbcopy` / `pbpaste` | 写入或读取剪贴板 | 可能读取到密码或令牌 | ⬜ |
| `textutil` | 文本文档格式转换 | 可能覆盖输出文件 | ⬜ |
| `sips` | 图片尺寸、格式、颜色配置转换 | 写操作需防覆盖 | ⬜ |
| `qlmanage` | Quick Look 预览与缩略图生成 | 适合生成预览 | ⬜ |

剪贴板**直接用 Swift `NSPasteboard`** 实现，避免内容进入 shell、日志和进程参数——正好在 GUI 进程内，天然合适。

**拟封装工具（草案）**

- [ ] `spotlight_search`
- [ ] `get_file_metadata`
- [ ] `read_clipboard` / `write_clipboard`（NSPasteboard 原生）
- [ ] `convert_image`（sips，防覆盖）
- [ ] `quicklook_thumbnail`

## 6. 截图、语音、声音和媒体

| 命令 | 主要能力 | 权限/风险 | 状态 |
|---|---|---|---|
| `screencapture` | 全屏、窗口、区域截图以及录屏 | 需要屏幕录制权限 | ⬜ |
| `say` | 系统语音合成、生成音频文件 | 低风险 | ⬜ |
| `afplay` | 播放本地音频 | 低风险，可停止 | ⬜ |
| `osascript set volume` | 查询、设置音量和静音 | 参数需限制在合理范围 | ⬜ |
| Music AppleScript | 播放、暂停、上下曲、当前歌曲 | 需要 Automation → Music | ⬜ |

macOS **没有**公开稳定的"控制任意媒体 App"系统 CLI，也没有稳定系统命令用于：

- 任意蓝牙设备连接
- 默认音频输入/输出设备切换
- 专注模式完整管理
- 任意 App 窗口移动和缩放
- 通知中心历史管理

这些能力需要原生 Framework、快捷指令或经过验证的 GUI 自动化（→ computer-use 域，不在本清单内）。

**拟封装工具（草案）**

- [ ] `take_screenshot`（注意与 wai computer 工具截图去重，避免双入口）
- [ ] `speak_text`
- [ ] `play_sound` / `stop_sound`
- [ ] `get_volume` / `set_volume`（限幅 0–100）
- [ ] `music_control`（播放/暂停/上下曲/当前曲目）

## 7. 磁盘、镜像与归档

| 命令 | 主要能力 | 权限/风险 | 状态 |
|---|---|---|---|
| `diskutil` | 磁盘、分区、APFS、挂载、修复和抹除 | 初期只应开放 list/info | ⬜ |
| `hdiutil` | 检查、挂载、卸载、创建和转换磁盘镜像 | 挂载可控，擦除密钥风险极高 | ⬜ |
| `tmutil` | Time Machine 状态和备份管理 | 删除备份风险高 | ⬜ |
| `ditto` | 保留 macOS 元数据地复制、压缩和解压 | 可能覆盖目标 | ⬜ |
| `zip` / `unzip` / `tar` | 常规归档 | 必须防目录穿越和覆盖 | ⬜ |
| `aa` | Apple Archive 格式归档 | macOS 原生但跨平台较弱 | ⬜ |
| `pkgutil` | 查询安装包、收据和签名 | `--forget` 会修改收据数据库 | ⬜ |
| `installer` | 安装 pkg | 管理员权限、高风险 | ⬜ |

**拟封装工具（草案，初期只读）**

- [ ] `list_disks` / `get_disk_info`（diskutil list/info）
- [ ] `get_timemachine_status`
- [ ] `create_archive` / `extract_archive`（防穿越、防覆盖）

**红线** ❌：通用 diskutil 参数入口、磁盘抹除、hdiutil 擦除密钥类操作、`installer` 直通。

## 8. 安全、隐私与代码签名

| 命令 | 主要能力 | 权限/风险 | 状态 |
|---|---|---|---|
| `security` | 钥匙串、密码、证书、身份和信任设置 | 可能直接输出秘密 | ⬜ |
| `codesign` | 查看、验证或签署 App | 签名会访问私钥并修改文件 | ⬜ |
| `spctl` | Gatekeeper 状态和 App 安全评估 | 禁止提供关闭 Gatekeeper | ⬜ |
| `syspolicy_check` | 综合检查 App 分发、签名和公证 | 适合只读安全评估 | ⬜ |
| `stapler` | 校验或写入公证票据 | validate 安全，staple 会修改文件；CLT 转发壳，依赖开发者工具 | ⬜ |
| `fdesetup` | FileVault 状态和管理 | 仅建议查询状态 | ⬜ |
| `csrutil` | SIP 状态和管理 | 仅建议查询状态 | ⬜ |
| `tccutil` | 重置隐私授权决定 | 不能查询或授予权限，只能重置 | ⬜ |
| `xattr` | 查询下载隔离标记 | 不应提供递归清除 quarantine | ⬜ |

钥匙串能力**直接用 `Security.framework`** 实现，秘密不得进入 argv、stdout 或日志。

**拟封装工具（草案，全部只读）**

- [ ] `verify_app_signature`（codesign -v / spctl -a）
- [ ] `get_gatekeeper_status`
- [ ] `get_filevault_status`
- [ ] `get_sip_status`
- [ ] `check_quarantine`（单文件查询）

**红线** ❌：关闭 Gatekeeper、递归清除 quarantine、输出钥匙串秘密、签名/staple 写操作、tccutil 重置直通。

## 9. 日志、性能与故障诊断

（本机确认存在；能力与风险为本次补全）

| 命令 | 主要能力 | 权限/风险 | 状态 |
|---|---|---|---|
| `log` | 统一日志：`show` 按时间窗+谓词查历史、`stream` 实时、`collect` 导出 logarchive | 只读；输出可能巨大，须强制时间窗+谓词；`stream` 常驻需生命周期管控；日志含敏感信息（系统默认对 private 字段打码） | ⬜ |
| `sysdiagnose` | 一键采集全量系统诊断包（日志/网络/电源/内核状态） | 需管理员；产物数百 MB、含大量隐私；生成耗时数分钟 | ⬜ |
| `sample` | 对指定进程采样调用栈 N 秒，诊断卡顿与 CPU 占用 | 只读；采样他人/系统进程需更高权限；对目标进程有轻微开销 | ⬜ |
| `vm_stat` | Mach 虚拟内存统计（free/active/wired/pageins/swap） | 只读，低风险，可轮询 | ⬜ |
| `memory_pressure` | 查询系统内存压力等级；`-S` 可模拟内存压力 | 查询只读；**模拟压力会真实挤压系统，禁止暴露** | ⬜ |
| `powermetrics` | CPU/GPU/ANE 功耗、频率、温度采样 | 需要 root；持续采样自身有开销 | ⬜ |
| `fs_usage` | 实时跟踪文件系统/网络系统调用 | 需要 root；输出洪水级，必须限时+限进程 | ⬜ |
| `opensnoop` | 跟踪文件打开事件（DTrace） | 需要 root；SIP 对受保护进程受限 | ⬜ |
| `lsof` | 列出打开的文件、网络连接、占用卷的进程 | 只读；输出含其他进程敏感路径与连接，涉及隐私；全量扫描慢，须限定目标 | ⬜ |
| `nettop` | 按进程统计网络连接与流量 | 只读；须用非交互快照模式（`-P -l 1`） | ⬜ |
| `wdutil` | Wi-Fi 诊断（`info` / `diagnose`，airport 废弃后的官方入口） | `info` 需 sudo；`diagnose` 生成诊断包含隐私 | ⬜ |

**拟封装工具（草案）**

- [ ] `query_logs`（强制时间窗+谓词白名单，防爆输出）
- [ ] `get_memory_stats`（vm_stat + memory_pressure 查询侧）
- [ ] `sample_process`
- [ ] `list_open_files`（限定 pid/路径）
- [ ] `get_network_activity`（nettop 快照）
- [ ] `get_wifi_diagnostics`（须 root，待评估）
- [ ] `get_power_metrics`（须 root，待评估）

**红线** ❌：`memory_pressure -S` 模拟压力、`fs_usage`/`opensnoop`/`sysdiagnose` 初期不暴露（root + 输出洪水/隐私包）。

---

## 红线总表（永不暴露）

| 红线 | 出处 |
|---|---|
| `run_raw_applescript` / 任意 JXA 透传 | §1 |
| 任意进程强杀 | §1 |
| `sysctl` 任意写入 | §2 |
| 无确认的睡眠/注销/重启/关机 | §3 |
| 通用 `diskutil` 参数入口、磁盘抹除、擦除密钥 | §7 |
| `installer` 直通 | §7 |
| 关闭 Gatekeeper | §8 |
| 递归清除 quarantine | §8 |
| 钥匙串秘密进 argv/stdout/日志 | §8 |
| `memory_pressure -S` 模拟压力 | §9 |

## 落地待办（实现阶段逐条勾销）

- [ ] 确定桥接方式：复用 `EventKitHTTPServer` 的 `/mcp` 挂新 namespace，或同端口新增系统工具路由（避免多桥多端口）
- [ ] 工具确认/审批 UX：高风险工具接岛内确认卡（先例：`propose_skill_revision`）
- [ ] Settings pane 白名单按当前 macOS 版本落档
- [ ] 网络写操作的旧状态存档与回滚格式
- [ ] 与 wai 内核既有 `computer` 工具的边界划分（截图、GUI 操作不重复暴露）
