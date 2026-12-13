import SwiftUI
import AppKit
import CoreGraphics
import EventKit
import IOKit.hid
import Speech
import UserNotifications
import ApplicationServices

/// 「权限 / 能力」面板 —— 把 computer 这层从黑箱变成可信系统:一眼看清 wai **能做什么、
/// 缺哪项权限、为什么需要、现在授没授**,以及它**始终不碰**的硬边界。
///
/// 借鉴 Codex Computer Use 那个专门的权限窗口(明确区分 Accessibility / Screen Recording)。
/// wai 的权限说明此前散落在 instructions、EventKit bridge、RecordingService 各处;这里统一
/// 成一个面板:每项能力对应它依赖的系统权限 + 实时授权状态 + 一键去授权。

@MainActor
final class CapabilityChecker: ObservableObject {
    @Published var accessibility = false
    @Published var screenRecording = false
    @Published var inputMonitoring = false
    @Published var reminders = false
    @Published var calendar = false
    @Published var notifications = false
    @Published var audioCapture = false
    @Published var speechRecognition = false

    /// 重新探测所有权限。同步项立即更新;通知是异步的,回来再刷。
    func refresh() {
        accessibility = AXIsProcessTrusted()
        screenRecording = CGPreflightScreenCaptureAccess()
        inputMonitoring = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        reminders = Self.ekGranted(.reminder)
        calendar = Self.ekGranted(.event)
        // 系统音频录制没有查询 API:读传感器最近一次建 tap 的结果(AudioTranscriber 记录;
        // 从未尝试 = false → 显示「去授权」,点击才做一次探针 tap 触发系统授权框)。
        audioCapture = UserDefaults.standard.bool(forKey: SettingsKeys.skysightAudioTapGranted)
        speechRecognition = SFSpeechRecognizer.authorizationStatus() == .authorized
        // 必须走 NotificationManager.safeCenter:裸二进制(快照/自检/swift run)
        // 没有 app bundle,直接 UNUserNotificationCenter.current() 会抛
        // NSException 当场崩溃;无 bundle 时跳过探测,保持「未授权」展示。
        if let center = NotificationManager.safeCenter {
            center.getNotificationSettings { s in
                // provisional(静默送达)也算已授权。注意:进程启动后才在系统设置里
                // 手动改的通知开关,这里查不到(实测 macOS 26 进程内状态不随外部
                // 变化刷新,重启 app 才生效),面板 footer 有对应提示。
                let on = s.authorizationStatus == .authorized || s.authorizationStatus == .provisional
                Task { @MainActor in self.notifications = on }
            }
        }
    }

    private static func ekGranted(_ type: EKEntityType) -> Bool {
        switch EKEventStore.authorizationStatus(for: type) {
        case .authorized, .fullAccess: return true
        // 「仅添加」读不到日程,查询与修改都会失败,按未授权展示
        default: return false
        }
    }

    // MARK: - 发起授权

    /// 本次会话里点过「去授权」的项。点过之后仍未授权的行会追加「重启生效」提示——
    /// 实测 macOS 26 部分权限(通知实证;屏幕录制/输入监控历来同类)在系统设置里手动
    /// 开启后,已运行进程读到的仍是启动时的冻结旧值,只有重启 app 才能看到新授权。
    @Published var attempted: Set<Permission> = []

