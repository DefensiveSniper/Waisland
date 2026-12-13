"""routines.py — 组合学习(设计 Phase 4「routine/宏」)的确定性起步。

私人助手的价值大半在组合:「看完日历就静音」这类**反复同现的意图序列**。
本模块对时间排序的 episodes 挖 bigram:两个意图在 GAP_MIN 分钟内先后出现、
且该顺序对出现 ≥MIN_N 次 → 一条 routine 候选,渲染进 cookbook(「常见连招」,
提示模型主动顺手做下一步/或一并确认),并在面板可见可删。

不自动执行——routine 在 Phase 1 形态是**提示知识**,不是自动化触发器
(自动触发涉及 earned autonomy 的更高门槛,后续阶段)。
"""
from __future__ import annotations

import json
import os
from collections import Counter

EVOLVE = os.path.expanduser(os.environ.get("WAI_EVOLVE_ROOT", "~/.wai/evolve"))
ROUTINES = os.path.join(EVOLVE, "routines.jsonl")

# 闸门(2026-06-27 按真实 130 条 episodes 实测标定):
# 原 15 分钟窗对个人稀疏使用太紧——129 个相邻里只有 23 个 survive,且全唯一,连招恒为空。
# 放宽到 45 分钟即浮出真实的同会话习惯(开 Edge→放音乐、提醒→提醒);而 45/60/90/120
# 产出稳定都是这 2 条 → MIN_N=2 把噪声闸死,放宽 gap 不会涌进垃圾,故落点 45。
# MIN_N 保持 2:降到 1 会让每个随机相邻都变「连招」(实测 23 条噪声),不可取。
GAP_MIN = 45
MIN_N = 2


def _ts(ep: dict) -> float:
    from datetime import datetime
    s = ep.get("created_at", "")
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except Exception:
        return 0.0


def mine(episodes: list[dict]) -> list[dict]:
    """时间排序的 episodes → bigram routine 候选。纯函数。
    abandoned(被打断)轮排除:没「做完 A」就谈不上「做完 A 接着 B」的连招语义。"""
    eps = sorted((e for e in episodes if _ts(e) > 0 and e.get("outcome") != "abandoned"), key=_ts)
    pairs: Counter = Counter()
    for a, b in zip(eps, eps[1:]):
        if a["intent_norm"] == b["intent_norm"]:
            continue   # 同意图重试不是连招
        if _ts(b) - _ts(a) <= GAP_MIN * 60:
            pairs[(a["intent_norm"], b["intent_norm"])] += 1
    out = []
    for (a, b), n in pairs.most_common():
        if n < MIN_N:
            break
        out.append({"a": a, "b": b, "n": n})
    return out


def write(routines: list[dict]) -> None:
    os.makedirs(EVOLVE, exist_ok=True)
    tmp = ROUTINES + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        for r in routines:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    os.replace(tmp, ROUTINES)


def load() -> list[dict]:
    out = []
    if os.path.exists(ROUTINES):
        for line in open(ROUTINES, encoding="utf-8"):
            line = line.strip()
            if line:
                try:
                    out.append(json.loads(line))
                except Exception:
                    continue
    return out
