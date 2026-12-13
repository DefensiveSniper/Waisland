#!/usr/bin/env python3
"""tasks.py — 任务层:同线程相邻回合按延续/纠正/指代/前轮失败合并成任务。

单轮 episode 看不到前文:「给本机装一下」丢了「rg 是什么」,被用户一句「不对」否掉的做法
仍记成功。任务层从回合层账本(turns.jsonl)、episodes 与内核事实确定性派生,零模型调用,
每轮整体重算(tasks.jsonl),随时可重建。

  python3 tasks.py --report   # 用本机账本重算并打印切分统计(不写文件)
"""
from __future__ import annotations

import argparse
import json
import os
import re
from collections import Counter
from datetime import datetime

import sensor

SCHEMA = 1
GAP_S = 3 * 3600          # 无指代标记的新句子隔这么久视为另起任务
QUICK_S = 10 * 60         # 紧跟上一轮的短句视为追问
QUICK_PROMPT = 20
SHORT_PROMPT = 12         # 纯聊天后的短指令视为同一任务
RETRY_PROMPT = 30         # 前轮失败后的短句视为重试
REPLY_CHARS = 200

REACTIONS = ("correction", "continuation", "followup", "anaphora")
_CORRECTION = re.compile(
    r"^\s*(不对|不是|不行|不能用|错了|有问题|还是(不|没|报错|失败)|没有?(用|反应|变化|生效|成功|效果)|"
    r"失败了|报错了|不要|别|重新|重来|再试|换(个|一个|成)|改(成|为)|应该(是|用)|我(说|要|指|问)的(是|不是)|"
    r"我是(说|指)|你(理解|搞|弄|看)错|停(停|下|一下)|等(等|一下)|no\b|nope|wrong|still\b|"
    r"doesn'?t work|not work)", re.I)
_CONTINUATION = re.compile(
    r"^\s*(继续|接着|然后|再(来|帮|把|给|做|加)|还有|另外|顺便|好的|好$|可以|行$|嗯|对(了|的|$)|是的|没错|"
    r"ok\b|okay|yes\b|go\b|执行|开始吧|确认|同意|就这样|按(这个|你说的)|照做|来吧|做吧|彳亍)", re.I)
# 追问上一轮的结果或做法:原因、状态、确认
_FOLLOWUP = re.compile(
    r"^\s*(为什么|为啥|既然|怎么(回事|了|没|不|会|样)|是不是|有没有|能不能|你(是|怎么|为什么|为啥|不是|刚|说|"
    r"能|看|现在|在)|那(现在|么|就|你|还)|所以|也就是|现在(呢|是|怎么|还)|结果呢|然后呢|效果呢)|呢[？?]*\s*$")
_ANAPHORA = re.compile(r"^\s*(这(个|些|里|样|次|是|边|份|张|条)?|那(个|些|里|样|次)?|刚才|刚刚|上面|上一|"
                       r"之前|前面|它|它们|上次|同样|一样的?|也)")

FAILED_OUTCOMES = ("struggle_fail", "abandoned")


def classify_reaction(prompt: str) -> str:
    """用户这句话相对上一轮的反应:纠正 / 延续 / 指代 / 新请求。"""
    text = (prompt or "").strip()
    if _CORRECTION.match(text):
        return "correction"
    if _CONTINUATION.match(text):
        return "continuation"
    if _FOLLOWUP.search(text):
        return "followup"
    if _ANAPHORA.match(text):
        return "anaphora"
    return "new"


