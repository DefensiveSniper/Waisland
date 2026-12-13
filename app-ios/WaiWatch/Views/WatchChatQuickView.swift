import SwiftUI
import WaiMobileCore
import UIKit
import WatchKit

private struct ChatScrollMetrics: Equatable {
    let offset: CGFloat
    let distanceToBottom: CGFloat
}

private enum ChatDockState: Equatable {
    case composer
    case hidden
    case scrollToBottom
}

/// 表端主会话页：无顶部标题，底部为左键盘圆钮 · 中状态精灵 · 右原生录音圆钮；上滑推出底栏，下滑显现触底圆钮。
struct WatchChatQuickView: View {
    @Bindable var model: WatchBridgeModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var recorder = WatchVoiceRecorder()
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var jumpPending = false
    @State private var dockState: ChatDockState = .composer
    @State private var suppressScrollTrackingUntil: Date = .distantPast
    @State private var statusPopoverOpen = false
    @State private var mascotKickScaleX: CGFloat = 1
    @State private var mascotKickScaleY: CGFloat = 1
    @State private var mascotKickOffsetY: CGFloat = 0
    @State private var mascotKickTask: Task<Void, Never>?
    @State private var dotPulse = false

    private var mainSession: BridgeSessionInfo? {
        model.mainSession
    }

    private var mainTargetId: String? {
        model.mainTargetId
    }

    private var messages: [BridgeTranscriptEntry] {
        guard let target = mainTargetId else { return [] }
        return Array(model.transcripts.transcript(for: target).messages.suffix(24))
    }

    private var currentTranscript: BridgeTargetTranscript {
        guard let target = mainTargetId else { return BridgeTargetTranscript() }
        return model.transcripts.transcript(for: target)
    }

    private var currentSteps: [BridgeStepDTO] {
        currentTranscript.steps
    }

    private var isSessionBusy: Bool {
        mainSession?.busy == true || model.isTranscribingVoice
    }

