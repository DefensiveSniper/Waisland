# Agent Note: 生成图像一步的详情窗

Status: implemented

## Problem

hosted `image_generation` 在处理过程里是一行「生成图像…」,详情窗(StepViewerView)却没有输入也没有输出:实时链只把落盘文件名塞进副标题,
resume 链连文件名都没有;resume 后回复气泡里也不再显示生成的图。数据其实都在:内核的 `imageGeneration` item 与 rollout 的
`image_generation_end` 事件带 `revised_prompt`、`result`(整张图的 base64)和 `saved_path`;`image_generation_call` 带前两项、不带路径。

## Decision

**实时链与 resume 链共用 `AppServerBridge.imageGenerationStep` 产出这一步,详情窗输入是改写后的提示词,输出是缩略图、路径与尺寸。**

- **输入**:`revised_prompt` 全文,原样显示(不走命令去壳,结尾引号保留)。模型调 hosted 工具时写的原话不回流本机,这是唯一可得的输入。
- **输出**:`saved_path` 一行 + `<宽> × <高> 像素，<文件大小>`(ImageIO 只读文件头);文件已不在时第二行写「图片文件已不在本机」。
  `result` 不进详情窗。缩略图由 `AgentStep.imagePath` 驱动,最大 360×240,点击在预览中打开。
- **行内**:副标题为提示词首行(80 字截断),悬停给全文,与 MCP 生图工具同口径;失败时失败原因为「图像没有生成出来」。
- **resume**:`image_generation_end` 与 `image_generation_call` 按 call_id 合成一行,任一顺序到达都成立;
  带路径的那条同时把图并入本轮回复气泡的 `imagePaths`,与实时 `.image` 事件一致。
- 内核在反序列化时丢弃上游的 `action` / `size` / `quality` / `output_format`,这几项不展示;尺寸从落盘文件读。

## Consequences

- 详情窗能看到这次生成实际用的提示词和产物;resume 后生成的图回到气泡里。
- 同一轮里重复发送的同一张图(send_image / view_image)resume 后只显示一次,与实时一致。
- 验证:`swift test --filter ImageGenerationStepTests`(实时快照内容、resume 与实时逐字段一致、两种记录顺序、失败、文件缺失);
  离屏 `WAI_SNAPSHOT_ONLY=step-viewer-image` 出详情窗图。
