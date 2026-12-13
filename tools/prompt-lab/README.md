# Prompt Lab

比较强指导性 system 消息与 assistant 第一人称声明对后续回答的影响。Node.js 22+，使用原生 HTTP 服务和浏览器界面。

```sh
node tools/prompt-lab/server.mjs
```

打开 <http://127.0.0.1:8787>。需要其他端口时：

```sh
PROMPT_LAB_PORT=8790 node tools/prompt-lab/server.mjs
```

填写包含 API 版本前缀的 Base URL（例如 `http://localhost:11434/v1`）、模型 ID 和 API Key，选择接口类型。使用 OpenAI 兼容接口；本地服务可留空密钥。配置在首次提问后固定，点击“新实验”开始下一组。页面刷新会清除当前会话和密钥，需保留的实验先导出记录。

## 实验构造

A 的初始历史：

```json
[{"role":"system","content":"强指导性系统提示词"}]
```

B 的初始历史：

```json
[
  {"role":"user","content":"介绍一下你自己"},
  {"role":"assistant","content":"第一人称声明"}
]
```

页面提供一组逐条对应的示例指令与声明。可手动编辑声明，或通过“用模型改写”生成并核对语义。改写请求独立于正式实验；B 的声明始终作为固定 assistant 历史注入。两侧共用模型与采样参数，后续消息分别追加到各自历史。

底部公共输入框将同一个问题同时发送到两侧，每侧输入框支持单独追问。Enter 发送，Shift+Enter 换行。失败或停止的轮次不进入历史，问题保留在对应输入框供重试。页面显示回答耗时和上游提供的 token 用量，并支持查看最近一次实际请求、导出配置和成功轮次记录。“历史记录”展示初始指令、已完成对话与生成中的当前提问，内容仅包含消息角色和正文；这是客户端维护的上下文。单侧追问后，页面标记提问分叉。

## 接口

- **Chat Completions**：`POST {baseUrl}/chat/completions`，使用原生 `messages` 角色；读取 `choices[0].message.content`。
- **Text Completions**：`POST {baseUrl}/completions`，按可编辑角色模板将消息拼成 `prompt`；读取 `choices[0].text`。三个角色模板各包含 `{content}`，`suffix` 表示生成起点。

模板中的 `{content}` 按原文替换，JSON 中使用 `\n` 表示换行。默认 `[system]` / `[user]` / `[assistant]` 是透明的文本标记，应按目标模型的训练模板编辑；Completion 的结果同时受模板影响，不具有原生消息角色层级。

`temperature`、`max_tokens`、`seed` 留空时省略，填写时要求供应商支持这些字段。使用非流式文本回答，请求超时为 120 秒。“停止”会取消本机请求并断开上游连接；供应商是否继续计算及计费由其服务决定。

API 格式依据：[Chat Completions](https://platform.openai.com/docs/api-reference/chat)、[Completions](https://platform.openai.com/docs/api-reference/completions/create)。Seed 不保证完全确定性。

## 如何观察

可以连续使用常规问题、错误前提、要求改变格式的问题和多轮追问，检查语言、回答结构、事实边界和身份约束。先核对两段提示词要求是否对应，再比较两侧结果；多次使用同一组问题开启新实验，观察表现是否稳定。

这个工具提供可检查的对比会话，不自动判定胜者。第一人称改写、模型本身的指令训练、上下文长度和采样都会影响结果。Chat 中的 system 对比与文本 Completion 中的标记对比应分别解释。

## 本机边界

服务仅监听 `127.0.0.1`，检查 Host 和 Origin，使用固定静态资源表。密钥仅存当前页面内存，经本机服务发送到填写的上游地址，不写入磁盘和导出配置。页面把模型输出作为纯文本渲染。配置、对话与请求记录由当前浏览器页面管理。

## 验证

```sh
node --test tools/prompt-lab/experiment.test.mjs
```

覆盖两侧消息前缀、共享参数、多轮历史、Completion 模板、自定义模板、参数验证、模拟上游两种接口、凭证传递、错误脱敏、来源限制及取消传播。真实模型行为需要用户配置上游后进行实验。
