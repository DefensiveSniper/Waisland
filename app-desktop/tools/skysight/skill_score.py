#!/usr/bin/env python3
"""skill_score.py — learned skill 的**执行成效校验**(信任阶梯第二层)。

第一层(record_distill 的置信晋升)只看蒸馏质量;这一层看 skill 被采纳后的**实战表现**:
把已采纳 skill 关联到 `~/.wai/computer-events/*/events.jsonl` 里它对应的动作段,统计 ok 率,
强信号下升 `verified` 或标记 `needs_refine`。这正是「晋升后继续完善」的数据驱动闭环——
表现好的升级信任、表现差的提示重录/完善。

⚠️ 归因是**弱的**:skill 是 prose 注入,事件流里没有 "skill_id"。这里用 (skill.app +
goal 关键词命中动作 label/detail) 做弱归因。所以策略保守:
  - 只在样本足(≥MIN_SESSIONS 个会话、≥MIN_ACTIONS 个动作)且 ok 率明确高/低时动作;
  - 升 verified 低风险(本就 adopted),自动执行;
  - 降级(撤回注入)默认**只标记 needs_refine 不移动**,WAI_SKILL_SCORE_AUTODEMOTE=1 才真移回草稿。
精确归因(注入时落 {thread_id, slugs})是后续增强;本 MVP 先用弱归因 + 保守动作。

调用:
  ./skill_score.py            # 跑一轮,打印每个 adopted skill 的成效
  ./skill_score.py --quiet    # island 后台调用
"""
from __future__ import annotations

import argparse
import fcntl
import glob
import json
import os
import re
import sys
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import skill_store  # noqa: E402

COMPUTER_EVENTS = os.path.expanduser(
    os.environ.get("WAI_COMPUTER_EVENTS_ROOT", "~/.wai/computer-events"))
# 用户在岛里对回复打的 👍/👎(FeedbackLog.swift 写,与 evolve 共用)——打分第三维(用户层面
# 显式评价)。比执行 ok 率更可信:用户明确说有用/没用,而非机器从动作流弱归因猜的。
FEEDBACK = os.path.expanduser(
    os.environ.get("WAI_FEEDBACK_FILE", "~/.wai/evolve/feedback.jsonl"))
LOCK = os.path.join(skill_store.SKILLS, ".skill_score.lock")
# note_skill_run 登记的「本轮在跑哪条采纳技能」(岛在执行技能前调用)。有它就能做**强归因**:
# 按运行标记的时间窗把动作对到技能上,不再只靠 goal 关键词猜。空/缺 → 退回弱归因。
RUNS = os.path.join(skill_store.SKILLS, "runs.jsonl")

# 只有会改变状态的动作才算"执行"(与 rollup 的 COMPUTER_VERBS 同源;state.read 等不算)。
MUTATING = {
    "mouse.click", "mouse.scroll", "mouse.drag", "keyboard.text_input",
    "keyboard.shortcut", "ax.set_value", "ax.select_text", "ax.action",
}

# 强信号门槛:样本不足不打分(避免单次偶然定生死)。
MIN_SESSIONS = 2
MIN_ACTIONS = 4
VERIFY_RATE = 0.80   # ok 率 ≥ 此 → 可升 verified
REFINE_RATE = 0.50   # ok 率 < 此 → 标记 needs_refine(实战不行)
# 反馈判据:加权净值 = 👍 - 👎 × 权重。THUMB_DOWN_WEIGHT=1.0 **对称起步**(👍👎等重),
# 待真实体验再调(若发现👎更该被重视就调 >1);不武断预设谁重。MIN_FEEDBACK:反馈样本下限,
# 不足不据反馈动状态(单条👍/👎既不否决也不晋升,只记录)——杜绝一票定生死。
THUMB_DOWN_WEIGHT = 1.0
MIN_FEEDBACK = 2

