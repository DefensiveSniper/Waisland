#!/usr/bin/env python3
"""analyze.py — 自进化闭环的「捕获 + 触发」离线跑:扫描真实 rollout 会话,
找出「挣扎→成功」的 episode 并排序,回答「wai 本该学会什么」。

这是 Phase 1 的可见成果:拿你自己的历史,回答「wai 到底踩过哪些坑、能学出什么」。

用法:
  ./analyze.py                      # 扫 ~/.wai/sessions,打印发现报告
  ./analyze.py --system-only        # 只看触达系统 App 的会话(过滤 Music 等噪声)
  ./analyze.py --since 2026-06-08
  ./analyze.py --emit               # 把 episodes 落 ~/.wai/evolve/episodes.jsonl
                                    #(配方由 pipeline 经模型精炼产出,不在此)
  ./analyze.py --md docs/done/self-evolution-FINDINGS.md   # 报告同时写文件
  ./analyze.py --emit --md docs/done/self-evolution-FINDINGS.md --top 12

依赖:仅标准库 + 随包的 evolve / eval 模块。
"""
from __future__ import annotations

import argparse
import glob
import os
import sys
from collections import Counter, defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
_BUNDLED = os.path.abspath(os.path.join(HERE, "..", "..", "app-desktop", "tools"))
for _p in (os.path.join(_BUNDLED, "evolve"), os.path.join(_BUNDLED, "eval")):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import score  # noqa: E402
import turns  # noqa: E402
from episode import episode_from_turn  # noqa: E402
import struggle as sg  # noqa: E402
import store as st  # noqa: E402


def collect_episodes(sessions_dir: str, since: str | None) -> list[dict]:
    """扫描 rollout，并返回完成且使用过工具的 turn 级 episode。"""
    base = os.path.expanduser(sessions_dir)
    paths = glob.glob(os.path.join(base, "**", "rollout-*.jsonl"), recursive=True)
    since_ts = score.parse_ts(since + "T00:00:00Z") if since else None
    eps = []
    for p in sorted(paths):
        trace = turns.load_rollout(p)
        if trace is None:
            continue
        for turn in trace.turns:
            if since_ts and (turn.start or 0) < since_ts:
                continue
            ep = episode_from_turn(turn)
            if ep:
                eps.append(ep)
    return eps


