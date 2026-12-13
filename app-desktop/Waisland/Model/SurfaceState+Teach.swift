import Foundation

/// 「教我做」（L2 演示录制）从主文件拆出：录制起停 + in-session 蒸馏成 Computer Playbook。
/// 录制/蒸馏都作用于发起它的界面的**选中会话**（演示是用户当下亲手做的，归属当下正看着的会话）。
@MainActor
extension SurfaceState {

    /// 启动演示录制（`/teach` 客观触发）：起 listen-only 监听 + 在前台弹出录制胶囊。
    /// `goal` 为空时用占位名。整个录制由用户在胶囊上手动「完成」/「丢弃」，模型不参与控制。
    func startTeach(goal: String) {
        let showCapsule = { [weak self] in
            TeachCapsuleController.shared.show(
                onFinish:  { self?.finishTeach() },
                onDiscard: { self?.discardTeach() })
        }
        if RecordingService.shared.isRecording {
            showCapsule()   // 已在录制：重新亮出胶囊即可（幂等）
            noteSystem("👁 已经在录制了 —— 用前台胶囊上的「完成」或 🗑 结束当前这次。")
            return
        }
        let g = goal.isEmpty ? "未命名演示" : goal
        switch RecordingService.shared.start(goal: g) {
        case .success:
            showCapsule()
            // 记一条提示进对话（不展开），随后把岛收进刘海给演示让位（任务2：teach 触发即收缩）。
            self.transcript.append(ChatMessage(role: .assistant,
                text: "🎬 演示录制已开始（\(g)）。在前台亲手操作一遍，完成后点胶囊上的「完成」结束（🗑 丢弃）。我在旁边看着学。"))
            collapse()
        case .failure(let err):
            noteSystem("⚠️ \(err.message)")   // 失败要让用户看见，照常展开提示
        }
    }

    /// 胶囊「完成」：停止录制 → 在**本次会话**里把演示蒸馏成 Computer Playbook 草稿。
    func finishTeach() {
        // dir 必须在 stop() **之前**取(stop 清空 active);count 必须在 stop() **之后**取(flushPending
        // 补计数,早读若唯一事件是待定滚动会得 0 误判"没录到"跳过蒸馏,Bug3)。关键帧现在是**同步**渲染
        // 落盘的,蒸馏读图时一定在盘上,不再需要等待/批次隔离(那套异步裁剪的机制已随之删除)。
        let dir = RecordingService.shared.active?.dir
        RecordingService.shared.stop()
        let count = RecordingService.shared.lastEventCount
        TeachCapsuleController.shared.hide()
        guard let dir, count > 0 else {
            noteSystem(dir == nil ? "（当前没有进行中的录制）" : "🤔 这次没录到操作，已结束（没生成 Computer Playbook）。")
            return
        }
        distillTeachInSession(dir: dir)
    }

    /// 「教我做」的 in-session 蒸馏。**实际链路逻辑在 Python**（`app-desktop/tools/skysight/teach.py`）：
    /// 这里调 `teach.py prompt <dir>` 把 events.jsonl 整理成**逐步择优**的蒸馏提示词，再注入
    /// **当前会话**，让在线 agent 看懂演示、写成一份择优操作手册（专用工具/URL/单条命令优先，computer-use
    /// 兜底）并调 `save_skill` 落库。Swift 只是壳。未指定目标时，提示里要求 agent 自总结名/描述。
    private func distillTeachInSession(dir: URL) {
        guard let script = AppPaths.toolScript("skysight/teach.py") else {
            noteSystem("⚠️ 找不到 teach.py（蒸馏脚本未随包）。"); return
        }
        if isBusy { cancel() }
        cancelAutoCollapse()
        expand()   // 展开，让用户看着 wai 把演示蒸馏成 Computer Playbook
        // OmniParser 候选标签辅助(#4)：设置里可开关 + 调数量；共用 Computer Use 的 sidecar 端口。主 actor 上读。
        let hintOn = UserDefaults.standard.bool(forKey: SettingsKeys.teachOmniHintEnabled)
        let hintK = UserDefaults.standard.integer(forKey: SettingsKeys.teachOmniHintCount)
        let omniPort = ComputerUseSidecar.shared.port
        Task { [weak self] in
            // teach.py prompt 现在输出**结构化 segments**（文字步骤 + 关键帧图交错）；TeachTurnBuilder
            // 把 image 相对路径解析成绝对 localImage，组成多模态输入，让模型**亲眼看**非 AX 应用的操作轨迹。
            let out = await Self.runTeachPrompt(script: script, dir: dir,
                                                hintOn: hintOn, hintK: hintK, omniPort: omniPort)
            guard let self else { return }
            guard let out, !out.isEmpty else {
                self.noteSystem("⚠️ 生成蒸馏提示失败（teach.py prompt 出错）。"); return
            }
            let items = TeachTurnBuilder.build(fromJSON: out, recordingDir: dir)
            self.center.runAgentTurn(on: self.selectedChat,
                                     userBubble: "📚 教我做：生成 Computer Playbook", agentInput: items)
        }
    }

    /// 调 Python `teach.py prompt <dir>` 生成**结构化 segments**(JSON, stdout);失败 nil。后台跑、回主线程。
    /// `hintOn`/`hintK`/`omniPort` 经 env 传给脚本:控制 #4 候选标签辅助的开关、数量、连哪个 OmniParser。
    private static func runTeachPrompt(script: String, dir: URL,
                                       hintOn: Bool, hintK: Int, omniPort: Int) async -> String? {
        await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["python3", script, "prompt", dir.path]
            var env = ProcessInfo.processInfo.environment
            env["WAI_TEACH_OMNI_HINT"] = hintOn ? "1" : "0"        // #4 候选标签总开关(默认关)
            env["WAI_TEACH_OMNI_HINT_K"] = String(max(1, hintK))   // 候选数量阈值
            env["WAI_OMNIPARSER_URL"] = "127.0.0.1:\(omniPort)"    // 连用户配置的同一 sidecar 端口
            p.environment = env
            let outPipe = Pipe()
            p.standardOutput = outPipe
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return nil }
            let out = outPipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return nil }
            return String(data: out, encoding: .utf8)
        }.value
    }

    /// 胶囊 🗑：丢弃这次录制，什么都不学，收起胶囊。
    func discardTeach() {
        RecordingService.shared.discard()
        TeachCapsuleController.shared.hide()
        noteSystem("🗑 已丢弃这次演示录制。")
    }
}
