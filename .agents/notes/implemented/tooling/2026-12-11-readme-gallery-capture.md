# README 图集由离屏快照出图

Status: implemented

## Problem

README 的图要随界面更新，还不能带出本机的真实数据：记忆、知识库、窗口标题、浏览器登录。手工截屏做不到
这两点，每次界面一改，图就过时，换一台机器也截不出同样的图。

## Decision

中英文 README 共用 `media/` 里的素材。`tools/gallery/capture.sh` 生成 Mac 界面，移动端在模拟器里单独截图。首页横幅 `waisland-banner.png` 是独立的品牌插画。

- **常规出图入口**使用真实组件和虚构数据。`gallery-island` 展示避开游泳课安排看展，`gallery-home` 展示日程、待办与知识库收录。
  看展演示全程使用 `media/waisland-recording-background-3600x2338.png`，固定壁纸和菜单栏。岛从收起到展开，在原生输入框逐字输入，显示示例回复后收起。画面提示 ⌥ Space、Return 和 Esc，按键演示只更新离屏界面。
  `gallery-review` 从新会话开始录制两轮对话，生成 `daily-recall.gif`。第一轮查找昨日活动，第二轮确认九溪并添加提醒。每次调用完成后再追加下一条，桌面工具列表按执行顺序展开。
  `memory-graph` 复用记忆图谱自带的示例画像和语义连线，生成 `memory-graph.png`。图集演示界面与操作意图，模型和外部服务的执行结果需另行验证。
- **工具步骤**按执行顺序归到对应正文段。先调用工具再回复的示例用 `galleryReply` 生成完整消息，流式演示在正文结束时调用 `sealSegment`。检查动图时，确认回复完成后工具列表仍在对应正文上方。
- **AI 日报**（`media/space-ai-news.gif`）单独录制。只把指定空间的页面、图标、元数据和公开新闻复制到隔离目录，排除阅读状态和其他会话。
  副本的信源数取自新闻数据。用原生新会话渲染逐字输入和示例回复，按回复中链接的字形位置对齐鼠标，通过链接打开空间，再放大日报面板。动图按每秒 25 帧合成。自动出图脚本不读取本机空间。
- **隔离**：`CFFIXED_USER_HOME`、`WAI_HOME` 和各数据根都指到同一个空的临时目录。家目录换掉以后，偏好设置和
  路径显示（`~/Projects/aurora/...`）都落在临时目录里。`AppWindows.fixture` 给「@」菜单固定的窗口候选，
  不读本机窗口。
- **动图**逐帧渲染，ffmpeg 按 `frames.txt` 拼接。看展和徒步回顾演示按每秒 25 帧编排，转场与输入节奏独立于 PNG 编码耗时。其他原生动效保留实际采集间隔。
  常规出图脚本使用不透明 GIF 和有序抖动，编码器只写每帧变化的区域。
- **框选与回复**：向离屏窗口发真实的鼠标事件和文字输入，走的是应用自己的框选与回复流程。打完字不发送，
  发送会起一轮模型对话。
- **示例文档**：`make_fixtures.py` 只用标准库生成 Word 和 Excel 文件，随仓库提交，让应用自带的渲染器能直接解析。
- **内置浏览器**：要真的 Chromium。脚本借 `build/WAI.app` 里的内核拼一个临时 .app（APFS 克隆），用本地小站
  提供 `tools/gallery/site/` 里的虚构网页。`WAI_SNAPSHOT_BROWSER` 与 `WAI_BROWSER_ROOT` 同时设了，快照模式才起
  内核；这时跳过钥匙串里的 Safe Storage 密钥，Chromium 用 `use-mock-keychain` 的内存假钥匙串。网页内容用
  DevTools 的 `Page.captureScreenshot` 截下，贴回标签区。没打过包就跳过这一张。
- **iPhone 与手表**：Debug 版带启动参数 `-WaiGalleryDemo` 时不连中转，只回放 `GalleryDemo` 里的虚构事件；
  配对档案只放在内存里，不写钥匙串，也不弹通知授权。在模拟器里用 `simctl launch <设备> <bundle id> -WaiGalleryDemo`
  启动后，用 `simctl io <设备> screenshot --mask=alpha <输出文件>` 截取同一封陶艺课邮件的审批卡，分别保存为
  `media/mobile-iphone.png` 与 `media/mobile-watch.png`。Release 版不编进这段代码。

## Alternatives considered

- **在真机上录屏**：最真实，动效和网页都不用另想办法。但会带出本机数据，每次界面改动都要人工重录，
  结果也没法复现。
- **浏览器区域画一张假网页**：不用起 Chromium，跑得快。但那就不是内置浏览器的真实画面，图集的意义没了。
- **浏览器用用户自己的资料目录**：省去临时 .app。但会和正在运行的 WAI 抢资料目录的锁，还会读写用户的
  钥匙串与登录状态。

## Consequences

- 重录 Mac 图集需要 ffmpeg，浏览器那张需要先打过包。更改演示情节时，同步核对两版 README 的正文、图片说明和移动端示例。
- 改了被出图的组件（首页、右侧面板、框选、「@」菜单）后，出图代码里用到的视图名和坐标可能要跟着改。
