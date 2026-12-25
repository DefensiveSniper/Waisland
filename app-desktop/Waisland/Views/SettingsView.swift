import Combine
import SwiftUI

extension Color {
    /// 设置页里放控件的圆角行底色:卡片底 #2B2B2D 上叠 4.5% 白。小标题不加底,只有控件行用它。
    static let settingsCard = Color(red: 52 / 255, green: 52 / 255, blue: 54 / 255)
}

/// 设置卡片的配色,取自设计稿。
enum SettingsInk {
    static let card = Color(red: 0x2B / 255, green: 0x2B / 255, blue: 0x2D / 255)
    static let border = Color.white.opacity(0.10)
    static let hairline = Color.white.opacity(0.08)
    static let nav = Color.black.opacity(0.12)
    static let caption = Color.white.opacity(0.56)
    static let selection = Color.white.opacity(0.10)
    static let hover = Color.white.opacity(0.05)
}

/// 设置卡片:左侧分区导航,右侧页头(标题、esc、×)与分区内容。主窗口的设置弹窗与离屏截图共用这一份。
/// `surface` 是承载设置的界面,通用、会话、扩展几页用它的会话与内核;卡片本身不观察它,免得流式输出时整张重算。
struct SettingsView: View {
    static let size = CGSize(width: 920, height: 680)
    /// 页头高度:左栏标题「设置」与右边分区标题落在同一条线上
    static let headerHeight: CGFloat = 56

    let surface: SurfaceState
    @Binding var selection: SettingsSection
    var onClose: () -> Void = {}

    @FocusState private var navFocused: Bool
    /// 代理「有未应用更改」的标记挂在卡片上,切到别的分区再回来仍然在。
    @State private var proxyDirty = false

    var body: some View {
        HStack(spacing: 0) {
            SettingsNav(selection: $selection)
                .frame(width: 224)
                .focusable()
                .focusEffectDisabled()
                .focused($navFocused)
                .onKeyPress(.downArrow) { step(1); return .handled }
                .onKeyPress(.upArrow) { step(-1); return .handled }
            Rectangle().fill(SettingsInk.hairline).frame(width: 1)
            VStack(alignment: .leading, spacing: 0) {
                header
                SettingsDetail(section: selection, surface: surface, proxyDirty: $proxyDirty)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .background(SettingsInk.card)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(SettingsInk.border))
        .onAppear { navFocused = true }   // 打开即把键盘焦点从背后的输入框收进卡片
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text(selection.title)
                .font(.system(size: 18, weight: .semibold))
            Spacer(minLength: 0)
            SettingsCloseButton(action: onClose)
        }
        .frame(height: Self.headerHeight)
        .padding(.leading, 28)
        .padding(.trailing, 14)
    }

    private func step(_ delta: Int) {
        let order = SettingsNav.order
        guard let index = order.firstIndex(of: selection) else { return }
        selection = order[(index + delta + order.count) % order.count]
    }
}

// MARK: - 分区导航

private struct NavGroup: Identifiable {
    let label: String?
    let items: [SettingsSection]
    var id: String { label ?? "" }
}

private struct SettingsNav: View {
    @Binding var selection: SettingsSection

    static let groups: [NavGroup] = [
        NavGroup(label: nil,    items: [.general, .permissions, .notifications, .display, .sound, .jobs]),
        NavGroup(label: "高级", items: [.model, .credentials, .shortcuts, .extensions, .computerUse, .skysight, .learned]),
        NavGroup(label: "桌面", items: [.agents, .mobile]),
    ]
    /// 「关于」压在导航底部
    static let order: [SettingsSection] = groups.flatMap(\.items) + [.about]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("设置")
                .font(.system(size: 18, weight: .semibold))
                .padding(.horizontal, 9)
                .frame(height: SettingsView.headerHeight)
            // 卡片被主窗口压矮时导航可以滚,「关于」仍压在底部
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Self.groups) { group in
                        if let label = group.label {
                            Text(label)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(SettingsInk.caption)
                                .padding(.horizontal, 9)
                                .padding(.top, 16)
                                .padding(.bottom, 4)
                        }
                        ForEach(group.items) { item in
                            SettingsNavRow(item: item, selected: selection == item) { selection = item }
                        }
                    }
                }
                .padding(.bottom, 8)
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
            SettingsNavRow(item: .about, selected: selection == .about) { selection = .about }
                .padding(.top, 6)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SettingsInk.nav)
    }
}

