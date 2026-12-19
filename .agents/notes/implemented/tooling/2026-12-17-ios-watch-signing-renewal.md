# iPhone 与 Apple Watch 免费签名无线续签脚本

Status: implemented

## Problem

免费个人 Apple ID 签发的 iOS / watchOS 描述文件（`.mobileprovision`）有效期硬性为 7 天，
即便底层的 `Apple Development` 证书仍有数月有效期，到期后真机上的 `WaiMobile` 与
`WaiWatch` 仍会失效，且 watchOS 会直接隐藏过期侧载的手表应用。每次手动打开 Xcode 分别
选 iPhone 和 Apple Watch 重新运行成本高，容易遗忘导致外出时手表端消失。

## Decision

在 `app-ios/renew-signing.sh` 提供统一的一键与后台定时无线续签脚本，覆盖
`WaiMobile`、`WaiActivityWidget`、`WaiWatch`、`WaiWatchWidgets` 四个 target（参见
[mobile-bridge-v2-architecture](../architecture/2026-12-09-mobile-bridge-v2-architecture.md)）：

- **零个人标识入库**：从 `Signing.xcconfig` 与 `LocalSigning.xcconfig` 动态解析 Team ID
  与 4 个 Bundle ID，通过 `xcrun devicectl list devices --json-output` 发现已配对物理
  iPhone 与 Apple Watch（支持 `WAI_IPHONE_DEVICE` / `WAI_WATCH_DEVICE` 环境变量覆盖）。
- **单次构建 + 双端显式安装**：清理超过 1 天或即将过期的本地缓存描述文件后，以单次
  `xcodebuild -scheme WaiMobile -allowProvisioningUpdates -allowProvisioningDeviceRegistration`
  刷新并内嵌全部 4 份描述文件；随后通过 `xcrun devicectl device install app` **分别**无线
  覆盖安装 `WaiMobile.app` 到 iPhone、安装 `WaiMobile.app/Watch/WaiWatch.app` 到 Apple Watch
  （仅安装 iPhone 宿主包不会把已失效的 Watch 应用重新推上手表）。
- **按设备记录真实安装到期时间**：在 `~/Library/Logs/WaiMobile/renew-state.json` 分别持久化
  iPhone 与 Watch 最近一次安装成功的内嵌描述文件最早到期时间，而非只看 Mac 本地 profile 缓存。
  `--install-schedule` 注册 `com.waisland.mobile.renew-signing` LaunchAgent，每 6 小时及登录时
  运行 `--auto`：全部目标设备剩余有效期大于 `WAI_RENEW_BEFORE_DAYS`（默认 2 天）时直接退出；
  一台设备离线时，后续重试在 24 小时内复用已构建产物并仅补装未完成设备。
- **失败可感知与节流**：续签成功发 macOS 通知；检测到 Xcode Apple ID 会话失效（`No Accounts` /
  `reauthenticate`）或设备剩余不足 24 小时仍离线时发送节流通知（每 12 小时至多一次）。

## Alternatives considered

- **仿照 macOS 本地开发模式去掉描述文件，只用 `Apple Development` 证书签名**：最强理由是可将
  有效期拉长到证书自身的 1 年周期且免去定时重建。不采用是因为 iOS 与 watchOS 在系统层强制
  校验 `embedded.mobileprovision`，去掉描述文件无法安装和启动。
- **使用 SideStore / AltStore 在手机端自签续期**：最强理由是不依赖 Mac 开机即可续签。不采用
  是因为免费账号侧载名额受限（3 个应用 / 7 天 10 个 App ID），且对含 `WaiWatch` 与多
  Widget Extension 的工程同步安装支持不稳定；本仓库开发机已有完整 Xcode 与 CoreDevice
  无线配对，直接走 `xcodebuild` + `devicectl` 最稳妥。
- **按 Mac 本地 `Provisioning Profiles` 缓存过期时间判断是否跳过 `--auto`**：最强理由是实现更
  简单、无需维护状态文件。不采用是因为构建成功刷新本地缓存后，若某台设备当时不在同一局域网
  导致安装失败，仅看本地缓存会误判为已续签并停止重试，最终导致该设备应用过期。

## Consequences

- **收益**：免费账号下无需手动打开 Xcode，约第 5 天自动无线覆盖续签，同 Bundle ID 覆盖安装
  保留钥匙串配对密钥、无需重新扫码；随时可通过 `./renew-signing.sh --status` 查看 4 份描述
  文件与双端实际到期时间。
- **代价与前提**：仍受 Apple 免费账号 7 天周期约束，设备需在到期前的 48 小时窗口内至少与 Mac
  处于同一局域网并可连接一次；Xcode 账号会话偶发掉线时仍需在 Xcode Settings -> Accounts 手动
  重新登录一次。若后续升级付费 Apple Developer 账号（1 年描述文件），同一套脚本仍可直接复用。
