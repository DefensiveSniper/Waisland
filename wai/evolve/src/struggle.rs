//! 触发判定:哪些 episode 值得蒸馏成 recipe。纯函数,与 `tools/evolve/struggle.py` 同义。
//!
//! 主信号:挣扎→成功(≥2 次失败后恢复且有胜出路径)。
//! 价值打分:`value = 频率 × 挣扎度`,挣扎度 = errors + 0.5·慢路往返 + 失败原因种类数。

use crate::model::Episode;
use crate::model::Outcome;

/// 是否为「可蒸馏」的挣扎→成功 episode。
pub fn is_struggle_success(ep: &Episode) -> bool {
    ep.outcome == Outcome::StruggleSuccess && ep.winning.is_some()
}

/// 挣扎度(与频率无关的纯结构信号)。
pub fn struggle_magnitude(ep: &Episode) -> f64 {
    let s = &ep.struggle;
    f64::from(s.errors) + 0.5 * f64::from(s.slow_roundtrips) + s.fail_reasons.len() as f64
}

/// 价值 = 频率 × 挣扎度。`frequency` 由上层按 `intent_norm` 统计后传入。
pub fn value_score(ep: &Episode, frequency: u32) -> f64 {
    f64::from(frequency) * struggle_magnitude(ep)
}

/// 是否进蒸馏:必须是挣扎→成功,且价值过阈值。
pub fn should_distill(ep: &Episode, frequency: u32, threshold: f64) -> bool {
    is_struggle_success(ep) && value_score(ep, frequency) >= threshold
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::sample_episode;

    #[test]
    fn struggle_success_with_winning_is_distillable() {
        let ep = sample_episode(Outcome::StruggleSuccess, 3, 2, true);
        assert!(is_struggle_success(&ep));
        // 3 errors + 0.5*2 slow + 1 reason = 5.0
        assert!((struggle_magnitude(&ep) - 5.0).abs() < 1e-9);
    }

    #[test]
    fn frequency_amplifies_value_and_gates_threshold() {
        let ep = sample_episode(Outcome::StruggleSuccess, 2, 0, true); // magnitude = 3.0
        assert!((value_score(&ep, 1) - 3.0).abs() < 1e-9);
        assert!((value_score(&ep, 4) - 12.0).abs() < 1e-9);
        assert!(should_distill(&ep, 1, 2.0));
        assert!(!should_distill(&ep, 1, 5.0));
        assert!(should_distill(&ep, 4, 5.0));
    }
}
