//! wai-evolve — 自进化闭环的内核数据层。
//!
//! 把「挣扎→成功」的轨迹固结成**经过验证的本地资产**(recipe / preference / entity)。
//! 设计全文见仓库 `docs/done/self-evolution.md`。本 crate 只负责**数据模型 + 本地存储 +
//! 触发判定**这一层(纯逻辑、可单测),不碰模型调用、不碰 app-server——那些是上层的事。
//!
//! 与 `tools/evolve/`(Python 离线原型)共用同一份 JSON/TOML 形状,故二者可互读:
//! 原型先在真实数据上验证设计,稳定的部分再下沉到这里。
//!
//! 三块:
//! - [`model`]:Episode / Recipe / Preference / Entity 及其枚举(serde,跨语言对齐)。
//! - [`EpisodeStore`]:append-only `episodes.jsonl`(贴 rollout-trace「先观察」哲学,无 DB 依赖)。
//! - [`RecipeStore`]:`recipes/<app>/<name>.toml` 读写。
//! - [`struggle`]:触发判定(挣扎→成功 + 价值打分),纯函数。

pub mod episodes;
pub mod model;
pub mod recipes;
pub mod struggle;

pub use episodes::EpisodeStore;
pub use model::{
    Anti, Episode, FailedBranch, Family, Kind, Outcome, Param, Recipe, RecipeMeta, Reversibility,
    Run, Source, Step, Struggle, Trust, Verify, Winning,
};
pub use recipes::RecipeStore;