private struct SettingsNavRow: View {
    let item: SettingsSection
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: item.icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 21, height: 21)
                    .background(RoundedRectangle(cornerRadius: 5.5, style: .continuous).fill(item.tint))
                Text(item.title)
                    .font(.system(size: 13.5, weight: selected ? .medium : .regular))
                    .foregroundStyle(Color.white.opacity(selected ? 1 : 0.86))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? SettingsInk.selection : hovering ? SettingsInk.hover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 页头右上角的关闭按钮,悬停时底色加深
private struct SettingsCloseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .bold))
                .frame(width: 30, height: 30)
                .contentShape(Circle())
        }
        .buttonStyle(PhaseButtonStyle { label, phase in
            label
                .foregroundStyle(Color.white.opacity(phase.hovering || phase.pressed ? 0.95 : 0.75))
                .background(Circle().fill(Color.white.opacity(ButtonInk.fill(rest: 0.08, hover: 0.14, phase))))
        })
        .accessibilityLabel("关闭设置")
    }
}

/// A white SF Symbol on a colored rounded tile — the System-Settings source-list look.
struct SettingsIcon: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 25

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.56, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                LinearGradient(colors: [tint.opacity(0.92), tint], startPoint: .top, endPoint: .bottom),
                in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            )
            .overlay(RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
    }
}

// MARK: - 分区内容

private struct SettingsDetail: View {
    let section: SettingsSection
    let surface: SurfaceState
    @Binding var proxyDirty: Bool

    var body: some View {
        switch section {
        case .general:       GeneralSettingsTab(vm: surface, proxyDirty: $proxyDirty)
        case .permissions:   PermissionsSettingsTab()
        case .notifications: NotificationsSettingsTab()
        case .display:       DisplaySettingsTab()
        case .sound:         SoundSettingsTab()
        case .jobs:          JobsSettingsPage(vm: surface)
        case .model:         ModelSettingsTab()
        case .credentials:   CredentialsSettingsPage()
        case .shortcuts:     ShortcutsSettingsTab()
        case .extensions:    ExtensionsSettingsTab(vm: surface)
        case .computerUse:   ComputerUseSettingsTab()
        case .skysight:      SkysightSettingsTab()
        case .learned:       LearnedSettingsTab()
        case .agents:        AgentsSettingsPage()
        case .mobile:        MobileSettingsTab()
        case .about:         AboutSettingsTab()
        }
    }
}

// MARK: - Sections

enum SettingsSection: String, CaseIterable, Identifiable {
    case general, permissions, notifications, display, sound, jobs, model, shortcuts, extensions, computerUse, skysight, learned, agents, mobile, about
    /// 凭证存储:网址、账号、密码、Base URL、Key,WAI 要用时在会话里弹卡问
    case credentials
    var id: String { rawValue }

    var title: String {
        switch self {
        case .general:       return "通用"
        case .permissions:   return "权限"
        case .notifications: return "通知"
        case .display:       return "灵动岛"
        case .sound:         return "声音"
        case .jobs:          return "任务"
        case .model:         return "模型"
        case .credentials:   return "凭证存储"
        case .shortcuts:     return "快捷键"
        case .extensions:    return "扩展"
        case .computerUse:   return "Computer Use"
        case .skysight:      return "SkySight"
        case .learned:       return "学到的关于我"
        case .agents:        return "智能体"
        case .mobile:        return "移动设备"
        case .about:         return "关于"
        }
    }
    var icon: String {
        switch self {
        case .general:       return "gearshape.fill"
        case .permissions:   return "lock.shield.fill"
        case .notifications: return "bell.fill"
        case .display:       return "capsule.fill"
        case .sound:         return "speaker.wave.2.fill"
        case .jobs:          return "clock.fill"
        case .model:         return "cpu.fill"
        case .credentials:   return "key.fill"
        case .shortcuts:     return "keyboard.fill"
        case .extensions:    return "puzzlepiece.extension.fill"
        case .computerUse:   return "cursorarrow.rays"
        case .skysight:      return "eye.fill"
        case .learned:       return "sparkles"
        case .agents:        return "square.grid.2x2.fill"
        case .mobile:        return "iphone"
        case .about:         return "info"
        }
    }
    /// 分区图标底色(Pantone 色卡取值,与设计稿一致)
    var tint: Color {
        switch self {
        case .general:       return Self.rgb(0x8A8D8F)   // Cool Gray 8 C
        case .permissions:   return Self.rgb(0x00A651)   // 354 C
        case .notifications: return Self.rgb(0xE4002B)   // 185 C
        case .display:       return Self.rgb(0x6D4F9F)   // 7677 C
        case .sound:         return Self.rgb(0x00A651)
        case .jobs:          return Self.rgb(0xED8B00)   // 144 C
        case .model:         return Self.rgb(0x0072CE)   // 285 C
        case .credentials:   return Self.rgb(0xC69214)   // 1245 C
        case .shortcuts:     return Self.rgb(0xA05EB5)   // 7442 C
        case .extensions:    return Self.rgb(0x485CC7)   // 2726 C
        case .computerUse:   return Self.rgb(0x009A8E)   // 3278 C
        case .skysight:      return Self.rgb(0x008C95)   // 321 C
        case .learned:       return Self.rgb(0xE87722)   // 158 C
        case .agents:        return Self.rgb(0x4D6BFE)   // 2726 C 亮
        case .mobile:        return Self.rgb(0x00A9E0)   // 299 C
        case .about:         return Self.rgb(0x0092BC)
        }
    }

