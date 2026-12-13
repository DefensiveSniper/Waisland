//! 数据模型。字段名/枚举值与 `tools/evolve/` 原型产出的 JSON/TOML 严格对齐,
//! 故 Python 落的 `episodes.jsonl` / `recipes/*.toml` 能被本 crate 原样读回。

use serde::Deserialize;
use serde::Serialize;

/// 工具家族:快路(shell)/ 慢路(computer/AX)/ 其它。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Family {
    Fast,
    Slow,
    Other,
}

/// 一个 turn 的最终结局。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Outcome {
    /// ≥2 次失败后恢复成功 —— 主学习信号。
    StruggleSuccess,
    /// 挣扎了但最终没成。
    StruggleFail,
    /// 一次到位、无失败。
    CleanSuccess,
    /// 其它(轻微失败/单步)。
    Minor,
    /// 会话死透仍未完成的被打断轮(Python 侧 abandoned 通道):只供负知识/频次,
    /// 永不蒸馏。缺这个变体会让 load_all 在第一条 abandoned 行上整体解析失败。
    Abandoned,
}

/// 可逆性分级 —— 决定能否自动重放验证、能否自动 trust。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Reversibility {
    ReadOnly,
    Reversible,
    /// 删除/发送/购买等 —— 永远需人工确认,永不自动 trust。
    Irreversible,
}

/// 信任阶梯。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Trust {
    /// 自评/单样本,不裸用。
    Candidate,
    /// verify 重放通过 M 次。
    Verified,
    /// verified + 可逆 + 用户未否决 —— 可直接用 + 自动放行审批。
    Trusted,
}

/// 来源:出厂 seed vs 本机习得。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Source {
    Learned,
    Seed,
}

/// recipe 的执行类型。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Kind {
    Shell,
    Jxa,
    Applescript,
    Mcp,
    Computer,
    ToolSeq,
}

// ── Episode(捕获产物)──────────────────────────────────────────────────────

/// 一次工具调用的精简记录。
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Step {
    pub tool: String,
    pub family: Family,
    pub klass: String,
    pub app: String,
    pub ok: bool,
    #[serde(default)]
    pub reason: String,
    #[serde(default)]
    pub latency: Option<f64>,
    #[serde(default)]
    pub cmd: String,
}

/// 挣扎指标。
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Struggle {
    pub errors: u32,
    pub slow_roundtrips: u32,
    pub fail_reasons: Vec<String>,
    #[serde(default)]
    pub duration_s: Option<f64>,
    pub recovered: bool,
    pub n_calls: u32,
}

/// 胜出步骤(最终促成目标的那一步)。
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Winning {
    pub tool: String,
    pub family: Family,
    pub klass: String,
    pub app: String,
    pub command: String,
}

/// 失败分支 —— 负知识的原料。
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct FailedBranch {
    pub klass: String,
    #[serde(default)]
    pub reason: String,
    #[serde(default)]
    pub error: String,
}

/// 一个 episode(当前 = 一个会话)。
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Episode {
    pub episode_id: String,
    pub schema: u32,
    pub session_path: String,
    pub originator: String,
    #[serde(default)]
    pub created_at: String,
    #[serde(default)]
    pub intent_raw: String,
    pub intent_norm: String,
    pub app: String,
    #[serde(default)]
    pub is_system_app: bool,
    #[serde(default)]
    pub steps: Vec<Step>,
    pub struggle: Struggle,
    #[serde(default)]
    pub winning: Option<Winning>,
    #[serde(default)]
    pub failed_branches: Vec<FailedBranch>,
    pub outcome: Outcome,
}

// ── Recipe(蒸馏产物)──────────────────────────────────────────────────────

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RecipeMeta {
    pub slug: String,
    pub name: String,
    #[serde(default)]
    pub intent: String,
    pub app: String,
    pub reversibility: Reversibility,
    pub trust: Trust,
    pub source: Source,
    #[serde(default)]
    pub created_from: Vec<String>,
    pub version: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_verified: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub os_build: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Run {
    pub kind: Kind,
    pub script: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Param {
    pub name: String,
    #[serde(rename = "type")]
    pub ty: String,
    #[serde(default)]
    pub example: String,
}

/// 机检 postcondition —— 一条 echo PASS/FAIL 的只读 shell(与 tools/eval 的 verify 同义)。
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Verify {
    #[serde(default)]
    pub cmd: String,
}

/// 负知识:别再试这个。
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Anti {
    pub tried: String,
    #[serde(default)]
    pub fails_with: String,
    #[serde(default)]
    pub note: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Recipe {
    pub meta: RecipeMeta,
    pub run: Run,
    #[serde(default)]
    pub params: Vec<Param>,
    #[serde(default)]
    pub verify: Verify,
    #[serde(default)]
    pub anti: Vec<Anti>,
}

impl Default for Verify {
    fn default() -> Self {
        Self { cmd: String::new() }
    }
}

impl Recipe {
    /// 是否可被自动重放验证(只读/可逆才行;irreversible 永远人工确认)。
    pub fn auto_verifiable(&self) -> bool {
        matches!(
            self.meta.reversibility,
            Reversibility::ReadOnly | Reversibility::Reversible
        ) && !self.verify.cmd.trim().is_empty()
    }
}

/// 测试夹具:构造一个 episode。供 `episodes`/`struggle` 模块的单测共用。
#[cfg(test)]
pub(crate) fn sample_episode(
    outcome: Outcome,
    errors: u32,
    slow: u32,
    with_winning: bool,
) -> Episode {
    Episode {
        episode_id: "ep_test".to_string(),
        schema: 1,
        session_path: "/tmp/x.jsonl".to_string(),
        originator: "wai-island".to_string(),
        created_at: String::new(),
        intent_raw: "把屏幕调暗".to_string(),
        intent_norm: "system-settings.brightness".to_string(),
        app: "System Settings".to_string(),
        is_system_app: true,
        steps: Vec::new(),
        struggle: Struggle {
            errors,
            slow_roundtrips: slow,
            fail_reasons: vec!["AppleScript语法".to_string()],
            duration_s: Some(12.0),
            recovered: matches!(outcome, Outcome::StruggleSuccess),
            n_calls: errors + 1,
        },
        winning: if with_winning {
            Some(Winning {
                tool: "exec_command".to_string(),
                family: Family::Fast,
                klass: "osascript".to_string(),
                app: "System Settings".to_string(),
                command: "osascript -e '...'".to_string(),
            })
        } else {
            None
        },
        failed_branches: Vec::new(),
        outcome,
    }
}