    private var currentActionText: String {
        if model.isTranscribingVoice { return "语音转写中…" }
        if let step = currentSteps.last(where: { $0.state == "running" })?.title,
           !step.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return step
        }
        if let act = currentTranscript.activityText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !act.isEmpty {
            return act
        }
        return "正在回复中…"
    }

    private var isStatusPopoverVisible: Bool {
        statusPopoverOpen && isSessionBusy && dockState == .composer && !recorder.isRecording
    }

    private var mainHasPendingNeedsYou: Bool {
        guard let target = mainTargetId else { return false }
        let hasApproval = model.inbox.approvals.contains { $0.targetId == target }
        let hasQuestion = model.inbox.visibleQuestions.contains { $0.targetId == target }
        return hasApproval || hasQuestion
    }

    private var sessionMascotColor: Color {
        if mainHasPendingNeedsYou { return WaiWatchInk.waiting }
        if isSessionBusy { return WaiWatchInk.running }
        return model.isIslandOnline ? WaiWatchInk.standby : WaiWatchInk.mute
    }

    private var sessionMascotMotion: WaiWatchMascotMotion {
        if mainHasPendingNeedsYou { return .waiting }
        if isSessionBusy { return .running }
        return model.isIslandOnline ? .idle : .offline
    }

    private var ambientAccent: Color {
        if recorder.isRecording { return WaiWatchInk.danger }
        if mainHasPendingNeedsYou { return WaiWatchInk.waiting }
        if isSessionBusy { return WaiWatchInk.running }
        return model.isIslandOnline ? WaiWatchInk.running.opacity(0.85) : WaiWatchInk.mute
    }

    private var bannerError: String? {
        recorder.errorMessage ?? model.lastErrorMessage
    }

    var body: some View {
        Group {
            if let targetId = mainTargetId {
                ZStack(alignment: .bottom) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 7) {
                            if messages.isEmpty && !model.isTranscribingVoice {
                                emptyMainSessionHero
                            } else {
                                ForEach(messages) { msg in
                                    watchBubble(msg)
                                }
                            }

                            if model.isTranscribingVoice {
                                transcribingBubble
                            }

                            if let err = bannerError {
                                errorPill(err)
                            }

                            // 固定底部留白，使悬浮底栏滑出/弹回时不触发滚动视口抖动。
                            Color.clear
                                .frame(height: 54)
                        }
                        .padding(.horizontal, 4)
                        .padding(.top, 2)
                    }
                    .scrollPosition($scrollPosition)
                    .defaultScrollAnchor(.bottom)
                    .onScrollGeometryChange(for: ChatScrollMetrics.self) { geo in
                        let maxOffset = max(0, geo.contentSize.height - geo.containerSize.height)
                        let offset = geo.contentOffset.y + geo.contentInsets.top
                        let distance = max(0, maxOffset - offset)
                        return ChatScrollMetrics(offset: offset, distanceToBottom: distance)
                    } action: { old, new in
                        handleScrollChange(old: old, new: new)
                    }
                    .onChange(of: messages.count) { _, _ in
                        guard dockState == .composer else { return }
                        scrollToBottom(animated: true)
                    }
                    .onChange(of: messages.last?.text.count) { _, _ in
                        guard dockState == .composer else { return }
                        scrollToBottom(animated: false)
                    }
                    .onChange(of: model.isTranscribingVoice) { _, active in
                        guard active else { return }
                        scrollToBottom(animated: true)
                    }
                    .onChange(of: isSessionBusy) { _, busy in
                        if !busy && statusPopoverOpen {
                            setStatusPopover(open: false, withKick: true)
                        }
                    }
                    .onChange(of: dockState) { _, next in
                        if next != .composer && statusPopoverOpen {
                            setStatusPopover(open: false, withKick: false)
                        }
                    }
                    .onChange(of: recorder.isRecording) { _, active in
                        if active && statusPopoverOpen {
                            setStatusPopover(open: false, withKick: false)
                        }
                    }

                    bottomInteractiveLayer(targetId: targetId)
                        .zIndex(2)
                }
            } else if !model.hasReceivedAnySync && model.directProfile != nil && model.activeChannel == .direct {
                ScrollView {
                    WaiWatchSkeletonCard()
                        .padding(.horizontal, 4)
                        .padding(.top, 6)
                }
            } else {
                VStack(spacing: 8) {
                    WaiWatchPixelMascot(tint: sessionMascotColor, size: 34)
                    Text("等待主会话同步")
                        .font(.system(.footnote, design: .rounded).weight(.semibold))
                        .foregroundStyle(WaiWatchInk.primaryText)
                    Text("连接 Mac 后自动加载主会话")
                        .font(.caption2)
                        .foregroundStyle(WaiWatchInk.secondaryText)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 8)
            }
        }
        .containerBackground(for: .navigation) {
            WaiWatchAmbientBackground(accent: ambientAccent)
        }
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if let target = mainTargetId {
                model.requestHistory(targetId: target)
                model.beginViewing(targetId: target)
            }
            recorder.onAutoStop = { data, durationMs in
                if let target = mainTargetId {
                    model.sendVoiceMessage(to: target, audioData: data, durationMs: durationMs)
                }
            }
            if !reduceMotion {
                withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                    dotPulse = true
                }
            }
        }
        .onDisappear {
            model.endViewing()
            mascotKickTask?.cancel()
            mascotKickTask = nil
            if recorder.isRecording {
                recorder.cancel()
            }
        }
    }

    /// 减速惯性中的滚动指令会被忽略，所以分几拍补跳，直到真正到底为止
    private func jumpToBottom() {
        jumpPending = true
        suppressScrollTrackingUntil = Date().addingTimeInterval(0.8)
        dockState = .composer
        for delay in [0, 0.08, 0.2, 0.4, 0.7] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard jumpPending else { return }
                scrollPosition.scrollTo(edge: .bottom)
            }
        }
    }

    private func scrollToBottom(animated: Bool) {
        suppressScrollTrackingUntil = Date().addingTimeInterval(0.45)
        if animated {
            withAnimation(.easeOut(duration: 0.25)) {
                scrollPosition.scrollTo(edge: .bottom)
                dockState = .composer
            }
        } else {
            scrollPosition.scrollTo(edge: .bottom)
            dockState = .composer
        }
    }

    private func handleScrollChange(old: ChatScrollMetrics, new: ChatScrollMetrics) {
        if recorder.isRecording {
            if dockState != .composer { dockState = .composer }
            return
        }
        if new.distanceToBottom <= 28 { jumpPending = false }
        guard Date() >= suppressScrollTrackingUntil else { return }
        if new.distanceToBottom <= 28 {
            if dockState != .composer {
                dockState = .composer
            }
            return
        }
        let delta = new.offset - old.offset
        if delta < -2.5 {
            if dockState != .hidden {
                dockState = .hidden
            }
        } else if delta > 2.5 {
            if dockState != .scrollToBottom {
                dockState = .scrollToBottom
            }
        }
    }

    private func bottomInteractiveLayer(targetId: String) -> some View {
        ZStack(alignment: .bottom) {
            if dockState == .composer || recorder.isRecording {
                statusPopoverRow(targetId: targetId)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 50)
                    .zIndex(3)

                Group {
                    if recorder.isRecording {
                        recordingBar(targetId: targetId)
                    } else {
                        composerBar(targetId: targetId)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 14)
                .padding(.bottom, 2)
                .background(
                    LinearGradient(
                        colors: [Color.black.opacity(0), Color.black.opacity(0.88), Color.black],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .allowsHitTesting(false)
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if dockState == .scrollToBottom && !recorder.isRecording {
                Button {
                    WKInterfaceDevice.current().play(.click)
                    jumpToBottom()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(WaiWatchInk.primaryText)
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(WaiWatchInk.aiBubble))
                        .overlay(Circle().strokeBorder(WaiWatchInk.hairline, lineWidth: 1))
                        .shadow(color: .black.opacity(0.55), radius: 8, y: 3)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 2)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .accessibilityLabel("立即回到底部")
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: dockState)
        .animation(.spring(response: 0.24, dampingFraction: 0.88), value: recorder.isRecording)
    }

    /// 方案 R4-A：点击运行态精灵后从精灵中心「由点到面」快出缓入推出动作描述胶囊与同高停止圆钮。
    private func statusPopoverRow(targetId: String) -> some View {
        let open = isStatusPopoverVisible
        let expandAnim: Animation = reduceMotion
            ? .easeOut(duration: 0.14)
            : .timingCurve(0.16, 1.0, 0.3, 1.0, duration: 0.36)
        let collapseAnim: Animation = reduceMotion
            ? .easeIn(duration: 0.12)
            : .timingCurve(0.55, 0.0, 1.0, 0.45, duration: 0.20)
        let stopExpandAnim: Animation = reduceMotion
            ? .easeOut(duration: 0.14)
            : .timingCurve(0.16, 1.0, 0.3, 1.0, duration: 0.40).delay(0.03)

        return HStack(spacing: 7) {
            Button {
                WKInterfaceDevice.current().play(.click)
                setStatusPopover(open: false, withKick: true)
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(WaiWatchInk.running)
                        .frame(width: 5.5, height: 5.5)
                        .opacity(dotPulse ? 0.45 : 1.0)
                    Text(currentActionText)
                        .font(.system(size: 11.5, weight: .medium, design: .rounded))
                        .foregroundStyle(WaiWatchInk.primaryText)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .opacity(open ? 1 : 0)
                .animation(
                    open ? .easeOut(duration: 0.18).delay(0.07) : .easeIn(duration: 0.08),
                    value: open
                )
                .padding(.horizontal, 11)
                .frame(height: 32)
                .frame(maxWidth: .infinity)
                .background(
                    Capsule().fill(Color(red: 14 / 255, green: 24 / 255, blue: 38 / 255).opacity(0.92))
                )
                .overlay(Capsule().strokeBorder(WaiWatchInk.running.opacity(0.36), lineWidth: 1))
                .shadow(color: .black.opacity(0.55), radius: 8, y: 3)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .scaleEffect(
                x: open ? 1.0 : 0.14,
                y: open ? 1.0 : 0.20,
                anchor: UnitPoint(x: 0.62, y: 1.0)
            )
            .offset(x: open ? 0 : 16, y: open ? 0 : 24)
            .opacity(open ? 1 : 0)
            .animation(open ? expandAnim : collapseAnim, value: open)

            if mainSession?.busy == true {
                Button {
                    setStatusPopover(open: false, withKick: true)
                    model.stopTurn(targetId: targetId)
                } label: {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(WaiWatchInk.denyText)
                        .frame(width: 10, height: 10)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(WaiWatchInk.denySurface))
                        .overlay(Circle().strokeBorder(WaiWatchInk.denyBorder, lineWidth: 1))
                        .shadow(color: .black.opacity(0.55), radius: 8, y: 3)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("停止当前任务")
                .scaleEffect(open ? 1.0 : 0.12)
                .offset(x: open ? 0 : -72, y: open ? 0 : 24)
                .opacity(open ? 1 : 0)
                .animation(open ? stopExpandAnim : collapseAnim, value: open)
            }
        }
        .allowsHitTesting(open)
    }

    private func setStatusPopover(open: Bool, withKick: Bool) {
        statusPopoverOpen = open
        guard withKick, !reduceMotion else { return }
        mascotKickTask?.cancel()
        if open {
            withAnimation(.timingCurve(0.16, 1.0, 0.3, 1.0, duration: 0.09)) {
                mascotKickScaleX = 0.84
                mascotKickScaleY = 0.88
                mascotKickOffsetY = 2
            }
            mascotKickTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 85_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.timingCurve(0.16, 1.0, 0.3, 1.0, duration: 0.14)) {
                    mascotKickScaleX = 1.10
                    mascotKickScaleY = 1.06
                    mascotKickOffsetY = -3
                }
                try? await Task.sleep(nanoseconds: 130_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.timingCurve(0.16, 1.0, 0.3, 1.0, duration: 0.16)) {
                    mascotKickScaleX = 1.0
                    mascotKickScaleY = 1.0
                    mascotKickOffsetY = 0
                }
            }
        } else {
            withAnimation(.timingCurve(0.16, 1.0, 0.3, 1.0, duration: 0.12)) {
                mascotKickScaleX = 1.08
                mascotKickScaleY = 0.90
                mascotKickOffsetY = 1.5
            }
            mascotKickTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.timingCurve(0.16, 1.0, 0.3, 1.0, duration: 0.16)) {
                    mascotKickScaleX = 1.0
                    mascotKickScaleY = 1.0
                    mascotKickOffsetY = 0
                }
            }
        }
    }

    private func composerBar(targetId: String) -> some View {
        HStack(spacing: 0) {
            TextFieldLink(prompt: Text("输入消息…")) {
                roundInputIcon("keyboard")
            } onSubmit: { text in
                model.sendMessage(to: targetId, text: text)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("键盘输入")

            Spacer(minLength: 6)

            Button {
                guard isSessionBusy else { return }
                WKInterfaceDevice.current().play(.click)
                setStatusPopover(open: !statusPopoverOpen, withKick: true)
            } label: {
                WaiWatchPixelMascot(
                    tint: sessionMascotColor,
                    size: 22,
                    motion: sessionMascotMotion
                )
                .scaleEffect(x: mascotKickScaleX, y: mascotKickScaleY)
                .offset(y: mascotKickOffsetY)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isSessionBusy ? "展开或收起当前任务状态" : "WAI 状态")

            Spacer(minLength: 6)

            Button {
                recorder.clearError()
                model.clearLastError()
                Task { await recorder.start() }
            } label: {
                roundInputIcon("mic.fill")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("语音录音发送")
        }
    }

    private func recordingBar(targetId: String) -> some View {
        HStack(spacing: 6) {
            Button {
                recorder.cancel()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(WaiWatchInk.denyText)
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(WaiWatchInk.aiBubble))
                    .overlay(Circle().strokeBorder(WaiWatchInk.denyBorder, lineWidth: 1))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("取消录音")

            Spacer(minLength: 2)

            VStack(spacing: 3) {
                HStack(spacing: 2.5) {
                    ForEach(Array(recorder.levels.enumerated()), id: \.offset) { _, lvl in
                        Capsule()
                            .fill(WaiWatchInk.danger)
                            .frame(width: 3, height: max(5, 16 * lvl))
                            .animation(.easeOut(duration: 0.08), value: lvl)
                    }
                }
                .frame(height: 16)

                Text(Self.formatDuration(recorder.elapsedSeconds))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(WaiWatchInk.secondaryText)
            }

            Spacer(minLength: 2)

            Button {
                if let payload = recorder.finish() {
                    model.sendVoiceMessage(to: targetId, audioData: payload.data, durationMs: payload.durationMs)
                }
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(WaiWatchInk.onAccent)
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(WaiWatchInk.done))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("发送语音")
        }
    }

    private func roundInputIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14.5, weight: .semibold))
            .foregroundStyle(WaiWatchInk.primaryText)
            .frame(width: 38, height: 38)
            .background(Circle().fill(WaiWatchInk.aiBubble))
            .overlay(Circle().strokeBorder(WaiWatchInk.hairline, lineWidth: 1))
            .contentShape(Circle())
    }

    private var transcribingBubble: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 24)
            HStack(spacing: 5) {
                Image(systemName: "waveform")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(dotPulse ? 0.45 : 0.95))
                Text("语音转写中")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.white.opacity(0.92))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(WaiWatchInk.running.opacity(0.75)))
        }
    }

    private func errorPill(_ message: String) -> some View {
        Button {
            recorder.clearError()
            model.clearLastError()
        } label: {
            Text(message)
                .font(.caption2)
                .foregroundStyle(WaiWatchInk.denyText)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity)
                .background(Capsule().fill(WaiWatchInk.denySurface))
                .overlay(Capsule().strokeBorder(WaiWatchInk.denyBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var emptyMainSessionHero: some View {
        VStack(spacing: 7) {
            WaiWatchPixelMascot(tint: sessionMascotColor, size: 32)
            Text("主会话已就绪")
                .font(.system(.footnote, design: .rounded).weight(.semibold))
                .foregroundStyle(WaiWatchInk.primaryText)
            Text("用底部键盘或麦克风直接和 WAI 对话")
                .font(.caption2)
                .foregroundStyle(WaiWatchInk.secondaryText)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
    }

    private func watchBubble(_ msg: BridgeTranscriptEntry) -> some View {
        let isUser = msg.role == "user"
        let rendered = Self.renderedWithBullets(msg.text)
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: 14,
            bottomLeadingRadius: isUser ? 14 : 5,
            bottomTrailingRadius: isUser ? 5 : 14,
            topTrailingRadius: 14,
            style: .continuous
        )

        return HStack(spacing: 0) {
            if isUser { Spacer(minLength: 18) }
            Text(rendered)
                .font(.caption)
                .foregroundStyle(isUser ? Color.white : WaiWatchInk.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(shape.fill(isUser ? WaiWatchInk.running : WaiWatchInk.aiBubble))
            if !isUser { Spacer(minLength: 14) }
        }
    }

    private static let bulletToken = "\u{E030}"

    // 手表只做行内渲染，「- / * / +」列表行在这里换成放大圆点，直径比例与 iPhone、Mac 一致
    private static func renderedWithBullets(_ text: String) -> AttributedString {
        var hasBullet = false
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let body = line.drop(while: { $0 == " " })
            guard let first = body.first, "-*+".contains(first), body.dropFirst().first == " " else { return String(line) }
            hasBullet = true
            return String(line.prefix(line.count - body.count)) + bulletToken + " " + body.dropFirst(2)
        }
        var out = MarkdownInline.attributed(lines.joined(separator: "\n"))
        guard hasBullet else { return out }
        // 系统粗体「•」直径约 0.246em、圆心约在基线上 0.287em：按此放大并对齐到大写字母高度中线
        let body = UIFont.preferredFont(forTextStyle: .caption1)
        let size = body.pointSize * MarkdownListItem.bulletScale / 0.246
        var dot = AttributedString("•")
        dot.font = .system(size: size, weight: .bold)
        dot.baselineOffset = body.capHeight / 2 - size * 0.287
        while let range = out.range(of: bulletToken) {
            out.replaceSubrange(range, with: dot)
        }
        return out
    }

    private static func formatDuration(_ seconds: Int) -> String {
        let m = seconds / 60
        let s = seconds % 60
        return String(format: "%d:%02d", m, s)
    }
}
