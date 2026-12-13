import AppKit
import Combine
import QuartzCore
import SwiftUI

/// Expanded island: a notch-row title bar (logo + status left, gear right),
/// then the conversation + composer below the notch.
struct ExpandedView: View {
    @ObservedObject var vm: IslandViewModel
    /// 实测底部卡片高度（审批卡 / 收起的问答卡）：会话区据此下缩同高，最新一条消息才不会被压住。
    @State private var bottomCardHeight: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            NotchTitleBar(vm: vm)
                .frame(height: vm.titleBarHeight)         // 与收束态胶囊同高（盖住刘海行）

            // 多会话会话条（方案 A）：标题栏下独立行。单会话/开关关时整行不挂载——
            // 窗口高度公式（targetFrame 的 hasSessionStrip）与这里同源，预留严格一致。
            if vm.showsSessionStrip {
                SessionStripView(vm: vm)
            }

            VStack(alignment: .leading, spacing: 10) {
                if vm.slashOpen {
                    // 「/」指令面板开启时，让出会话区，把面板钉在输入框正上方
                    // （窗口已由 IslandWindowController 据 slashOpen 增高预留空间）。
                    Spacer(minLength: 0)
                    SlashPaletteView(vm: vm)
                } else if let ask = vm.pendingUserInput, !vm.userInputMinimized {
                    // 计划模式等：agent 用 request_user_input 提问 → 占据会话区显示问答卡片。
                    // 凭证工具的卡也挂在这个卡位上，画成凭证卡。
                    if let credential = ask.credential {
                        CredentialCard(prompt: credential, style: .island,
                                       onMinimize: { vm.userInputMinimized = true }) { vm.resolveUserInput($0) }
                            .id(ask.id)   // 排队的下一张补上时,里面选的、填的从头来
                    } else {
                        UserInputBanner(request: ask, title: "WAI 想了解一些信息",
                                        onMinimize: { vm.userInputMinimized = true }) { vm.resolveUserInput($0) }
                    }
                } else if vm.sessionPickerOpen {
                    // /resume：岛内会话选择器（占据会话区，选一段恢复）。
                    SessionPickerView(vm: vm)
                } else {
                    // 审批卡与收起后的问答卡悬浮在会话区底部：不参与纵向排布，出卡前后岛大小恒定。
                    // 会话区按实测卡高留等高 inset（safeAreaInset 会把内容顶出窗口，顶栏被挤掉）。
                    ZStack(alignment: .bottom) {
                        VStack(alignment: .leading, spacing: 10) {
                            TranscriptSection(transcript: vm.transcript,
                                              bottomInset: bottomCardHeight > 0 ? bottomCardHeight + 8 : 0)
                                .equatable()
                                .environment(\.turnRetry) { [center = vm.center] in center.retryFailedTurn($0) }
                                .environment(\.liveTurnSession, vm.activeChat)
                        }
                        bottomCard
                            .background(GeometryReader { geo in
                                Color.clear.preference(key: BottomCardHeightKey.self,
                                                       value: geo.size.height)
                            })
                    }
                    .onPreferenceChange(BottomCardHeightKey.self) { bottomCardHeight = $0 }
                    if !vm.messages.isEmpty {
                        // 会话区与输入框的分隔线;后台子智能体任务卡贴在线上,像从线上长出来。
                        // 窗口不为任务卡预留高度,由会话区让位;覆盖层(面板/卡片)出现时不显示。
                        VStack(spacing: 0) {
                            if !vm.hasComposerOverlay {
                                BackgroundCommandDock(vm: vm, chat: vm.activeChat)
                                SubagentDock(vm: vm, chat: vm.activeChat)
                            }
                            Rectangle()
                                .fill(.white.opacity(0.08))
                                .frame(height: 1)
                        }
                    }
                }
                ComposerView(vm: vm)
            }
            .padding(EdgeInsets(top: 6, leading: 16, bottom: 12, trailing: 12))
        }
        .onHover { vm.setHovering($0) }                   // hovering pauses the auto-collapse
    }

    /// 会话区底部那张卡：待裁决的审批卡（可收起）> 收起的问答卡 > 收起的修订卡。
    /// 三者同一时刻只会有一张——turn 挂在哪张卡上就等哪张。
    @ViewBuilder private var bottomCard: some View {
        if let approval = vm.pendingApproval {
            if vm.approvalMinimized {
                MinimizedCardBar(tint: WaiInk.waiting,
                                 title: ApprovalBanner.title(for: approval),
                                 summary: approval.command,
                                 onExpand: { vm.approvalMinimized = false }) {
                    // 收起态保留裁决入口：读完上下文可以直接拍板，不必先展开。
                    CardDecisionButtons(onDeny: { vm.resolveApproval(approve: false) },
                                        onAllow: { vm.resolveApproval(approve: true) })
                }
            } else {
                ApprovalBanner(request: approval, vm: vm)
            }
        } else if let ask = vm.pendingUserInput, vm.userInputMinimized {
            MinimizedCardBar(tint: ask.credential?.kind == .request ? WaiInk.waiting : WaiInk.standby,
                             title: ask.credential?.title ?? "WAI 想了解一些信息",
                             summary: ask.questions.first?.question ?? "",
                             onExpand: { vm.userInputMinimized = false })
        }
    }
}

