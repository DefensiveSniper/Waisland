# Agent Note: 提示词角色对比实验工具

Status: implemented

## Problem
需要在相同模型参数下观察 system 指令与 assistant 第一人称声明对后续对话的影响。实验需要检查真实请求历史，并区分 Chat 原生角色与文本 Completion 模板。

## Decision
工具位于 tools/prompt-lab，使用 Node 原生 HTTP 服务与静态双栏页面。两侧共用固定配置，分别构造 system 前缀与 user「介绍一下你自己」/assistant 前缀，后续历史独立维护。首次请求后冻结配置，防止多轮中途修改实验条件。

Chat 直接发送 messages，Completion 按公开可编辑模板序列化 prompt。第一人称声明可编辑或由模型独立改写；正式实验固定注入这段历史。失败和取消的轮次不进入历史，问题保留在对应输入框以便重试。历史记录查看器使用相同的 messagesFor 构造初始消息与完整会话，生成中追加当前提问，展示客户端维护的消息上下文。

服务只监听 127.0.0.1，校验 Host 与 Origin，固定静态资源入口。API Key 仅保存在页面内存，经本机服务传递；导出配置不包含凭证。模型回答作为纯文本渲染。

## Alternatives considered
复用 Rust 内核可以共享供应商适配，但现有内核与桌面会话绑定，消息规整和持久化会引入额外实验变量。独立工具直接发送可检查的请求。

浏览器直接访问供应商能省去服务层，但会受到供应商 CORS 配置限制。本机 Node 代理支持用户配置的 HTTP(S) 上游，并提供统一取消与超时控制。

## Consequences
工具不引入依赖，可在 Node.js 22+ 直接启动；需要用户配置 OpenAI 兼容上游。页面刷新清除会话，保留结果需导出。当前使用非流式文本回答，不处理工具调用和推理专用响应。

单次主观观察不产生普遍性结论。第一人称改写改变上下文，Completion 另受模型模板影响；因此导出包含指令、声明、参数和实际请求。需要自动评分或重复试验统计时，再按实际研究任务扩展。

## Verification
node --test tools/prompt-lab/experiment.test.mjs：四项测试通过，涵盖消息前缀、共享参数、多轮历史、模板及 HTTP 模拟上游的错误、来源与取消链路。

浏览器使用独立模拟上游验证同步提问、单侧追问、请求查看、改写、凭证排除的导出、Chat / Completion 回答、失败与停止；检查桌面截图和 390px 布局。真实模型效果由用户配置上游后验证。

## Related evidence
已检索活跃笔记：kernel/2026-10-25-chat-completions-wire.md 说明桌面内核 Chat 契约，工具实验与其职责独立；其余 prompt 命中涉及记忆、wiki 与桌面展示，均不属于实验工具。
