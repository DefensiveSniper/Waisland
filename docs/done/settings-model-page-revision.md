# 设置改版:模型页合并两块 Provider + footer 全部改成一句话用途(2026-08-02)

涉及文件:`ModelSettingsTab.swift`、`ProviderBlock.swift`、`WebSearchSection.swift`、
`SkysightSettingsTab.swift`、`ComputerUseSettingsTab.swift`、`SettingsView.swift`。

## 改了什么

1. **「后台摘要模型」从 设置 ▸ SkySight 迁回 设置 ▸ 模型**,紧跟「对话模型」之下,两块模型配置
   同页并列便于对照。UserDefaults 键名与钥匙串 account 全部不变(`skysight.*` 是既有约定),
   存量配置无感。SkySight 页只剩 观察 / 传感器 / 感知上游 三段。
2. **四段 footer 全部重写成「一句话用途」**:
   - 对话模型 → 「Waisland 主模型。」(原来是协议长说明 + 重启提示)
   - 后台摘要模型 → 「SkySight 被动活动记忆在后台归纳你的活动时所用的模型。」
   - 联网搜索 → 「模型不支持服务端联网时,改用这里的 Provider 检索。」(原三段长说明)
   - Embedding → 「驱动「学到的关于我」的模糊检索。」(原三行本地/远程说明)
   `ProviderBlock` 的 `extraNote` 参数随之改名 `purpose`,并删掉 `protocolCaption` 计算属性
   (协议说明整块移除)。
3. **删除「应用并继续当前会话」按钮**。`ProviderBlock` 的 `applyAction` / `isApplying` /
   `applyTitle` 三个参数与 `flushPendingKeySave()` 一并删除(去掉按钮后已无调用者)。
4. **删除联网搜索的「高级」折叠块**(Brave/豆包端点覆盖、强制服务端搜索的模型)。
   这三个键**仍留在 UserDefaults 里继续被 `SettingsStore` 读取**,存量自定义值不受影响,
   只是不再可编辑;`save()` 不再写它们,故也不会被空值覆盖。
5. **Computer Use ▸「识别精确度」分段控件右对齐**。原因:分段控件固有宽度约 100pt,却套了
   `.frame(width: 160)`,控件在更宽的框里**居中**,右侧凭空空出约 30pt。改用 `.fixedSize()`。

## 顺带的连带改动

`ModelSettingsTab` 不再持有 `IslandViewModel`(去掉应用按钮后已无用),`SettingsView` 的调用
改为 `ModelSettingsTab()`。这一条不只是清理:观察整个 vm 会让**流式回复期间每个 token 都重建
整棵设置树**,而 `ProviderBlock` 的 `@State` 初值表达式每次构造都会求值(见其内注释)。

## 行为变化(需知晓)

设置页不再有「应用并继续当前会话」,因此在**设置页**改 Base URL / API Key 后,不会立刻重启内核
接管当前会话——下次新建会话时生效。**岛上**底部的模型下拉与协议下拉仍会调
`applyAgentSettings()`(重启内核并恢复当前 thread),这条路径未受影响。

## 验证(2026-08-02)

用 `WAI_SNAPSHOT_DIR` 离屏渲染真实设置窗口逐页比对(改前/改后各一套):

- Computer Use 页:「识别精确度」右缘由 x≈1368 移到 x≈1428,与同卡开关右缘(x≈1427)齐平。
- 模型页:对话模型 footer 只剩「Waisland 主模型。」+「保存」,应用按钮消失;
  「后台摘要模型」整块出现在其下;联网搜索无「高级」块,footer 一行;Embedding footer 一行。
- SkySight 页:「后台摘要模型」已不在该页。

`swift build` 通过,未引入新告警。**待用户实机确认视觉效果。**

## 交付确认(2026-08-02)

用户实机确认视觉效果无误。95 项单元测试全通过(`WAI_NO_KEYCHAIN=1 swift test`)。