/// The thin bar across the notch row of the expanded island: brand + live status
/// in the left wing, sound toggle + new-conversation + settings gear in the right
/// wing (the center is the notch). The right-wing icons are crisp white. The bar
/// is exactly as tall as the collapsed pill, so the brand never jumps on expand.
struct NotchTitleBar: View {
    @ObservedObject var vm: IslandViewModel
    // Bound to the same 声音 master switch as Settings → 声音: toggling here flips
    // the gate SoundPlayer reads, and a change made in Settings flips this icon.
    @AppStorage(SettingsKeys.soundEnabled) private var soundOn = true

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 7) {
                PixelLogo(state: vm.activeChat.dotState)
                Text(vm.statusLabel)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity((vm.isBusy || vm.isReconfiguringAgent) ? 0.9 : 0.6))
                    .lineLimit(1)
            }
            .padding(.leading, 18)

            Spacer(minLength: 0)                          // the occluded notch center

            HStack(spacing: 2) {
                IconButton(system: soundOn ? "speaker.wave.2.fill" : "speaker.slash.fill",
                           size: 13, weight: .medium, restOpacity: 0.9, hoverOpacity: 1) {
                    soundOn.toggle()                      // mute / unmute WAI's effects
                }
                .waiTooltip(soundOn ? "关闭音效" : "打开音效")

                // 新建会话——从底部工具栏移到顶栏，落在音效与设置之间
                IconButton(system: "square.and.pencil", size: 13, weight: .medium,
                           restOpacity: 0.9, hoverOpacity: 1) {
                    vm.newConversation()
                }
                .disabled(vm.isReconfiguringAgent)
                .waiTooltip("新建会话")

                IconButton(system: "gearshape.fill", size: 14, weight: .medium,
                           restOpacity: 0.9, hoverOpacity: 1) {
                    vm.openSettings()
                }
                .waiTooltip("设置")
            }
            .padding(.trailing, 8)
        }
    }
}

/// 底部卡片实测高度 → 会话区 inset。卡消失时无人上报，回落到 0。
private struct BottomCardHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// The input row + toolbar — the bar from the reference mock.
struct ComposerView: View {
    @ObservedObject var vm: SurfaceState
    @ObservedObject var voice: VoiceController
    /// 主窗口里点输入框的路径小标签交给右侧面板;岛上没有
    @Environment(\.transcriptLinkRouter) private var linkRouter
    @State private var pasteMonitor: Any?
    @State private var inputContentHeight: CGFloat = 0   // GrowingTextView 回报的当前内容高度