    private static func rgb(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
              blue: Double(hex & 0xFF) / 255)
    }
}

// MARK: - 通用

struct GeneralSettingsTab: View {
    let vm: SurfaceState
    @AppStorage(SettingsKeys.hideInFullscreen) private var hideInFullscreen = true
    @AppStorage(SettingsKeys.autoCollapseSeconds) private var autoCollapseSeconds = 5
    @AppStorage(SettingsKeys.maxParallelSessions) private var maxSessions = 3
    @AppStorage(SettingsKeys.idleSuspendEnabled) private var idleSuspendEnabled = true
    @AppStorage(SettingsKeys.idleSuspendMinutes) private var idleSuspendMinutes = 15
    @AppStorage(SettingsKeys.codeModeEnabled) private var codeModeEnabled = false
    @AppStorage(SettingsKeys.proxyEnabled) private var proxyEnabled = false
    @AppStorage(SettingsKeys.proxyURL) private var proxyURL = ""
    @AppStorage(ActivationPolicyCoordinator.returnToIslandKey) private var returnToIsland = true
    @State private var launchAtLogin = false
    @State private var loginItemSynced = false
    @State private var isReconfiguring = false
    /// 代理改动需重启内核才生效 —— 标记“有未应用更改”,据此点亮“应用并重启”按钮。
    @Binding var proxyDirty: Bool