    /// 发起授权。原则:有原生请求 API 的先真正发起请求(弹系统授权框,用户点「允许」
    /// 后状态立即生效并回查刷新);已被拒绝或 API 静默的场景才打开系统设置分页兜底。
    func request(_ p: Permission) {
        attempted.insert(p)
        switch p {
        case .accessibility:
            // 复用 MacPermissions:弹系统辅助功能提示并把 app 注册进「辅助功能」列表。
            // 该提示每个 app 只出现一次,之后调用静默,故始终同时打开分页兜底;授权
            // 对运行中的进程即时生效,回到前台刷新即可变绿。
            MacPermissions.requestAccessibility()
            p.openPane()
        case .screenRecording:
            MacPermissions.requestScreenRecording()   // 每个进程生命周期只弹一次,之后静默
            p.openPane()
        case .inputMonitoring:
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            p.openPane()
        case .reminders:
            requestEventKit(.reminder, p)
        case .calendar:
            requestEventKit(.event, p)
        case .notifications:
            requestNotifications()
        case .audioCapture:
            // 探针 tap:TCC 未决时同步触发系统授权框;已拒绝时失败 → 打开分页兜底。
            if #available(macOS 14.4, *), AudioTranscriber.probeAudioCaptureAuthorization() {
                refresh()
            } else {
                p.openPane()
            }
        case .speechRecognition:
            if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                SFSpeechRecognizer.requestAuthorization { _ in
                    Task { @MainActor in self.refresh() }
                }
            } else {
                p.openPane()
            }
        }
    }

    /// 日历/提醒:未决定时经 EventKitService 弹系统授权框,点「允许」立即生效并刷新;
    /// 已拒绝时请求 API 不再弹框,直接去系统设置分页。裸二进制(swift run/快照)没有
    /// Info.plist 的用途描述键,发起 EventKit 请求会被系统直接终止进程,一律降级为分页。
    private func requestEventKit(_ type: EKEntityType, _ p: Permission) {
        guard Bundle.main.bundleIdentifier != nil,
              EKEventStore.authorizationStatus(for: type) == .notDetermined else {
            p.openPane()
            return
        }
        Task { @MainActor in
            if type == .reminder {
                _ = await EventKitService.shared.requestReminders()
            } else {
                _ = await EventKitService.shared.requestEvents()
            }
            refresh()
        }
    }

    /// 通知:未决定时发起 requestAuthorization(弹系统授权框,点「允许」立即生效);
    /// 其余情况——已拒绝,或系统设置里手动开过但本进程状态被冻结在 notDetermined
    /// (此时请求会被系统静默拒绝,实测 UNErrorCode 1)——打开通知分页,行内提示会
    /// 引导重启。请求完成后回查刷新。
    private func requestNotifications() {
        guard let center = NotificationManager.safeCenter else {
            Permission.notifications.openPane()
            return
        }
        center.getNotificationSettings { s in
            Task { @MainActor in
                if s.authorizationStatus == .notDetermined {
                    NotificationManager.shared.requestAuthorization { _ in
                        Task { @MainActor in self.refresh() }
                    }
                } else {
                    Permission.notifications.openPane()
                }
            }
        }
    }
}

/// 一项系统权限。只负责「打开对应的系统设置分页」这个兜底动作;真正的授权请求
/// 流程在 `CapabilityChecker.request` 里按权限种类分派(能弹系统授权框的走原生 API)。
enum Permission {
    case accessibility, screenRecording, inputMonitoring, reminders, calendar, notifications
    case audioCapture, speechRecognition

    private var paneId: String {
        switch self {
        case .accessibility: return "com.apple.preference.security?Privacy_Accessibility"
        case .screenRecording: return "com.apple.preference.security?Privacy_ScreenCapture"
        case .inputMonitoring: return "com.apple.preference.security?Privacy_ListenEvent"
        case .reminders: return "com.apple.preference.security?Privacy_Reminders"
        case .calendar: return "com.apple.preference.security?Privacy_Calendars"
        case .notifications: return "com.apple.preference.notifications"
        case .audioCapture: return "com.apple.preference.security?Privacy_AudioCapture"
        case .speechRecognition: return "com.apple.preference.security?Privacy_SpeechRecognition"
        }
    }

