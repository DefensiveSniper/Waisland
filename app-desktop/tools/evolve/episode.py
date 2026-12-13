"""episode.py — 把一个真实任务轮次(TurnTrace)蒸成一个轮级 episode:
带挣扎指标(errors / 慢路往返 / 失败原因)、胜出路径、失败分支(负知识)。

意图、失败与胜出路径严格来自同一个 task_started → task_complete 区间，杜绝把会话
第一句话与后续任务命令错配。
"""
from __future__ import annotations

import hashlib
import os
import re
import sys
from collections import Counter

# ── 复用 score.py(同一套 rollout 解析)───────────────────────────────────────
_EVAL = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "eval"))
if _EVAL not in sys.path:
    sys.path.insert(0, _EVAL)
import score  # noqa: E402  (../eval/score.py)

SCHEMA = 2

# 意图归一:从 prompt 抽一个粗关键词。够用即可,不追求完美聚类——
# 只为「同类意图」的频率统计和检索 key 服务。
_KEYWORDS = [
    ("brightness", re.compile(r"亮度|brightness|调暗|调亮|变暗|变亮|暗一点|亮一点")),
    ("appearance", re.compile(r"深色|浅色|暗色|亮色|dark mode|外观模式")),
    ("volume", re.compile(r"音量|声音|静音|volume|mute|大声|小声")),
    ("wifi", re.compile(r"wifi|无线|wi-fi|联网|网络")),
    ("bluetooth", re.compile(r"蓝牙|bluetooth")),
    ("event", re.compile(r"日程|日历|会议|开会|event|calendar")),
    ("note", re.compile(r"备忘|笔记|记一下|note")),
    ("reminder", re.compile(r"提醒|待办|todo|reminder")),
    ("play", re.compile(r"播放|放歌|放首|音乐|play|歌")),
    ("screenshot", re.compile(r"截图|screenshot|截屏|抓屏")),
    ("open-app", re.compile(r"打开|启动|open |launch")),
    ("search", re.compile(r"搜索|查一下|查询|search|find ")),
    ("battery", re.compile(r"电量|电池|battery")),
    ("focus", re.compile(r"专注|勿扰|focus|do not disturb")),
]


# 无具名 App 的哨兵。它不是「某个叫 frontmost 的 App」,而是「这条轨迹里没有任何
# App 操作」——蒸馏据此判定该轨迹不属于自己。
NO_APP = "(frontmost)"


def slug(s: str) -> str:
    """文件/键安全的 slug。中文会被压成 misc,故 app 名建议传英文 bundle 名。"""
    s = (s or "").strip().lower()
    s = re.sub(r"[^a-z0-9]+", "-", s).strip("-")
    return s or "misc"


def keyword(prompt: str) -> str:
    for name, rx in _KEYWORDS:
        if rx.search(prompt or ""):
            return name
    toks = re.findall(r"[a-zA-Z]{3,}", prompt or "")
    if toks:
        return toks[0].lower()
    h = hashlib.sha1((prompt or "").encode("utf-8")).hexdigest()[:6]
    return f"q{h}"


def command_of(c) -> str:
    """从一个 score.Call 还原可读命令摘要(脱敏前,会被截断)。"""
    a = c.args or {}
    if c.name == "exec":
        # 单元的命令取首个非只读嵌套调用;只有计划/查看类调用时为空,不参与胜出归因
        subs = [(sub, command_of(sub)) for sub in c.nested]
        subs = [(sub, cmd) for sub, cmd in subs if cmd]
        lead = next(((sub, cmd) for sub, cmd in subs if sub.klass not in _READ_KLASS),
                    subs[0] if subs else None)
        return lead[1] if lead else ""
    if c.name == "apply_patch":
        header = next((ln[4:] for ln in (a.get("input") or "").splitlines()
                       if ln.startswith("*** ") and " File: " in ln), "")
        return f"apply_patch {header}".strip()
    cmd = a.get("cmd") or a.get("command")
    if isinstance(cmd, list):
        cmd = " ".join(map(str, cmd))
    if not cmd and c.name == "computer":
        target = a.get("app") or a.get("text") or a.get("coordinate") or ""
        cmd = f"computer.{a.get('action','?')}({target})"
    return (cmd or "").strip()


