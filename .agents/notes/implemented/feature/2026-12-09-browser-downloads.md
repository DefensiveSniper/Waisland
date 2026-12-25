# Agent Note: 内置浏览器的下载与历史记录

Status: implemented

## Problem

内置浏览器用 CEF 的 Alloy 风格。Alloy 在客户端没有 `CefDownloadHandler` 时会取消所有下载，所以点按下载链接（例如 Apple 开发者网站的 `.xip`）没有任何反应。链接右键菜单只看 `GetLinkUrl()`，并且页面上有选中文字时只给「回复」和「复制」，链接项不出现。

## Decision

- `WAIClient` 实现 `CefDownloadHandler`。`OnBeforeDownload` 用网页建议的文件名存进用户的「下载」文件夹，重名时加 ` (1)` 这类序号，不弹保存对话框。`OnDownloadUpdated` 把进度包成 `WAICEFDownload`，经可选回调 `cefBrowser:downloadUpdated:` 交给 `BrowserSession`。
- 工具栏最右端依次是「历史记录」「下载」两个按钮，下拉用全应用统一的 `FloatingMenu`。访问记录由 `BrowserHistory` 记，各标签共用，存在浏览器资料目录的 `history.json`，同一网址只留最新一条，最多 300 条，下拉显示最近 20 条。下载列表由 `BrowserDownloads` 记，只在内存里保存这次启动后的下载，是查看下载进度的唯一位置。下载菜单开着时订阅这份列表，经 `FloatingMenu.update` 原地换行内容，进度实时走。进行中的点按取消，中断的点按原网址重下。
- 下载完成后，点按整行或回车在内置文件管理器定位实际落盘路径。「打开下载文件夹」使用同一入口。指针悬停时在行内右端显示访达图标，点图标在系统访达选中文件。菜单的绘制和点击区域共用宽度，键盘高亮与指针悬停分别处理。文件已移走时，浏览器底栏显示提示。
- 取消下载：`OnDownloadUpdated` 把进行中下载的 `CefDownloadItemCallback` 按下载 id 存进一张表，结束即移除；`+[WAICEFBrowser cancelDownload:]` 查表调 `Cancel()`。下载 id 在整个浏览器资料里唯一，取消不用知道是哪个标签发起的。
- PDF：Chromium 的内置 PDF 阅读器跑在扩展地址 `chrome-extension://mhjfbmdgcfjbbpaeojofohoefgiehjai/` 下。`OnBeforeBrowse` 的协议白名单会拦掉它，所以单独放行这一个扩展，其他 `chrome-extension://` 仍不开。
- 右键菜单：`GetLinkUrl()` 为空时退回 `GetUnfilteredLinkUrl()`。点中链接时总给链接项，有选中文字时在链接项后面加「复制」。链接项新增「下载链接」，调 `CefBrowserHost::StartDownload`，用于点按后跳转网页而不是直接下载的链接。

## Alternatives considered

- **`OnBeforeDownload` 里 `show_dialog = true`，让用户每次选位置**：和桌面浏览器的「每次询问」一致，用户能自己定目录。但系统保存面板会从右侧面板弹出新的模态窗口，大多数下载只是存进「下载」文件夹，多一步没有收益。
- **把下载交给用户的默认浏览器（`NSWorkspace.open`）**：不用管进度和落盘。但默认浏览器没有内置浏览器里的登录态，需要登录的下载（Apple 开发者网站）会跳回登录页。

## Consequences

- 下载链接在内置浏览器里直接下载，文件和桌面浏览器一样放在「下载」文件夹，进度和取消都在工具栏的下载菜单里，底栏不显示下载。
- 菜单换内容时只在尺寸变化才挪窗口，同位置的行沿用旧 id，悬停高亮不跳。文件标签按路径复用，定位只更新文件树和可见行，保留未保存的编辑。
- 重启后下载列表清空，文件仍在「下载」文件夹。
- 下载由弹窗标签发起、且弹窗随即关闭时，进度回调落在已关闭的标签上，下载菜单里看不到这一条。
- PDF 链接在内置浏览器里直接打开阅读，不再被当成被拦的地址。
