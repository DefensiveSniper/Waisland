import SwiftUI
import AppKit
import Combine

// MARK: - 设置 ▸ SkySight（v3.1 独立分区，PRD §6）
//
// skysight 的采集/引擎配置从「学到的关于我」独立成侧栏分区（高级 ▸ Computer Use 之下、
// 学到的关于我 之上）。**迁移只动 UI 归属，UserDefaults 键名全部不变**（`skysight.*`
// 是既有约定），存量配置无感。「学到的关于我」保留消费侧（画像/每日回顾浏览）。
// 分区自上而下：观察（迁自 Learned）/ 传感器（P0）。
// 「后台摘要模型」已迁回 设置 ▸ 模型（与对话模型并列，便于对照）；键名不变。

struct SkysightSettingsTab: View {
    @AppStorage(SettingsKeys.skysightEnabled) private var skysight = false
    @AppStorage(SettingsKeys.skysightIntervalMinutes) private var interval = 10
    @AppStorage(SettingsKeys.skysightExcludedApps) private var excluded = ""
    @AppStorage(SettingsKeys.skysightAudioEnabled) private var audioOn = false
    @AppStorage(SettingsKeys.skysightFramesEnabled) private var framesOn = false
    @AppStorage(SettingsKeys.skysightFramesUpload) private var framesUpload = true
    @AppStorage(SettingsKeys.skysightSpeechLocale) private var speechLocale = ""
    @AppStorage(SettingsKeys.skysightSignals) private var signalsOn = true
    @State private var signalRows: [ObservationSignal] = []
    @State private var signalOutcomes: [String: String] = [:]
    @State private var sensorStatus = ""

