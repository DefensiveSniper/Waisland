# Agent Note: 本机外部智能体的委派边界

Status: proposed

## Problem

外部命令行智能体能操作文件并产生费用。桌面端通过 hook 观察外部会话，观察权限本身不包含委派授权。

## Proposal

如果产品启用对本机 Claude Code 的主动委派，由桌面端管理授权。向用户展示任务、工作目录、权限范围和费用上限，按批准的范围组装固定参数。凭证由工具自己的登录环境提供。结果只回传必要的状态、改动范围和摘要。

## Alternatives considered

通用命令入口可以直接复用现有终端，但难以限定外部智能体的参数和花费。单靠工具审批注解接入简单，但无法表达独立于当前会话权限档的委派授权。

## Acceptance criteria

验证用户拒绝、改变目录或权限、超出预算和主动取消。未经授权的调用不得启动，实际执行范围与确认内容一致。

## Risks

外部 CLI 的权限行为和计费方式可能变化。当前实现范围见[桌面会话与外部观察](../../implemented/simplification/2026-11-12-desktop-hosts-wai-sessions-only.md)。