def _iso(ts: float | None) -> str:
    if not ts:
        return ""
    from datetime import datetime, timezone
    return datetime.fromtimestamp(ts, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# 历史 headless 轨迹会把命令输出包进 "Chunk ID / Wall time / Process exited / token count" 噪声里。
# 负知识要的是真正的报错行,不是这些包裹。
_OUT_NOISE = ("Chunk ID", "Wall time", "Process exited", "Original token", "Output token", "Tokens")


def error_snippet(out: str) -> str:
    out = out or ""
    m = score.ERROR_MARKERS.search(out)
    if m:
        i = max(0, m.start() - 40)
        seg = out[i : m.end() + 90]
    else:
        lines = [ln.strip() for ln in out.splitlines() if ln.strip()]
        meaningful = [ln for ln in lines if not ln.startswith(_OUT_NOISE)]
        seg = (meaningful[-1] if meaningful else (lines[-1] if lines else ""))
    return re.sub(r"\s+", " ", seg).strip()[:140]


# 纯搜索/读取类——不算「促成目标的动作」,胜出归因时跳过。
_READ_KLASS = score.READ_KLASS


TURN_SCHEMA = 1


def turn_record(turn, prev_turn_id: str | None, episode_id: str | None, abandoned: bool) -> dict:
    """已定性的真实指令轮 → 回合层记录(含纯聊天轮),任务层据此串起同线程上下文。"""
    return {
        "turn_id": turn.turn_id,
        "schema": TURN_SCHEMA,
        "thread_id": turn.session_id,
        "session_path": turn.session_path,
        "index": turn.index,
        "prev_turn_id": prev_turn_id,
        "started_at": _iso(turn.start),
        "ended_at": _iso(turn.end),
        "completed": turn.completed,
        "abandoned": abandoned,
        "prompt": turn.prompt,
        "reply": turn.reply,
        "n_calls": len(turn.calls),
        "plan": turn.plan,
        "episode_id": episode_id,
    }


def episode_from_turn(turn, abandoned: bool = False) -> dict | None:
    """TurnTrace → 轮级 episode；无真实指令或无工具调用的轮次不进入学习。

    abandoned=True 收「会话已死仍未完成」的被打断轮——用户中途放弃/打断恰恰是强挣扎信号。
    这类 episode 只贡献负知识面(failed_branches/struggle 统计)、意图频次、实体与画像原料:
    outcome="abandoned" 且 winning=None,故永不被蒸馏(is_struggle_success 恒 False),
    routines.mine 亦显式排除(没「做完」谈不上连招)。"""
    calls = turn.calls
    wanted_completed = not abandoned
    if turn.completed != wanted_completed or not turn.prompt or not calls:
        return None

    # 焦点 App:出现最多的具名 App;都没有则 (frontmost)。Music 等噪声照常计入,
    # 由 analyze 层按 system-app / 挣扎度筛。
    app_counts = Counter(c.app for c in calls if c.app)
    app = app_counts.most_common(1)[0][0] if app_counts else NO_APP

    errors = sum(1 for c in calls if not c.ok)
    slow_rt = sum(1 for c in calls if c.family == "slow")
    fail_reasons = sorted({c.fail_reason for c in calls if not c.ok and c.fail_reason})

    # 「先失败后成功」:存在 i<j 使 calls[i] 失败、calls[j] 成功。
    success_after_fail = False
    seen_fail = False
    for c in calls:
        if not c.ok:
            seen_fail = True
        elif seen_fail:
            success_after_fail = True
    last_ok = calls[-1].ok
    recovered = success_after_fail and last_ok

    if errors >= 2 and recovered:
        outcome = "struggle_success"
    elif errors >= 2 and not last_ok:
        outcome = "struggle_fail"
    elif errors == 0:
        outcome = "clean_success"
    else:
        outcome = "minor"

    # 胜出步骤:最后一个「有意义」(非纯搜索/读取)的成功调用 —— 多步任务里它更接近
    # 真正促成目标的动作。退化:最后一个成功调用。
    winning = None
    for c in reversed(calls):
        if c.ok and command_of(c) and c.klass not in _READ_KLASS:
            winning = c
            break
    if winning is None:
        for c in reversed(calls):
            if c.ok and command_of(c):
                winning = c
                break
    if abandoned:
        # 放弃轮没有可信的「胜出路径」:最后一个成功调用只是中断前的状态,不能当做法学
        outcome = "abandoned"
        winning = None

    # 失败分支(负知识):按 (klass, 原因) 去重。
    fb: dict = {}
    for c in calls:
        if not c.ok:
            key = (c.klass or c.name, c.fail_reason or "")
            if key not in fb:
                fb[key] = c

    steps = [
        {
            "tool": c.name,
            "family": c.family,
            "klass": c.klass,
            "app": c.app,
            "ok": c.ok,
            "reason": c.fail_reason,
            "latency": round(c.latency, 2) if c.latency is not None else None,
            "cmd": command_of(c)[:200],
        }
        for c in calls[:60]
    ]

    return {
        "episode_id": f"ep_{turn.turn_id}",
        "schema": SCHEMA,
        "turn_id": turn.turn_id,
        "thread_id": turn.session_id,
        "session_path": turn.session_path,
        "originator": turn.originator,
        "created_at": _iso(turn.start),
        "intent_raw": turn.prompt,
        "intent_norm": f"{slug(app)}.{keyword(turn.prompt)}",
        "app": app,
        "is_system_app": app in score.SYSTEM_APPS,
        "steps": steps,
        "struggle": {
            "errors": errors,
            "slow_roundtrips": slow_rt,
            "fail_reasons": fail_reasons,
            "duration_s": round(turn.wall, 1) if turn.wall else None,
            "recovered": recovered,
            "n_calls": len(calls),
        },
        "winning": (
            {
                "tool": winning.name,
                "family": winning.family,
                "klass": winning.klass,
                "app": winning.app,
                "command": command_of(winning)[:240],
            }
            if winning
            else None
        ),
        "failed_branches": [
            {
                "klass": c.klass or c.name,
                "reason": c.fail_reason,
                "error": error_snippet(c.out),
            }
            for c in fb.values()
        ],
        "outcome": outcome,
    }
