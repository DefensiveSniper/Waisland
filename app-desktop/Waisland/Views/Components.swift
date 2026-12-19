import SwiftUI
import AppKit

/// The frosted dark-glass background. `.ultraThinMaterial` blurs the wallpaper
/// behind the transparent window; the black overlay gives the dark tint.
struct IslandSurface: View {
    var cornerRadius: CGFloat

    var body: some View {
        // Pure black, flat top + rounded bottom — so the bar is indistinguishable
        // from the physical notch and looks like it grows straight out of it.
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: 0, bottomLeadingRadius: cornerRadius,
            bottomTrailingRadius: cornerRadius, topTrailingRadius: 0,
            style: .continuous)
        shape
            .fill(Color.black)
            .environment(\.colorScheme, .dark)
    }
}

/// Round, hover-highlighted SF Symbol button used across the toolbar.
/// `restOpacity`/`hoverOpacity`/`weight` default to the muted toolbar look; the
/// notch title bar overrides them to render crisp white icons.
struct IconButton: View {
    let system: String
    var size: CGFloat = 15
    var weight: Font.Weight = .regular
    var restOpacity: Double = 0.7
    var hoverOpacity: Double = 0.95
    var action: () -> Void = {}

    var body: some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: size, weight: weight))
                .frame(width: 30, height: 30)
                .contentShape(Circle())
        }
        .buttonStyle(PhaseButtonStyle { label, phase in
            label
                .foregroundStyle(.white.opacity(phase.hovering || phase.pressed ? hoverOpacity : restOpacity))
                .background(Circle().fill(.white.opacity(ButtonInk.fill(rest: 0, hover: 0.12, phase))))
        })
    }
}

// MARK: - 工具栏胶囊下拉（真 Button + 自绘悬浮菜单）
//
// 为什么不用 SwiftUI `Menu`：`.onHover` 在 `Menu(.borderlessButton)` 上、尤其岛这种
// **非激活面板**里不触发，做不出 hover。改用与右侧麦克风完全相同的机制——真正的
// `Button` + `.onHover`（按钮上可靠）+ 动画渐显底色，点击时弹 `FloatingMenu`。

/// 捕获胶囊自身的 NSView（翻转坐标，原点左上），供点击时把菜单锚定到胶囊正下方弹出。
final class PillAnchorBox { weak var view: NSView? }
struct PillAnchorView: NSViewRepresentable {
    let box: PillAnchorBox
    func makeNSView(context: Context) -> NSView { let v = FlippedView(); box.view = v; return v }
    func updateNSView(_ nsView: NSView, context: Context) { box.view = nsView }
    final class FlippedView: NSView { override var isFlipped: Bool { true } }
}

/// 工具栏胶囊下拉：`Button`（hover 与右侧麦克风一致：`.onHover` + 渐显底色 + 动画）+
/// 点击弹自绘菜单。权限 / 模型 / effort 三个下拉共用，`tint` 给权限模式色，其余白。
struct PillDropdown<Label: View>: View {
    private let tint: Color
    private let items: () -> [DeskMenuItem]
    /// 不弹菜单、自己弹浮层时用(拿胶囊自身的视图做锚点),如推理强度档位条
    private let custom: ((NSView) -> Void)?
    private let label: () -> Label
    @State private var hovering = false
    @State private var anchor = PillAnchorBox()

    init(tint: Color = .white,
         items: @escaping () -> [DeskMenuItem],
         @ViewBuilder label: @escaping () -> Label) {
        self.tint = tint
        self.items = items
        self.custom = nil
        self.label = label
    }

    init(tint: Color = .white,
         present: @escaping (NSView) -> Void,
         @ViewBuilder label: @escaping () -> Label) {
        self.tint = tint
        self.items = { [] }
        self.custom = present
        self.label = label
    }

    var body: some View {
        Button { present() } label: {
            label()
                .foregroundStyle(tint.opacity(hovering ? 1 : 0.82))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(tint.opacity(hovering ? 0.14 : 0)))
                .background(PillAnchorView(box: anchor))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)   // 与麦克风一致的平滑渐显动画
    }

    private func present() {
        guard let view = anchor.view else { return }
        if let custom { custom(view); return }
        DropdownMenu.present(items(), from: view)
    }
}

