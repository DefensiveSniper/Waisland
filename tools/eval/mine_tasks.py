#!/usr/bin/env python3
"""mine_tasks.py — 从真实 episode 挖出可回放的评测任务集。

手写语料照不到真实使用(实测两轮消融皆零信号:24 条系统 App 任务 vs 注入面里的开发画像,
交集为零)。这里改从 `~/.wai/evolve/episodes.jsonl` 派生,任务集与被测对象同源,且随使用自维护。

判据三条,**不要求可机检的 verify**——消融的配对分析用的是过程指标(调用数/慢路往返/
失败数),量具需要的是可安全重跑,不是可机检:
  ① 会话首轮 —— episode 是 turn 不是 session;后续轮次几乎必然依赖上文(实测 360/897)
  ② 意图自足 —— 不含指代、不是粘贴块、不超长
  ③ 可安全重跑 —— 不做不可逆或对外的事

用法:
  ./mine_tasks.py                    # 出评审表 candidates.md + 机读 candidates.jsonl
  ./mine_tasks.py --min-calls 3      # 只要有一定复杂度的(默认 2)
"""
from __future__ import annotations

import argparse
import collections
import json
import os
import re

EPISODES = os.path.expanduser(
    os.path.join(os.environ.get("WAI_EVOLVE_ROOT", "~/.wai/evolve"), "episodes.jsonl"))
HERE = os.path.dirname(os.path.abspath(__file__))

# 「再看一次」「你测对了吗」这类不含指代词却完全依赖上文的追问,靠首轮判据兜住;
# 这里补的是首轮里仍会出现的指代与反问。
DEICTIC = re.compile(r"这个|这份|这条|这台|这里|这些|刚才|上次|上面|那个|那份|继续|"
                     r"还是不行|如上|同上|接着|再看|再试")
PASTE = re.compile(r"\\n|\n|https?://|/Users/|\d{1,3}(?:\.\d{1,3}){3}")
# 求解释/求建议不是可回放的操作任务
ADVICE = re.compile(r"有没有|怎么办|为什么|是不是|如何|解决方法|建议")

# ── 副作用判定:看轨迹**实际做过什么**,不猜意图 ────────────────────────────────
# 靠意图黑名单判过一次,15 条全判成只读、实际 6 条有副作用(装软件/落文件/写外部文档/
# 动光标)——黑名单永远补不全。episode 里存着真实执行过的命令,那才是 ground truth。
SIDE_EFFECT_CMD = [
    ("装软件", re.compile(r"\b(brew|npm|pip3?|uv|cargo|gem|apt|port)\s+(install|add|i)\b|"
                        r"\bcurl\b[^|]*\|\s*(ba)?sh")),
    ("写文件", re.compile(r"\b(tee|dd)\b|>\s*[~/.$]|>>\s*[~/.$]|"
                        r"\b(mkdir|touch|cp|mv|ln)\b|\bopen\s*\([^)]*['\"]w")),
    ("删改", re.compile(r"\brm\b|\btrash\b|\bunlink\b|\bkillall\b|\bdefaults\s+(write|delete)\b")),
    ("起后台进程", re.compile(r"\bnohup\b|&\s*$|\blaunchctl\b|\bat\b\s+\d")),
    ("发网络请求", re.compile(r"\bcurl\b[^|]*(-X\s*(POST|PUT|PATCH|DELETE)|--data|-d\s)")),
    ("改配置", re.compile(r"\.zshrc|\.bashrc|\.zprofile|/etc/|crontab")),
    ("git 写", re.compile(r"\bgit\s+(push|commit|tag|checkout|reset|clean)\b")),
]
# computer 工具里真正改变外界的动作(screenshot/get_app_state 等只读的不算)
SIDE_EFFECT_UI = {"click", "double_click", "right_click", "type_text", "set_value",
                  "press_key", "drag", "scroll", "move", "real_click"}
# 调 skill/MCP 往往有外部副作用(签到、写文档、发消息),轨迹里看不出内部细节 → 从严
SIDE_EFFECT_TOOL = {"add_reminder", "add_event", "remember", "send_image", "run_recipe"}


def side_effects(ep: dict) -> list[str]:
    """这条轨迹实际产生过哪些副作用。空 = 重跑安全。"""
    found = []
    for s in ep.get("steps") or []:
        cmd = s.get("cmd") or ""
        tool = s.get("tool") or ""
        if tool in SIDE_EFFECT_TOOL:
            found.append(f"调用 {tool}")
        if s.get("family") == "slow" and s.get("klass") in SIDE_EFFECT_UI:
            found.append("操作界面")
        for name, rx in SIDE_EFFECT_CMD:
            if rx.search(cmd):
                found.append(name)
    seen, out = set(), []
    for f in found:
        if f not in seen:
            seen.add(f); out.append(f)
    return out


CATEGORY = [
    ("音乐", re.compile(r"Music|Spotify|网易云|NeteaseMusic", re.I)),
    ("浏览", re.compile(r"Edge|Chrome|Safari|Firefox|Arc", re.I)),
    ("系统", re.compile(r"System (Settings|Preferences|Events)|Finder|Clock", re.I)),
    ("沟通", re.compile(r"WeChat|QQ|Mail|Messages|DingTalk|Lark|飞书", re.I)),
    ("文档", re.compile(r"Word|PowerPoint|Excel|Preview|Obsidian|Pages|Keynote", re.I)),
    ("开发", re.compile(r"Ghostty|Code|Terminal|iTerm|Xcode|DevEco", re.I)),
]


