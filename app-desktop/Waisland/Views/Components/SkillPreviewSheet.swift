import SwiftUI

/// 任意 skill 的只读预览(SKILL.md 正文)。三类 skill(导入 / 蒸馏 / Playbook)共用,
/// 「扩展」与「学到的关于我」两处都从这里开。
struct SkillPreviewSheet: View {
    let skill: LearnedSkill
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(skill.title.isEmpty ? skill.slug : skill.title)
                    .font(.headline).lineLimit(1)
                SkillOriginBadge(origin: skill.origin)
                Spacer()
                Button("关闭", action: onClose).keyboardShortcut(.cancelAction)
            }
            if !skill.subtitle.isEmpty {
                Text(skill.subtitle)
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !skill.sourceGoal.isEmpty, skill.sourceGoal != skill.subtitle {
                Text("来源指令：\(skill.sourceGoal)")
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                Text(skill.body.isEmpty ? "(空)" : skill.body)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 240)
            HStack(spacing: 8) {
                Text(skill.path)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("在访达中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting(
                        [URL(fileURLWithPath: skill.path)])
                }
                .buttonStyle(.plain).font(.system(size: 11))
                .foregroundStyle(.blue.opacity(0.9))
            }
        }
        .padding(18)
        .frame(width: 520, height: 480)
    }
}

/// 来源角标。传统安装的不标注(与 SKILL.md 里不写 origin 一致)。
struct SkillOriginBadge: View {
    let origin: SkillOrigin

    var body: some View {
        if origin != .installed {
            Text(origin == .evolve ? "会话蒸馏" : "演示录制")
                .font(.system(size: 9.5, weight: .medium))
                .padding(.horizontal, 5).padding(.vertical, 1.5)
                .background(Capsule().fill(Color.accentColor.opacity(0.16)))
                .foregroundStyle(Color.accentColor.opacity(0.95))
        }
    }
}