    var body: some View {
        Form {
            Section {
                Toggle("登录时打开", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        guard loginItemSynced else { return }
                        LoginItem.setEnabled(on)
                    }
                Toggle(isOn: $returnToIsland) {
                    SettingLabel(title: "关闭主窗口后回到纯岛模式",
                                 caption: "收起 Dock 图标和菜单栏，只留下灵动岛。")
                }
                .onChange(of: returnToIsland) { _, _ in ActivationPolicyCoordinator.shared.update() }
            } header: {
                Text("系统")
            }
            .listRowBackground(Color.settingsCard)

            // 「运行」：并行会话上限（权限模式不在设置页提供入口——composer 的权限胶囊是唯一切换处）。
            Section {
                SettingRow {
                    DropdownPicker(selection: $maxSessions, options: (1...5).map { ($0, "\($0) 个") })
                } label: {
                    Text("并行会话上限")
                }
                SettingRow {
                    DropdownPicker(selection: $idleSuspendEnabled, options: [(true, "自动收起"), (false, "不挂起")])
                } label: {
                    SettingLabel(title: "空闲会话",
                                 caption: idleSuspendEnabled
                                     ? "收起的会话可以用 /resume 找回。"
                                     : "超出上限时，回收最久没动过的那个会话。")
                }
                if idleSuspendEnabled {
                    SettingRow {
                        DropdownPicker(selection: $idleSuspendMinutes, options: [5, 10, 15, 30].map { ($0, "\($0) 分钟") })
                    } label: {
                        Text("闲置多久后收起")
                    }
                }
                Toggle("Code Mode", isOn: $codeModeEnabled)
                    .onChange(of: codeModeEnabled) { _, _ in
                        vm.applyCodeModeSetting()
                    }
            } header: {
                Text("运行")
            }
            .listRowBackground(Color.settingsCard)

            Section {
                Toggle("全屏时隐藏", isOn: $hideInFullscreen)
                    .onChange(of: hideInFullscreen) { _, _ in
                        NotificationCenter.default.post(name: .islandBehaviorChanged, object: nil)
                    }
                SettingRow {
                    DropdownPicker(selection: $autoCollapseSeconds, options: [2, 3, 5, 10].map { ($0, "\($0) 秒") })
                } label: {
                    Text("回复完成后自动停留时长")
                }
            } header: {
                Text("显隐")
            }
            .listRowBackground(Color.settingsCard)

            Section {
                Toggle("使用网络代理", isOn: $proxyEnabled)
                    .onChange(of: proxyEnabled) { _, _ in proxyDirty = true }

                if proxyEnabled {
                    InlineField("代理地址", text: $proxyURL, prompt: "http://127.0.0.1:7890")
                        .onChange(of: proxyURL) { _, _ in proxyDirty = true }
                }
            } header: {
                Text("网络代理")
            } footer: {
                HStack(spacing: 12) {
                    if proxyDirty {
                        Text("重启内核后生效，当前对话会换成新对话。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 12)
                    Button("应用并重启") {
                        vm.restartAgentWithNewConversation()
                        proxyDirty = false
                    }
                        .buttonStyle(.borderedProminent)
                        .disabled(!proxyDirty || isReconfiguring)
                }
                .padding(.top, 4)
            }
            .listRowBackground(Color.settingsCard)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onAppear { isReconfiguring = vm.isReconfiguringAgent }
        .onReceive(vm.$selectedChat) { isReconfiguring = $0.isReconfiguring }
        .onReceive(vm.selectedChat.$isReconfiguring.removeDuplicates()) { isReconfiguring = $0 }
        .task {
            let enabled = await Task.detached(priority: .userInitiated) { LoginItem.isEnabled }.value
            launchAtLogin = enabled
            loginItemSynced = true
        }
    }

}

/// 「标题 + 下方小字说明」的设置项标签 —— 把原本堆在 Section footer 的解释，移到对应
/// 控件标题的正下方(macOS 系统设置的副标题样式,参考图二)。用作 `Toggle` 的 label。
/// internal(非 private):供 LearnedSettingsTab 等同模块设置页复用(CLAUDE.md 规则4)。
struct SettingLabel: View {
    let title: String
    /// 只写标题说不清的事(后果、去向、何时生效);没有就不写,别复述标题
    var caption: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
            if let caption, !caption.isEmpty {
                Text(caption)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)   // 允许多行换行,不被截断
            }
        }
    }
}

// MARK: - 通知

struct NotificationsSettingsTab: View {
    @AppStorage(SettingsKeys.notifEnabled)  private var enabled = true
    @AppStorage(SettingsKeys.notifOnDone)   private var onDone = true
    @AppStorage(SettingsKeys.notifOnError)  private var onError = true
    @AppStorage(SettingsKeys.notifOnApproval) private var onApproval = true
    @AppStorage(SettingsKeys.notifOnUserInput) private var onUserInput = true
    @AppStorage(SettingsKeys.notifOnlyWhenBackground) private var onlyBackground = true