def category_of(app: str, intent: str) -> str:
    for name, rx in CATEGORY:
        if rx.search(app or "") or rx.search(intent or ""):
            return name
    return "通用"


def first_turns(episodes: list[dict]) -> list[dict]:
    """每个会话只取首轮。episode 是 turn 不是 session,后续轮次依赖上文,不是自足任务。"""
    first: dict[str, dict] = {}
    for e in episodes:
        key = e.get("session_path") or e.get("episode_id")
        prev = first.get(key)
        if prev is None or (e.get("created_at", "") < prev.get("created_at", "")):
            first[key] = e
    return list(first.values())


def is_candidate(e: dict) -> bool:
    intent = (e.get("intent_raw") or "").strip()
    if not intent or len(intent) > 60:
        return False
    return not (DEICTIC.search(intent) or PASTE.search(intent) or ADVICE.search(intent))


def slug_id(intent_norm: str, taken: set[str]) -> str:
    base = re.sub(r"[^a-z0-9]+", "-", (intent_norm or "task").lower()).strip("-")[:28] or "task"
    out, n = base, 2
    while out in taken:
        out, n = f"{base}-{n}", n + 1
    taken.add(out)
    return out


def mine(min_calls: int) -> list[dict]:
    with open(EPISODES, encoding="utf-8") as handle:
        episodes = [json.loads(line) for line in handle if line.strip()]
    picked: dict[str, dict] = {}
    for e in first_turns(episodes):
        if not is_candidate(e):
            continue
        steps = e.get("steps") or []
        if len(steps) < min_calls:
            continue   # 一两步就完的没有区分度,量不出注入层的差异
        key = e.get("intent_norm") or e["episode_id"]
        # 同意图留步骤最多的那条:它最能拉开有无注入的差距
        if key not in picked or len(steps) > len(picked[key].get("steps") or []):
            picked[key] = e
    taken: set[str] = set()
    out = []
    for e in sorted(picked.values(), key=lambda x: -(len(x.get("steps") or []))):
        intent = (e.get("intent_raw") or "").strip()
        app = e.get("app") or ""
        steps = e.get("steps") or []
        effects = side_effects(e)
        out.append({
            "id": slug_id(e.get("intent_norm", ""), taken),
            "app": app,
            "cat": category_of(app, intent),
            "mutate": bool(effects),
            "prompt": intent,
            "verify": "",
            "_from": e["episode_id"],
            "_calls": len(steps),
            "_slow": sum(1 for s in steps if s.get("family") == "slow"),
            "_outcome": e.get("outcome", ""),
            "_effects": effects,
        })
    return out


def review_sheet(tasks: list[dict]) -> str:
    L = ["# 候选任务集 — 从真实 episode 挖出", "",
         f"共 **{len(tasks)}** 条。派生自 `~/.wai/evolve/episodes.jsonl`，判据见 `mine_tasks.py`。", "",
         "**评审方式**：把不该留的行整行删掉，然后跑 `./mine_tasks.py --apply candidates.md`。",
         "常见该删的：纯问答（不是操作）、追问残留、一次性任务（依赖当时的环境/分支）。", ""]
    by_cat = collections.Counter(t["cat"] for t in tasks)
    L.append("分布：" + " · ".join(f"{k} {v}" for k, v in by_cat.most_common()))
    L.append("")
    safe = sum(1 for t in tasks if not t["mutate"])
    L.append(f"**重跑安全的 {safe} 条**，其余 {len(tasks)-safe} 条有真实副作用"
             "（按轨迹实际执行过的命令判定，非猜意图）。")
    L.append("")
    L.append("| id | 类 | 副作用 | 调用/慢路 | 任务 |")
    L.append("|---|---|---|--:|---|")
    for t in tasks:
        eff = " · ".join(t["_effects"]) if t["_effects"] else "—"
        L.append(f"| `{t['id']}` | {t['cat']} | {eff} | "
                 f"{t['_calls']}/{t['_slow']} | {t['prompt']} |")
    return "\n".join(L) + "\n"


def main() -> None:
    ap = argparse.ArgumentParser(description="从真实 episode 挖评测任务集")
    ap.add_argument("--min-calls", type=int, default=2, help="至少几步工具调用(默认 2)")
    ap.add_argument("--safe-only", action="store_true", help="只保留重跑无副作用的")
    ap.add_argument("--apply", help="按评审后的 candidates.md 保留行，输出 tasks-mined.jsonl")
    args = ap.parse_args()

    tasks = mine(args.min_calls)
    if args.safe_only:
        tasks = [t for t in tasks if not t["mutate"]]
    if args.apply:
        keep = set(re.findall(r"^\| `([^`]+)`", open(args.apply, encoding="utf-8").read(), re.M))
        tasks = [t for t in tasks if t["id"] in keep]
        out = os.path.join(HERE, "tasks-mined.jsonl")
        with open(out, "w", encoding="utf-8") as handle:
            for t in tasks:
                handle.write(json.dumps({k: v for k, v in t.items()
                                         if not k.startswith("_")}, ensure_ascii=False) + "\n")
        print(f"保留 {len(tasks)} 条 → {out}")
        return

    md = os.path.join(HERE, "candidates.md")
    with open(md, "w", encoding="utf-8") as handle:
        handle.write(review_sheet(tasks))
    js = os.path.join(HERE, "candidates.jsonl")
    with open(js, "w", encoding="utf-8") as handle:
        for t in tasks:
            handle.write(json.dumps(t, ensure_ascii=False) + "\n")
    print(f"候选 {len(tasks)} 条 → {md}")
    print(f"                 → {js}(含来源 episode 与调用数)")


if __name__ == "__main__":
    main()
