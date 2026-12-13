# 钥匙串授权弹框治理:8 次 → 1 次(2026-08-02)

现象:每次重新打包 app,启动要输 3 次登录密码,进「模型」设置再输 5 次。
涉及文件:`Sources/Waisland/Support/Secrets.swift`(仅此一个)。

## 根因(实测,非推断)

macOS **旧式钥匙串的授权 ACL 是按条目记录的**,而本项目用**不受信任的自签名证书**
(`Waisland Dev Signing`,`security find-identity` 标 `CSSMERR_TP_NOT_TRUSTED`)签名时,
ACL 钉的是写入那一刻二进制的 **cdhash**,而不是签名者。于是每重新编译一次,全部条目的
ACL 一起失效,读一条弹一次框。

对照实验(scratchpad 内一次性探针,同证书、同 identifier、真实改动二进制):

| 组 | 写入方式 | 同一二进制读 | 真·重编译+重签名后读 |
|---|---|---|---|
| A | 默认 ACL,自签名证书 | `0` | **`-25293`**(即弹框) |
| B | `SecAccessCreate` 传空 trusted-list | **`-25293`** | `-25293` |
| C | 默认 ACL,**Apple Development 证书**(受信任) | `0` | **`0`** |

- A 组坐实根因;C 组坐实「证书受信任 → ACL 钉签名者、可跨重打包存活」。
- B 组推翻了一个常见说法:空 trusted-list **不是**「允许所有 app」,而是「谁都不许」。
- 另测:删除**不需要** ACL 授权(`SecItemDelete` 在 ACL 失配下仍返回 `0` 且不弹框)——
  这是「读到后立刻重写、把 ACL 重钉到当前构建」得以成立的前提。
- 数据保护钥匙串(无 ACL、永不弹框)走不通:自签名下 `SecItemAdd` 返回 `-34018`;
  硬加 `keychain-access-groups` entitlement 则进程被 AMFI 直接杀掉(exit 137)。
  要走这条路必须 Apple 开发者证书 + 描述文件。

## 改法(不动签名身份、不动 TCC 授权)

1. **8 条并成 1 条**。原来按 account 逐条存(`provider.apiKey` / `skysight.apiKey` /
   `embed.apiKey` / `webSearch.{brave,doubao}.apiKey` / `preset.<UUID>`×N),现在全部装进单条
   `vault.v1` 的 JSON blob。弹框次数按「条目 × 每次访问」计,条目数即弹框数上限。
2. **进程内缓存**。整份 blob 一次进程只读一次。
3. **静默探测 + ACL 重钉**。加载时先在「禁止弹框」状态下探一次:
   - 认 → 直接用,零弹框零写入;
   - 不认 → 弹一次授权框读出来,**立刻用当前构建重写该条目**,把 ACL 重钉到这版二进制;
   - 不存在 → 走一次性迁移。
4. **一次性迁移**。枚举旧条目只取属性不取数据(不触发授权),逐条读明文吸收进 vault 后删除。
   读失败的条目也记进 `migrated`,避免每次启动重弹;这类条目不删,留在钥匙串里便于人工找回。
5. 用户拒绝授权时**绝不回写空 vault**(否则会抹掉盘上机密);后续保存前会补读一次。

净效果:**重新打包后弹 1 次(不是 8 次),同一构建之后启动 0 次。**
迁移当次会按遗留条目数各弹一次(最多 8 次),仅此一轮。

要连重新打包后那 1 次也消掉,只能让 ACL 钉在签名者上,即改用**受信任证书**签名
(C 组已验证有效)——代价是 app 的 designated requirement 变化,Accessibility / 屏幕录制 /
输入监控等 TCC 授权需重授一次,且开发证书每年到期。本轮未做,留作后续决策。

## 验证(2026-08-02)

用**真实 `Secrets.swift` 代码**(仅把 service 名替换为隔离命名空间 `…MIGTEST`,签同一张证书)
跑端到端,全部通过:

- 播种 3 条旧式逐条项 → 首次访问后三个 Key 全部读出,钥匙串只剩 `vault.v1`;
- 重开进程(同一构建)零弹框读到;
- `set` / `delete` / `get` 正确,始终只有 `vault.v1` 一个条目;
- `bypass` 语义不变(`get → nil`、`set → false`),离屏快照/无头路径不受影响;
- 测试条目已全部清理,未触碰真实的 `com.example.waisland` 命名空间。

`swift build` 通过。`SecKeychainSetUserInteractionAllowed` 已弃用但为旧式钥匙串唯一的
弹框开关(数据保护钥匙串那套 `kSecUseAuthenticationUI` 管不到它),已收敛进单个
`withoutPrompts` 帮助函数,弃用告警只剩这一处。

**待用户实机验证**:重新打包 → 首次启动会按遗留条目数弹框(点「允许」即可)→ 此后
重新打包只弹 1 次、同一构建再启动 0 次。

---

## 迁移落地实测 + 顺序修正(2026-08-02)

用户实机跑了首轮:启动输了 8 次密码,与设计预期一致(旧的 8 条各带一份 ACL,必须逐条读出来
才能搬进新条目)。搬家结果已核实:`com.example.waisland` 命名空间下**只剩 1 个条目 `vault.v1`**,
旧的 8 条已全部成功吸收并清除 —— 即此后每次重新打包只需输 1 次,同一构建再启动 0 次,
且以后新增密钥自动进同一 blob,弹框次数不随密钥数增长(用户诉求正是这一条)。

同时修掉迁移路径上的一个**潜在机密全丢窗口**:原实现是 `migrateLegacy` 内部先 `purgeLegacy`
删旧条目、再由调用方 `writeVault` 落盘;一旦落盘失败,新旧两头皆空。改为
`migrateLegacy` 只返回成功吸收的 account 列表,由调用方 **`writeVault` 成功后才 `purgeLegacy`**。
本机已迁移完毕不会再走该路径,此修正是为其它机器/重装场景兜底。`swift build` 通过。

## 交付确认(2026-08-02)

用户实机验证:重新打包(`build-app.sh release`)后启动**只需输 1 次密码**,目标达成。
诉求原文是「8 个密钥(后续可能变多)只需输入一次」——合并成单条 `vault.v1` 后弹框次数
只跟条目数走、不跟密钥数走,后续新增密钥自动进同一 blob,不会回退。

顺带清掉两条会在 Swift 6 语言模式下变成**编译错误**的既有并发告警(`Package.swift` 已注明
将来要 tighten to .v6):
- `AudioTranscriber.swift`:`@preconcurrency import AVFoundation` —— AVAudioConverter 输入块被标
  `@Sendable` 但实为同步就地回调,捕获 `AVAudioPCMBuffer` 是假阳性。
- `OmniEngineBridge.swift`:`packet(type:payload:)` 标 `nonisolated` —— 纯拼字节函数,不该继承
  类的 `@MainActor` 隔离,否则无法在 writeQueue 上调用。

release 构建告警 5 处 → 3 处,剩余 3 处均为有意保留的弃用 API 且已注释:
钥匙串弹框开关 `SecKeychainSetUserInteractionAllowed` ×2(旧式钥匙串唯一开关)、
`CGWindowListCreateImage` ×1(SCK 只有异步接口,而该处硬要求是不丢帧)。