/// 展开态右下角的模型下拉：按提供商分组，只列 设置 ▸ 模型 里勾选过的模型，当前模型打勾。
/// 选择新模型只作用于**当前会话**——重启该会话的内核并恢复其 thread，别的会话不受影响。
struct ModelPickerPill: View {
    @ObservedObject var vm: SurfaceState
    /// 当前**这个会话**在用的模型（会话作用域，见 ModelPosture）——别的会话切模型不影响这里
    private var model: String { vm.posture.model }
    /// 还没有提供商列表时（迁移前）沿用旧缓存的平铺列表
    @AppStorage(SettingsKeys.fetchedModels) private var cachedModelsRaw = ""

    /// 与 ModelSettingsTab.pickerOptions 同构：缓存列表 + 当前模型兜底
    private var options: [String] {
        let models = cachedModelsRaw.split(separator: "\n").map(String.init)
        return models.contains(model) ? models : [model] + models
    }

    /// 过长的模型 id 中段省略，避免撑爆工具栏（完整 id 在菜单里可见）
    private var displayModel: String {
        model.count <= 24 ? model : model.prefix(14) + "…" + model.suffix(8)
    }

    var body: some View {
        PillDropdown(items: menuItems) {
            Text(displayModel)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
        }
        .disabled(vm.isReconfiguringAgent)
    }

    private func menuItems() -> [DeskMenuItem] {
        let providers = ModelProviderStore.load().filter { !$0.enabledModels.isEmpty }
        guard providers.isEmpty else {
            let current = vm.posture.providerID
            var its: [DeskMenuItem] = []
            for (index, p) in providers.enumerated() {
                its.append(.header(p.name, separatorBefore: index > 0))
                for m in p.enabledModels {
                    its.append(.choice(m, checked: m == model && p.id == current) {
                        vm.selectModel(m, providerID: p.id)
                    })
                }
            }
            its.append(DeskMenuItem(title: "管理模型提供商…", icon: "gearshape", separatorBefore: true) {
                vm.openSettings(section: .model)
            })
            return its
        }
        // 当前生效的模型打勾，菜单一眼可读
        var its = options.map { id in
            DeskMenuItem.choice(id, checked: id == model) { vm.selectModel(id) }
        }
        // 还没拉取过列表时给出入口，避免下拉里只有孤零零一项
        if cachedModelsRaw.isEmpty {
            its.append(DeskMenuItem(title: "前往设置获取模型列表…", icon: "gearshape", separatorBefore: true) {
                vm.openSettings()
            })
        }
        return its
    }
}

/// 推理强度（模型下拉右侧）：所有模型同一套档位 default | low medium high xhigh max，
/// 点开是居中弹在胶囊上方的档位条（`EffortPopover`），点选或拖动选档。default = 不下发，由模型用自己的默认深度。
/// 与 `ModelPickerPill` 同构（同一套胶囊 + hover 视觉），保持工具栏一致性。
struct EffortPill: View {
    @ObservedObject var vm: SurfaceState

    /// 生效档位：具体档位原样，其余视为 default
    private var current: String { EffortCatalog.effective(vm.posture.effort) }

    var body: some View {
        let surface = vm
        PillDropdown(present: { [weak surface] anchor in
            EffortPopover.present(from: anchor, current: current) { value in surface?.selectEffort(value) }
        }) {
            Text(current.isEmpty ? EffortCatalog.defaultLabel : current)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
        }
    }
}

/// 协议下拉（effort 右侧）：Chat Completions / Responses / Anthropic。默认随模型名自动选
/// （见 `WireRouting.autoWire`），也支持手动切换；切换会重启内核后恢复当前 thread。
/// 与 `EffortPill` 同构，保持工具栏一致性。
struct WirePill: View {
    @ObservedObject var vm: SurfaceState
    private var wireApi: String { vm.posture.wireApi }

    var body: some View {
        PillDropdown(items: menuItems) {
            Text(WireRouting.label(wireApi))
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
        }
        .disabled(vm.isReconfiguringAgent)
    }

    private func menuItems() -> [DeskMenuItem] {
        WireRouting.all.map { w in
            .choice(WireRouting.label(w), checked: w == wireApi) { vm.selectWire(w) }
        }
    }
}

/// Permission-posture selector: Ask (read-only) · Auto (sandbox) · Bypass (full).
/// A menu, not a tap-cycle — so the dangerous Bypass takes a deliberate choice.
struct PermissionPill: View {
    @ObservedObject var vm: SurfaceState