    var body: some View {
        Form {
            // ── 观察(迁自 学到的关于我;键名不变) ──
            Section {
                Toggle(isOn: $skysight) {
                    SettingLabel(
                        title: "被动活动记忆",
                        caption: "后台归纳你在做什么，作为「最近活动」带进对话。"
                    )
                }
                // 活动观察只在启动时挂上、声音传感器不自己重读总开关:开关一动就通知它们跟上。
                .onChange(of: skysight) { _, _ in
                    ActivityObserver.shared.startIfEnabled()
                    if #available(macOS 14.4, *) { AudioTranscriber.shared.applySettings() }
                }
                SettingRow {
                    DropdownPicker(selection: $interval, options: [10, 30, 45, 60].map { ($0, "\($0) 分钟") })
                } label: {
                    Text("归纳间隔")
                }
                .disabled(!skysight)
                VStack(alignment: .leading, spacing: 6) {
                    SettingLabel(
                        title: "不观察这些 app",
                        caption: "按回车或逗号添加，所有传感器都不记录。密码类 app 已默认排除。"
                    )
                    TokenField(text: $excluded, prompt: "例如 微信")
                }
                .disabled(!skysight)
                if !sensorStatus.isEmpty {
                    LabeledContent("当前状态") {
                        Text(sensorStatus)
                            .font(.system(size: 11.5)).foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
            } header: {
                Text("观察")
            } footer: {
                HStack {
                    Text("数据只存在本机。")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("打开数据目录") {
                        NSWorkspace.shared.open(AppPaths.skysightRoot)
                    }
                }
            }
            .listRowBackground(Color.settingsCard)

            // ── 传感器(P0,逐传感器 opt-in 默认关 = 隐私线) ──
            Section {
                Toggle(isOn: $audioOn) {
                    SettingLabel(
                        title: "声音传感器",
                        caption: "在本机把正在播放的声音转写进记忆。只采系统音频，不采麦克风，不上传。"
                    )
                }
                .disabled(!skysight)
                .onChange(of: audioOn) { _, _ in
                    if #available(macOS 14.4, *) { AudioTranscriber.shared.applySettings() }
                }
                SettingRow {
                    DropdownPicker(selection: $speechLocale,
                                   options: [("", "跟随系统"), ("zh-CN", "中文"), ("en-US", "English"), ("ja-JP", "日本語")])
                } label: {
                    Text("转写语言")
                }
                .disabled(!skysight || !audioOn)
                .onChange(of: speechLocale) { _, _ in
                    if #available(macOS 14.4, *) { AudioTranscriber.shared.localeChanged() }
                }
                Toggle(isOn: $framesOn) {
                    SettingLabel(
                        title: "画面帧传感器",
                        caption: "读不到文字的窗口(微信、视频、游戏)截帧在本机识别，关键帧在摘要完成后删除。"
                    )
                }
                .disabled(!skysight)
                if framesOn {
                    Toggle(isOn: $framesUpload) {
                        SettingLabel(
                            title: "随摘要上行画面帧",
                            caption: "关键帧拼成宫格发给后台摘要模型。画面会离开本机，部分网关按文本计费图片，留意用量。"
                        )
                    }
                    .disabled(!skysight)
                }
            } header: {
                Text("传感器")
            } footer: {
                Text("排除的 app 在前台、锁屏或正在输入密码时，传感器自动暂停。")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .listRowBackground(Color.settingsCard)

            // ── 观察信号:屏幕上值得注意的事,筛过后交给主会话自己决定说不说 ──
            Section {
                Toggle(isOn: $signalsOn) {
                    SettingLabel(
                        title: "把值得注意的事告诉主会话",
                        caption: "后台对照日历与提醒研判，少数值得说的交给主会话；它只能查看，改动要等你回话。主动性为「关」时不运行。"
                    )
                }
                .disabled(!skysight)
                if signalRows.isEmpty {
                    Text("还没有研判过的信号。")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                } else {
                    ForEach(signalRows, id: \.seq) { row in   // 同一候选会出现多行(挂起后再判),按 seq 区分
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Self.signalSentence(row, outcome: signalOutcomes[row.id]))
                                .font(.system(size: 12)).lineLimit(3)
                            if let date = row.date {
                                Text(date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: {
                Text("观察信号")
            }
            .listRowBackground(Color.settingsCard)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .task { await loadSignals() }
        .task(id: skysight) {
            refreshStatus()
            guard skysight else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                refreshStatus()
            }
        }
    }

    private func loadSignals() async {
        let result = await Task.detached(priority: .userInitiated) {
            let rows = Array(ObservationSignals.ledger().suffix(20).reversed())
            let outcomes = Dictionary(ObservationSignals.outcomes().map { ($0.id, $0.kind) }, uniquingKeysWith: { _, b in b })
            return (rows, outcomes)
        }.value
        guard !Task.isCancelled else { return }
        signalRows = result.0
        signalOutcomes = result.1
    }

    static func signalSentence(_ row: ObservationSignal, outcome: String?) -> String {
        func clip(_ s: String) -> String { s.count > 80 ? String(s.prefix(80)) + "…" : s }
        let reason = row.reason.isEmpty ? "" : "理由是\(row.reason)。"
        switch row.kind {
        case "briefed":
            let brief = row.brief.split(whereSeparator: \.isNewline).first.map(String.init) ?? row.brief
            let tail: String
            switch outcome {
            case "silent": tail = "主会话判断不必打扰你。"
            case "spoken", "answered", "unanswered": tail = "主会话已经告诉了你。"
            case "expired": tail = "过了时效还没送出,已作废。"
            case "delivered": tail = "已经交给主会话。"
            default: tail = "等主会话空下来再交给它。"
            }
            return "交给主会话:\(clip(brief))\(tail)"
        case "held":
            return "先放着到时再看:\(clip(row.text))。\(reason)"
        case "merged":
            return "并进了另一条信号:\(clip(row.text))。"
        default:
            return "没有交给主会话:\(clip(row.text))。\(reason)"
        }
    }

    /// 动态预览:传感器的一句话实况。只读进程内状态,零 IO。
    private func refreshStatus() {
        guard skysight else { sensorStatus = ""; return }
        var bits: [String] = []
        if audioOn, #available(macOS 14.4, *) {
            bits.append("♪ " + AudioTranscriber.shared.statusText)
        }
        if framesOn { bits.append("⌗ " + FrameSensor.shared.statusText) }
        sensorStatus = bits.joined(separator: "，")
    }
}
