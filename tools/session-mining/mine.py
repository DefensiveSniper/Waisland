#!/usr/bin/env python3
"""
mine.py — session 挖掘：把三个常开证据源蒸馏成「agent 可优化点」周期报告。

三个源（只读，不改任何一处）：
  1) ~/.wai/sessions/**/rollout-*.jsonl   会话全量（消息/思考/工具调用/token/中断/压缩）
  2) ~/.wai/logs_2.sqlite                 内核 tracing（按 thread_id=会话id 归因 ERROR/WARN）
  3) ~/.wai/computer-events/<sid>/        CU 动作事件流（冗余/失败）

与 app-desktop/tools/eval/score.py 的分工：score.py 回答「调度走没走对路」（快路 vs 慢路、按 App）；
本工具回答「agent 运行健康不健康」（重试风暴、中断摩擦、工具失败、token/上下文压力、CU 冗余）。
response_item 解析复用 score.py 共享层（同一套账，改动只改 score.py）。

用法：
  ./mine.py                        # 近 14 天，终端报告
  ./mine.py --days 30
  ./mine.py --since 2026-07-01
  ./mine.py --real-only            # 只看刘海真实会话（originator=wai-island）
  ./mine.py --md docs/session-mining/2026-07-29.md
  ./mine.py --top 15               # 最该钻取的 N 个会话

依赖：仅标准库 + ../../app-desktop/tools/eval/score.py。
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import sqlite3
import statistics
import sys
import time
from collections import Counter, defaultdict
from dataclasses import dataclass, field
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
_EVAL = os.path.abspath(os.path.join(HERE, "..", "..", "app-desktop", "tools", "eval"))
if _EVAL not in sys.path:
    sys.path.insert(0, _EVAL)

import score  # noqa: E402


# ── 数据模型 ──────────────────────────────────────────────────────────────────
@dataclass
class TurnMine:
    turn_id: str
    start: float | None = None
    end: float | None = None
    status: str = "dangling"          # completed | aborted | dangling
    abort_reason: str = ""
    duration_ms: int | None = None
    prompt: str = ""
    model: str = ""
    effort: str = ""
    calls: list = field(default_factory=list)      # list[score.Call]
    reqs: int = 0                                   # token_count 事件数 ≈ API 请求数
    out_tokens: int = 0
    in_tokens: int = 0
    cached_tokens: int = 0
    max_request_tokens: int = 0    # 单次请求 input+output 峰值 ≈ 该轮触及的最大上下文
    context_window: int = 0
    retry_runs: list = field(default_factory=list)  # 连续同用量 token_count 的 run 长度(≥3 才算风暴)
    empty_complete: bool = False                    # task_complete 且 last_agent_message 为空(重试打死的指纹)
    compactions: int = 0

    @property
    def storms(self) -> list:
        # ≥3 才算风暴：正常收尾后可能补发一条同用量 tail(岛端已知行为)，
        # run=2 无法与之区分，宁可漏报不误报。
        return [r for r in self.retry_runs if r >= 3]

    @property
    def context_pressure(self) -> float | None:
        # 注意不能用 total_token_usage(会话累计,天然超窗);last_token_usage 的
        # input+output 才是该次请求的真实上下文占用。
        if self.context_window and self.max_request_tokens:
            return self.max_request_tokens / self.context_window
        return None


@dataclass
class SessionMine:
    sid: str = ""
    path: str = ""
    originator: str = ""
    start: float | None = None
    turns: list = field(default_factory=list)      # list[TurnMine]
    # 交叉源(报告阶段填充)
    log_errors: int = 0
    log_warns: int = 0
    top_error: str = ""
    cu_actions: int = 0
    cu_fails: int = 0
    cu_redundant_reads: int = 0                     # 连续 state.read ≥3 的 run 数(反复读屏不动手)
    cu_apps: Counter = field(default_factory=Counter)

    @property
    def is_real(self) -> bool:
        return self.originator == "wai-island"

    # 综合病灶分：给「最该钻取」排序用。权重只求把明显异常顶上来，不追求精确。
    @property
    def badness(self) -> int:
        storms = sum(len(t.storms) for t in self.turns)
        empty = sum(1 for t in self.turns if t.empty_complete)
        aborted = sum(1 for t in self.turns if t.status == "aborted")
        call_fails = sum(1 for t in self.turns for c in t.calls if not c.ok)
        return 3 * storms + 3 * empty + 2 * aborted + 2 * call_fails \
            + self.cu_redundant_reads + self.cu_fails + self.log_errors


# ── 源 1：rollout 解析（单遍）─────────────────────────────────────────────────
def load_session(path: str) -> SessionMine | None:
    s = SessionMine(path=path)
    contexts: dict[str, dict] = {}                 # turn_id → turn_context payload
    pending: dict[str, object] = {}
    cur: TurnMine | None = None
    last_usage_key: str | None = None
    run_len = 0

    def flush_run():
        nonlocal run_len, last_usage_key
        if cur is not None and run_len >= 2:
            cur.retry_runs.append(run_len)
        run_len, last_usage_key = 0, None

    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            lines = fh.readlines()
    except OSError:
        return None

    for line in lines:
        try:
            o = json.loads(line)
        except Exception:
            continue
        typ = o.get("type")
        p = o.get("payload", {})
        if not isinstance(p, dict):
            continue
        ts = score.parse_ts(o.get("timestamp"))
        if ts is not None and s.start is None:
            s.start = ts

        if typ == "session_meta":
            s.sid = p.get("id", "")
            s.originator = p.get("originator", "")
            continue
        if typ == "turn_context":
            tid = p.get("turn_id", "")
            if tid:
                contexts[tid] = p
            continue

        pt = p.get("type")
        if typ == "event_msg" and pt == "task_started":
            flush_run()
            cur = TurnMine(turn_id=p.get("turn_id", ""), start=ts)
            s.turns.append(cur)
            pending = {}
            continue

        if typ == "event_msg" and pt == "token_count":
            info = p.get("info") or {}
            last = info.get("last_token_usage") or {}
            if cur is not None:
                cur.reqs += 1
                cur.out_tokens += last.get("output_tokens") or 0
                cur.in_tokens += last.get("input_tokens") or 0
                cur.cached_tokens += last.get("cached_input_tokens") or 0
                cur.max_request_tokens = max(
                    cur.max_request_tokens,
                    (last.get("input_tokens") or 0) + (last.get("output_tokens") or 0))
                cur.context_window = info.get("model_context_window") or cur.context_window
                # 重试指纹：连续多条 token_count 的 last_token_usage 完全相同，
                # 且中间没有任何 response_item(x666 排障实证的特征)。
                key = json.dumps(last, sort_keys=True)
                if key == last_usage_key:
                    run_len += 1
                else:
                    flush_run()
                    last_usage_key, run_len = key, 1
            continue

        if cur is None:
            continue

        if typ == "response_item":
            flush_run()
            it = p.get("type")
            user_text = score.user_text_from_item(p)
            if user_text and not cur.prompt:
                cur.prompt = user_text
            elif it == "function_call":
                cur.calls.append(score.call_from_item(p, ts, pending))
            elif it == "function_call_output":
                score.settle_call_output(p, ts, pending)
            elif it in ("compaction", "context_compaction"):
                cur.compactions += 1
            continue

        if typ == "event_msg" and pt == "context_compacted":
            cur.compactions += 1
            continue

        if typ == "event_msg" and pt == "task_complete" and p.get("turn_id") == cur.turn_id:
            flush_run()
            cur.end = ts
            cur.status = "completed"
            cur.duration_ms = p.get("duration_ms")
            msg = p.get("last_agent_message")
            cur.empty_complete = not (isinstance(msg, str) and msg.strip())
            cur = None
            pending = {}
            continue

        if typ == "event_msg" and pt == "turn_aborted" and p.get("turn_id") == cur.turn_id:
            flush_run()
            cur.end = ts
            cur.status = "aborted"
            cur.abort_reason = p.get("reason", "")
            cur.duration_ms = p.get("duration_ms")
            cur = None
            pending = {}

    flush_run()
    for t in s.turns:
        ctx = contexts.get(t.turn_id) or {}
        t.model = ctx.get("model", "")
        t.effort = ctx.get("effort", "")
    if not s.turns:
        return None
    return s


def collect_sessions(sessions_root: str, since_ts: float, real_only: bool) -> list[SessionMine]:
    base = os.path.expanduser(sessions_root)
    out = []
    for p in sorted(glob.glob(os.path.join(base, "**", "rollout-*.jsonl"), recursive=True)):
        # 先用文件名日期粗筛(rollout-YYYY-MM-DDT..)，省掉窗口外文件的全量解析。
        name = os.path.basename(p)
        d = score.parse_ts(name[8:18] + "T00:00:00Z") if name.startswith("rollout-") else None
        if d is not None and d < since_ts - 86400:
            continue
        s = load_session(p)
        if s is None or (s.start or 0) < since_ts:
            continue
        if real_only and not s.is_real:
            continue
        out.append(s)
    return out


# ── 源 2：logs_2.sqlite 交叉 ─────────────────────────────────────────────────
def join_logs(db_path: str, sessions: list[SessionMine], since_ts: float):
    """按 thread_id(=会话id)归因 ERROR/WARN；返回窗口内全局 top ERROR target。"""
    db = os.path.expanduser(db_path)
    if not os.path.exists(db):
        return []
    by_sid = {s.sid: s for s in sessions if s.sid}
    try:
        # 只读打开：挖掘工具绝不能写生产库。
        conn = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
        cur = conn.execute(
            "select thread_id, level, count(*) from logs "
            "where thread_id is not null and level in ('ERROR','WARN') "
            "group by thread_id, level")
        for tid, level, n in cur.fetchall():
            s = by_sid.get(tid)
            if s is None:
                continue
            if level == "ERROR":
                s.log_errors += n
            else:
                s.log_warns += n
        for s in sessions:
            if s.log_errors and s.sid:
                row = conn.execute(
                    "select target, count(*) c from logs where thread_id=? and level='ERROR' "
                    "group by target order by c desc limit 1", (s.sid,)).fetchone()
                s.top_error = row[0] if row else ""
        top = conn.execute(
            "select target, count(*) c from logs where level='ERROR' and ts>=? "
            "group by target order by c desc limit 8", (int(since_ts),)).fetchall()
        conn.close()
        return top
    except sqlite3.Error:
        return []


# ── 源 3：computer-events 交叉 ───────────────────────────────────────────────
def join_cu(cu_root: str, sessions: list[SessionMine]):
    root = os.path.expanduser(cu_root)
    for s in sessions:
        f = os.path.join(root, s.sid, "events.jsonl")
        if not s.sid or not os.path.exists(f):
            continue
        read_run = 0
        try:
            with open(f, encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    try:
                        e = json.loads(line)
                    except Exception:
                        continue
                    s.cu_actions += 1
                    if e.get("ok") is False:
                        s.cu_fails += 1
                    if e.get("app"):
                        s.cu_apps[e["app"]] += 1
                    # 冗余定义：连续 ≥3 次 state.read 中间不夹任何动作 = 反复读屏找不到下手点。
                    if e.get("type") == "state.read":
                        read_run += 1
                        if read_run == 3:
                            s.cu_redundant_reads += 1
                    else:
                        read_run = 0
        except OSError:
            continue


# ── 报告 ──────────────────────────────────────────────────────────────────────
def med(xs):
    xs = [x for x in xs if x is not None]
    return statistics.median(xs) if xs else None


def fdate(ts):
    return f"{datetime.fromtimestamp(ts, timezone.utc):%m-%d}" if ts else "—"


def build_report(sessions: list[SessionMine], top_errors, args) -> str:
    out: list[str] = []
    w = out.append
    turns = [t for s in sessions for t in s.turns]
    if not turns:
        return "（窗口内没有会话。）"
    real = [s for s in sessions for _ in [0] if s.is_real]
    done = [t for t in turns if t.status == "completed"]
    aborted = [t for t in turns if t.status == "aborted"]
    dangling = [t for t in turns if t.status == "dangling"]
    calls = [c for t in turns for c in t.calls]
    fails = [c for c in calls if not c.ok]
    storms = [(s, t, r) for s in sessions for t in s.turns for r in t.storms]
    empty = [(s, t) for s in sessions for t in s.turns if t.empty_complete]

    w(f"# Session 挖掘报告 · {datetime.now(timezone.utc):%Y-%m-%d}\n")
    w(f"> 窗口：近 {args.days} 天" + (f"（--since {args.since}）" if args.since else "") +
      f" · 源：rollout + logs_2.sqlite + computer-events" +
      ("（仅真实会话）" if args.real_only else ""))
    w("")
    w("## 总览")
    w(f"- 会话 **{len(sessions)}**（刘海真实 {len(real)} · 其它 {len(sessions)-len(real)}）  轮次 **{len(turns)}**"
      f"（完成 {len(done)} · 用户中断 {len(aborted)} · 悬挂 {len(dangling)}）")
    w(f"- 工具调用 **{len(calls)}**，失败 **{len(fails)}（{score.pct(len(fails), len(calls))}）**")
    w(f"- API 请求 **{sum(t.reqs for t in turns)}**，输出 token **{sum(t.out_tokens for t in turns):,}**"
      f"，输入缓存命中 **{score.pct(sum(t.cached_tokens for t in turns), sum(t.in_tokens for t in turns))}**")
    w(f"- ⚡ 重试风暴 **{len(storms)}** 处 · 空手 task_complete **{len(empty)}** 轮"
      f" · 上下文压缩 **{sum(t.compactions for t in turns)}** 次")
    w("")

    # 按模型：这台机器经常换模型/网关，病灶通常是模型/网关维度的。
    w("## 按模型")
    w("| 模型 | 轮次 | 完成率 | 请求/轮(中位) | 输出tok/轮(中位) | 调用失败率 | 风暴 | 空手完成 |")
    w("|---|--:|--:|--:|--:|--:|--:|--:|")
    by_model = defaultdict(list)
    for t in turns:
        by_model[t.model or "(未知)"].append(t)
    for m, ts_ in sorted(by_model.items(), key=lambda kv: -len(kv[1])):
        cs = [c for t in ts_ for c in t.calls]
        cf = sum(1 for c in cs if not c.ok)
        st = sum(len(t.storms) for t in ts_)
        ec = sum(1 for t in ts_ if t.empty_complete)
        comp = sum(1 for t in ts_ if t.status == "completed")
        w(f"| {m} | {len(ts_)} | {score.pct(comp, len(ts_))} | {med([t.reqs for t in ts_ if t.reqs]) or '—'} | "
          f"{int(med([t.out_tokens for t in ts_ if t.reqs]) or 0):,} | {score.pct(cf, len(cs))} | {st} | {ec} |")
    w("")

    if storms or empty:
        w("## ⚡ 重试风暴 / 空手完成（网关-模型线不健康的直接证据）")
        w("| 日期 | 模型 | 连发 | 空手 | 任务 | 会话 |")
        w("|---|---|--:|:--:|---|---|")
        rows = {}
        for s, t, r in storms:
            row = rows.setdefault((s.sid, t.turn_id), [s, t, 0])
            row[2] = max(row[2], r)
        for s, t in empty:
            rows.setdefault((s.sid, t.turn_id), [s, t, 0])
        for s, t, r in sorted(rows.values(), key=lambda x: -x[2]):
            prompt = (t.prompt or "—").replace("\n", " ")[:36]
            w(f"| {fdate(t.start)} | {t.model or '?'} | {r if r else '—'} | {'✓' if t.empty_complete else ''} | {prompt} | {s.sid[-8:]} |")
        w("")

    w("## 工具健康（按工具/动作）")
    w("| 工具 | 调用 | 失败率 | 中位延迟 | 主要失败原因 |")
    w("|---|--:|--:|--:|---|")
    by_tool = defaultdict(list)
    for c in calls:
        name = f"computer/{c.klass}" if c.name == "computer" and c.klass else c.name
        by_tool[name].append(c)
    for name, cs in sorted(by_tool.items(), key=lambda kv: -len(kv[1]))[:14]:
        bad = [c for c in cs if not c.ok]
        reason = Counter(c.fail_reason for c in bad if c.fail_reason).most_common(1)
        w(f"| {name} | {len(cs)} | {score.pct(len(bad), len(cs))} | {score.fmt_s(med([c.latency for c in cs]))} | "
          f"{reason[0][0] if reason else '—'} |")
    w("")

    if aborted:
        w("## ✋ 用户中断摩擦（多久之后用户放弃等待）")
        secs = sorted((t.duration_ms or 0) / 1000 for t in aborted)
        w(f"- 中断 {len(aborted)} 轮 · 中位 **{med(secs):.0f}s** 后被掐 · 最长 {secs[-1]:.0f}s")
        w("| 日期 | 模型 | 等了 | 任务 |")
        w("|---|---|--:|---|")
        for t in sorted(aborted, key=lambda t: -(t.duration_ms or 0))[:8]:
            prompt = (t.prompt or "—").replace("\n", " ")[:40]
            w(f"| {fdate(t.start)} | {t.model or '?'} | {(t.duration_ms or 0)/1000:.0f}s | {prompt} |")
        w("")

    pressured = [t for t in turns if (t.context_pressure or 0) >= 0.7]
    if pressured or any(t.compactions for t in turns):
        w("## 上下文压力")
        hi = [t for t in pressured if t.context_pressure >= 0.9]
        w(f"- 触及窗口 70% 的轮次 **{len(pressured)}**，90% 的 **{len(hi)}**；压缩共 {sum(t.compactions for t in turns)} 次")
        w("")

    cu_sessions = [s for s in sessions if s.cu_actions]
    if cu_sessions:
        acts = sum(s.cu_actions for s in cu_sessions)
        cf = sum(s.cu_fails for s in cu_sessions)
        rr = sum(s.cu_redundant_reads for s in cu_sessions)
        apps = Counter()
        for s in cu_sessions:
            apps.update(s.cu_apps)
        w("## CU 健康（computer-events）")
        w(f"- 触达 {len(cu_sessions)} 会话 · 动作 **{acts}** · 失败 {score.pct(cf, acts)} · "
          f"冗余读屏(连读≥3) **{rr}** 处 · Top App：" +
          "、".join(f"{a}({n})" for a, n in apps.most_common(4)))
        w("")

    logged = [s for s in sessions if s.log_errors]
    if logged or top_errors:
        w("## logs_2.sqlite 交叉（内核侧 ERROR 归因）")
        if top_errors:
            w("窗口内全局 top ERROR target：" +
              "、".join(f"`{t}`×{n}" for t, n in top_errors[:5]))
        if logged:
            w("")
            w("| 会话 | ERROR | WARN | top target |")
            w("|---|--:|--:|---|")
            for s in sorted(logged, key=lambda s: -s.log_errors)[:8]:
                w(f"| {s.sid[-8:]} | {s.log_errors} | {s.log_warns} | `{s.top_error}` |")
        w("")

    w(f"## 🎯 最该钻取的 {args.top} 个会话（综合病灶分）")
    w("| 分 | 日期 | 模型 | 信号 | 任务 | rollout |")
    w("|--:|---|---|---|---|---|")
    for s in sorted(sessions, key=lambda s: -s.badness)[:args.top]:
        if s.badness <= 0:
            break
        models = ",".join(sorted({t.model for t in s.turns if t.model})) or "?"
        sig = []
        st = sum(len(t.storms) for t in s.turns)
        if st:
            sig.append(f"风暴×{st}")
        ec = sum(1 for t in s.turns if t.empty_complete)
        if ec:
            sig.append(f"空手×{ec}")
        ab = sum(1 for t in s.turns if t.status == "aborted")
        if ab:
            sig.append(f"中断×{ab}")
        cf = sum(1 for t in s.turns for c in t.calls if not c.ok)
        if cf:
            sig.append(f"调用败×{cf}")
        if s.cu_redundant_reads:
            sig.append(f"冗余读屏×{s.cu_redundant_reads}")
        if s.log_errors:
            sig.append(f"内核ERR×{s.log_errors}")
        prompt = next((t.prompt for t in s.turns if t.prompt), "—").replace("\n", " ")[:32]
        w(f"| {s.badness} | {fdate(s.start)} | {models} | {' '.join(sig)} | {prompt} | "
          f"`{os.path.basename(s.path)}` |")
    w("")
    w("_钻取方法：`jq . ~/.wai/sessions/<日期路径>/<rollout文件>`；CU 明细在 "
      "`~/.wai/computer-events/<会话id>/events.jsonl`；内核日志 "
      "`sqlite3 ~/.wai/logs_2.sqlite \"select * from logs where thread_id='<会话id>'\"`。_")
    return "\n".join(out)


def main():
    ap = argparse.ArgumentParser(description="session 挖掘：agent 健康周期报告")
    ap.add_argument("--sessions", default="~/.wai/sessions")
    ap.add_argument("--logs-db", default="~/.wai/logs_2.sqlite")
    ap.add_argument("--cu-events", default="~/.wai/computer-events")
    ap.add_argument("--days", type=int, default=14, help="窗口天数(默认14)")
    ap.add_argument("--since", help="覆盖 --days，只看该日期后 (YYYY-MM-DD)")
    ap.add_argument("--real-only", action="store_true", help="只看刘海真实会话")
    ap.add_argument("--top", type=int, default=10, help="最该钻取的会话数")
    ap.add_argument("--md", help="报告同时写到此文件")
    args = ap.parse_args()

    since_ts = score.parse_ts(args.since + "T00:00:00Z") if args.since \
        else time.time() - args.days * 86400
    sessions = collect_sessions(args.sessions, since_ts, args.real_only)
    if not sessions:
        print("窗口内没找到会话。", file=sys.stderr)
        sys.exit(1)
    top_errors = join_logs(args.logs_db, sessions, since_ts)
    join_cu(args.cu_events, sessions)
    report = build_report(sessions, top_errors, args)
    print(report)
    if args.md:
        os.makedirs(os.path.dirname(args.md) or ".", exist_ok=True)
        open(args.md, "w", encoding="utf-8").write(report)
        print(f"\n[已写入 {args.md}]", file=sys.stderr)


if __name__ == "__main__":
    main()