# goal 关键词提取时丢弃的通用词(留下"实体"以降低弱归因串味)。
STOP = {
    "打开", "搜索", "播放", "点击", "选择", "进入", "查看", "确认", "设置", "输入", "添加",
    "创建", "保存", "关闭", "返回", "在", "并", "的", "了", "和", "与",
    "app", "open", "play", "click", "search", "select", "the", "and", "with", "into", "to", "a",
}


def now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_ts(s: str) -> float:
    """ISO 时间 → unix 秒。兼容 feedback 的 `…Z`、computer-events 的 `+08:00`、
    meta 的 promoted_at。解析失败 → 0.0(视为最早,不会误过滤)。"""
    try:
        return datetime.fromisoformat((s or "").replace("Z", "+00:00")).timestamp()
    except Exception:
        return 0.0


def keywords(goal: str) -> list[str]:
    """从 goal 抽实体关键词,用于把 computer 动作弱归因到 skill(命中 label/detail 才算)。
    英文取 ≥3 字母词;中文无分词器,把每段中文拆成 **bigram** 近似实体(label 只含部分实体
    时也能命中,如 goal「…播放周杰伦」的 bigram「周杰」「杰伦」命中 label「周杰伦」),
    并滤掉通用动词 bigram(搜索/播放…)以降噪。"""
    out: list[str] = []
    for seg in re.findall(r"[A-Za-z]{3,}|[一-鿿]{2,}", goal or ""):
        if seg[0].isascii():
            out.append(seg)
        else:
            out += [seg[i:i + 2] for i in range(len(seg) - 1)]  # 中文 bigram
    return [k for k in dict.fromkeys(out) if k.lower() not in STOP and len(k) >= 2]


def read_actions() -> list[dict]:
    """读所有 session 的 computer 动作(只留会改状态的),带 session/app/label/detail/ok。"""
    out = []
    for path in glob.glob(os.path.join(COMPUTER_EVENTS, "*", "events.jsonl")):
        try:
            with open(path, encoding="utf-8") as f:
                for line in f:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        o = json.loads(line)
                    except Exception:
                        continue
                    if o.get("type") not in MUTATING:
                        continue
                    out.append({
                        "session": o.get("session", ""),
                        "app": o.get("app"),
                        "label": o.get("label") or "",
                        "detail": o.get("detail") or "",
                        "ok": bool(o.get("ok", True)),
                        "ts": parse_ts(o.get("ts", "")),
                    })
        except OSError:
            continue
    return out