    // 输入框最多增长到 4 行，再多则框内上下滚动（窗口不再继续变高）。
    private static let maxInputLines = 4
    // 与字号匹配的单行行高（点），用作窗口增高的基准（额外高度 = 内容高度 − 单行）。
    private static let inputLineHeight: CGFloat =
        NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 15))
    /// 输入框首行基线离顶边的距离;占位文字按它对齐,和打出来的字落在同一条基线上
    private static let inputBaseline: CGFloat =
        NSLayoutManager().defaultBaselineOffset(for: .systemFont(ofSize: 15))

    /// 输入「/」时弹指令面板。岛上开着；桌面主窗口关掉，「/」只是普通字符。
    private let slashPalette: Bool
    /// 主窗口:输入「@」引用右侧面板的标签
    private let tabMentions: TabMentionPicker?

    init(vm: SurfaceState, slashPalette: Bool = true, tabMentions: TabMentionPicker? = nil) {
        self.vm = vm
        self.voice = vm.voice          // observe voice state for the live-dictation UI
        self.slashPalette = slashPalette
        self.tabMentions = tabMentions
    }

    private var listening: Bool { voice.state == .listening }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 选中会话文字点了「回复」:引用条挂在最上面,发送时带上
            if let quote = vm.replyQuote {
                ReplyQuoteChip(quote: quote) { vm.replyQuote = nil }
            }
            // Staged files/images show as thumbnails above the input (not raw paths).
            if !vm.attachments.isEmpty {
                AttachmentStrip(vm: vm)
            }
            QueuedInputStrip(vm: vm, chat: vm.selectedChat)   // 排在本轮之后的消息(空则不占位)
            // 文本输入：固定宽度、自动换行、纵向增长到 4 行后框内滚动（聆听时改显实时听写）。
            // 用自绘 GrowingTextView（NSTextView+NSScrollView）以撑满宽度并支持滚轮/拖动回看。
            ZStack(alignment: .topLeading) {
                GrowingTextView(text: $vm.input,
                                contentHeight: $inputContentHeight,
                                maxLines: Self.maxInputLines,
                                onSubmit: { vm.submit() },
                                onSlashUpdate: { [slashPalette] text in
                                    if slashPalette { vm.slashUpdate(for: text) }
                                },
                                isSlashOpen: { [slashPalette, tabMentions] in
                                    tabMentions?.isOpen == true || (slashPalette && vm.slashOpen)
                                },
                                onSlashNav: { [slashPalette, tabMentions] nav in
                                    if let tabMentions, tabMentions.isOpen { return tabMentions.handle(nav) }
                                    return slashPalette && vm.slashNav(nav)
                                },
                                codeTokens: vm.skillSlugs,
                                openPath: linkRouter.map { router in { router.openFileTab($0) } },
                                openWeb: tabMentions.map { picker in { picker.panel.open(.web($0)) } },
                                openSpace: tabMentions != nil ? { _ = SpacesModel.openLink($0) } : nil,
                                tabMentions: tabMentions,
                                isActive: vm.composerIsLive,
                                isActiveNow: { [weak vm] in vm?.composerIsLive == true },
                                onAttachFile: { [weak vm] in vm?.attachDocument() },
                                pasteAttachment: pasteAttachment)
                    .frame(height: max(Self.inputLineHeight, inputContentHeight))
                    // 占位文字叠在输入框上、不参与排版:中文占位的行高比输入框单行高两三点,
                    // 放进布局里会把空输入框撑高,打下第一个字就缩一下。按基线对齐到输入框首行。
                    .overlay(alignment: .topLeading) {
                        if vm.input.isEmpty {
                            // 听写把文字实时写进 vm.input，所以输入框始终可见可编辑；
                            // 这里只在还没出字时把占位文案换成「聆听中…」作为提示。
                            Text(listening ? "聆听中…"
                                           : (vm.planMode ? "计划模式：描述你的目标" : "有问题，尽管问"))
                                .font(.system(size: 15))
                                .foregroundStyle(.white.opacity(listening ? 0.7 : 0.42))
                                .lineLimit(1)
                                .alignmentGuide(.top) { $0[.firstTextBaseline] - Self.inputBaseline }
                                .allowsHitTesting(false)   // 占位文字不挡点击/拖选
                        }
                    }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            // 内容高度变化 → 折算成"超出单行的额外高度"驱动窗口增高（封顶在 maxLines）。
            .onChange(of: inputContentHeight) {
                let extra = max(0, inputContentHeight - Self.inputLineHeight)
                if abs(extra - vm.composerExtraHeight) > 0.5 { vm.composerExtraHeight = extra }
            }

            // Toolbar row.
            HStack(spacing: 4) {
                IconButton(system: "plus") { vm.attachDocument() }    // upload document(s)
                PermissionPill(vm: vm)                     // Ask / Auto / Bypass
                    .disabled(vm.isReconfiguringAgent)
                PlanModePill(vm: vm)                        // 计划模式指示器（仅开启时出现）
                    .disabled(vm.isReconfiguringAgent)
                Spacer(minLength: 8)
                ModelPickerPill(vm: vm)                    // 模型下拉（与设置共用模型列表）
                EffortPill(vm: vm)                         // 推理强度下拉（按模型族给 effort 档位）
                WirePill(vm: vm)                           // 协议下拉（随模型名自动选，可手动切换）
                MicButton(vm: vm)                          // on-device voice loop
                SendButton(vm: vm)
            }
        }
        .onExitCommand { vm.dismissComposer() }            // Esc:岛收起,主窗口关浮层
        .onAppear(perform: installPasteMonitor)            // 聚焦/光标/回车均由 GrowingTextView 自理
        .onDisappear(perform: removePasteMonitor)
    }

    // MARK: - Paste (Cmd+V): images/files → attachments, text → the field as usual

    private func installPasteMonitor() {
        guard pasteMonitor == nil else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.contains(.command),
                  event.charactersIgnoringModifiers?.lowercased() == "v",
                  vm.acceptsPaste(keyWindow: NSApp.keyWindow) else { return event }
            return pasteAttachment() ? nil : event          // 收成附件就吞掉这次 ⌘V
        }
    }

    /// 剪贴板是文件或图片时收成附件,返回 true;纯文字返回 false,照常贴进输入框
    private func pasteAttachment() -> Bool {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self],
                                     options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            vm.attach(urls: urls)
            return true
        }
        // 图片(如截图)→ 附件;但 Preview/Photos 等来源会同时放文本表示,故以
        // "文本为空/纯空白"为准,而非要求 string 为 nil(否则截图会漏附,静默无反应)。
        let text = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.isEmpty, let image = NSImage(pasteboard: pb) {
            vm.attachPastedImage(image)
            return true
        }
        return false
    }

    private func removePasteMonitor() {
        if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor); self.pasteMonitor = nil }
    }
}

// MARK: - Attachment thumbnails

/// 排在本轮之后的消息条:点文字回输入框改,✕ 撤掉。轮结束后按顺序自动起轮。
struct QueuedInputStrip: View {
    @ObservedObject var vm: SurfaceState
    @ObservedObject var chat: ChatSession

    var body: some View {
        if !chat.queuedInputs.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(chat.queuedInputs) { item in
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.4))
                        Text(item.text.isEmpty ? "附件 ×\(item.attachments.count)" : item.text)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Button { vm.center.removeQueued(item, from: chat) } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                        .buttonStyle(.plain)
                        .waiTooltip("撤掉这条")
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.white.opacity(0.06)))
                    .contentShape(Rectangle())
                    .onTapGesture { vm.editQueued(item, from: chat) }
                    .waiTooltip("排在本轮之后发送，点击修改")
                }
            }
        }
    }
}

/// Horizontal strip of staged attachments shown above the composer input.
struct AttachmentStrip: View {
    @ObservedObject var vm: SurfaceState

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(vm.attachments) { attachment in
                    AttachmentThumb(url: attachment.url) { vm.removeAttachment(attachment) }
                }
            }
            .padding(.vertical, 1)
        }
        .frame(height: Layout.attachmentStripHeight)
    }
}

/// One attachment chip — an image thumbnail (tap to enlarge) or a file chip.
/// Shared by the composer (with a hover-reveal remove button) and sent message
/// bubbles (no remove → pass `onRemove: nil`).
struct AttachmentThumb: View {
    let url: URL
    var onRemove: (() -> Void)? = nil
    @State private var hovering = false
    @State private var enlarged = false

    private var image: NSImage? { Attachment.isImage(url) ? ImageCache.image(at: url) : nil }
    private let side = Layout.attachmentThumbSize
    private var corner: CGFloat { side * 3 / 16 }        // 32 → 6