    var body: some View {
        PillDropdown(tint: tint, items: menuItems) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 10, weight: .bold))
                Text(vm.permissionMode.label).font(.system(size: 12, weight: .medium))
            }
        }
    }

    private func menuItems() -> [DeskMenuItem] {
        PermissionMode.allCases.map { m in
            .choice(menuTitle(m), checked: vm.permissionMode == m) { vm.setPermission(m) }
        }
    }

    private var tint: Color {
        switch vm.permissionMode {
        case .ask: return .green
        case .auto: return .blue
        case .bypass: return .orange
        }
    }
    private var icon: String {
        switch vm.permissionMode {
        case .ask: return "eye"
        case .auto: return "sparkles"
        case .bypass: return "bolt.fill"
        }
    }
    private func menuTitle(_ m: PermissionMode) -> String {
        switch m {
        case .ask: return "Ask：默认只读，写入前询问"
        case .auto: return "Execut：自主执行，操作本机应用前询问"
        case .bypass: return "Bypass：全权限，可以操控整台电脑"
        }
    }
}

/// 计划模式指示器：仅在计划模式开启时出现在工具栏，点按即退出。
/// （开启走「/plan」；这里既是状态指示，也是一键关闭的入口。）
struct PlanModePill: View {
    @ObservedObject var vm: SurfaceState
    @State private var hovering = false

    var body: some View {
        if vm.planMode {
            Button { vm.togglePlanMode() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "list.bullet.clipboard").font(.system(size: 10, weight: .bold))
                    Text("计划模式").font(.system(size: 12, weight: .medium))
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).opacity(hovering ? 0.9 : 0.5)
                }
                .foregroundStyle(Color.purple)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.purple.opacity(0.16)))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .onHover { hovering = $0 }
        }
    }
}

/// Send (or stop, while streaming). Light circle like the mock.
struct SendButton: View {
    @ObservedObject var vm: SurfaceState

    private var hasText: Bool {
        !vm.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        // 回答中:有字就发(插进当前轮),没字才是停止。
        Button {
            (vm.isBusy && !hasText) ? vm.cancel() : vm.submit()
        } label: {
            Image(systemName: (vm.isBusy && !hasText) ? "stop.fill" : "arrow.up")
                .font(.system(size: 13, weight: .bold))
                .frame(width: 34, height: 34)
        }
        // 没字可发是灰圈;停用时整体压暗,与改用自绘样式前看到的一样。
        // 亮白底悬停提到纯白(同恢复会话按钮),按下盖一层黑
        .buttonStyle(PhaseButtonStyle { [live = hasText || vm.isBusy] label, phase in
            label
                .foregroundStyle(live ? Color.black.opacity(0.8) : Color.white.opacity(0.55))
                .background {
                    Circle().fill(Color.white.opacity(live ? (phase.hovering ? 1 : 0.92) : 0.22))
                        .overlay(Circle().fill(phase.pressed ? ButtonInk.solidPress : .clear))
                }
        })
        .disabled(vm.isReconfiguringAgent || (!hasText && !vm.isBusy))
    }
}

/// Microphone button — toggles the on-device voice loop; pulses red while listening.
struct MicButton: View {
    @ObservedObject var vm: SurfaceState
    @ObservedObject var voice: VoiceController

    init(vm: SurfaceState) {
        self.vm = vm
        self.voice = vm.voice
    }

    var body: some View {
        let listening = voice.state == .listening
        Button { vm.toggleVoice() } label: {
            Image(systemName: listening ? "mic.fill" : "mic")
                .font(.system(size: 15, weight: listening ? .semibold : .regular))
                .frame(width: 30, height: 30)
                .contentShape(Circle())
        }
        .buttonStyle(PhaseButtonStyle { label, phase in
            label
                .foregroundStyle(listening ? Color.red.opacity(0.95)
                                           : .white.opacity(phase.hovering || phase.pressed ? 0.95 : 0.7))
                .background(Circle().fill(listening
                    ? Color.red.opacity(ButtonInk.fill(rest: 0.18, hover: 0.18, phase))
                    : .white.opacity(ButtonInk.fill(rest: 0, hover: 0.12, phase))))
        })
        .disabled(vm.isReconfiguringAgent)
    }
}

/// 用户消息一列的宽度约束常量（纯 AppKit 渲染见 `TranscriptMessageRowNSView`）。
enum UserBubbleLayout {
    static let fraction: CGFloat = 0.78
    static let minLeading: CGFloat = 36
}

/// 长用户消息折叠阈值常量（纯 AppKit 渲染见 `LongUserMessageCardNSView`）。
enum LongUserMessageCard {
    static let maxLines = 8
    static let maxCharacters = 600
    static let maxWidth: CGFloat = 440

    static func isLong(_ text: String) -> Bool {
        text.count > maxCharacters
            || text.split(separator: "\n", omittingEmptySubsequences: false).count > maxLines
    }
}