def build_report(eps: list[dict], args) -> tuple[str, list[dict]]:
    out: list[str] = []
    w = out.append

    # intent 频率(用于 value = 频率 × 挣扎度)
    freq = Counter(ep["intent_norm"] for ep in eps)

    by_outcome = Counter(ep["outcome"] for ep in eps)
    struggles = [ep for ep in eps if sg.is_struggle_success(ep)]
    if args.system_only:
        struggles = [ep for ep in struggles if ep.get("is_system_app")]
    struggles.sort(key=lambda ep: sg.value_score(ep, freq[ep["intent_norm"]]), reverse=True)

    w("# wai 自进化 — 发现报告\n")
    w(f"- 扫描会话/episode:**{len(eps)}**   刘海真实 {sum(1 for e in eps if e['originator']=='wai-island')}")
    w("- outcome 分布:" + " · ".join(f"{k} **{v}**" for k, v in by_outcome.most_common()))
    w(f"- **挣扎→成功(可蒸馏)episode:{len(struggles)}**"
      + ("(已按系统 App 过滤)" if args.system_only else ""))
    w("")

    # 按 App 聚合挣扎
    by_app = defaultdict(list)
    for ep in struggles:
        by_app[ep["app"]].append(ep)
    if by_app:
        w("## 挣扎→成功 — 按 App")
        w("| App | episode 数 | 累计失败 | 主要失败原因 | 系统App? |")
        w("|---|--:|--:|---|:--:|")
        for app, es in sorted(by_app.items(), key=lambda kv: -sum(e["struggle"]["errors"] for e in kv[1])):
            tot_err = sum(e["struggle"]["errors"] for e in es)
            reasons = Counter(r for e in es for r in e["struggle"]["fail_reasons"])
            top = ",".join(r for r, _ in reasons.most_common(2)) or "—"
            tag = "✅" if app in score.SYSTEM_APPS else ""
            w(f"| {app} | {len(es)} | {tot_err} | {top} | {tag} |")
        w("")

    # Top 挣扎→成功 episode(= 最该学的 recipe)
    top = struggles[: args.top]
    w(f"## Top {len(top)} 挣扎→成功(= wai 最该学的 recipe)")
    w("| # | 价值 | App | 失败 | 慢路 | 失败原因 | 胜出路径 | 意图 |")
    w("|--:|--:|---|--:|--:|---|---|---|")
    for i, ep in enumerate(top, 1):
        v = sg.value_score(ep, freq[ep["intent_norm"]])
        win = ep.get("winning") or {}
        wpath = f"{win.get('family','?')}/{win.get('klass','?')}"
        reasons = ",".join(ep["struggle"]["fail_reasons"]) or "—"
        intent = (ep["intent_raw"] or "—").replace("\n", " ")[:38]
        w(f"| {i} | {v:.1f} | {ep['app']} | {ep['struggle']['errors']} | "
          f"{ep['struggle']['slow_roundtrips']} | {reasons} | {wpath} | {intent} |")
    w("")

    # 展示一条完整 candidate recipe 骨架 —— 优先快路(更能体现确定性 recipe 的价值)
    showcase = None
    for ep in top:
        win = ep.get("winning") or {}
        if win.get("command") and win.get("family") == "fast":
            showcase = ep
            break
    if showcase is None:
        for ep in top:
            if (ep.get("winning") or {}).get("command"):
                showcase = ep
                break
    if showcase:
        w("## 样例:一条最该被学会的轨迹")
        w(f"> 来自 episode `{showcase['episode_id']}` — 意图「{showcase['intent_raw'][:40]}」")
        w(f"> 胜出命令:`{(showcase.get('winning') or {}).get('command', '')[:120]}`")
        w("")
        w("配方由对抗式蒸馏的模型从这类轨迹里精炼(需泛化成 {{参数}}),本工具只做发现,不铸配方。")
        w("")
        w("_注:`trust=candidate`、`[verify].cmd` 待补——补一条 echo PASS/FAIL 的校验后,"
          "过 `tools/eval` 的 run.py 重放,PASS 才升 verified。`anti[]` 是从失败分支自动攒的负知识。_")
        w("")

    return "\n".join(out), top


def emit(eps: list[dict], top: list[dict]) -> list[str]:
    written = []
    # 所有 episode 落 jsonl(真实系统用 claim/lease 去重;原型简单 append)
    p = None
    for ep in eps:
        p = st.append_episode(ep)
    if p:
        written.append(p)
    # 配方不在这里铸:它必须由对抗式蒸馏的模型精炼出可迁移的通用做法(具体值抽成参数),
    # 确定性骨架只会把一次操作的录像当成配方(实测 51/51 条如此)。
    return written


def main():
    ap = argparse.ArgumentParser(description="wai 自进化 — 发现挣扎→成功 + 蒸馏 candidate recipe")
    ap.add_argument("--sessions", default="~/.wai/sessions")
    ap.add_argument("--since")
    ap.add_argument("--system-only", action="store_true")
    ap.add_argument("--top", type=int, default=12)
    ap.add_argument("--emit", action="store_true", help="落 episodes.jsonl + candidate recipes 到 ~/.wai/evolve")
    ap.add_argument("--md", help="报告同时写到此文件")
    args = ap.parse_args()

    eps = collect_episodes(args.sessions, args.since)
    if not eps:
        print("没找到会话。检查 --sessions 路径。", file=sys.stderr)
        sys.exit(1)

    report, top = build_report(eps, args)
    print(report)

    if args.md:
        os.makedirs(os.path.dirname(os.path.abspath(args.md)), exist_ok=True)
        open(args.md, "w", encoding="utf-8").write(report)
        print(f"\n[报告已写入 {args.md}]", file=sys.stderr)

    if args.emit:
        written = emit(eps, top)
        print(f"[已落盘 {len(written)} 个文件到 ~/.wai/evolve:"
              f" episodes.jsonl + {sum(1 for x in written if x.endswith('.toml'))} 条 candidate recipe]",
              file=sys.stderr)


if __name__ == "__main__":
    main()