    var body: some View {
        content
            .overlay(alignment: .topTrailing) {
                if let onRemove {
                    Button(action: onRemove) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))   // 32 方块上 14 太压角
                            .foregroundStyle(.white, .black.opacity(0.55))
                            .padding(2)
                    }
                    .buttonStyle(.plain)
                    .opacity(hovering ? 1 : 0)
                }
            }
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
    }

    @ViewBuilder private var content: some View {
        if let image {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).strokeBorder(.white.opacity(0.14)))
                .contentShape(Rectangle())
                .onTapGesture { enlarged = true }
                .popover(isPresented: $enlarged, arrowEdge: .top) {
                    // 放大后的图再点一次 → 收起 popover 并用系统「预览」打开，可继续无级缩放。
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: 420, maxHeight: 420)
                        .padding(8)
                        .contentShape(Rectangle())
                        .onTapGesture { enlarged = false; NSWorkspace.shared.open(url) }
                }
        } else {
            // 方块放不下文件名：只画文档图标，名字/路径走悬停提示。
            Image(systemName: "doc.fill")
                .font(.system(size: side * 5 / 16))      // 32 → 10
                .foregroundStyle(.white.opacity(0.65))
                .frame(width: side, height: side)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: corner, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).strokeBorder(.white.opacity(0.12)))
                .waiTooltip(url.path)
        }
    }
}

// MARK: - 纯 AppKit 展开态灵动岛（零顶层 NSHostingView）

/// 纯 AppKit 展开态灵动岛容器：直挂刘海顶栏、多会话条、原生会话滚道与定位栅栏、
/// 审批/问答/凭证/斜杠/恢复浮层、任务卡及 `ComposerBarNSView`。
@MainActor
final class IslandExpandedNSView: FlippedNSView {
    private enum BodyMode: Equatable {
        case slash
        case userInputOverlay
        case sessionPicker
        case conversation
    }

    private struct TranscriptSyncKey: Equatable {
        let chatID: UUID
        let transcriptRevision: UInt64
        let count: Int
        let firstID: UUID?
        let lastID: UUID?
        let windowAnchorID: UUID?
        let latestPageStart: Int
        let bottomInsetHalfPt: Int
    }

    private struct FenceSyncKey: Equatable {
        let chatID: UUID
        let transcriptRevision: UInt64
        let count: Int
        let firstID: UUID?
        let lastID: UUID?
        let windowAnchorID: UUID?
        let latestPageStart: Int
    }

    private let vm: IslandViewModel
    private let ambientGlowView = IslandAmbientGlowNSView()
    private let ambientSnowView = ThemeSnowfallNSView(slotID: .islandExpandedAmbient)
    private let notchGarlandView = ThemeSlotNSView(slotID: .islandNotchGarland)
    private let titleBar: NotchTitleBarNSView
    private let sessionStrip: IslandSessionStripNSView

    private let transcriptView = TranscriptContainerNSView()
    private let fenceRail = UserFenceRailNSView(style: .island)
    private let fenceGeometry = FenceGeometryStore()
    private let pager = EarlierHistoryPager()
    private let actionBridge = TranscriptActionBridge()

    private let dividerLine = FlippedNSView()
    private let subagentDock = SubagentDockNSView()
    private var bgCommandHost: NSHostingView<BackgroundCommandDock>?
    private var bgCommandChatID: UUID?

    private let slashPalette = SlashPaletteNSView()
    private let sessionPicker: IslandSessionPickerNSView

    private var overlayCardView: NSView?
    private var overlayCardKey: String?
    private var bottomCardView: NSView?
    private var bottomCardKey: String?
    private var bottomCardHeight: CGFloat = 0

    private let composerBar: ComposerBarNSView

    private var bodyMode: BodyMode = .conversation
    private var pinnedToBottom = true
    private var scrollPending = false
    private var didInitialScroll = false
    private var refreshScheduled = false
    private var transcriptRevision: UInt64 = 0
    private var lastTranscriptSyncKey: TranscriptSyncKey?
    private var lastFenceSyncKey: FenceSyncKey?
    private var lastShowSessionStrip = false
    private var lastHasMessages = false
    private var tracking: NSTrackingArea?

    private weak var observedChat: ChatSession?
    private var cancellables: Set<AnyCancellable> = []
    private var chatCancellables: Set<AnyCancellable> = []
    private nonisolated(unsafe) var notificationTokens: [NSObjectProtocol] = []

