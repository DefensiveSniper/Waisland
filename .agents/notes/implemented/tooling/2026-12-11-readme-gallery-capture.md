# README 图集由离屏快照出图

## Problem

README 的图要随界面更新，还不能带出本机的真实数据：记忆、知识库、窗口标题、浏览器登录。手工截屏做不到
这两点，每次界面一改，图就过时，换一台机器也截不出同样的图。

## Decision

`tools/gallery/capture.sh` 一条命令出全部图集，写进 `media/`：

- **出图入口**：离屏快照里以 `gallery-` 开头的几组（`SnapshotRenderer+Gallery*.swift`）。数据全是代码里写死的
  虚构内容，界面用的是真实组件。
- **隔离**：`CFFIXED_USER_HOME`、`WAI_HOME` 和各数据根都指到同一个空的临时目录。家目录换掉以后，偏好设置和
  路径显示（`~/Projects/aurora/...`）都落在临时目录里。`AppWindows.fixture` 给「@」菜单固定的窗口候选，
  不读本机窗口。
- **动图**：逐帧渲染，每帧的实际时长记进 `frames.txt`，ffmpeg 按它拼接（concat）。整窗的动图用 1x 渲染。
  GIF 不带透明、用有序抖动，编码器只写每帧变化的那一块，单张在几百 KB。
- **框选与回复**：向离屏窗口发真实的鼠标事件和文字输入，走的是应用自己的框选与回复流程。打完字不发送，
  发送会起一轮模型对话。
- **示例文档**：`make_fixtures.py` 只用标准库生成 Word 和 Excel 文件，随仓库提交，让应用自带的渲染器能直接解析。
- **内置浏览器**：要真的 Chromium。脚本借 `build/WAI.app` 里的内核拼一个临时 .app（APFS 克隆），用本地小站
  提供 `tools/gallery/site/` 里的虚构网页。`WAI_SNAPSHOT_BROWSER` 与 `WAI_BROWSER_ROOT` 同时设了，快照模式才起
  内核；这时跳过钥匙串里的 Safe Storage 密钥，Chromium 用 `use-mock-keychain` 的内存假钥匙串。网页内容用
  DevTools 的 `Page.captureScreenshot` 截下，贴回标签区。没打过包就跳过这一张。
- **iPhone 与手表**：Debug 版带启动参数 `-WaiGalleryDemo` 时不连中转，只回放 `GalleryDemo` 里的虚构事件；
  配对档案只放在内存里，不写钥匙串，也不弹通知授权。在模拟器里用 `simctl launch <设备> <bundle id> -WaiGalleryDemo`
  启动后截图，拼成 `media/mobile-iphone.png` 与 `media/mobile-watch.png`。Release 版不编进这段代码。

## Alternatives considered

- **在真机上录屏**：最真实，动效和网页都不用另想办法。但会带出本机数据，每次界面改动都要人工重录，
  结果也没法复现。
- **浏览器区域画一张假网页**：不用起 Chromium，跑得快。但那就不是内置浏览器的真实画面，图集的意义没了。
- **浏览器用用户自己的资料目录**：省去临时 .app。但会和正在运行的 WAI 抢资料目录的锁，还会读写用户的
  钥匙串与登录状态。

## Consequences

- 改界面后跑一次脚本即可重出全部图集，约一分钟。需要 ffmpeg；浏览器那张需要先打过包。
- 改了被出图的组件（首页、右侧面板、框选、「@」菜单）后，出图代码里用到的视图名和坐标可能要跟着改。
