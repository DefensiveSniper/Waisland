"""struggle.py — 触发判定:哪些 episode 值得蒸馏成技能。

主信号:挣扎→成功(≥2 次失败后恢复)。
价值打分:value = 频率 × 挣扎度(errors + 0.5·慢路往返 + 失败原因种类数)。
反向:trivial(无失败)、无胜出路径、纯失败的不进蒸馏。
"""
from __future__ import annotations


def is_struggle_success(ep: dict) -> bool:
    return ep.get("outcome") == "struggle_success" and ep.get("winning") is not None


def struggle_magnitude(ep: dict) -> float:
    """挣扎度。优先用内核第一手事实,拿不到才回退到从 rollout 反推的那套。

    `steer_count` 是用户中途插话的次数——**用户不满意的直接证据**,比从散文里数
    错误、猜慢路往返可靠得多。事实流由 pipeline 的 ingest_kernel_facts 挂上来。
    """
    st = ep.get("struggle", {})
    base = (
        st.get("errors", 0)
        + 0.5 * st.get("slow_roundtrips", 0)
        + len(st.get("fail_reasons", []))
    )
    facts = ep.get("kernel_facts") or {}
    summary = facts.get("turn_summary") or {}
    steer = summary.get("steer_count")
    if steer:
        # 一次打断 ≈ 一次失败:它意味着模型走的路用户当场否了。
        base += float(steer)
    return base


def value_score(ep: dict, frequency: int = 1) -> float:
    """频率 × 挣扎度。frequency 由 analyze 层按 intent_norm 统计后传入。"""
    return frequency * struggle_magnitude(ep)