    init(viewModel: IslandViewModel) {
        self.vm = viewModel
        self.titleBar = NotchTitleBarNSView(viewModel: viewModel)
        self.sessionStrip = IslandSessionStripNSView(viewModel: viewModel)
        self.sessionPicker = IslandSessionPickerNSView(vm: viewModel)
        self.composerBar = ComposerBarNSView(vm: viewModel, slashPalette: true)
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = false

        dividerLine.wantsLayer = true
        dividerLine.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        dividerLine.isHidden = true

        ambientSnowView.showsBokehAndTrees = false
        ambientSnowView.showsBottomDrift = false
        ambientSnowView.gutterWidth = 0

        slashPalette.isHidden = true
        sessionPicker.isHidden = true
        sessionStrip.isHidden = true
        transcriptView.isHidden = true
        fenceRail.isHidden = true

        actionBridge.turnRetry = { [weak center = viewModel.center] id in
            center?.retryFailedTurn(id)
        }
        transcriptView.onPinnedChange = { [weak self] pinned in
            self?.pinnedToBottom = pinned
        }
        subagentDock.onHeightChanged = { [weak self] in
            self?.needsLayout = true
        }
        composerBar.onHeightChanged = { [weak self] in
            self?.needsLayout = true
        }

        // 层级顺序：氛围底光 -> 轻粒子 -> 滚道 -> 定位栅栏 -> 顶缘挂饰 -> 底部悬浮卡/任务卡/分隔线 -> 覆盖层 -> 输入栏 -> 会话条 -> 顶栏
        addSubview(ambientGlowView)
        addSubview(ambientSnowView)
        addSubview(transcriptView)
        addSubview(fenceRail)
        addSubview(notchGarlandView)
        addSubview(dividerLine)
        addSubview(slashPalette)
        addSubview(sessionPicker)
        addSubview(sessionStrip)
        addSubview(titleBar)

        observeModels()
        rebindActiveChatIfNeeded()
        applyTheme()
        syncNow()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var isHidden: Bool {
        didSet {
            guard isHidden != oldValue else { return }
            applyActiveAttachments()
            if !isHidden { syncNow() }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyActiveAttachments()
        guard window != nil else { return }
        if !isHidden {
            syncNow()
            if !didInitialScroll, !vm.messages.isEmpty {
                didInitialScroll = true
                pinnedToBottom = true
                vm.transcript.noteViewport(atBottom: true)
                DispatchQueue.main.async { [weak self] in
                    self?.transcriptView.scrollToBottom()
                }
            }
        }
    }

    /// 隐藏期间摘掉输入栏、任务卡与后台命令卡，自动卸除 pasteMonitor 与定时唤醒。
    private func applyActiveAttachments() {
        if isHidden {
            if composerBar.superview != nil { composerBar.removeFromSuperview() }
            if subagentDock.superview != nil { subagentDock.removeFromSuperview() }
            unmountBackgroundCommandDock()
        } else {
            if composerBar.superview == nil {
                addSubview(composerBar, positioned: .below, relativeTo: sessionStrip)
            }
        }
    }

    // MARK: - 悬停暂停自动收起

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            tracking = area
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isHiddenOrHasHiddenAncestor, vm.mode == .expanded else { return }
        vm.setHovering(true)
    }

    override func mouseExited(with event: NSEvent) {
        guard !isHiddenOrHasHiddenAncestor, vm.mode == .expanded else { return }
        vm.setHovering(false)
    }

    // MARK: - 观察与合并刷新

    private func observeModels() {
        vm.objectWillChange
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)
        vm.voice.objectWillChange
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)
        vm.$selectedChat
            .dropFirst()
            .sink { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    self?.rebindActiveChatIfNeeded()
                    self?.scheduleRefresh()
                }
            }
            .store(in: &cancellables)

        let center = NotificationCenter.default
        notificationTokens = [
            center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            },
            center.addObserver(forName: .waiThemeDidChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.applyTheme()
                    self.titleBar.syncNow()
                    self.needsLayout = true
                }
            },
            center.addObserver(forName: .islandTranscriptScrollToTop, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.transcriptView.scrollToTop() }
            },
            center.addObserver(forName: .islandTranscriptRevealMessage, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let id = note.object as? UUID,
                          self.vm.transcript.window.messages.contains(where: { $0.id == id }) else { return }
                    self.pinnedToBottom = false
                    self.vm.transcript.noteViewport(atBottom: false)
                    self.transcriptView.scrollToMessage(id, anchor: .center)
                }
            },
            center.addObserver(forName: .islandTranscriptNeedsRebuild, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.transcriptView.rebuildAll() }
            },
        ]
    }

    private func rebindActiveChatIfNeeded() {
        let chat = vm.activeChat
        guard observedChat !== chat else { return }
        observedChat = chat
        chatCancellables.removeAll()

        chat.transcript.objectWillChange
            .sink { [weak self] _ in
                self?.transcriptRevision &+= 1
                self?.scheduleRefresh()
            }
            .store(in: &chatCancellables)
        chat.transcript.streaming.$revision
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in self?.handleStreamingTick() }
            .store(in: &chatCancellables)
        chat.$backgroundCommands
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &chatCancellables)

        subagentDock.configure(vm: vm, chat: chat)
        pinnedToBottom = true
        chat.transcript.noteViewport(atBottom: true)
        transcriptRevision &+= 1
        lastTranscriptSyncKey = nil
        lastFenceSyncKey = nil
        if !isHidden, !chat.transcript.messages.isEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pinnedToBottom else { return }
                self.transcriptView.scrollToBottom()
            }
        }
    }

    private func scheduleRefresh() {
        guard !isHidden, !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            guard !self.isHidden else { return }
            self.syncNow()
        }
    }

    private func handleStreamingTick() {
        guard !isHidden, pinnedToBottom, !scrollPending, !vm.transcript.messages.isEmpty else { return }
        scrollPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.scrollPending = false
            if !self.isHidden, self.pinnedToBottom, !SelectableMarkdownTextView.isAnySelectionDragActive {
                self.transcriptView.scrollToBottom()
            }
        }
    }

    private func applyTheme() {
        let store = ThemeStore.shared
        let useTheme = !store.active.isDefault && store.isOrnamentActive(for: .subtle)
        let dividerColor = useTheme
            ? store.active.tokens.hairlineAccent.nsColor
            : NSColor.white.withAlphaComponent(0.08)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dividerLine.layer?.backgroundColor = dividerColor.cgColor
        CATransaction.commit()
        ambientGlowView.applyTheme()
    }

    // MARK: - 同步模型状态到原生子树

    func syncNow() {
        rebindActiveChatIfNeeded()
        applyActiveAttachments()

        titleBar.syncNow()
        ambientSnowView.isActiveWorkState = vm.isBusy
            || vm.isReconfiguringAgent
            || vm.voice.state == .listening

        let showStrip = vm.showsSessionStrip
        var layoutDirty = showStrip != lastShowSessionStrip
        lastShowSessionStrip = showStrip
        sessionStrip.isHidden = !showStrip
        if showStrip { sessionStrip.syncNow() }

        let nextMode: BodyMode
        if vm.slashOpen {
            nextMode = .slash
        } else if vm.pendingUserInput != nil && !vm.userInputMinimized {
            nextMode = .userInputOverlay
        } else if vm.sessionPickerOpen {
            nextMode = .sessionPicker
        } else {
            nextMode = .conversation
        }
        if nextMode != bodyMode {
            if nextMode == .sessionPicker { sessionPicker.resetPage() }
            bodyMode = nextMode
            layoutDirty = true
        }

        slashPalette.isHidden = nextMode != .slash
        if nextMode == .slash {
            slashPalette.configure(items: vm.slashItems, selection: vm.slashSelection) { [weak vm] idx in
                guard let vm else { return }
                vm.slashSelection = idx
                _ = vm.slashComplete()
            }
            layoutDirty = true
        }

        sessionPicker.isHidden = nextMode != .sessionPicker
        if nextMode == .sessionPicker {
            sessionPicker.syncNow()
            layoutDirty = true
        }

        if syncOverlayCard(active: nextMode == .userInputOverlay) {
            layoutDirty = true
        }

        let inConversation = nextMode == .conversation
        let hasMessages = !vm.messages.isEmpty
        if hasMessages != lastHasMessages {
            lastHasMessages = hasMessages
            layoutDirty = true
        }

        if syncBottomCard(active: inConversation) {
            layoutDirty = true
        }
        let contentW = max(1, (bounds.width > 1 ? bounds.width : Layout.expandedWidth) - 28)
        let measuredBottom = measureBottomCardHeight(width: contentW)
        if abs(measuredBottom - bottomCardHeight) > 0.5 {
            bottomCardHeight = measuredBottom
            layoutDirty = true
        }

        let showTranscript = inConversation && hasMessages
        if transcriptView.isHidden != !showTranscript {
            transcriptView.isHidden = !showTranscript
            layoutDirty = true
        }
        dividerLine.isHidden = !showTranscript

        let showDocks = showTranscript && !vm.hasComposerOverlay && !isHidden
        if showDocks {
            if subagentDock.superview == nil {
                addSubview(subagentDock, positioned: .below, relativeTo: dividerLine)
            }
        } else if subagentDock.superview != nil {
            subagentDock.removeFromSuperview()
        }
        if syncBackgroundCommandDock(active: showDocks && !vm.activeChat.backgroundCommands.isEmpty) {
            layoutDirty = true
        }

        if showTranscript {
            if syncTranscriptAndFence() { layoutDirty = true }
            if !didInitialScroll, window != nil {
                didInitialScroll = true
                pinnedToBottom = true
                vm.transcript.noteViewport(atBottom: true)
                DispatchQueue.main.async { [weak self] in
                    self?.transcriptView.scrollToBottom()
                }
            }
        } else if !fenceRail.isHidden {
            fenceRail.isHidden = true
            layoutDirty = true
        }

        if layoutDirty {
            needsLayout = true
        }
    }

    @discardableResult
    private func syncOverlayCard(active: Bool) -> Bool {
        guard active, let ask = vm.pendingUserInput else {
            guard let card = overlayCardView else { return false }
            card.removeFromSuperview()
            overlayCardView = nil
            overlayCardKey = nil
            return true
        }
        let key = ask.credential != nil ? "cred:\(ask.id.uuidString)" : "ask:\(ask.id.uuidString)"
        if overlayCardKey == key, overlayCardView != nil { return false }

        overlayCardView?.removeFromSuperview()
        let next: NSView
        if let credential = ask.credential {
            let card = CredentialCardNSView(
                prompt: credential,
                style: .island,
                onMinimize: { [weak vm] in vm?.userInputMinimized = true },
                onAnswer: { [weak vm] in vm?.resolveUserInput($0) }
            )
            card.onHeightInvalidated = { [weak self] in self?.needsLayout = true }
            next = card
        } else {
            let card = UserInputBannerNSView(
                request: ask,
                title: "WAI 想了解一些信息",
                onMinimize: { [weak vm] in vm?.userInputMinimized = true },
                onSubmit: { [weak vm] in vm?.resolveUserInput($0) }
            )
            card.onHeightInvalidated = { [weak self] in self?.needsLayout = true }
            next = card
        }
        addSubview(next, positioned: .below, relativeTo: sessionStrip)
        overlayCardView = next
        overlayCardKey = key
        return true
    }

    @discardableResult
    private func syncBottomCard(active: Bool) -> Bool {
        guard active else {
            return clearBottomCard()
        }
        if let approval = vm.pendingApproval {
            let key = vm.approvalMinimized ? "approval-min:\(approval.id)" : "approval:\(approval.id)"
            if bottomCardKey == key, bottomCardView != nil { return false }
            bottomCardView?.removeFromSuperview()
            let next: NSView
            if vm.approvalMinimized {
                next = MinimizedCardBarNSView(
                    tint: WaiNSInk.waiting,
                    title: ApprovalBanner.title(for: approval),
                    summary: approval.command,
                    onExpand: { [weak vm] in vm?.approvalMinimized = false },
                    decisionActions: (
                        onDeny: { [weak vm] in vm?.resolveApproval(approve: false) },
                        onAllow: { [weak vm] in vm?.resolveApproval(approve: true) }
                    )
                )
            } else {
                next = ApprovalBannerNSView(
                    request: approval,
                    onMinimize: { [weak vm] in vm?.approvalMinimized = true },
                    onDeny: { [weak vm] in vm?.resolveApproval(approve: false) },
                    onAllow: { [weak vm] in vm?.resolveApproval(approve: true) }
                )
            }
            addSubview(next, positioned: .above, relativeTo: fenceRail)
            bottomCardView = next
            bottomCardKey = key
            return true
        }
        if let ask = vm.pendingUserInput, vm.userInputMinimized {
            let key = "ask-min:\(ask.id.uuidString)"
            if bottomCardKey == key, bottomCardView != nil { return false }
            bottomCardView?.removeFromSuperview()
            let tint = ask.credential?.kind == .request ? WaiNSInk.waiting : WaiNSInk.standby
            let next = MinimizedCardBarNSView(
                tint: tint,
                title: ask.credential?.title ?? "WAI 想了解一些信息",
                summary: ask.questions.first?.question ?? "",
                onExpand: { [weak vm] in vm?.userInputMinimized = false }
            )
            addSubview(next, positioned: .above, relativeTo: fenceRail)
            bottomCardView = next
            bottomCardKey = key
            return true
        }
        return clearBottomCard()
    }

    @discardableResult
    private func clearBottomCard() -> Bool {
        guard let card = bottomCardView else { return false }
        card.removeFromSuperview()
        bottomCardView = nil
        bottomCardKey = nil
        return true
    }

    private func measureBottomCardHeight(width: CGFloat) -> CGFloat {
        if let banner = bottomCardView as? ApprovalBannerNSView {
            return banner.measureHeight(width: width)
        }
        if let bar = bottomCardView as? MinimizedCardBarNSView {
            return bar.measureHeight(width: width)
        }
        return 0
    }

    @discardableResult
    private func syncBackgroundCommandDock(active: Bool) -> Bool {
        guard active else {
            return unmountBackgroundCommandDock()
        }
        let chat = vm.activeChat
        if let host = bgCommandHost, bgCommandChatID == chat.id {
            host.isHidden = false
            return false
        }
        unmountBackgroundCommandDock()
        let host = NSHostingView(rootView: BackgroundCommandDock(vm: vm, chat: chat))
        host.sizingOptions = []
        if #available(macOS 13.3, *) { host.safeAreaRegions = [] }
        host.autoresizingMask = []
        addSubview(host, positioned: .below, relativeTo: dividerLine)
        bgCommandHost = host
        bgCommandChatID = chat.id
        return true
    }

    @discardableResult
    private func unmountBackgroundCommandDock() -> Bool {
        guard let host = bgCommandHost else { return false }
        host.removeFromSuperview()
        bgCommandHost = nil
        bgCommandChatID = nil
        return true
    }

    @discardableResult
    private func syncTranscriptAndFence() -> Bool {
        var dirty = false
        let chat = vm.activeChat
        let transcript = chat.transcript
        let messages = transcript.messages
        let inset = bottomCardHeight > 0 ? bottomCardHeight + 8 : 0

        let syncKey = TranscriptSyncKey(
            chatID: chat.id,
            transcriptRevision: transcriptRevision,
            count: messages.count,
            firstID: messages.first?.id,
            lastID: messages.last?.id,
            windowAnchorID: transcript.windowAnchorID,
            latestPageStart: transcript.latestPageStart,
            bottomInsetHalfPt: Int((inset * 2).rounded())
        )
        if syncKey != lastTranscriptSyncKey {
            lastTranscriptSyncKey = syncKey
            let env = TranscriptRowEnvSnapshot(
                linkRouter: nil,
                typography: .island,
                liveStepsExpanded: false,
                liveTurnSession: chat,
                quoteReplyTarget: nil,
                hasTurnRetry: true,
                hasDesktopStepPresenter: false,
                conversationPaneWidth: nil
            )
            transcriptView.configure(
                transcript: transcript,
                bottomInset: inset,
                fenceStyle: .island,
                contentWidth: nil,
                fenceGeometry: fenceGeometry,
                pager: pager,
                actionBridge: actionBridge,
                envSnapshot: env,
                pinnedBinding: nil
            )
            dirty = true
        }

        let fenceKey = FenceSyncKey(
            chatID: chat.id,
            transcriptRevision: transcriptRevision,
            count: messages.count,
            firstID: messages.first?.id,
            lastID: messages.last?.id,
            windowAnchorID: transcript.windowAnchorID,
            latestPageStart: transcript.latestPageStart
        )
        if fenceKey != lastFenceSyncKey {
            lastFenceSyncKey = fenceKey
            let fenceItems = UserFenceRail.items(from: transcript.window.messages)
            let showFence = !fenceItems.isEmpty
            if fenceRail.isHidden != !showFence {
                fenceRail.isHidden = !showFence
                dirty = true
            }
            if showFence {
                fenceRail.configure(items: fenceItems, state: fenceGeometry) { [weak self] id in
                    guard let self else { return }
                    self.pinnedToBottom = false
                    self.vm.transcript.noteViewport(atBottom: false)
                    self.transcriptView.scrollToMessage(id, anchor: .top)
                }
                dirty = true
            }
        }
        return dirty
    }

    // MARK: - 布局

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 32, h > 1 else { return }

        let titleH = vm.titleBarHeight
        titleBar.frame = NSRect(x: 0, y: 0, width: w, height: titleH)

        let ambientFrame = NSRect(x: 0, y: titleH, width: w, height: max(0, h - titleH))
        ambientGlowView.frame = ambientFrame
        ambientSnowView.frame = ambientFrame

        var bodyTop = titleH
        if !sessionStrip.isHidden {
            sessionStrip.frame = NSRect(x: 0, y: bodyTop, width: w, height: Layout.sessionStripHeight)
            bodyTop += Layout.sessionStripHeight
        }
        // 挂在刘海顶栏正下缘衔接带，天然避开物理刘海与右翼按钮热区。
        let garlandH = CGFloat(ThemeStore.shared.active.slot(.islandNotchGarland)?.height ?? 14)
        notchGarlandView.frame = NSRect(x: 16, y: bodyTop, width: max(1, w - 32), height: min(14, max(10, garlandH)))

        let leftPad: CGFloat = 16
        let rightPad: CGFloat = 12
        let topPad: CGFloat = 6
        let bottomPad: CGFloat = 12
        let contentW = max(1, w - leftPad - rightPad)

        let composerH = composerBar.measureHeight(width: contentW)
        let composerY = max(bodyTop + topPad, h - bottomPad - composerH)
        if composerBar.superview != nil {
            composerBar.frame = NSRect(x: leftPad, y: composerY, width: contentW, height: composerH)
        }

        let upperTop = bodyTop + topPad
        let upperBottom = max(upperTop, composerY - 10)
        let upperH = max(0, upperBottom - upperTop)

        switch bodyMode {
        case .slash:
            let sh = min(upperH, slashPalette.measureHeight(width: contentW))
            slashPalette.frame = NSRect(x: leftPad, y: upperBottom - sh, width: contentW, height: sh)

        case .userInputOverlay:
            if let card = overlayCardView {
                let ch: CGFloat
                if let cred = card as? CredentialCardNSView {
                    ch = cred.measureHeight(width: contentW)
                } else if let ask = card as? UserInputBannerNSView {
                    ch = ask.measureHeight(width: contentW)
                } else {
                    ch = upperH
                }
                let fittedH = min(upperH, ch)
                card.frame = NSRect(x: leftPad, y: upperTop, width: contentW, height: fittedH)
            }

        case .sessionPicker:
            let ph = min(upperH, sessionPicker.measureHeight(width: contentW))
            sessionPicker.frame = NSRect(x: leftPad, y: upperTop, width: contentW, height: ph)

        case .conversation:
            var areaBottom = upperBottom
            if !dividerLine.isHidden {
                dividerLine.frame = NSRect(x: leftPad, y: areaBottom - 1, width: contentW, height: 1)
                areaBottom -= 1

                let showDocks = !vm.hasComposerOverlay && !isHidden
                if showDocks {
                    let subH = subagentDock.preferredHeight
                    if subH > 0, subagentDock.superview != nil {
                        let clamped = min(subH, max(0, areaBottom - upperTop))
                        subagentDock.frame = NSRect(x: leftPad, y: areaBottom - clamped, width: contentW, height: clamped)
                        areaBottom -= clamped
                    }
                    if let bgHost = bgCommandHost {
                        let bgH = min(bgHost.fittingSize.height, max(0, areaBottom - upperTop))
                        bgHost.frame = NSRect(x: leftPad, y: areaBottom - bgH, width: contentW, height: bgH)
                        areaBottom -= bgH
                    }
                }
            }

            let areaH = max(0, areaBottom - upperTop)
            if !transcriptView.isHidden {
                if !fenceRail.isHidden {
                    let railW = fenceRail.railWidth
                    let railX = leftPad + contentW - 1 - railW
                    let transcriptW = max(1, contentW - 1 - railW - 4)
                    transcriptView.frame = NSRect(x: leftPad, y: upperTop, width: transcriptW, height: areaH)
                    fenceRail.frame = NSRect(x: railX, y: upperTop, width: railW, height: areaH)
                } else {
                    transcriptView.frame = NSRect(x: leftPad, y: upperTop, width: contentW, height: areaH)
                }
            }

            if let card = bottomCardView {
                let measured = measureBottomCardHeight(width: contentW)
                if abs(measured - bottomCardHeight) > 0.5 {
                    bottomCardHeight = measured
                    if !transcriptView.isHidden { syncTranscriptAndFence() }
                }
                let ch = min(areaH, measured)
                card.frame = NSRect(x: leftPad, y: areaBottom - ch, width: contentW, height: ch)
            }
        }
    }
}

