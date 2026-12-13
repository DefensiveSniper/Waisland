#!/usr/bin/env python3
"""
score.py — WAI 系统级 App 指令调度记分卡

把 wai 的 rollout 会话流（`~/.wai/sessions/**/rollout-*.jsonl`）解析成可对比的
调度记分卡：每条任务走了哪些工具、几轮往返、多久、走快路（osascript/defaults）
还是慢路（computer/AX）、成没成。

两个数据来源，同一套解析：
  1) 你用刘海的真实会话（originator = wai-island）—— 已经攒了好几天。
  2) `tools/eval/run.py` 跑语料产生的新会话 —— 加配方前后的可控 A/B。

用法：
  ./score.py                      # 分析 ~/.wai/sessions 全部，输出聚合报告
  ./score.py --since 2026-06-08   # 只看某日之后
  ./score.py --real-only          # 只看刘海真实会话（排除 exec 脚本跑的）
  ./score.py --system-only        # 只统计系统级 App（设置/日历/备忘录/提醒/邮件/信息/时钟）
  ./score.py --per-task           # 逐任务明细表
  ./score.py --run runs/2026-...  # 分析某次语料跑（给 score 一个目录或单文件）
  ./score.py --md report.md       # 报告同时写到文件
  ./score.py --worst 15           # 列出 computer 往返最多的 N 条任务（最该优化的）

依赖：仅标准库。
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import re
import statistics
import sys
from collections import Counter, defaultdict
from dataclasses import dataclass, field
from datetime import datetime, timezone

import code_mode

# ── 系统级 App 识别 ───────────────────────────────────────────────────────────
# computer.app 的名字（bundle 名，英文）；以及 osascript `tell application "X"` 的 X。
SYSTEM_APPS = {
    "System Settings", "System Preferences",
    "Calendar", "Notes", "Reminders", "Clock",
    "Mail", "Messages", "Contacts", "Maps", "Music",
    "Photos", "Finder", "Weather", "Stocks", "Voice Memos",
}
# 浏览器：归类为「应走 Chrome MCP / open，而非 computer」，单列。
BROWSERS = {"Microsoft Edge", "Edge", "Google Chrome", "Chrome", "Safari", "Safari浏览器", "Arc", "Firefox"}

# exec_command 命令分类：正则 → 类别
CMD_CLASSES = [
    ("osascript", re.compile(r"\bosascript\b")),
    ("defaults", re.compile(r"\bdefaults\s+(read|write|delete)\b")),
    ("open-url-scheme", re.compile(r"open\s+(-g\s+)?['\"]?x-apple")),
    ("open-app", re.compile(r"\bopen\s+(-g\s+)?-[ab]\b")),
    ("networksetup", re.compile(r"\bnetworksetup\b")),
    ("pmset/systemsetup", re.compile(r"\b(pmset|systemsetup)\b")),
    ("shortcuts-cli", re.compile(r"\bshortcuts\s+run\b")),
    ("find/mdfind", re.compile(r"\b(mdfind|find|ls|rg|grep)\b")),
    ("screencapture", re.compile(r"\bscreencapture\b")),
]
# 这些 osascript 目标视为「驱动系统 App 的快路」（好）
OSA_APP = re.compile(r'(?:tell application(?:\s+process)?\s+"([^"]+)"|Application\(\s*[\'"]([^\'"]+)[\'"]\s*\))', re.I)
# open -a "App" / -b bundle.id 的目标
OPEN_APP = re.compile(r"\bopen\s+(?:-g\s+)?-a\s+(?:\"([^\"]+)\"|'([^']+)'|(\S+))")

ERROR_MARKERS = re.compile(
    r"(execution error|can'?t be found|not allowed|permission|missing|could not find|"
    r"\(-\d{3,4}\)|not authori|accessibility|screen recording|denied)",
    re.I,
)
EXIT_RE = re.compile(r"Process exited with code (-?\d+)|^Exit code: (-?\d+)", re.M)
WALL_RE = re.compile(r"Wall time:?\s*([\d.]+)\s*seconds")
# code mode 的 exec/wait 输出头是内核给的第一手状态;脚本自己打印的内容不参与判定
SCRIPT_STATUS_RE = re.compile(r"\AScript (completed|failed|terminated|running with cell ID)")
PATCH_REJECTED = "apply_patch verification failed"
# 纯查看/读取类动作:不算促成目标的步骤(胜出归因与 exec 定性共用)
READ_KLASS = {"find/mdfind", "get_app_state", "screencapture", "screenshot"}

# 失败原因分类（按 macOS/AppleScript 错误码 + 关键词）。顺序敏感：先具体后笼统。
FAIL_REASONS = [
    ("TCC自动化未授权", re.compile(r"-1743|not authoriz|not allowed to send|not permitted to send")),
    ("App找不到/未运行", re.compile(r"-2700|-600\b|-609|-10814|can'?t be found|isn'?t running|application can'?t")),
    ("对象/属性取不到", re.compile(r"-1728|can'?t get|doesn'?t understand|无法获得")),
    ("AppleScript语法", re.compile(r"-2741|-2740|syntax error|expected|预期|缺少参数|-1701")),
    ("AX/可访问性/录屏", re.compile(r"frontmost application|accessibility|screen recording|可访问性|not authorized.*ax")),
    ("权限/沙箱", re.compile(r"operation not permitted|permission denied|sandbox|不允许")),
    ("超时/无响应", re.compile(r"-1712|timed out|timeout")),
    ("元素/UI错误", re.compile(r"-10827|-1719|-25200|no element|element not")),
]


UNCLASSIFIED = "其它/未归类"


def classify_fail(out: str) -> str:
    for name, rx in FAIL_REASONS:
        if rx.search(out):
            return name
    return UNCLASSIFIED


def parse_ts(s: str) -> float | None:
    if not s:
        return None
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except Exception:
        return None


@dataclass
class Call:
    name: str            # exec_command | computer | view_image | write_stdin | web_search ...
    args: dict
    ts: float | None
    out: str = ""
    out_ts: float | None = None
    ok: bool = True
    exit_code: int | None = None
    wall: float | None = None     # exec_command 自带 Wall time，最准
    klass: str = ""               # exec_command 的命令类别 / computer 的 action
    app: str = ""                 # 操作的目标 App（若能识别）
    fail_reason: str = ""         # 失败时的归类原因
    nested: list = field(default_factory=list)   # exec 单元里的嵌套调用(Call,不带输出)

    @property
    def latency(self) -> float | None:
        if self.wall is not None:
            return self.wall
        if self.ts is not None and self.out_ts is not None and self.out_ts >= self.ts:
            return self.out_ts - self.ts
        return None

    @property
    def family(self) -> str:
        if self.name == "computer":
            return "slow"          # AX 慢路
        if self.name in ("exec_command", "local_shell_call", "shell", "write_stdin"):
            return "fast"          # shell 快路候选
        if self.name == "exec":    # code mode 单元按嵌套调用定性
            families = {sub.family for sub in self.nested}
            if "slow" in families:
                return "slow"
            if "fast" in families:
                return "fast"
        return "other"


@dataclass
class Session:
    sid: str = ""
    path: str = ""
    originator: str = ""
    start: float | None = None
    end: float | None = None
    first_prompt: str = ""
    calls: list[Call] = field(default_factory=list)

    @property
    def is_real(self) -> bool:
        return self.originator == "wai-island"

    @property
    def apps(self) -> set[str]:
        return {c.app for c in self.calls if c.app}

    @property
    def system_apps(self) -> set[str]:
        return {a for a in self.apps if a in SYSTEM_APPS}

    @property
    def wall(self) -> float | None:
        if self.start and self.end and self.end >= self.start:
            return self.end - self.start
        return None


def classify_cmd(cmd: str) -> tuple[str, str]:
    """返回 (类别, 目标App)。App 只从精确锚点提取：osascript 的 tell/Application(),
    或 open -a 的目标——绝不用子串猜（避免 'system' 撞 system_profiler 之类的假阳性）。"""
    app = ""
    m = OSA_APP.search(cmd)
    if m:
        app = m.group(1) or m.group(2) or ""
    if not app:
        mo = OPEN_APP.search(cmd)
        if mo:
            app = (mo.group(1) or mo.group(2) or mo.group(3) or "").strip()
    # 归一：中文名/bundle id → 英文 bundle 名
    app = {"音乐": "Music", "com.apple.Music": "Music", "日历": "Calendar",
           "备忘录": "Notes", "提醒事项": "Reminders", "系统设置": "System Settings",
           "邮件": "Mail", "信息": "Messages", "访达": "Finder"}.get(app, app)
    for name, rx in CMD_CLASSES:
        if rx.search(cmd):
            return name, app
    return "other", app


def load_session(path: str) -> Session | None:
    s = Session(path=path)
    pending: dict[str, Call] = {}
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            lines = handle.read().splitlines()
    except Exception:
        return None
    for line in lines:
        line = line.strip()
        if not line:
            continue
        try:
            o = json.loads(line)
        except Exception:
            continue
        typ = o.get("type")
        ts = parse_ts(o.get("timestamp"))
        if ts is not None:
            s.start = ts if s.start is None else s.start
            s.end = ts
        p = o.get("payload", {})
        if typ == "session_meta":
            s.sid = p.get("id", "")
            s.originator = p.get("originator", "")
        elif typ == "response_item":
            pt = p.get("type")
            if pt == "message" and p.get("role") == "user" and not s.first_prompt:
                s.first_prompt = user_text_from_item(p)
            elif pt == "function_call":
                s.calls.append(call_from_item(p, ts, pending))
            elif pt == "custom_tool_call":
                s.calls.append(call_from_custom_item(p, ts, pending))
            elif pt in ("function_call_output", "custom_tool_call_output"):
                settle_call_output(p, ts, pending)
    if not s.calls and not s.first_prompt:
        return None
    return s


def _extract_text(content) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for blk in content:
            if isinstance(blk, dict):
                parts.append(blk.get("text") or blk.get("content") or "")
        return "\n".join(p for p in parts if p)
    return ""


def _enrich_call(c: Call) -> None:
    if c.name == "computer":
        c.klass = c.args.get("action", "")
        c.app = (c.args.get("app") or "").strip()
    elif c.name in ("exec_command", "local_shell_call", "shell"):
        cmd = c.args.get("cmd")
        if cmd is None:
            cmd = c.args.get("command")
            if isinstance(cmd, list):
                cmd = " ".join(map(str, cmd))
        cmd = cmd or ""
        c.klass, c.app = classify_cmd(cmd)
    elif c.name == "exec":
        for name, args in code_mode.tool_calls(c.args.get("code", "")):
            if name == "exec":
                continue
            sub = Call(name=name, args=args, ts=None)
            _enrich_call(sub)
            c.nested.append(sub)
        acting = [sub for sub in c.nested if sub.family in ("slow", "fast")]
        lead = next((sub for sub in acting if sub.klass not in READ_KLASS),
                    acting[0] if acting else None)
        if lead is not None:
            c.klass = lead.klass
        elif c.nested:
            c.klass = f"tools.{c.nested[0].name}"
        c.app = next((sub.app for sub in c.nested if sub.app), "")
    elif c.name == "apply_patch":
        c.klass = "apply_patch"


def _grade_output(c: Call) -> None:
    out = c.out or ""
    head = out.split("\nOutput:", 1)[0]   # 只认头部元数据,命令输出里的同形文字不算
    w = WALL_RE.search(head)
    if w:
        try:
            c.wall = float(w.group(1))
        except Exception:
            pass
    status = SCRIPT_STATUS_RE.match(out)
    if status:
        verdict = status.group(1)
        if verdict == "failed":
            c.ok = False
            reason = classify_fail(out.rsplit("Script error:", 1)[-1])
            c.fail_reason = "脚本异常" if reason == UNCLASSIFIED else reason
        elif verdict == "terminated":
            c.ok = False
            c.fail_reason = "脚本被终止"
        return
    if c.name == "apply_patch" and out.startswith(PATCH_REJECTED):
        c.ok = False
        c.fail_reason = "补丁不匹配"
        return
    m = EXIT_RE.search(head)
    if m:
        c.exit_code = int(m.group(1) or m.group(2))
    if c.exit_code not in (None, 0):
        c.ok = False
    elif c.name == "computer":
        # get_app_state 成功会返回一大段 AX 树；失败是简短错误串。
        # 故仅当输出短(<400字)且命中错误串，才判失败——避免把正常树误判。
        if len(out) < 400 and ERROR_MARKERS.search(out):
            c.ok = False
    elif c.exit_code is None and ERROR_MARKERS.search(out):
        c.ok = False
    if not c.ok:
        c.fail_reason = classify_fail(out)


# ── response_item 共享解析(eval 评分与 evolve turns 同一套账,改动只改这里)────────
def user_text_from_item(p: dict) -> str:
    """response_item(message/user) → 可信用户原话(截断 200);非用户消息或注入块返回空。

    注入过滤刻意用粗前缀 `<` / `# `:内核把 environment_context/turn_aborted/skill/
    user_instructions/permissions 等包进 <tag>,evolve 自身的蒸馏 prompt 以 "# " 开头,
    且标记集随内核演进是半开放的——白名单漏掉一个,就会把整块注入当「用户原话」学进
    画像(比误伤更糟)。全机 3262 条真实用户消息以 < 或 "# " 开头的为 0(2026-07-12 实测),
    粗前缀的误伤代价为零,宁可粗、必须稳。"""
    if p.get("type") != "message" or p.get("role") != "user":
        return ""
    text = _extract_text(p.get("content")).strip()
    if not text or text.lstrip().startswith(("<", "# ")):
        return ""
    return text[:200]


def assistant_text_from_item(p: dict) -> str:
    """response_item(message/assistant) → 助手正文;其它消息返回空。"""
    if p.get("type") != "message" or p.get("role") != "assistant":
        return ""
    return _extract_text(p.get("content")).strip()


def call_from_item(p: dict, ts: float | None, pending: dict) -> Call:
    """response_item(function_call) → Call(enrich + 按 call_id 挂账等待输出)。"""
    try:
        args = json.loads(p.get("arguments") or "{}")
    except Exception:
        args = {}
    c = Call(name=p.get("name", ""), args=args if isinstance(args, dict) else {}, ts=ts)
    _enrich_call(c)
    cid = p.get("call_id")
    if cid:
        pending[cid] = c
    return c


def call_from_custom_item(p: dict, ts: float | None, pending: dict) -> Call:
    """response_item(custom_tool_call) → Call。输入是原始文本:exec 为 JS 源码,apply_patch 为补丁。"""
    key = "code" if p.get("name") == "exec" else "input"
    c = Call(name=p.get("name", ""), args={key: p.get("input") or ""}, ts=ts)
    _enrich_call(c)
    cid = p.get("call_id")
    if cid:
        pending[cid] = c
    return c


def _content_items(out) -> list | None:
    """输出若是内容项数组(或其 JSON 串)就返回数组;普通文本返回 None。"""
    if isinstance(out, str) and out.startswith("[{"):
        try:
            out = json.loads(out)
        except ValueError:
            return None
    if isinstance(out, list) and out and all(isinstance(b, dict) and "type" in b for b in out):
        return out
    return None


def settle_call_output(p: dict, ts: float | None, pending: dict) -> Call | None:
    """response_item(function_call_output / custom_tool_call_output) → 回填对应 Call 的输出并评分。"""
    c = pending.pop(p.get("call_id"), None)
    if c is None:
        return None
    out = p.get("output")
    items = _content_items(out)
    if items is not None:
        out = _extract_text(items)
    elif isinstance(out, dict):
        out = out.get("content") or json.dumps(out, ensure_ascii=False)
    c.out = out if isinstance(out, str) else json.dumps(out, ensure_ascii=False)
    c.out_ts = ts
    _grade_output(c)
    return c


# ── 报告 ──────────────────────────────────────────────────────────────────────
def pct(n, d):
    return f"{100*n/d:.0f}%" if d else "—"


def med(xs):
    xs = [x for x in xs if x is not None]
    return statistics.median(xs) if xs else None


def fmt_s(x):
    return f"{x:.1f}s" if isinstance(x, (int, float)) else "—"


def build_report(sessions: list[Session], args) -> str:
    out: list[str] = []
    w = out.append

    all_calls = [c for s in sessions for c in s.calls]
    if not all_calls:
        return "（无可分析的工具调用。）"

    dates = sorted(s.start for s in sessions if s.start)
    drange = ""
    if dates:
        drange = f"{datetime.fromtimestamp(dates[0], timezone.utc):%Y-%m-%d} → {datetime.fromtimestamp(dates[-1], timezone.utc):%Y-%m-%d}"
    real = sum(1 for s in sessions if s.is_real)

    fam = Counter(c.family for c in all_calls)
    slow = fam.get("slow", 0)
    fast = fam.get("fast", 0)
    total = len(all_calls)

    w("# WAI 指令调度记分卡\n")
    w(f"- 会话：**{len(sessions)}**（刘海真实 {real} · 其它 {len(sessions)-real}）   日期：{drange}")
    w(f"- 工具调用：**{total}**   慢路 computer/AX **{slow}（{pct(slow,total)}）** · 快路 shell **{fast}（{pct(fast,total)}）** · 其它 {fam.get('other',0)}")
    bad = sum(1 for c in all_calls if not c.ok)
    w(f"- 失败调用：**{bad}（{pct(bad,total)}）**   慢路失败率 {pct(sum(1 for c in all_calls if c.family=='slow' and not c.ok), slow)} · 快路失败率 {pct(sum(1 for c in all_calls if c.family=='fast' and not c.ok), fast)}")
    w("")

    # ── 慢路（computer）按 App ──
    w("## 慢路 computer/AX — 按 App")
    w("| App | 调用数 | 失败率 | 中位延迟 | 系统App? |")
    w("|---|--:|--:|--:|:--:|")
    by_app = defaultdict(list)
    for c in all_calls:
        if c.family == "slow":
            by_app[c.app or "(frontmost)"].append(c)
    for app, cs in sorted(by_app.items(), key=lambda kv: -len(kv[1])):
        tag = "✅系统" if app in SYSTEM_APPS else ("🌐浏览器" if app in BROWSERS else "")
        w(f"| {app} | {len(cs)} | {pct(sum(1 for c in cs if not c.ok), len(cs))} | {fmt_s(med([c.latency for c in cs]))} | {tag} |")
    w("")

    # ── 快路（exec_command）命令分类 ──
    w("## 快路 shell — 命令分类")
    w("| 类别 | 调用数 | 失败率 | 中位延迟 |")
    w("|---|--:|--:|--:|")
    by_cls = defaultdict(list)
    for c in all_calls:
        if c.family == "fast":
            by_cls[c.klass or "other"].append(c)
    for cls, cs in sorted(by_cls.items(), key=lambda kv: -len(kv[1])):
        w(f"| {cls} | {len(cs)} | {pct(sum(1 for c in cs if not c.ok), len(cs))} | {fmt_s(med([c.latency for c in cs]))} |")
    w("\n_注：shell 常是多步 bash 复合命令，退出码反映整段——故按命令分类的失败率会略偏高；下表按输出里的错误码归因，更可信。_\n")

    # ── 失败原因分类（institutionalized drill）──
    failed = [c for c in all_calls if not c.ok]
    if failed:
        w("## 🔧 失败原因分类（按错误码/关键词归因）")
        w("| 原因 | 次数 | 慢路(computer) | 快路(shell) | 主要类别 |")
        w("|---|--:|--:|--:|---|")
        by_reason = defaultdict(list)
        for c in failed:
            by_reason[c.fail_reason or "其它/未归类"].append(c)
        for reason, cs in sorted(by_reason.items(), key=lambda kv: -len(kv[1])):
            ns = sum(1 for c in cs if c.family == "slow")
            nf = sum(1 for c in cs if c.family == "fast")
            top_cls = Counter(c.klass for c in cs if c.klass).most_common(1)
            tc = f"{top_cls[0][0]}" if top_cls else "—"
            w(f"| {reason} | {len(cs)} | {ns} | {nf} | {tc} |")
        w("\n_「AppleScript语法/对象取不到/App找不到」三类合计 = 模型写错脚本的量级 → 用验证过的快路配方可直接消除。「TCC/权限」少 = 主因不是授权。_\n")

    # ── 系统级 App 聚焦（money table）──
    w("## 🎯 系统级 App 聚焦 — 慢路 vs 快路")
    w("> 每个系统 App：慢路（computer/AX）调用 vs 快路（osascript/defaults）调用。慢路占比高 = 该写 app_instructions 配方 / 加快路引导。")
    w("")
    w("| 系统 App | 慢路调用 | 快路调用 | 慢路占比 | 慢路失败率 | 触达会话 |")
    w("|---|--:|--:|--:|--:|--:|")
    sysrows = []
    for app in sorted(SYSTEM_APPS):
        slow_cs = [c for c in all_calls if c.family == "slow" and c.app == app]
        # 快路：只认从 osascript/open 精确锚点解析出的同名 App（不用子串猜）
        fast_cs = [c for c in all_calls if c.family == "fast" and c.app == app]
        ns, nf = len(slow_cs), len(fast_cs)
        if ns == 0 and nf == 0:
            continue
        sess_touch = sum(1 for s in sessions if any((c.app == app and c.family in ("slow","fast")) for c in s.calls))
        sysrows.append((ns + nf, app, ns, nf, pct(ns, ns+nf), pct(sum(1 for c in slow_cs if not c.ok), ns), sess_touch))
    for _, app, ns, nf, sp, sf, st in sorted(sysrows, reverse=True):
        flag = " ⚠️无配方" if app in ("System Settings", "Calendar", "Notes", "Reminders") and ns > 0 else ""
        w(f"| {app}{flag} | {ns} | {nf} | {sp} | {sf} | {st} |")
    if not sysrows:
        w("| （存量数据里系统 App 触达很少 → 用 run.sh 跑语料补数据） |||||| ")
    w("")
    w("_注：Music/Spotify/Clock 已有配方；⚠️ 标记的是你点名要优化、但当前没有 app_instructions 配方的 App。_")
    w("")

    # ── 慢路往返分布（每任务 computer 调用数）──
    rt = [sum(1 for c in s.calls if c.family == "slow") for s in sessions]
    rt = [x for x in rt if x > 0]
    if rt:
        w("## 慢路往返分布（每会话 computer 调用次数）")
        buckets = Counter()
        for x in rt:
            b = "1-3" if x <= 3 else "4-8" if x <= 8 else "9-15" if x <= 15 else "16+"
            buckets[b] += 1
        order = ["1-3", "4-8", "9-15", "16+"]
        w("| 区间 | 会话数 |")
        w("|---|--:|")
        for b in order:
            if buckets[b]:
                w(f"| {b} 次 | {buckets[b]} |")
        w(f"\n中位 {int(med(rt))} 次/会话 · 最多 {max(rt)} 次。**长尾（往返多）= 模型在 AX 树里反复试探，最该用配方收敛。**\n")

    # ── 最该优化的任务 ──
    if args.worst:
        w(f"## 最该优化的 {args.worst} 条任务（慢路往返最多）")
        ranked = sorted(sessions, key=lambda s: sum(1 for c in s.calls if c.family == "slow"), reverse=True)
        w("| computer次 | 失败 | App | 任务 |")
        w("|--:|--:|---|---|")
        for s in ranked[: args.worst]:
            sc = [c for c in s.calls if c.family == "slow"]
            if not sc:
                break
            fails = sum(1 for c in sc if not c.ok)
            apps = ",".join(sorted(s.system_apps)) or ",".join(sorted(s.apps))[:24] or "—"
            prompt = (s.first_prompt or "—").replace("\n", " ")[:48]
            w(f"| {len(sc)} | {fails} | {apps} | {prompt} |")
        w("")

    # ── 逐任务明细 ──
    if args.per_task:
        w("## 逐任务明细")
        w("| 日期 | 源 | computer | shell | 系统App | 时长 | 失败 | 任务 |")
        w("|---|---|--:|--:|---|--:|--:|---|")
        for s in sorted(sessions, key=lambda s: s.start or 0):
            sc = sum(1 for c in s.calls if c.family == "slow")
            fc = sum(1 for c in s.calls if c.family == "fast")
            if args.system_only and not s.system_apps:
                continue
            d = f"{datetime.fromtimestamp(s.start, timezone.utc):%m-%d}" if s.start else "—"
            src = "刘海" if s.is_real else (s.originator or "?")[:8]
            fails = sum(1 for c in s.calls if not c.ok)
            apps = ",".join(sorted(s.system_apps)) or "—"
            prompt = (s.first_prompt or "—").replace("\n", " ")[:40]
            w(f"| {d} | {src} | {sc} | {fc} | {apps} | {fmt_s(s.wall)} | {fails} | {prompt} |")
        w("")

    return "\n".join(out)


def collect_sessions(args) -> list[Session]:
    paths: list[str] = []
    if args.run:
        if os.path.isdir(args.run):
            paths = glob.glob(os.path.join(args.run, "**", "*.jsonl"), recursive=True)
        else:
            paths = [args.run]
    else:
        base = os.path.expanduser(args.sessions)
        paths = glob.glob(os.path.join(base, "**", "rollout-*.jsonl"), recursive=True)
    since = parse_ts(args.since + "T00:00:00Z") if args.since else None
    sessions = []
    for p in sorted(paths):
        s = load_session(p)
        if s is None:
            continue
        if since and (s.start or 0) < since:
            continue
        if args.real_only and not s.is_real:
            continue
        if args.system_only and not s.system_apps:
            continue
        sessions.append(s)
    return sessions


def main():
    ap = argparse.ArgumentParser(description="WAI 系统级 App 指令调度记分卡")
    ap.add_argument("--sessions", default="~/.wai/sessions", help="rollout 会话目录")
    ap.add_argument("--run", help="改为分析某次语料跑（目录或单个 .jsonl）")
    ap.add_argument("--since", help="只看该日期之后 (YYYY-MM-DD)")
    ap.add_argument("--real-only", action="store_true", help="只看刘海真实会话")
    ap.add_argument("--system-only", action="store_true", help="只看触达系统 App 的会话")
    ap.add_argument("--per-task", action="store_true", help="逐任务明细表")
    ap.add_argument("--worst", type=int, default=10, help="列出慢路往返最多的 N 条（0 关闭）")
    ap.add_argument("--md", help="同时把报告写到此文件")
    args = ap.parse_args()

    sessions = collect_sessions(args)
    if not sessions:
        print("没找到会话。检查 --sessions 路径，或先用 run.py 跑语料。", file=sys.stderr)
        sys.exit(1)
    report = build_report(sessions, args)
    print(report)
    if args.md:
        open(args.md, "w", encoding="utf-8").write(report)
        print(f"\n[已写入 {args.md}]", file=sys.stderr)


if __name__ == "__main__":
    main()