def _ts(value: str) -> float | None:
    try:
        return datetime.fromisoformat((value or "").replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def _load_jsonl(path: str) -> list[dict]:
    rows: list[dict] = []
    if not os.path.exists(path):
        return rows
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            try:
                rows.append(json.loads(line))
            except ValueError:
                continue
    return rows


def _turn_outcome(turn: dict, episode: dict | None) -> str:
    if turn.get("n_calls", 0) == 0:
        return "abandoned" if turn.get("abandoned") else "chat"
    if episode:
        return episode.get("outcome") or "minor"
    return "abandoned" if turn.get("abandoned") else "incomplete"


def _join(prev: dict | None, turn: dict, prev_outcome: str) -> tuple[bool, str, bool]:
    """当前回合是否并入上一回合所在任务:(合并, 理由, 边界存疑)。"""
    if prev is None:
        return False, "thread_start", False
    reaction = turn["reaction"]
    start = _ts(turn.get("started_at"))
    end = _ts(prev.get("ended_at")) or _ts(prev.get("started_at"))
    gap = (start - end) if start is not None and end is not None else 0.0
    if reaction in REACTIONS:
        # 带标记的句子隔再久也在接上一轮(回来说「继续」「不对」);隔得久的留给后续语义判定
        return True, reaction, gap > GAP_S
    if gap > GAP_S:
        return False, "gap", False
    length = len((turn.get("prompt") or "").strip())
    if prev_outcome == "chat" and length <= SHORT_PROMPT:
        return True, "short_after_chat", False
    if prev_outcome in FAILED_OUTCOMES + ("incomplete",) and length <= RETRY_PROMPT:
        return True, "retry_after_fail", False
    if gap <= QUICK_S and length <= QUICK_PROMPT:
        return True, "quick_short", False
    return False, "new_request", gap <= QUICK_S


def _kernel_summary(turn_ids: list[str], facts: dict) -> dict:
    """任务内各轮内核事实的汇总:插话、逐次调用结果、沙箱、token。"""
    out = {"steer_count": 0, "tool_calls": 0, "tool_failures": 0, "nonzero_exits": 0,
           "sandbox_events": 0, "tokens": 0}
    for turn_id in turn_ids:
        bucket = facts.get(turn_id) or {}
        out["steer_count"] += int((bucket.get("turn_summary") or {}).get("steer_count") or 0)
        for call in bucket.get("tool_call") or []:
            out["tool_calls"] += 1
            if call.get("status") not in (None, "completed"):
                out["tool_failures"] += 1
            if call.get("exit_code") not in (None, 0):
                out["nonzero_exits"] += 1
        out["sandbox_events"] += len(bucket.get("tool_sandbox") or [])
        out["tokens"] += int((bucket.get("turn_token_usage") or {}).get("total") or 0)
    return out


def _outcome(entries: list[dict], evidence: list[str]) -> str:
    actions = [e for e in entries if e["kind"] == "action"]
    if not actions:
        return "chat"
    last = actions[-1]["outcome"]
    if last in ("abandoned", "incomplete"):
        return "abandoned"
    if last == "struggle_fail":
        return "failed"
    if any(e["reaction"] == "correction" for e in entries[entries.index(actions[-1]) + 1:]):
        evidence.append("correction_after_last_action")
        return "rejected"
    first_action = entries.index(actions[0])
    corrected = any(e["reaction"] == "correction" for e in entries[first_action + 1:])
    earlier_fail = any(e["outcome"] in FAILED_OUTCOMES for e in actions[:-1])
    if corrected:
        evidence.append("user_correction")
    if earlier_fail:
        evidence.append("earlier_turn_failed")
    return "success_after_correction" if corrected or earlier_fail else "success"


def _task_record(thread_turns: list[dict], episodes: dict, facts: dict, turn_feedback: dict,
                 suspects: set, approvals: dict) -> dict:
    entries: list[dict] = []
    rejected: list[dict] = []
    failed: list[dict] = []
    evidence: list[str] = []
    for position, turn in enumerate(thread_turns):
        episode = episodes.get(turn["turn_id"])
        entry = {
            "turn_id": turn["turn_id"],
            "index": turn.get("index"),
            "kind": "action" if turn.get("n_calls", 0) else "chat",
            "prompt": turn.get("prompt", ""),
            "reaction": turn["reaction"] if position else "first",
            "join": turn["join"],
            "outcome": turn["outcome"],
            "n_calls": turn.get("n_calls", 0),
            "errors": ((episode or {}).get("struggle") or {}).get("errors", 0),
            "winning": ((episode or {}).get("winning") or {}).get("command"),
            "plan": turn.get("plan") or [],
        }
        if entry["kind"] == "chat":
            entry["reply"] = (turn.get("reply") or "")[:REPLY_CHARS]
        entries.append(entry)
        for branch in (episode or {}).get("failed_branches") or []:
            failed.append({"turn_id": turn["turn_id"], **branch})
        thumb = turn_feedback.get(turn["turn_id"])
        if thumb:
            evidence.append(f"thumb_{'up' if thumb > 0 else 'down'}@{turn['turn_id']}")
        elif episode and episode.get("episode_id") in suspects:
            evidence.append(f"thumb_down@{turn['turn_id']}")
        for decision in approvals.get(turn["turn_id"], []):
            evidence.append(f"approval_{decision}@{turn['turn_id']}")
    for current, following in zip(entries, entries[1:]):
        if following["reaction"] == "correction" and current["kind"] == "action":
            rejected.append({"turn_id": current["turn_id"], "command": current["winning"],
                             "correction": following["prompt"]})

    first_action = next((e for e in entries if e["kind"] == "action"), None)
    goal = first_action or entries[0]
    context = [e["prompt"] for e in entries[:entries.index(goal)]]
    turn_ids = [e["turn_id"] for e in entries]
    kernel = _kernel_summary(turn_ids, facts)
    if kernel["steer_count"]:
        evidence.append(f"steer:{kernel['steer_count']}")
    outcome = _outcome(entries, evidence)
    last_action = next((e for e in reversed(entries) if e["kind"] == "action"), None)
    head, tail = thread_turns[0], thread_turns[-1]
    return {
        "task_id": f"task_{head['turn_id']}",
        "schema": SCHEMA,
        "thread_id": head.get("thread_id"),
        "session_path": head.get("session_path"),
        "started_at": head.get("started_at"),
        "ended_at": tail.get("ended_at") or tail.get("started_at"),
        "turn_ids": turn_ids,
        "episode_ids": [episodes[t]["episode_id"] for t in turn_ids if t in episodes],
        "goal_raw": goal["prompt"],
        "context": context,
        "corrections": [e["prompt"] for e in entries[1:] if e["reaction"] == "correction"],
        "turns": entries,
        "final": last_action["winning"] if last_action and outcome.startswith("success") else None,
        "rejected_paths": rejected,
        "failed_branches": failed,
        "outcome": outcome,
        "evidence": evidence,
        "boundary_uncertain": head.get("uncertain", False),
        "kernel": kernel,
    }


def derive(turn_rows: list[dict], episodes: list[dict], state: dict,
           approvals: list[dict] | None = None) -> list[dict]:
    """回合层账本 + episodes + 内核事实 → 任务列表(按开始时间)。"""
    by_turn_episode = {ep["turn_id"]: ep for ep in episodes if ep.get("turn_id")}
    facts = state.get("kernel_facts") or {}
    turn_feedback = state.get("turn_feedback") or {}
    suspects = set(state.get("suspect_episodes") or [])
    approvals_by_turn: dict[str, list[str]] = {}
    for row in approvals or []:
        if row.get("turn_id") and row.get("decision"):
            approvals_by_turn.setdefault(row["turn_id"], []).append(row["decision"])

    disabled_ids, disabled_paths = sensor.disabled_memory_threads()
    threads: dict[str, list[dict]] = {}
    seen: set[str] = set()
    for row in turn_rows:
        tid = row.get("thread_id") or ""
        spath = row.get("session_path") or ""
        if (tid and tid in disabled_ids) or sensor.is_path_disabled(spath, disabled_paths):
            continue
        if row.get("turn_id") and row["turn_id"] not in seen and row.get("prompt"):
            seen.add(row["turn_id"])
            threads.setdefault(tid or spath, []).append(dict(row))

    tasks: list[dict] = []
    for rows in threads.values():
        rows.sort(key=lambda r: (r.get("started_at") or "", r.get("index") or 0))
        current: list[dict] = []
        prev = None
        prev_outcome = ""
        for row in rows:
            row["reaction"] = classify_reaction(row.get("prompt", ""))
            row["outcome"] = _turn_outcome(row, by_turn_episode.get(row["turn_id"]))
            merge, reason, uncertain = _join(prev, row, prev_outcome)
            row["join"] = reason
            if not merge and current:
                tasks.append(_task_record(current, by_turn_episode, facts, turn_feedback,
                                          suspects, approvals_by_turn))
                current = []
            if not current:
                row["uncertain"] = uncertain
            current.append(row)
            prev, prev_outcome = row, row["outcome"]
        if current:
            tasks.append(_task_record(current, by_turn_episode, facts, turn_feedback,
                                      suspects, approvals_by_turn))
    tasks.sort(key=lambda t: (t.get("started_at") or "", t["task_id"]))
    return tasks


def build(root: str, state: dict, episodes: list[dict]) -> dict:
    """重算 root 下的 tasks.jsonl(临时文件原子换入),返回统计。"""
    turn_rows = _load_jsonl(os.path.join(root, "turns.jsonl"))
    approvals = _load_jsonl(os.path.join(root, "approvals.jsonl"))
    tasks = derive(turn_rows, episodes, state, approvals)
    path = os.path.join(root, "tasks.jsonl")
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        for task in tasks:
            handle.write(json.dumps(task, ensure_ascii=False) + "\n")
    os.replace(tmp, path)
    return summarize(tasks)


def summarize(tasks: list[dict]) -> dict:
    """切分与结局统计,供 pipeline 日志与离线度量共用。"""
    outcomes = Counter(t["outcome"] for t in tasks)
    joins = Counter(e["join"] for t in tasks for e in t["turns"][1:])
    return {
        "tasks": len(tasks),
        "multi_turn": sum(1 for t in tasks if len(t["turn_ids"]) > 1),
        "with_context": sum(1 for t in tasks if t["context"]),
        "uncertain": sum(1 for t in tasks if t["boundary_uncertain"]),
        "outcomes": dict(outcomes),
        "joins": dict(joins),
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="任务层派生与离线度量")
    parser.add_argument("--report", action="store_true", help="重算并打印统计,不写文件")
    parser.add_argument("--root", default=os.path.expanduser(os.environ.get("WAI_EVOLVE_ROOT", "~/.wai/evolve")))
    args = parser.parse_args()
    state_path = os.path.join(args.root, "state.json")
    state = json.load(open(state_path, encoding="utf-8")) if os.path.exists(state_path) else {}
    episodes = _load_jsonl(os.path.join(args.root, "episodes.jsonl"))
    if args.report:
        tasks = derive(_load_jsonl(os.path.join(args.root, "turns.jsonl")), episodes, state,
                       _load_jsonl(os.path.join(args.root, "approvals.jsonl")))
        print(json.dumps(summarize(tasks), ensure_ascii=False, indent=2))
        return
    print(json.dumps(build(args.root, state, episodes), ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
