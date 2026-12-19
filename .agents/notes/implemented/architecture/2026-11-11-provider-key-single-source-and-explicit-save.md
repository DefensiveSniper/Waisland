# 提供商 Key 只存一份 + 编辑区改为显式保存(2026-11-11)

Status: implemented

## 起因

知识库后台(蒸馏模型 → gateway.example.com)连续报 `401 Invalid API key`。同一网关用另一把 key 实测 200;
同一提供商的后台摘要(`WAI_SKYSIGHT`)当天早上仍成功,失败的全是 `WAI_EVOLVE_REFINE`。
重启 app(缓存重读)后照样失败 → 钥匙串里蒸馏那份 Key 本身就是错的。

根因是结构性的:提供商 Key 存在 `modelProvider.<uuid>`,`ModelRoles.sync` 再把它复制成
`provider.apiKey` / `skysight.apiKey` / `distill.apiKey` 三份给各用途读。副本与真值之间任何一次
写入失败、漏同步,后台就拿着旧 Key 跑,而设置页「测试」用的是输入框里的值,显示绿灯。
编辑区还是边打字边自动保存(Key 防抖 0.8s、写钥匙串失败静默、一次性 suppress 标志可能吞掉一次粘贴)。

## 决定

1. **Key 只存提供商那一份。** `ModelRoles.ownKey(role)` / `ModelRoles.chatKey()` 在用的时候按
   「用途 → providerID → modelProvider.<uuid>」现取;`ToolModelEnvironment`、`AppServerBridge`
   (对话默认配置、后台摘要)都改读它。`ModelRoles.sync` 只回写非机密旧键,并删掉三份旧副本
   (`ProviderSecret.dropRoleKeyCopies`,没有副本时不碰钥匙串)。
2. **后台工具环境先清同名变量。** `ToolModelConfiguration.apply` 先删 `<PREFIX>_BASE_URL/WIRE_API/API_KEY/ANTHROPIC_BETA`
   再按本次配置写,不沿用继承来的旧值。
3. **编辑区显式保存。** 名称、地址、协议、Key、模型勾选都先改工作副本;「保存」一次写入提供商记录和 Key,
   Key 去首尾空白并回读核对,写不进钥匙串就停在编辑态报错;「还原」丢弃修改。⌘S 保存。
   - Key 输入框下写明钥匙串里正在用的那把的尾号,改了没保存时标橙并说明保存后换成哪把。
   - 测试与获取模型用表单当前值;配置没改动时结果直接落盘,有改动时随「保存」一起写,并提示「点保存后生效」。
   - 有未保存修改时收起、换一家或点「添加模型提供商」先确认「放弃修改 / 继续编辑」;列表行显示「未保存」。

## 凭证与用途

对话、摘要、蒸馏和图像用途各自解析所选提供商，界面编辑草稿时保持已保存配置可用。钥匙串授权跟签名身份有关，逐凭证读取会放大授权弹窗。共享 vault 的读取与进程内缓存要区分访问失败和首次创建，授权失败不能用空数据覆盖现有密钥。
