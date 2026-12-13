# Agent Note: 动态模型默认注册、批量图片淘汰与移除压缩前记忆整理

Status: implemented

## Problem

在完成 [Anthropic 缓存与前缀稳定化](2026-12-07-prompt-cache-stability-and-anthropic-caching.md) 后，仍存在四处不必要的 Token 消耗与模型扩展摩擦：

1. **新模型受制于内置 `models.json`**：设置中新增但未写入 `models.json` 的模型会命中退化回退路径——`supported_reasoning_levels` 为空（子代理推理档位校验失败）、`shell_type` 为 `Default`、`visibility` 为 `None`，且每轮发出「Model metadata not found」降级警告，逼迫新增模型必须修改 Rust 预设并重编内核。
2. **历史截图永不淘汰**：`ContextManager` 在压缩前长期保留每一轮 `InputImage`，Computer Use 与识图长会话反复重传几十张旧截图；SkySight 3×3 宫格又显式传 `image_detail="original"`，绕过标准图片压缩预算。
3. **压缩前记忆整理冗余且昂贵**：`compact_memory_pass.rs` 在上下文最臃肿时额外起最多 6 轮旗舰模型调用做 `remember`/`wiki_submit`。而会话本身就在持续调用记忆与 Wiki 投稿、压缩本身保留了核心摘要、后台还有 rollout 抽取兜底，这一步属于重复消耗。
4. **成熟技能顺跑时每轮空检**：已采纳（`adopted`/`verified`）技能在零失败步骤的顺畅回合后仍自动触发全上下文旗舰修订轮。

## Decision

1. **设置模型默认一等注册（不依赖 `models.json`）**：
   - `wai/models-manager/src/model_info.rs` 的 `model_info_from_slug` 改为完整动态元数据：`supported_reasoning_levels` 默认提供完整推理档位（`low`/`medium`/`high`/`xhigh`/`max`），`shell_type` 设为 `ConfigShellToolType::ShellCommand`，`visibility` 设为 `ModelVisibility::List`，日志降为 `debug`。
   - `wai/core/src/session/turn_context.rs` 的 `maybe_emit_unknown_model_warning_for_turn` 置空，设置中配置的任何模型不再弹降级警告。
   - 不设置人为的 Claude 200K 自动压缩线（Anthropic Claude 4.6+ 1M 上下文全区间平价计费，已无 2× 长上下文加价）。
2. **缓存友好型高水位批量图片淘汰 + SkySight 去掉 `original`**：
   - `wai/core/src/context_manager/history.rs` 在 `record_items` 末尾执行 `prune_old_images_if_needed`：历史总图片数达到高水位（`8` 张）时一次性将早期图片替换为 `[Earlier image omitted to save context]`，保留最新 `2` 张及末条含图消息里的全部图片（保护用户单次粘贴的多图）。
   - `app-desktop/tools/skysight/rollup.py` 去掉 `image_detail="original"`，3×3 宫格按常规压缩与视觉预算发送。
3. **移除压缩前记忆整理（`compact_memory_pass`）**：
   - 删除 `wai/core/src/compact_memory_pass.rs` 及其在 `lib.rs`、`compact.rs`、`compact_remote.rs`、`compact_remote_v2.rs` 中的全部调用。
4. **技能会话内修订门控**（已同步更新 [技能草稿加载与会话内修订](../architecture/2026-10-28-skill-revision-in-session.md)）：
   - `SkillStore.isWaiDraft` 判定草稿状态；`SessionCenter.skillsNeedingRevision` 在本轮出现 `.failed` 步骤时修订全部用到的 WAI 技能，零失败步骤时仅修订草稿期技能。

## Alternatives considered

- **每轮滑动窗口淘汰旧图（第 4 张就删第 1 张、第 5 张删第 2 张）**：能把实时图片数压得更低，但每一步都修改早期历史项会连续击穿 KV 前缀缓存，在缓存读 0.1×、重写 1.25× 的计费模型下反而得不偿失。改为高水位（8 → 2）单次批量淘汰，既将上下文图片数封顶，又让 6/7 的步骤保持 100% 缓存命中。
- **保留压缩前记忆整理并缩减为 2 轮 + 关思考**：虽可降低该步开销，但会话进行中与后台 rollout 抽取已覆盖记忆沉淀，直接删除比维护一套隐藏多轮调用更简洁且零额外延迟。
- **彻底删除 `models.json` 文件与 `bundled_models_response()`**：上游及核心测试套件大量测试直接依赖 `bundled_models_response()` 构造测试夹具；让 `model_info_from_slug` 与内置条目能力完全对齐并静默未知警告，即可在不破坏测试基建的前提下彻底解除运行时对 `models.json` 的依赖。

## Consequences

- **收益**：设置中新增任意模型即插即用无需重编内核；压缩延迟与额外满上下文 Token 消耗清零；长会话视觉 Token 有界且不逐轮击穿缓存；成熟技能顺跑零额外修订开销。
- **代价**：长对话中超过 8 张后的早期截图在模型侧变为文本占位（如需回看早期细节，需重新截屏或 `view_image`）；成熟技能若无工具报错但存在更优路径，将转由离线 Evolve 管线或用户显式要求修订。
- **后续交付**：需重编 release 版 `wai-app-server` 并跑 `build-app.sh` 才会打入 `WAI.app`。
- **验证**：`cargo test -p wai-models-manager --lib`（30/30）、`cargo test -p wai-core --lib context_manager::history`（42/42）、`cargo test -p wai-core --lib compact`（39/39）、`cargo check -p wai-app-server`、`swift test --filter SkillRevisionTests`（5/5）及 `python3 -m py_compile app-desktop/tools/skysight/rollup.py` 全部通过。
