# Agent Note: Rust 本地高速打包档 release-fast 与 target 缓存定期清理

Status: implemented

## Problem

`wai/Cargo.toml` 的 `[profile.release]` 为压缩分发包体积设置了 `lto = "thin"` 与 `codegen-units = 1`，会关闭 crate 内增量并迫使 `wai-core` 等大型 crate 单核优化，导致日常本地迭代每改一次内核重编 `wai-app-server` 都需要约 10 分钟；同时 Cargo 默认不自动回收失效哈希产物，长期开发下 `wai/target/debug` 膨胀到超过 100 GB。此外，macOS `dyld` 会拒绝被 `strip = "symbols"` 处理的 proc-macro `.dylib`（`mis-aligned LINKEDIT string pool`）。

## Decision

- 在 `wai/Cargo.toml` 新增 `[profile.release-fast]`（`inherits = "release"`、`lto = false`、`codegen-units = 16`、`incremental = true`），并分别为 `release` 与 `release-fast` 设置 `build-override` 的 `strip = "none"`（最终可执行文件 `wai-app-server` 仍保留 `strip = "symbols"`）。
- 更新 `build-app.sh` 支持任意自定义 `WAI_HELPER_PROFILE`（如 `WAI_HELPER_PROFILE=release-fast ./build-app.sh`），保持默认 `./build-app.sh` 仍使用 `release` 供正式分发。
- 在本机安装 `cargo-sweep` 并配置 macOS `launchd` 用户代理每 14 天清理超过 14 天未使用的 Cargo 缓存产物，控制 `wai/target` 磁盘膨胀。

## Alternatives considered

- **直接改弱 `[profile.release]` 去掉 `lto` 与 `codegen-units = 1`**：省去多维护一套 profile。不用它是因为正式分发包仍希望保留 `thin LTO` 与体积收敛，拆出 `release-fast` 可在不影响发版产物的情况下给本地迭代提速。
- **日常打包直接用 `debug` helper**：编译最快。不用它是因为 `debug` 产物约 290 MB、启动与运行明显慢于优化版，且开启 debug 断言可能在日常使用中触发非预期 panic。
- **全量引入 `sccache` 作为默认编译包装**：适合多 worktree 共享第三方依赖。不用它作为必需依赖是因为在单仓库下 `release-fast` 的多核增量收益更直接，不增加外部守护进程复杂度。

## Consequences

- **收益**：本地内核迭代在保留 `opt-level = 3`、`strip = "symbols"` 与无 debug 断言的前提下开启 16 核并行与 crate 增量编译，显著缩短二次编译与链接时间；`cargo-sweep` 14 天定时任务防止 `wai/target` 无上限膨胀。
- **代价**：首次构建 `release-fast` 会在 `wai/target/release-fast/` 建立独立缓存目录，需要一次全量预热编译。
- **验证**：`(cd wai && cargo build --profile release-fast -p wai-app-server) && WAI_HELPER_PROFILE=release-fast ./build-app.sh`、`launchctl list | grep cargo-sweep`、以及 Agent Note 格式校验。
