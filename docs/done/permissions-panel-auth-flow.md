# 设置 ▸ 权限:授权判定与「去授权」流程(2026-07-24)

两天内对「权限」面板做的三轮工作:通知误报修复 → 六项判定全量审计 → 授权请求流程改造。
涉及文件:`Sources/Waisland/Views/PermissionsSettingsTab.swift`、`Sources/Waisland/Model/EventKitService.swift`。

## 判定口径(CapabilityChecker)

| 权限 | 判定 API | 口径 |
|---|---|---|
| 辅助功能 | `AXIsProcessTrusted()` | 布尔 |
| 屏幕录制 | `CGPreflightScreenCaptureAccess()` | 布尔 |
| 输入监控 | `IOHIDCheckAccess(.listenEvent)` | `== granted` |
| 提醒事项 | `EKEventStore.authorizationStatus(.reminder)` | `authorized / fullAccess` |
| 日历 | `EKEventStore.authorizationStatus(.event)` | `authorized / fullAccess / **writeOnly**`(app 的日历能力只有 addEvent 纯写入,「仅添加」档已完全够用) |
| 通知 | `getNotificationSettings`(经 `NotificationManager.safeCenter`) | `authorized / provisional`;裸二进制无 bundle 时跳过探测 |

2026-07-24 审计结论:六项判定与真实能力全部吻合(用同身份探针 + lldb 注入运行中进程 +
实际拉数据三方对照验证;方法与仪器局限见 memory `notif-auth-process-freeze`)。

## 「去授权」流程(CapabilityChecker.request)

原则:**有原生请求 API 的先真正发起请求**(弹系统授权框,点「允许」后运行中的进程立即
可见并回查刷新);已拒绝或 API 静默的场景才深链系统设置分页兜底。

- 辅助功能:`MacPermissions.requestAccessibility()`(注册进列表,提示每 app 只弹一次)+ 分页兜底;授权即时生效。
- 屏幕录制:`MacPermissions.requestScreenRecording()`(每进程只弹一次)+ 分页。
- 输入监控:`IOHIDRequestAccess` + 分页。
- 日历/提醒:notDetermined → `EventKitService.requestFullAccessTo{Events,Reminders}` 弹框,完成后刷新;否则分页。裸二进制没有用途描述键,发起请求会被系统杀进程,一律降级为分页。
- 通知:notDetermined → `requestAuthorization` 弹框;否则分页。

## macOS 26 进程内授权状态冻结(重启才生效)

实测(2026-07-24,通知项实证):**进程启动后,用户在系统设置里手动改的授权对该进程不可见**
——`getNotificationSettings` 一直返回启动时的旧状态,`requestAuthorization` 被静默拒
(UNErrorCode 1),进程内无法自愈,重启 app 后立即恢复正常。屏幕录制/输入监控历来同类
(系统设置改完会提示「退出并重新打开」)。辅助功能不受影响(即时生效)。

对策:每行点过「去授权」后仍未授权的,追加橙色提示按钮**「已开启仍未生效？重启 Waisland」**
一键重启(延迟 1s 拉起新实例 + `NSApp.terminate` 走完整清理);footer 也有一句通用说明。
经 app 自己弹框授权的路径不受冻结影响,这也是请求流程改造的意义:把新用户引向不会踩
冻结陷阱的路。
