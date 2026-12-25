# 桌面端由 GitHub Actions 签名并发布

Status: implemented

## Problem

别人要用 Waisland 只能从源码构建。项目不使用付费的 Apple Developer 账号，安装包没有公证。本机打出的包还
嵌着家目录路径和本机的 bundle id，不适合公开。

## Decision

`.github/workflows/release.yml` 在推送 `v1.2.3` 形式的 tag 时编译、签名并创建 GitHub Release。手动运行走同样的
步骤，只把安装包留作 7 天的运行产物，用来试装。

- **签名**：始终用发布专用的自签名证书「Waisland Release Signing」，与本机开发用的「Waisland Dev Signing」分开。
  `tools/make-release-cert.sh` 生成它（20 年有效），备份到 `~/.config/waisland/release-cert/`，并上传到 GitHub。
  系统授权按 bundle id 加证书指纹认人，所以流程核对变量 `WAISLAND_SIGN_CERT_SHA1`，指纹不同就失败。证书和密码在
  Secrets `WAISLAND_SIGN_P12`、`WAISLAND_SIGN_P12_PASSWORD` 里，只交给导入证书那一步，导进临时钥匙串，结束时删除。
- **bundle id**：取自仓库变量 `WAISLAND_BUNDLE_ID`，第一次发布后不再改。缺了就失败，不落回示例值。
- **浏览器内核**：带解码器的 CEF 原包放在本仓库的草稿 Release 里，只有协作者能看到。流程按 `tools/fetch-cef.sh` 的
  SHA-256 找附件。升级 CEF 时，把新的原包也传进这个草稿。
- **构建机**：用 `xcode-27` 镜像里的 Xcode 27.3，与本机一致。内核按 `release` 档编译。流程把 cargo 配置里的国内镜像
  换成直连 crates.io。
- **检查**：`build-app.sh` 缺内核、缺浏览器、缺证书时只告警，发布流程把这几种情况都算失败，还检查程序有没有
  依赖构建机上的库。
- **版本号**：`WAI_VERSION` 由 tag 得出，`build-app.sh` 在签名前写进 `Info.plist`。
- **发布说明**：tag 所指提交的正文，加上 `.github/release-install.md` 的安装步骤。

公开仓库只收 `master`，它的每个提交是 `main` 的一份快照。tag 打在 `master` 的提交上。

## Alternatives considered

- **Developer ID 签名加公证**：用户双击就能打开，不用手动放行，更新后也不用再输钥匙串密码。需要付费账号，项目不采用。
- **本机打包后上传**：不用配 Secrets，也不用等构建机。但包里会带上本机路径，每次都要另换环境重编再逐项检查。
- **沿用本机的开发证书**：不用再生成。但 GitHub 上的那份一旦泄露，别人签的程序能冒充本机的开发版，沿用它已有的
  系统授权。
- **从 wai-cef 的运行产物取浏览器内核**：不用另存一份。产物 30 天过期，过期后发布流程就停了。

## Consequences

- 用户每下载一个新版本，都要到「隐私与安全性」放行一次。更新后系统可能再要一次钥匙串密码。
- 安装包只支持 Apple 芯片，因为浏览器内核只有 arm64 版。
- 证书丢失或更换后，所有用户要重新授予辅助功能和屏幕录制权限，所以 `.p12` 和密码要在仓库外留备份。
- 能往仓库推 workflow 的人就能用到签名证书，写权限只给信任的人。