    var body: some View {
        Form {
            Section {
                Toggle("启用系统通知", isOn: $enabled)
            } header: {
                Text("系统通知")
            }
            .listRowBackground(Color.settingsCard)

            Section("提醒时机") {
                Toggle("完成回复时", isOn: $onDone).disabled(!enabled)
                Toggle("出现异常时", isOn: $onError).disabled(!enabled)
                Toggle("需要批准时", isOn: $onApproval).disabled(!enabled)
                Toggle("需要你回答时", isOn: $onUserInput).disabled(!enabled)
            }
            .listRowBackground(Color.settingsCard)

            Section {
                Toggle(isOn: $onlyBackground) {
                    SettingLabel(title: "仅在你没看着时提醒",
                                 caption: "正在看的会话不提醒；切到别的应用，或后台会话有动静时照常提醒。")
                }
                .disabled(!enabled)
            } header: {
                Text("提醒条件")
            } footer: {
                HStack {
                    Spacer()
                    Button("发送测试通知") { NotificationManager.shared.sendTest() }
                        .buttonStyle(.borderedProminent)
                }
                .padding(.top, 4)
            }
            .listRowBackground(Color.settingsCard)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onChange(of: enabled) { _, on in
            if on { NotificationManager.shared.requestAuthorization() }
        }
    }
}

// MARK: - 灵动岛 (island position + size)

struct DisplaySettingsTab: View {
    @AppStorage(SettingsKeys.islandPosY)       private var posY = 0
    @AppStorage(SettingsKeys.islandLeftDelta)  private var leftDelta = 0
    @AppStorage(SettingsKeys.islandRightDelta) private var rightDelta = 0
    @AppStorage(SettingsKeys.islandHeightDelta) private var heightDelta = 0
    @AppStorage(SettingsKeys.sessionStripEnabled)   private var sessionStrip = true
    @AppStorage(SettingsKeys.pillSessionDotsEnabled) private var pillDots = true

    var body: some View {
        Form {
            // 开关与各自的效果预览合成同一 listRow（VStack）——行内无系统分割线。
            // 会话条影响展开窗口高度 → 切换即通知窗口重排；胶囊点由 @AppStorage 自行刷新。
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("会话条（展开时）", isOn: $sessionStrip)
                        .onChange(of: sessionStrip) { IslandGeometry.notifyChanged() }
                    SessionStripPreview()
                }
                .padding(.vertical, 4)
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("后台会话状态点（收束时）", isOn: $pillDots)
                    PillDotsPreview()
                }
                .padding(.vertical, 4)
            } header: {
                Text("多会话")
            } footer: {
                Text("只在多个会话并行时出现。蓝色呼吸表示正在跑，绿色表示完成未读，橙色慢闪表示等你确认。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .listRowBackground(Color.settingsCard)

            Section {
                DeltaSlider(title: "垂直位置", value: $posY, range: IslandGeometry.posYRange)
            } header: {
                Text("位置")
            }
            .listRowBackground(Color.settingsCard)

            Section {
                DeltaSlider(title: "左翼宽度", value: $leftDelta, range: IslandGeometry.wingRange)
                DeltaSlider(title: "右翼宽度", value: $rightDelta, range: IslandGeometry.wingRange)
                DeltaSlider(title: "高度",     value: $heightDelta, range: IslandGeometry.heightRange)
            } header: {
                Text("尺寸（收束时）")
            } footer: {
                HStack {
                    Spacer()
                    Button("恢复默认") {
                        posY = 0; leftDelta = 0; rightDelta = 0; heightDelta = 0
                        IslandGeometry.notifyChanged()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.top, 4)
            }
            .listRowBackground(Color.settingsCard)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}

/// A labeled integer slider (signed px) that re-lays-out the island live on change.
private struct DeltaSlider: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>

    var body: some View {
        LabeledContent {
            HStack(spacing: 12) {
                Slider(
                    value: Binding(
                        get: { Double(value) },
                        set: { value = Int($0.rounded()); IslandGeometry.notifyChanged() }
                    ),
                    in: Double(range.lowerBound)...Double(range.upperBound),
                    step: 1
                )
                .frame(width: 190)
                Text(signed(value))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 46, alignment: .trailing)
            }
        } label: {
            Text(title)
        }
    }

    private func signed(_ v: Int) -> String { v > 0 ? "+\(v)px" : (v < 0 ? "\(v)px" : "0px") }
}

// MARK: - 声音

struct SoundSettingsTab: View {
    @AppStorage(SettingsKeys.soundEnabled) private var enabled = true
    @AppStorage(SettingsKeys.soundVolume)  private var volume = 0.6
    @AppStorage(SettingsKeys.soundPitch)   private var pitch = 0
    @AppStorage(SettingsKeys.soundSubmit)  private var submit = true
    @AppStorage(SettingsKeys.soundDone)    private var done = true
    @AppStorage(SettingsKeys.soundError)   private var error = true
    @AppStorage(SettingsKeys.soundSummon)  private var summon = true
    @AppStorage(SettingsKeys.soundBackgroundSessions) private var backgroundSessions = true

