# Agent Note: 用户发出去的图片落在 ~/.wai/pasted_images

Status: implemented

## Problem

岛把粘贴图与 Appshot 截图写进系统临时目录(`wai-paste-*.png` / `wai-appshot-*.png`),发送时把这条路径拼进用户消息,内核照记进 rollout。
resume 时用户气泡按这条路径回显图片;而岛每次启动都会清掉临时目录里的 `wai-paste-*`,Appshot 也会被系统定期清理,
于是重启之后用户发过的图在会话里一律消失。

## Decision

**用户为本次输入新生成的图片落在 `~/.wai/pasted_images/<YYYY-MM-DD>/`,与内核放模型生图的 `~/.wai/generated_images/` 并列;
原图已不在的旧会话,resume 时用 rollout 里内嵌的那份补回。**

- **位置**(`PastedImageStore.root`):`$WAI_HOME/pasted_images`,未设 `WAI_HOME` 时为 `~/.wai/pasted_images`;
  `WAI_PASTED_IMAGES_ROOT` 供离屏自检指到夹具目录。按本地日期分子目录。
- **新图**:粘贴与 Appshot 共用 `newPasteURL()`,文件名 `<HHmmss>-<8 位随机>.png`。附件带 `isFreshPaste` 标记,
  发送前在输入框里移除即从磁盘删除;从访达拖入的文件不带标记,永不删除。启动时不再清理任何粘贴图。
- **补回**(`SessionStore.transcript`):内核把每张本地图记成 `<image name=[Image #N] path="…">` + 紧随的 `input_image`(data URL),
  且这条 response_item 先于 `user_message` 事件落盘。解析时记下「原路径 → data URL」;用户消息里的图片路径不存在时,
  `PastedImageStore.restore` 把它写成 `<当日目录>/restored-<原文件名>.<按 MIME 定的扩展名>` 并替换气泡里的路径,日期取该行 `timestamp`。
  目标已存在即复用,反复 resume 不重复落盘;没有内嵌数据的保留原路径,气泡显示占位。

## Consequences

- 重启后用户发过的图仍在会话里;旧会话里已被清掉的图在第一次 resume 时补回,之后与新图一样常驻。
- 补回的是内核压缩后、模型当时看到的那份(长边约 1568 的 JPEG),不是原图像素。
- 目录不自动清理,Retina 截图 PNG 会随使用累积;切会话时尚未发送的粘贴图留在目录里。
- 验证:`swift test --filter PastedImageStoreTests`(落盘位置、补回只写一次、非图片 data URL 拒绝、原图仍在不动、无内嵌数据保留路径)。