/// 展开态刘海下缘柔光层，叠加透明度封顶 12% 以保证黑底白字可读性。
@MainActor
private final class IslandAmbientGlowNSView: FlippedNSView {
    private var glowColor: ThemeColor?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        clipsToBounds = true
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func applyTheme() {
        let store = ThemeStore.shared
        let raw = store.active.tokens.islandAmbientGlow
        guard !store.active.isDefault,
              store.isOrnamentActive(for: .subtle),
              raw.a > 0.001 else {
            glowColor = nil
            isHidden = true
            return
        }
        let scale = store.ornamentLevel == .subtle ? 0.68 : 1.0
        glowColor = raw.withAlpha(min(0.12, raw.a * scale))
        isHidden = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext,
              let color = glowColor,
              bounds.width > 10, bounds.height > 10 else { return }
        let secondary = ThemeStore.shared.active.tokens.accentSecondary
            .withAlpha(min(0.08, color.a * 0.65))
        let colors = [color.cgColor, secondary.cgColor, NSColor.clear.cgColor] as CFArray
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors,
            locations: [0, 0.45, 1]
        ) else { return }
        ctx.saveGState()
        ctx.translateBy(x: bounds.midX, y: 0)
        ctx.scaleBy(x: 1.35, y: 0.58)
        ctx.drawRadialGradient(
            gradient,
            startCenter: .zero,
            startRadius: 0,
            endCenter: .zero,
            endRadius: bounds.width * 0.48,
            options: []
        )
        ctx.restoreGState()
    }
}