    var body: some View {
        Form {
            // 开关 + 音量 + 音调合成一块（无小标题）：标签行内置于调整条左侧，
            // 两条调整条同款样式（两端图标紧贴、底部刻度、右侧等宽数值，纵向对齐）。
            Section {
                Toggle("启用音效", isOn: $enabled)

                LabeledContent {
                    HStack(spacing: 10) {
                        Image(systemName: "speaker.fill")
                            .foregroundStyle(.secondary).font(.system(size: 11))
                        Slider(value: $volume, in: 0...1, step: 0.05)
                        Image(systemName: "speaker.wave.3.fill")
                            .foregroundStyle(.secondary).font(.system(size: 11))
                        Text("\(Int((volume * 100).rounded()))%")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                } label: {
                    Text("音量")
                }
                .disabled(!enabled)

                LabeledContent {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                        Slider(value: Binding(get: { Double(pitch) }, set: { pitch = Int($0.rounded()) }),
                               in: Double(SoundPlayer.pitchRange.lowerBound)...Double(SoundPlayer.pitchRange.upperBound),
                               step: 1)
                        Image(systemName: "arrow.up")
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                        Text(pitch > 0 ? "+\(pitch)" : "\(pitch)")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                } label: {
                    Text("音调")
                }
                .disabled(!enabled)
            }
            .listRowBackground(Color.settingsCard)

            Section("提示音") {
                // ⌥Space 唤起岛时的音效（与「快捷键 ▸ 唤起 WAI」同名）
                SoundRow(title: "唤起 WAI", effect: .summon, isOn: $summon, enabled: enabled)
                SoundRow(title: "输入确认", effect: .submit, isOn: $submit, enabled: enabled)
                SoundRow(title: "完成回复", effect: .done, isOn: $done, enabled: enabled)
                SoundRow(title: "出现异常", effect: .error, isOn: $error, enabled: enabled)
                // 后台会话总闸（多会话）：样式与上面三行一致；试听播完成音（后台最典型的一声）。
                SoundRow(title: "后台会话提示音", effect: .done, isOn: $backgroundSessions, enabled: enabled)
            }
            .listRowBackground(Color.settingsCard)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}

private struct SoundRow: View {
    let title: String
    let effect: SoundPlayer.Effect
    @Binding var isOn: Bool
    let enabled: Bool

    var body: some View {
        LabeledContent {
            HStack(spacing: 14) {
                Button { SoundPlayer.shared.preview(effect) } label: {
                    Image(systemName: "play.circle.fill").font(.system(size: 16))
                }
                .buttonStyle(.borderless)
                Toggle("", isOn: $isOn).labelsHidden().toggleStyle(.switch)
            }
        } label: {
            Text(title)
        }
        .disabled(!enabled)
    }
}

// MARK: - 快捷键

struct ShortcutsSettingsTab: View {
    var body: some View {
        Form {
            Section {
                LabeledContent("唤起 WAI") {
                    ShortcutRecorder(storageKey: SettingsKeys.shortcutSummon, fallback: .defaultSummon) { _ in
                        ShortcutManager.shared.reloadSummon()   // rebind the global hotkey
                    }
                }
                LabeledContent("区域截图到会话") {
                    ShortcutRecorder(storageKey: SettingsKeys.shortcutCaptureRegion, fallback: .defaultCaptureRegion) { _ in
                        ShortcutManager.shared.reloadCaptureRegion()
                    }
                }
                LabeledContent("语音输入") {
                    StaticShortcutChip(label: KeyCombo.voiceHoldDisplay)
                }
                LabeledContent("收起面板") {
                    ShortcutRecorder(storageKey: SettingsKeys.shortcutCollapse, fallback: .defaultCollapse)
                }
                LabeledContent("收展左侧面板") {
                    StaticShortcutChip(label: KeyCombo.leftPanelToggleDisplay)
                }
                LabeledContent("收展右侧面板") {
                    StaticShortcutChip(label: KeyCombo.rightPanelToggleDisplay)
                }
                LabeledContent("退出") {
                    ShortcutRecorder(storageKey: SettingsKeys.shortcutQuit, fallback: .defaultQuit)
                }
            } header: {
                Text("面板")
            }
            .listRowBackground(Color.settingsCard)

            Section {
                LabeledContent("新建会话") {
                    ShortcutRecorder(storageKey: SettingsKeys.shortcutNewSession, fallback: .defaultNewSession)
                }
                LabeledContent("关闭当前会话") {
                    ShortcutRecorder(storageKey: SettingsKeys.shortcutCloseSession, fallback: .defaultCloseSession)
                }
                LabeledContent("快速切换会话") {
                    StaticShortcutChip(label: KeyCombo.sessionSwitchDisplay)
                }
            } header: {
                Text("会话")
            } footer: {
                HStack(spacing: 12) {
                    Spacer(minLength: 12)
                    Button("恢复默认") { resetShortcuts() }
                        .buttonStyle(.borderedProminent)
                }
                .padding(.top, 4)
            }
            .listRowBackground(Color.settingsCard)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private func resetShortcuts() {
        let defaults = UserDefaults.standard
        for key in [SettingsKeys.shortcutSummon, SettingsKeys.shortcutCaptureRegion, SettingsKeys.shortcutCollapse,
                    SettingsKeys.shortcutQuit, SettingsKeys.shortcutNewSession,
                    SettingsKeys.shortcutCloseSession] {
            defaults.removeObject(forKey: key)   // absent → recorders fall back to defaults
        }
        ShortcutManager.shared.reloadSummon()    // re-register the global hotkey at its default
        ShortcutManager.shared.reloadCaptureRegion()
    }
}

// MARK: - 关于

private struct SnapshotThemeDroplistOpenKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// 离屏截图专用：为 true 时在关于页图标右侧直接内联渲染主题下拉浮层。
    var snapshotThemeDroplistOpen: Bool {
        get { self[SnapshotThemeDroplistOpenKey.self] }
        set { self[SnapshotThemeDroplistOpenKey.self] = newValue }
    }
}

struct AboutSettingsTab: View {
    @ObservedObject private var themeStore = ThemeStore.shared
    @ObservedObject private var droplist = ThemeDroplistController.shared
    @Environment(\.snapshotThemeDroplistOpen) private var snapshotDroplistOpen

    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1"
        return "版本 \(v)"
    }

    var body: some View {
        VStack(spacing: 14) {
            AboutThemeIconButton(
                themeStore: themeStore,
                isOpen: droplist.isOpen || snapshotDroplistOpen
            )
            .overlay(alignment: .bottomLeading) {
                if snapshotDroplistOpen {
                    ThemeDroplistContent(
                        store: themeStore,
                        state: ThemeDroplistState.snapshot,
                        castsShadow: true
                    )
                    .fixedSize()
                    .offset(
                        x: 92 + ThemeDroplistMetrics.anchorGap,
                        y: ThemeDroplistMetrics.anchorBottomOffset
                    )
                    .allowsHitTesting(false)
                }
            }
            .zIndex(1)
            VStack(spacing: 4) {
                Text("WAI").font(.title2.weight(.semibold))
                Text(version).font(.callout).foregroundStyle(.secondary)
            }
            Text("藏在灵动岛里的 Mac 智能体——由 wai 内核驱动。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
        .onDisappear { ThemeDroplistController.shared.dismiss() }
    }
}

/// 92×92 关于页图标入口：平时无边框，悬停/展开浮细描边环，点击在右侧弹出主题列表。
private struct AboutThemeIconButton: View {
    @ObservedObject var themeStore: ThemeStore
    let isOpen: Bool

    @State private var hovering = false
    @State private var anchor = PillAnchorBox()

    var body: some View {
        Button {
            if let view = anchor.view {
                ThemeDroplistController.shared.toggle(from: view)
            }
        } label: {
            ZStack {
                if let icon = themeStore.aboutIconImage() {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 92, height: 92)
                        .id(themeStore.active.id)
                        .transition(.opacity)
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 44, weight: .light))
                        .foregroundStyle(.tint)
                        .frame(width: 92, height: 92)
                }
            }
            .frame(width: 92, height: 92)
            .animation(.easeInOut(duration: 0.18), value: themeStore.active.id)
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(Color.white.opacity(hovering || isOpen ? 0.14 : 0), lineWidth: 1)
                    .padding(-4)
            }
            .background(PillAnchorView(box: anchor))
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.14), value: hovering)
        .animation(.easeOut(duration: 0.14), value: isOpen)
        .waiTooltip("点击切换主题")
        .accessibilityLabel("切换外观主题")
    }
}

// MARK: - 学到的关于我