    func openPane() {
        if let url = URL(string: "x-apple.systempreferences:\(paneId)") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct PermissionsSettingsTab: View {
    @StateObject private var checker = CapabilityChecker()

    /// 一行能力:依赖的权限 + 它解锁了什么。
    private struct Cap: Identifiable {
        // caps 是计算属性,每次 body 重算都重建数组;id 用 UUID() 会让 SwiftUI 视为
        // "全删全插"(每次 app 激活刷新授权状态都整列表拆重建)。title 恒定且唯一,用它。
        var id: String { title }
        let title: String
        let enables: String
        let permission: String
        let icon: String
        let tint: Color
        let granted: Bool
        let request: Permission
    }

    private var caps: [Cap] {
        var list = [
            Cap(title: "屏幕操作", enables: "读应用界面、点击控件、输入文本(computer 工具的根基)",
                permission: "辅助功能", icon: "macwindow.and.cursorarrow", tint: .blue,
                granted: checker.accessibility, request: .accessibility),
            Cap(title: "看屏幕内容", enables: "截图判断点哪里、读取视觉内容、Appshot 抓前台 app、SkySight 画面帧传感器",
                permission: "屏幕录制", icon: "camera.viewfinder", tint: .red,
                granted: checker.screenRecording, request: .screenRecording),
            Cap(title: "教我做与 Appshot", enables: "演示录制的键盘监听、双 ⌘ 抓图(监听-only,不拦截输入)",
                permission: "输入监控", icon: "keyboard", tint: .orange,
                granted: checker.inputMonitoring, request: .inputMonitoring),
            Cap(title: "提醒事项", enables: "查看、添加、修改和完成提醒",
                permission: "提醒事项", icon: "checklist", tint: .green,
                granted: checker.reminders, request: .reminders),
            Cap(title: "日历", enables: "查看、添加、修改和删除日程",
                permission: "日历", icon: "calendar", tint: .pink,
                granted: checker.calendar, request: .calendar),
            Cap(title: "通知", enables: "回复完成 / 出错 / 待审批时给你发系统通知",
                permission: "通知", icon: "bell.badge", tint: .purple,
                granted: checker.notifications, request: .notifications),
        ]
        if #available(macOS 14.4, *) {
            // SkySight 声音传感器:采的是**本机播放的声音**(process-tap 全局混音),
            // 不是麦克风——文案必须讲清,这是最常被误解的一项。
            list.append(Cap(
                title: "听系统声音", enables: "SkySight 声音传感器把本机播放的声音转写进被动记忆(只采系统音频,不采麦克风)",
                permission: "系统音频录制", icon: "waveform", tint: .cyan,
                granted: checker.audioCapture, request: .audioCapture))
        }
        if #unavailable(macOS 26.0) {
            // macOS 26+ 走 SpeechAnalyzer(资产下载制,免授权);更老系统回退
            // SFSpeechRecognizer 才需要「语音识别」授权,26+ 上这一行没有意义。
            list.append(Cap(
                title: "转写系统声音", enables: "声音传感器的设备端语音识别(强制离线,云端永不启用)",
                permission: "语音识别", icon: "text.bubble", tint: .indigo,
                granted: checker.speechRecognition, request: .speechRecognition))
        }
        return list
    }

    var body: some View {
        Form {
            Section {
                ForEach(caps) { cap in
                    HStack(alignment: .top, spacing: 11) {
                        SettingsIcon(symbol: cap.icon, tint: cap.tint, size: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(cap.title).font(.system(size: 13, weight: .semibold))
                                Text("需要「\(cap.permission)」权限").font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            Text(cap.enables).font(.system(size: 11)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        statusControl(cap)
                    }
                    .padding(.vertical, 3)
                }
            } header: {
                Text("能力与权限")
            } footer: {
                Text("在系统设置里打开权限后，这里仍没变的话，重启 WAI。")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .listRowBackground(Color.settingsCard)

            Section {
                boundaryRow("密码框不碰", "密码 / 密钥输入框 wai 绝不替你输入,任何确认都绕不过")
                boundaryRow("安全应用不碰", "登录窗口、钥匙串、SecurityAgent、密码管理器内不做任何操作")
                boundaryRow("破坏性操作先确认", "删除 / 发送 / 支付 / 转账 / 授权等会先向你说明并征得同意")
                boundaryRow("你一动手就让位", "你在 wai 操控的 app 上动了鼠标或键盘,它立即停手交还控制权")
            } header: {
                Text("始终生效的安全边界")
            } footer: {
                Text("这些边界写在代码里，不受上面的权限影响。")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .listRowBackground(Color.settingsCard)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onAppear { checker.refresh() }
        // 从系统设置授权回来后,窗口重新激活时刷新状态。
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            checker.refresh()
        }
    }

    @ViewBuilder private func statusControl(_ cap: Cap) -> some View {
        if cap.granted {
            Label("已授权", systemImage: "checkmark.circle.fill")
                .labelStyle(.titleAndIcon)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.green)
        } else {
            VStack(alignment: .trailing, spacing: 4) {
                Button("去授权") { checker.request(cap.request) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                if checker.attempted.contains(cap.request) {
                    // 点过「去授权」仍未变绿:多半是在系统设置里开了、但本进程读到的
                    // 是启动时的冻结旧值(通知实证如此),就地给一个重启出口。
                    Button("已开启仍未生效？重启 WAI") { relaunchApp() }
                        .buttonStyle(.plain)
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    /// 重启 Waisland:先派生一个延迟 1s 拉起新实例的壳进程,再走正常退出
    /// (NSApp.terminate → applicationWillTerminate 完整清理,helper 不会成孤儿)。
    /// 延迟是为了让旧实例先退干净,避免两个实例短暂抢刘海。
    private func relaunchApp() {
        let path = Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open -n '\(path)'"]
        try? p.run()
        NSApp.terminate(nil)
    }

    private func boundaryRow(_ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: "lock.shield.fill")
                .foregroundStyle(.green)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
    }
}
