import SwiftUI
import AppKit

/// 「高级 ▸ Computer Use」设置页，集中管理屏幕识别、操作反馈与 Computer Playbook。
struct ComputerUseSettingsTab: View {
    @StateObject private var sidecar = ComputerUseSidecar.shared

    @AppStorage(SettingsKeys.computerUseEnabled) private var enabled = false
    @AppStorage(SettingsKeys.computerUseAutoStart) private var autoStart = true
    @AppStorage(SettingsKeys.computerUseOCR) private var ocr = true
    @AppStorage(SettingsKeys.computerUseVisionLevel) private var visionLevel = "accurate"
    @AppStorage(SettingsKeys.recordingEnabled) private var recording = false
    @AppStorage(SettingsKeys.teachOmniHintEnabled) private var teachHint = false
    @AppStorage(SettingsKeys.teachOmniHintCount) private var teachHintCount = 8
    @AppStorage(SettingsKeys.agentCursorEnabled) private var agentCursor = true
    @AppStorage(SettingsKeys.computerStatusItemEnabled) private var computerStatusItem = true
    @AppStorage(SettingsKeys.computerSharingEnabled) private var computerSharing = true
    @AppStorage(SettingsKeys.appshotEnabled) private var appshot = true

    var body: some View {
        Form {
            computerUseSection
            visualizationSection
            if enabled {
                runtimeSection
            }
            ComputerPlaybookSettingsSection()
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onAppear { sidecar.refresh() }
    }

    // MARK: - Computer Use

    private var computerUseSection: some View {
        Section {
            Toggle("随 WAI 启动视觉识别", isOn: $autoStart)

            Toggle(isOn: $enabled) {
                SettingLabel(
                    title: "视觉辅助点击",
                    caption: "在缺少可访问控件的应用中识别可点击位置。"
                )
            }
            .onChange(of: enabled) { _, on in
                if on {
                    sidecar.refresh()
                    if sidecar.ready { sidecar.start() }
                } else {
                    sidecar.stop()
                }
            }

            VStack(alignment: .leading, spacing: 12) {
                Toggle("文字识别", isOn: $ocr)
                .onChange(of: ocr) { _, _ in
                    if sidecar.runState == .online { sidecar.restart() }
                }
                if ocr {
                    SettingRow {
                        DropdownPicker(selection: $visionLevel, options: [("accurate", "精确"), ("fast", "快速")])
                    } label: {
                        Text("识别精确度")
                    }
                    .onChange(of: visionLevel) { _, _ in sidecar.writeVisionLevel() }
                }
            }
            .disabled(!enabled)

            Toggle(isOn: $recording) {
                SettingLabel(
                    title: "允许「教我做」录制",
                    caption: "你演示一遍，WAI 生成一份 Computer Playbook 草稿。"
                )
            }

            Toggle(isOn: $teachHint) {
                SettingLabel(
                    title: "增强 Playbook 定位",
                    caption: "为演示截图补充点击位置附近的文字。"
                )
            }
            .disabled(!enabled || !recording)

            if teachHint {
                Stepper(value: $teachHintCount, in: 3...16) {
                    Text("候选文字数量：\(teachHintCount)")
                }
                .disabled(!enabled || !recording)
            }
        } header: {
            Text("Computer Use")
        }
        .listRowBackground(Color.settingsCard)
    }

    // MARK: - 屏幕操作可视化

    private var visualizationSection: some View {
        Section {
            Toggle("显示操作光标", isOn: $agentCursor)
            Toggle(isOn: $computerStatusItem) {
                SettingLabel(
                    title: "菜单栏状态",
                    caption: "显示正在操作哪个应用，可以从那里停止。"
                )
            }
            Toggle(isOn: $computerSharing) {
                SettingLabel(
                    title: "操作期间保持屏幕共享",
                    caption: "系统的共享指示器一直亮着，从那里能看到正在操作的画面。"
                )
            }
            Toggle(isOn: $appshot) {
                SettingLabel(
                    title: "双 ⌘ 截图到输入框",
                    caption: "同时按下左右两个 ⌘，截下当前应用。"
                )
            }
            .onChange(of: appshot) { _, _ in AppshotService.shared.reload() }
        } header: {
            Text("屏幕操作可视化")
        }
        .listRowBackground(Color.settingsCard)
    }

    // MARK: - 视觉识别服务

    private var runtimeSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                runtimeLabel("运行状态")
                HStack {
                    Circle().fill(stateColor).frame(width: 8, height: 8)
                    Text(sidecar.runState.label)
                    if sidecar.runState == .online, let ocrOn = sidecar.ocrOnline {
                        Text(ocrOn ? "（文字识别已开启）" : "（只识别图标）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("127.0.0.1:\(sidecar.port)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                }
                HStack(spacing: 10) {
                    Button("启动") { sidecar.start() }
                        .disabled(!sidecar.ready || sidecar.runState == .online || sidecar.runState == .starting)
                    Button("停止") { sidecar.stop() }
                        .disabled(sidecar.runState == .stopped || sidecar.runState == .onlineExternal)
                    Button("重启") { sidecar.restart() }
                        .disabled(!sidecar.ready)
                    Spacer()
                    Button("刷新") { sidecar.refresh() }
                }
            }

            VStack(alignment: .leading, spacing: 12) {
                runtimeLabel("环境")
                statusRow(
                    ok: sidecar.workspaceReady,
                    okText: "已就绪",
                    badText: "未初始化",
                    detail: "工作文件"
                )
                statusRow(
                    ok: sidecar.venvPython != nil,
                    okText: "已安装",
                    badText: "未安装",
                    detail: "运行依赖"
                )
                Button(sidecar.venvPython == nil ? "准备环境" : "重装依赖") {
                    sidecar.setupEnvironment()
                }
                .disabled(sidecar.busy)
            }

            let _ = sidecar.modelsRevision
            VStack(alignment: .leading, spacing: 12) {
                runtimeLabel("模型")
                ForEach(ComputerUseSidecar.modelItems) { item in
                    HStack {
                        Image(systemName: item.present ? "checkmark.circle.fill" : "circle.dashed")
                            .foregroundStyle(item.present ? .green : .secondary)
                        Text(item.id)
                        Spacer()
                        if sidecar.downloadingID == item.id {
                            ProgressView().controlSize(.small)
                        } else if item.present {
                            Text("已就位")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Button("下载") { sidecar.downloadOne(item) }
                                .buttonStyle(.borderless)
                                .disabled(sidecar.busy)
                        }
                    }
                }
                HStack(spacing: 10) {
                    Button("下载全部缺失") { sidecar.downloadMissing() }
                        .disabled(sidecar.busy)
                    Button("打开模型目录") { NSWorkspace.shared.open(ComputerUseSidecar.modelsDir) }
                    Spacer()
                }
            }

            if sidecar.busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(sidecar.activity.isEmpty ? "处理中…" : sidecar.activity)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            if let error = sidecar.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("视觉识别服务")
        } footer: {
            Text("第一次使用要先准备环境并下载模型。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .listRowBackground(Color.settingsCard)
    }

    // MARK: - Helpers

    /// 构造合并服务区中的短分组标签。
    private func runtimeLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
    }

    private var stateColor: Color {
        switch sidecar.runState {
        case .online, .onlineExternal: return .green
        case .starting: return .yellow
        case .failed: return .orange
        case .stopped: return .secondary
        }
    }

    /// 构造环境准备状态行。
    private func statusRow(ok: Bool, okText: String, badText: String, detail: String) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(ok ? .green : .secondary)
            Text(detail)
            Spacer()
            Text(ok ? okText : badText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