def load_skill_runs() -> dict[str, list[float]]:
    """读 ~/.wai/evolve/skills/runs.jsonl(note_skill_run 登记的「本轮在跑哪条技能」)→ {slug: [ts...]}。
    缺/空文件 → {}(退回弱归因)。"""
    out: dict[str, list[float]] = {}
    try:
        with open(RUNS, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                slug = o.get("slug")
                if slug:
                    out.setdefault(slug, []).append(parse_ts(o.get("ts", "")))
    except OSError:
        pass
    for v in out.values():
        v.sort()
    return out


def run_windows(runs_by_slug: dict[str, list[float]]) -> dict[str, list[tuple[float, float]]]:
    """把所有运行标记排成**时间线**,每个标记的归因窗口 = [本标记 ts, 下一个标记 ts)。
    返回 {slug: [(start, end), ...]}。某动作落在哪个窗口,就归因给那个窗口的 slug —— 强归因。"""
    markers = sorted((ts, slug) for slug, tss in runs_by_slug.items() for ts in tss)
    out: dict[str, list[tuple[float, float]]] = {}
    for i, (ts, slug) in enumerate(markers):
        end = markers[i + 1][0] if i + 1 < len(markers) else float("inf")
        out.setdefault(slug, []).append((ts, end))
    return out


def score_skill(meta: dict, actions: list[dict], sole_in_app: bool = False,
                since: float = 0.0,
                windows: list[tuple[float, float]] | None = None) -> tuple[int, int, int, float | None]:
    """算某 skill 的执行成效,按 session 汇总。返回 (会话数, ok 数, 总数, ok 率)。
    `windows` 非空 → **强归因**:动作落在该 skill 的运行时间窗内即算(note_skill_run 登记的,
    slug 明确,不靠猜);否则退回**弱归因**:命中 (app 相同 且 goal 关键词出现在 label/detail)。
    `since`:只算**采纳之后**(unix 秒)的动作,避免拿采纳前的旧成效误判(因果倒置)。
    `sole_in_app`:弱归因时,该 app 下仅此一个已采纳 skill 则关键词不命中也按 app 归因(兜底)。"""
    app = meta.get("app")
    kws = keywords(meta.get("goal", ""))
    sessions: dict[str, list[int]] = {}
    for a in actions:
        ts = a.get("ts", 0.0)
        if ts < since:
            continue
        if windows:                                  # 强归因:落在运行窗内即算(不再 app/关键词过滤)
            if not any(s <= ts < e for s, e in windows):
                continue
        else:                                        # 弱归因:app + goal 关键词
            if app and a["app"] != app:
                continue
            if kws and not sole_in_app:
                hay = (a["label"] + " " + a["detail"]).lower()
                if not any(k.lower() in hay for k in kws):
                    continue
        sessions.setdefault(a["session"], []).append(1 if a["ok"] else 0)
    total = sum(len(v) for v in sessions.values())
    ok = sum(sum(v) for v in sessions.values())
    rate = (ok / total) if total else None
    return len(sessions), ok, total, rate


def read_feedback() -> list[dict]:
    """读用户 👍/👎 反馈(~/.wai/evolve/feedback.jsonl,与 evolve 共用)。每行 {ts,thumb,intent}。"""
    out = []
    try:
        with open(FEEDBACK, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if isinstance(o.get("thumb"), int):
                    o["_t"] = parse_ts(o.get("ts", ""))
                    out.append(o)
    except FileNotFoundError:
        pass
    return out


def attribute_thumbs(meta: dict, feedback: list[dict], since: float = 0.0) -> tuple[int, int]:
    """把用户 👍/👎 弱归因到某 skill:反馈的用户原话(intent)命中 skill goal 关键词即算,
    返回 (👍数, 👎数)。`since`:只算**采纳之后**(unix 秒)的反馈 —— 采纳前的旧反馈(往往正是
    催生这条 skill 的那条差评)算进来会因果倒置,反过来惩罚为解决它而学的 skill。
    intent 与 goal 都是用户原话,关键词匹配比拿 computer-events label 去猜更准。无关键词
    (goal 挤不出实体)→ 不归因(0,0),避免把无关反馈算到泛化 skill 头上。"""
    kws = keywords(meta.get("goal", ""))
    if not kws:
        return 0, 0
    up = down = 0
    for fb in feedback:
        if fb.get("_t", 0.0) < since:
            continue
        hay = (fb.get("intent", "") or "").lower()
        if any(k.lower() in hay for k in kws):
            t = fb.get("thumb", 0)
            if t > 0:
                up += 1
            elif t < 0:
                down += 1
    return up, down


def run(autodemote: bool, quiet: bool) -> int:
    from collections import Counter
    actions = read_actions()
    feedback = read_feedback()
    adopted = skill_store.list_adopted()
    wins = run_windows(load_skill_runs())   # 强归因窗口(note_skill_run);空则各 skill 退回弱归因
    # 每个 app 有几个已采纳 skill —— 唯一时允许"按 app"退化归因(见 score_skill)。
    app_count = Counter(m.get("app") for m in adopted if m.get("app"))
    touched = 0
    for meta in adopted:
        slug = meta["slug"]
        sole = app_count.get(meta.get("app"), 0) == 1
        # 采纳时刻 = 成效/反馈的观察起点。无 promoted_at(存量/旧数据/Swift 漏写)→ 补 now,
        # 从此刻起观察、不追溯历史(修「拿采纳前的旧动作/旧差评惩罚新 skill」的因果倒置)。
        promoted_at = meta.get("promoted_at")
        if not promoted_at:
            promoted_at = now_iso()
            meta["promoted_at"] = promoted_at
        since = parse_ts(promoted_at)
        nsess, ok, total, rate = score_skill(meta, actions, sole_in_app=sole, since=since,
                                             windows=wins.get(slug))
        up, down = attribute_thumbs(meta, feedback, since=since)
        meta["exec"] = {"sessions": nsess, "ok": ok, "total": total,
                        "rate": round(rate, 3) if rate is not None else None,
                        "scored_at": now_iso()}
        meta["feedback"] = {"up": up, "down": down}
        # 先落本次分(含可能新补的 promoted_at);随后 promote/demote 基于磁盘最新 meta 改 status。
        skill_store.save_meta(slug, meta)
        action = "—"
        status = meta.get("status")
        rate_ok = nsess >= MIN_SESSIONS and total >= MIN_ACTIONS and rate is not None
        n_fb = up + down
        fb_net = up - down * THUMB_DOWN_WEIGHT  # 加权净值(权重对称起步,待体验调)
        decided = False
        # ── 用户反馈达样本门槛 → 用户信号主导(显式评价 > 机器推断),按**净值**,绝不一票否决:
        #    5👍1👎 仍是正向,不会被那 1👎 误标;1👍/1👎 单条不足以定生死,只记录。
        if n_fb >= MIN_FEEDBACK:
            if fb_net <= -1.0:                       # 负反馈占优(加权后)
                m2 = skill_store.read_meta(slug) or meta
                m2["needs_refine"] = True
                skill_store.save_meta(slug, m2)
                if autodemote and status in ("adopted", "verified"):
                    skill_store.demote(slug, reason=f"用户反馈偏负({up}赞/{down}踩)")
                    action = f"→ demoted ({up}赞/{down}踩)"
                else:
                    action = f"⚠ needs_refine ({up}赞/{down}踩); 用户反馈偏负"
                decided = True
                touched += 1
            elif fb_net >= 1.0 and up >= 2 and status == "adopted":  # 正反馈占优**且有量**
                skill_store.promote(slug, by="feedback", to="verified")
                action = f"→ verified ({up}赞/{down}踩)"
                decided = True
                touched += 1
            # 净值≈0(如 1赞1踩)→ 不动,已记录在 meta.feedback
        # ── 反馈样本不足 → 退回纯执行率。
        if not decided and rate_ok:
            if rate >= VERIFY_RATE and status == "adopted":
                skill_store.promote(slug, by="score", to="verified")
                action = f"→ verified (ok {rate:.0%}, {total} 动作/{nsess} 会话)"
                touched += 1
            elif rate < REFINE_RATE:
                if autodemote and status in ("adopted", "verified"):
                    skill_store.demote(slug, reason=f"实战 ok 率仅 {rate:.0%}")
                    action = f"→ demoted to draft (ok {rate:.0%})"
                else:
                    m2 = skill_store.read_meta(slug) or meta
                    m2["needs_refine"] = True
                    skill_store.save_meta(slug, m2)
                    action = f"⚠ needs_refine (ok {rate:.0%}); 设 WAI_SKILL_SCORE_AUTODEMOTE=1 可自动降级"
                touched += 1
        if not quiet:
            r = f"{rate:.0%}" if rate is not None else "n/a"
            print(f"  {slug}: ok={r} 👍{up}/👎{down} sessions={nsess}  {action}")
    if not quiet:
        print(f"scored {len(adopted)} adopted skill(s), {touched} changed")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()
    autodemote = os.environ.get("WAI_SKILL_SCORE_AUTODEMOTE", "0") not in ("0", "false")

    os.makedirs(skill_store.SKILLS, exist_ok=True)
    lock_fd = open(LOCK, "w")
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        if not args.quiet:
            print("another skill_score is running; skipping.")
        return 0
    try:
        return run(autodemote, args.quiet)
    finally:
        fcntl.flock(lock_fd, fcntl.LOCK_UN)
        lock_fd.close()


if __name__ == "__main__":
    sys.exit(main())
