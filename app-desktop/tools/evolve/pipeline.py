#!/usr/bin/env python3
"""pipeline.py — 自进化闭环的**自动运转器**(一次调用 = 一轮完整固结)。

    捕获(增量) → 信号摄取(👍/👎、内核统计) → 任务层 → 技能蒸馏 → 技能打分与快速路径
    → 连招/实体 → 画像固结 → 向量索引 → 渲染 COOKBOOK → 知识库维护 → 状态

挣扎后成功的回合只蒸成技能草稿(~/.wai/evolve/skills/<slug>/,status=draft,内核直接加载),不再有
配方库、闸门和信任阶梯(2026-10-28 删除,见 .agents/notes/implemented/simplification/
2026-10-28-remove-recipe-lane.md)。技能用过之后的修订在岛内会话里当场做,不在这里(后台快速路径已删,
见 .agents/notes/implemented/architecture/2026-10-28-skill-revision-in-session.md)。

设计要点(系统路径,不针对任何具体 app):
  - **幂等可重入**:state.json 记 watermark(已处理的 turn_id、rollout 文件版本、feedback 偏移、
    已蒸馏 slug 的价值),重复跑无副作用;flock 防并发。
  - **信号被真正消费**:feedback.jsonl(thumbs)按 时间±6h + 意图关键词 归因到
    episode;👎 → 该 episode 标记可疑、**不蒸馏**;👍 → 蒸馏价值加权。
  - **完整轮次门**:只消费已有 task_complete 的 turn;未完成轮次等 rollout 后续追加时再收。
  - 默认只学 originator=wai-island 的真实会话(exec 测试轨迹是噪声),--all-sources 放开。

调用方式:
  ./pipeline.py            # 跑一轮,打印摘要
  ./pipeline.py --quiet    # island 启动时后台调用(只写 log,不打印)
  ./pipeline.py --status   # 只看状态,不跑
  ./pipeline.py --render-only # 只重建 COOKBOOK,不学习、不调模型

island 在 AppDelegate 启动时后台拉起一轮；可选的每 6 小时固结由 App 内定时器触发。
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import sys
import time
from collections import Counter
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
_EVAL = os.path.abspath(os.path.join(HERE, "..", "eval"))
_SKYSIGHT = os.path.abspath(os.path.join(HERE, "..", "skysight"))
for _p in (HERE, _EVAL, _SKYSIGHT):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import score  # noqa: E402
import turns  # noqa: E402
from episode import episode_from_turn, keyword, turn_record  # noqa: E402
import struggle as sg  # noqa: E402
import distill as dz  # noqa: E402
import store as st  # noqa: E402
import render as rd  # noqa: E402
import refine as rf  # noqa: E402
import routines as rt  # noqa: E402
import entities as en  # noqa: E402
import embed as eb  # noqa: E402
import profile as pfl  # noqa: E402  — 「关于你」大脑(模型固结)
import vindex as vx  # noqa: E402  — 个人向量库(embedding 产出/检索底座)
import skill_store as sks  # noqa: E402  — 与 /teach 共用的 skill 存储与信任阶梯
import tasks as tk  # noqa: E402  — 任务层(同线程回合合并)

EVOLVE = os.path.expanduser(os.environ.get("WAI_EVOLVE_ROOT", "~/.wai/evolve"))
SESSIONS = os.path.expanduser("~/.wai/sessions")
STATE = os.path.join(EVOLVE, "state.json")
STATUS = os.path.join(EVOLVE, "status.json")
LOG = os.path.join(EVOLVE, "evolve.log")
FEEDBACK = os.path.join(EVOLVE, "feedback.jsonl")
EPISODES = os.path.join(EVOLVE, "episodes.jsonl")

STATE_SCHEMA = 2
FB_MATCH_WINDOW_S = 6 * 3600      # 反馈归因窗口
DISTILL_THRESHOLD = 2.0
# rollout 静置超过此时长视为会话已死:其未完成轮定性为「放弃」,以 abandoned episode 收负知识。
# 不能太短——thread/resume 可以隔很久续写同一 rollout;24h 是保守落点(放弃学习不赶时间)。
ABANDON_AFTER_S = 24 * 3600


def ledger_path(name: str) -> str:
    """与 episodes.jsonl 同目录的派生账本(回合层、任务层);跟随 EPISODES,测试改一处即隔离。"""
    return os.path.join(os.path.dirname(EPISODES), name)


def now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def log(line: str) -> None:
    os.makedirs(EVOLVE, exist_ok=True)
    with open(LOG, "a", encoding="utf-8") as f:
        f.write(f"{now_iso()} {line}\n")


# ── state ────────────────────────────────────────────────────────────────────
class StaleStateError(RuntimeError):
    """state.json 还是旧的会话级 schema,需要先 rebuild 重建成轮级账本。"""


def new_state() -> dict:
    """创建 turn 级固结状态；所有捕获 watermark 都以真实 turn_id 为准。"""
    return {
        "schema": STATE_SCHEMA,
        "processed_turns": [],
        "rollout_versions": {},
        "fb_offset": 0,
        "distilled": {},
        "suspect_episodes": [],
        "last_run": None,
    }


def load_state() -> dict:
    """读取轮级 schema 状态，并用已落盘 episode 对账 turn watermark。"""
    if os.path.exists(STATE):
        with open(STATE, encoding="utf-8") as f:
            s = json.load(f)
    else:
        s = new_state()
    if s.get("schema") != STATE_SCHEMA:
        raise StaleStateError("evolve state 是旧的会话级账本；需要 rebuild 重建")
    # capture() 先追加 episode、main() 末尾才存 state；崩溃后据 turn_id 对账避免重复。
    if os.path.exists(EPISODES):
        seen = set(s.get("processed_turns", []))
        with open(EPISODES, encoding="utf-8") as episode_file:
            for line in episode_file:
                line = line.strip()
                if not line:
                    continue
                try:
                    row = json.loads(line)
                except Exception:
                    continue
                turn_id = row.get("turn_id")
                if not turn_id:
                    # 账本混入旧的会话级行(典型:手删 state.json 而旧 episodes.jsonl 还在):
                    # 新旧两种行同时计数会虚高频次/价值分,交给自动 rebuild 从 rollout 重建干净账本。
                    raise StaleStateError("episodes.jsonl 混有旧的会话级行；需要 rebuild 重建")
                seen.add(turn_id)
        if seen and not os.path.exists(ledger_path("turns.jsonl")):
            # 回合层之前的账本没有纯聊天轮与线程序号,任务层串不起上下文:重建一次补齐
            raise StaleStateError("缺少 turns.jsonl 回合层账本；需要 rebuild 重建")
        s["processed_turns"] = sorted(seen)
    # 纯聊天轮只落在回合层账本里,同样按 turn_id 对账
    if os.path.exists(ledger_path("turns.jsonl")):
        seen = set(s.get("processed_turns", []))
        with open(ledger_path("turns.jsonl"), encoding="utf-8") as turn_file:
            for line in turn_file:
                try:
                    turn_id = json.loads(line).get("turn_id")
                except ValueError:
                    continue
                if turn_id:
                    seen.add(turn_id)
        s["processed_turns"] = sorted(seen)
    return s


def save_state(s: dict) -> None:
    s["last_run"] = now_iso()
    tmp = STATE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(s, f, ensure_ascii=False, indent=1)
    os.replace(tmp, STATE)


def load_episodes() -> list[dict]:
    out = []
    if os.path.exists(EPISODES):
        for line in open(EPISODES, encoding="utf-8"):
            line = line.strip()
            if line:
                try:
                    out.append(json.loads(line))
                except Exception:
                    continue
    return out


def _exclude_disabled_episodes(episodes: list[dict]) -> list[dict]:
    """剔除已关闭记忆生成的会话产出的 episode，避免后续蒸馏、实体与画像消费。"""
    disabled_ids, disabled_paths = turns.disabled_memory_threads()
    if not disabled_ids and not disabled_paths:
        return episodes
    out = []
    for ep in episodes:
        tid = ep.get("thread_id") or ""
        spath = ep.get("session_path") or ""
        if (tid and tid in disabled_ids) or turns.is_path_disabled(spath, disabled_paths):
            continue
        out.append(ep)
    return out


# ── ① 捕获(增量)────────────────────────────────────────────────────────────
def capture(state: dict, all_sources: bool, session_paths: list[str] | None = None) -> int:
    """捕获新增完整 turn；同一 rollout 后续追加任务时按版本重读、按 turn_id 去重。"""
    done = set(state.get("processed_turns", []))
    abandoned = set(state.get("abandoned_turns", []))
    upgrades: dict = {}   # 复活通道:episode_id → 完成版 episode
    turn_upgrades: dict = {}   # 复活通道:turn_id → 完成版回合记录
    versions: dict = state.setdefault("rollout_versions", {})
    disabled_ids, disabled_paths = turns.disabled_memory_threads()
    # 修剪已删除 rollout 的版本水位:该表只增不减会让 state.json 随历史无限膨胀
    # (长路径字符串是大头);文件没了就永远不会再被扫到,水位可以安全丢弃。
    for stale_path in [p for p in versions if not os.path.exists(p)]:
        del versions[stale_path]
    new = 0
    paths = session_paths
    if paths is None:
        paths = turns.rollout_paths(SESSIONS)
    for p in sorted(paths):
        version = turns.rollout_version(p)
        if version is None or versions.get(p) == version:
            continue
        trace = turns.load_rollout(p)
        if trace is None:
            continue
        if (not all_sources and not trace.is_real) or not trace.memory_enabled or (
            trace.session_id and trace.session_id in disabled_ids
        ) or turns.is_path_disabled(p, disabled_paths):
            versions[p] = version
            continue
        try:
            session_dead = (time.time() - os.stat(p).st_mtime) > ABANDON_AFTER_S
        except OSError:
            session_dead = False
        deferred = False
        for turn in trace.turns:
            prev_turn_id = trace.turns[turn.index - 1].turn_id if turn.index else None
            if turn.turn_id in done:
                # 复活通道:先前按「会话已死」定性为放弃的轮,后来真的补上了完成标记
                # (典型:机器睡眠 mtime 停走,唤醒瞬间 pipeline 抢先定性,任务随后恢复
                # 完成)→ 完成版原地替换旧行:负知识撤销、成功路径入账,实战信号放行重计。
                if turn.completed and turn.turn_id in abandoned:
                    episode = episode_from_turn(turn)
                    if episode:
                        upgrades[episode["episode_id"]] = episode
                        turn_upgrades[turn.turn_id] = turn_record(
                            turn, prev_turn_id, episode["episode_id"], abandoned=False)
                        abandoned.discard(turn.turn_id)
                continue
            if turn.completed:
                episode = episode_from_turn(turn)
            elif session_dead:
                episode = episode_from_turn(turn, abandoned=True)
                if episode:
                    abandoned.add(turn.turn_id)
            else:
                deferred = True   # 轮次可能还在进行,等 rollout 追加或会话死透再定性
                continue
            if episode:
                st.append_episode(episode, EPISODES)
                new += 1
            if turn.prompt:
                episode_id = episode["episode_id"] if episode else None
                st.append_episode(turn_record(turn, prev_turn_id, episode_id,
                                              abandoned=not turn.completed), ledger_path("turns.jsonl"))
            done.add(turn.turn_id)
        if not deferred:
            # 有轮次悬而未决时不落版本水位,下轮重读该文件(否则静置死亡的会话永不再被扫)
            versions[p] = version
    if upgrades:
        replaced = st.replace_episodes(upgrades, EPISODES)
        for eid, episode in upgrades.items():
            if eid not in replaced:   # 放弃时没产出行(极端)→ 完成版直接入账
                st.append_episode(episode, EPISODES)
            new += 1   # 复活也是新学到的内容
    if turn_upgrades:
        replaced = st.replace_episodes(turn_upgrades, ledger_path("turns.jsonl"), key="turn_id")
        for turn_id, row in turn_upgrades.items():
            if turn_id not in replaced:
                st.append_episode(row, ledger_path("turns.jsonl"))
    state["processed_turns"] = sorted(done)
    state["abandoned_turns"] = sorted(abandoned)
    return new


# ── ② 信号摄取(thumbs → episode 归因)───────────────────────────────────────
KERNEL_FACTS = os.path.join(EVOLVE, "kernel-facts.jsonl")
# 后台工具的 app-server 以 session-source=exec 起,其回合永远配不上岛上轮次
BACKGROUND_SESSION_SOURCE = "Exec"
# 一轮多条的事实按出现序累积;轮转或重建后重读到同一条时按这些键去重
LIST_FACT_KEYS = {"tool_call": ("call_id",), "tool_sandbox": ("call_id", "outcome")}
KF_PENDING_CAP = 2000
KF_BACKGROUND_THREADS_CAP = 500


def _put_fact(bucket: dict, kind: str, data) -> None:
    """把一条事实写进某轮的事实桶:单值类覆盖,列表类按键去重追加。"""
    keys = LIST_FACT_KEYS.get(kind)
    if keys is None:
        bucket[kind] = data
        return
    rows = bucket.setdefault(kind, [])
    ident = tuple((data or {}).get(k) for k in keys)
    if all(tuple(r.get(k) for k in keys) != ident for r in rows):
        rows.append(data)


def ingest_kernel_facts(state: dict, episodes: list[dict]) -> dict:
    """读内核第一手事实(kernel-facts.jsonl)增量,按 turn_id 记账并挂回 episode。

    这些量此前只能从 rollout 散文反推:工具调用分类计数与逐次结果、token 用量、生效配置、
    结构化错误、skill 调用频次。内核是从结构化事件直接数的,不用正则猜。

    与 feedback/approvals 同一套字节偏移 watermark;文件轮转后旧偏移失效则从头重读。
    已捕获的轮次(含纯聊天轮)都记账,供任务层使用;后台线程的事实整条丢弃。
    """
    res = {"read": 0, "attached": 0, "orphan": 0, "background": 0}
    facts: dict = state.setdefault("kernel_facts", {})
    by_turn = {ep.get("turn_id"): ep for ep in episodes if ep.get("turn_id")}
    # episode 行不带事实:已入账的每轮重新挂回,否则只有入账那一轮的内存里看得见
    for turn, bucket in facts.items():
        if turn in by_turn:
            by_turn[turn]["kernel_facts"] = bucket
    if not os.path.exists(KERNEL_FACTS):
        return res
    with open(KERNEL_FACTS, "rb") as handle:
        start = state.get("kf_offset", 0)
        if start > os.fstat(handle.fileno()).st_size:
            start = 0   # 轮转过 → 旧偏移失效,从头重读(否则新数据永不被消费)
        handle.seek(start)
        chunk = handle.read()
        state["kf_offset"] = handle.tell()
    rows = list(state.get("kf_pending") or [])
    for line in chunk.decode("utf-8", "replace").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rows.append(json.loads(line))
        except ValueError:
            continue
        res["read"] += 1

    background = list(state.get("kf_background_threads") or [])
    known = set(background)
    for row in rows:
        data = row.get("data") or {}
        thread = row.get("thread_id") or ""
        if (row.get("kind") == "turn_resolved_config" and thread and thread not in known
                and data.get("session_source") == BACKGROUND_SESSION_SOURCE):
            known.add(thread)
            background.append(thread)

    captured = set(state.get("processed_turns", []))
    thread_facts: dict = state.setdefault("thread_facts", {})
    still = []
    for row in rows:
        thread = row.get("thread_id") or ""
        kind = row.get("kind")
        if thread in known:
            res["background"] += 1
            continue
        turn = row.get("turn_id")
        if not turn:
            if thread and kind:   # 线程级事实(记忆抽取)不属于任何一轮
                thread_facts.setdefault(thread, {})[kind] = row.get("data")
            continue
        if turn not in by_turn and turn not in captured:
            # 事实先于轮次捕获落盘是常态(要等会话写完 rollout):暂存,下轮再认领
            still.append(row)
            continue
        bucket = facts.setdefault(turn, {})
        _put_fact(bucket, kind, row.get("data"))
        if turn in by_turn:
            by_turn[turn]["kernel_facts"] = bucket
        res["attached"] += 1
    res["orphan"] = len(still)
    # 攒太久说明那条 turn 永远不会出现(会话被丢弃),别无界增长
    state["kf_pending"] = still[-KF_PENDING_CAP:]
    state["kf_background_threads"] = background[-KF_BACKGROUND_THREADS_CAP:]
    return res


def ingest_feedback(state: dict, episodes: list[dict]) -> tuple[int, int]:
    """读 feedback.jsonl 增量(fb_offset),归因到 episode。
    返回 (新信号数, 新可疑episode数)。👎→可疑(不蒸馏);👍→价值加权。"""
    if not os.path.exists(FEEDBACK):
        return 0, 0
    by_kw: dict = {}
    for ep in episodes:
        by_kw.setdefault(keyword(ep.get("intent_raw", "")), []).append(ep)

    n_sig, n_suspect = 0, 0
    boosts: dict = state.setdefault("thumb_boost", {})   # JSON 往返后恒为 dict,非 Counter
    suspects = set(state.get("suspect_episodes", []))
    by_turn = {ep.get("turn_id"): ep for ep in episodes if ep.get("turn_id")}
    turn_feedback: dict = state.setdefault("turn_feedback", {})
    with open(FEEDBACK, "rb") as f:
        start = state.get("fb_offset", 0)
        if start > os.fstat(f.fileno()).st_size:
            start = 0   # 文件被截断/轮转 → 旧偏移失效,从头重读(否则新数据永不被消费)
        f.seek(start)
        chunk = f.read()
        state["fb_offset"] = f.tell()
    for line in chunk.decode("utf-8", errors="replace").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            fb = json.loads(line)
        except Exception:
            continue
        thumb = fb.get("thumb", 0)
        turn_id = fb.get("turn_id")
        if turn_id:
            # 岛写入时带回合 ID:精确归因,以最后一次点击为准(含撤回)
            if thumb:
                turn_feedback[turn_id] = thumb
            else:
                turn_feedback.pop(turn_id, None)
            exact = by_turn.get(turn_id)
            if exact is None:
                continue   # 纯聊天轮没有 episode,只记回合反馈
            n_sig += 1
            eid = exact["episode_id"]
            if thumb < 0:
                n_suspect += eid not in suspects
                suspects.add(eid)
                boosts.pop(eid, None)
            else:
                suspects.discard(eid)
                if thumb > 0:
                    boosts[eid] = 1
                else:
                    boosts.pop(eid, None)
            continue
        if thumb == 0:
            continue   # 撤回
        ts = score.parse_ts(fb.get("ts", "")) or 0
        kw = keyword(fb.get("intent", ""))
        best, best_dt = None, FB_MATCH_WINDOW_S
        for ep in by_kw.get(kw, []):
            ep_ts = score.parse_ts(ep.get("created_at", "")) or 0
            dt = abs(ts - ep_ts)
            if dt < best_dt:
                best, best_dt = ep, dt
        if best is None:
            continue
        n_sig += 1
        eid = best["episode_id"]
        if thumb < 0:
            if eid not in suspects:
                suspects.add(eid)
                n_suspect += 1
        else:
            boosts[eid] = boosts.get(eid, 0) + 1
    state["suspect_episodes"] = sorted(suspects)
    return n_sig, n_suspect


# ── ③ 触发 + 蒸馏(thumb 感知)──────────────────────────────────────────────
def collect_distill_queue(state: dict, episodes: list[dict]) -> list[dict]:
    """选出值得花一次模型调用的轨迹。产不产技能、产成什么样,由对抗式蒸馏的模型按
    skill_extraction.md 判定;这里只挑值得花这次调用的。"""
    freq = Counter(ep["intent_norm"] for ep in episodes)
    suspects = set(state.get("suspect_episodes", []))
    boosts = state.get("thumb_boost", {})
    distilled: dict = state.setdefault("distilled", {})
    queue: list[dict] = []
    seen_slug: dict = {}
    for ep in episodes:
        if not sg.is_struggle_success(ep):
            continue
        if ep["episode_id"] in suspects:
            continue   # 用户点过 👎:看似成功实则可疑,不蒸馏
        f_eff = freq[ep["intent_norm"]] + 2 * boosts.get(ep["episode_id"], 0)
        value = sg.value_score(ep, f_eff)
        if value < DISTILL_THRESHOLD:
            continue
        slug = ep["intent_norm"]
        if distilled.get(slug, -1.0) >= value or seen_slug.get(slug, -1.0) >= value:
            continue   # 同意图只送最高价值的那条(induction:别让弱样本覆盖强样本)
        ok, _why = dz.worth_distilling(ep)
        if not ok:
            continue
        seen_slug[slug] = value
        queue.append(ep)
    return queue


# 基础设施性失败(超时/进程起不来)与模型的判断无关,值得重试;但要封顶,否则一条永远
# 起不来的轨迹会每轮吃掉一个名额。
DISTILL_MAX_ATTEMPTS = 2
_RETRIABLE = ("timeout", "turn-fail")


def distill_episodes(state: dict, queue: list[dict]) -> dict:
    """把轨迹逐条交给对抗式蒸馏。每条处理完立即落盘水位——模型调用要几分钟,
    攒到 run() 末尾才存盘,中途死掉会把已烧掉的调用记录一并丢失。"""
    res = {"queued": 0, "attempted": 0, "skill": 0,
           "none": 0, "timeout": 0, "empty": 0, "parse-fail": 0, "failed": 0}
    if not queue:
        return res
    done = set(state.setdefault("skill_distilled", []))
    tries: dict = state.setdefault("skill_distill_tries", {})
    todo = [ep for ep in queue
            if ep.get("episode_id") not in done
            and tries.get(ep.get("episode_id"), 0) < DISTILL_MAX_ATTEMPTS]
    res["queued"] = len(todo)
    if not todo:
        return res
    app_server_bin = rf.find_app_server(HERE)
    if not app_server_bin:
        res["skipped"] = "wai-app-server 不可用"
        return res
    for ep in todo[: rf.MAX_PER_RUN]:
        eid = ep.get("episode_id")
        res["attempted"] += 1
        tries[eid] = tries.get(eid, 0) + 1
        outcome = rf.distill_from_episode(ep, app_server_bin)
        res[outcome if outcome in res else "failed"] += 1
        if outcome not in _RETRIABLE:
            done.add(eid)
        state["skill_distilled"] = sorted(x for x in done if x)
        save_state(state)   # 立即落盘:下一条又是几分钟的模型调用
    return res


# ── ⑨ evolve skill 成效校验 ──────────────────────────────────────────────────
SKILL_MIN_SAMPLES = 2                              # 少于这么多可判样本不下结论
_STRUGGLING = {"struggle_success", "struggle_fail"}
_SMOOTH = {"clean_success", "minor"}               # abandoned 语义含混,两边都不算


def _iso_ts(s: str) -> float:
    try:
        return datetime.fromisoformat((s or "").replace("Z", "+00:00")).timestamp()
    except Exception:
        return 0.0


def _skill_intents(meta: dict, by_id: dict) -> set:
    """skill → 它治的 intent_norm 集合。合并过的 skill 会覆盖多个意图,故收字符串也收列表。
    meta 里没有(origin 键之前落的)就按 source `evolve:<episode_id>` 回查 episode。"""
    raw = meta.get("intent")
    if raw:
        return {raw} if isinstance(raw, str) else set(raw)
    src = meta.get("source", "")
    ep = by_id.get(src[len("evolve:"):]) if src.startswith("evolve:") else None
    got = (ep or {}).get("intent_norm", "")
    return {got} if got else set()


def score_evolve_skills(state: dict, episodes: list[dict]) -> dict:
    """采纳后的成效判据:**同意图是否还在挣扎**。

    skill 是 prose 注入,事件流里没有 skill_id,精确归因做不到。但这条 skill 的目的就是
    让下次不再摸索——直接测这个即可,零新埋点。观察窗从 `promoted_at`(采纳时刻)起算,
    否则会拿采纳前的旧数据倒推因果。用户 👎 过的轮(suspect_episodes)一票否决。"""
    res = {"scored": 0, "verified": 0, "needs_refine": 0}
    by_id = {e["episode_id"]: e for e in episodes}
    suspects = set(state.get("suspect_episodes", []))
    for meta in sks.list_adopted():
        if meta.get("origin") != sks.ORIGIN_EVOLVE or meta.get("status") == "verified":
            continue
        intents = _skill_intents(meta, by_id)
        start = _iso_ts(meta.get("promoted_at", ""))
        if not intents or not start:
            continue
        judged = [e for e in episodes
                  if e.get("intent_norm") in intents
                  and _iso_ts(e.get("created_at", "")) > start
                  and e.get("outcome") in (_STRUGGLING | _SMOOTH)]
        if len(judged) < SKILL_MIN_SAMPLES:
            continue
        res["scored"] += 1
        bad = [e for e in judged
               if e.get("outcome") in _STRUGGLING or e["episode_id"] in suspects]
        if bad:
            meta["needs_refine"] = True
            sks.save_meta(meta["slug"], meta)
            res["needs_refine"] += 1
        else:
            sks.promote(meta["slug"], by="score", to="verified")
            res["verified"] += 1
    return res


# ── ⑤c 组合(连招)+ 实体 ─────────────────────────────────────────────────────
def learn_routines_entities(episodes: list[dict]) -> tuple[int, int]:
    routines = rt.mine(episodes)
    rt.write(routines)
    ents = en.extract(episodes)
    en.write(ents)
    return len(routines), len(ents)


# ── ⑤d 大脑:模型固结「关于你」(profile)──────────────────────────────────────
def learn_profile(state: dict, episodes: list[dict]) -> dict:
    """跨会话把用户原话固结成 profile.jsonl(唯一真相源)。使用后台摘要 Provider；
    调用失败保留水位。增量 watermark + 置信封顶 + 语义去重三道闸防回声放大。"""
    app_server_bin = rf.find_app_server(HERE)
    if not app_server_bin:
        return {"skipped": "wai-app-server 不可用"}
    return pfl.distill(state, episodes, app_server_bin)


# ── ⑤e 个人向量库:把 profile/entities 写成向量(embedding 的 PRODUCER)──────────
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "runtime"))
from learned_paths import learned_dir  # noqa: E402

SKYSIGHT_ROOT = learned_dir("skysight", "WAI_SKYSIGHT_ROOT")


def _skysight_streams() -> list[tuple[str, str, str, int]]:
    """O3:skysight 的内容/事件记忆流(O1 蒸馏产物,90 天)→ (id, kind, text, unix_ts)。
    id = 前缀 + sha1(text):同款条目跨窗去重;行随 rollup 轮转消失 → want 不含 →
    prune_except 自动清理,生命周期零额外代码。文本源自被动观察 = 非受信证据,
    入库**仅供 recall 检索**,不进任何注入面。"""
    import hashlib
    out = []
    for fname, prefix, kind in (("media.jsonl", "md_", "media"),
                                ("notables.jsonl", "nb_", "notable")):
        try:
            with open(os.path.join(SKYSIGHT_ROOT, fname), encoding="utf-8") as f:
                for line in f:
                    try:
                        o = json.loads(line)
                    except Exception:
                        continue
                    text = str(o.get("text", "")).strip()
                    if not text:
                        continue
                    try:
                        ts = int(datetime.fromisoformat(
                            str(o.get("ts", "")).replace("Z", "+00:00")).timestamp())
                    except Exception:
                        ts = 0
                    out.append((prefix + hashlib.sha1(text.encode("utf-8")).hexdigest()[:10],
                                kind, text, ts))
        except FileNotFoundError:
            continue
    return out


INDEX_LOCK = os.path.join(EVOLVE, ".index.lock")
# 整表重建时的写入顺序:画像先、媒体最后,断在半路时最常用的先能搜
_KIND_ORDER = {"fact": 0, "entity": 1, "notable": 2, "media": 3}


def build_vector_index() -> dict:
    """profile.jsonl + entities.jsonl + skysight media/notables 流 → index.sqlite。
    只重算文本变化的条目(幂等),并 prune 掉已删除或随流轮转消失的条目。embedding 离线则跳过。
    换 embedding 后端(指纹变)时整表重算:逐批写入,进度记在 meta 的 embed_sig_pending,
    中途断了下次从断点续,全部写完才换上新指纹。向量库有自己的锁(.index.lock):学习管线、
    单独重建(--reindex)和 recall 触发的重建同一时刻只有一个在写,其余直接跳过。"""
    res = {"embedded": 0, "pruned": 0}
    os.makedirs(EVOLVE, exist_ok=True)
    lockf = open(INDEX_LOCK, "w")
    try:
        fcntl.flock(lockf, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        lockf.close()
        res["skipped"] = "另一个进程正在重建向量库"
        return res
    try:
        return _build_vector_index(res)
    finally:
        lockf.close()


def _pending_rebuild(sig: str) -> set:
    """上次没写完的整表重建里,已经按 sig 重算过的 id。"""
    try:
        p = json.loads(vx.get_meta("embed_sig_pending") or "{}")
    except Exception:
        return set()
    return set(p.get("ids", [])) if p.get("sig") == sig else set()


def _build_vector_index(res: dict) -> dict:
    import hashlib
    if not eb.available():
        res["skipped"] = "embedding 离线"
        return res
    facts = pfl.load()
    ents = en.load()
    # 期望入库的条目:fact 文本 = "key:value";entity 文本 = name
    want = {f["id"]: ("fact", f"{f['key']}:{f['value']}") for f in facts}
    for e in ents:
        eid = "en_" + hashlib.sha1(e["name"].encode("utf-8")).hexdigest()[:10]
        want[eid] = ("entity", e["name"])
    # O3:内容/事件记忆(「上周看的那个讲 X 的视频」经 recall 可召回)。
    stream_ts: dict[str, int] = {}
    for sid, kind, text, ts in _skysight_streams():
        want[sid] = (kind, text)
        stream_ts[sid] = ts
    have = vx.existing()   # {id: text}
    # 后端指纹(维度+端点+模型):换 embedding 模型时它会变 → 整表重算,杜绝新旧维度或
    # 向量空间混用。探活拿不到维度(sig 以 "0|" 开头,非常规网关)时不据此判变,避免空转。
    sig = eb.signature()
    backend_changed = not sig.startswith("0|") and vx.get_meta("embed_sig") != sig
    done = _pending_rebuild(sig) if backend_changed else set()
    if backend_changed:
        todo = [(i, kind, text) for i, (kind, text) in want.items()
                if not (i in done and have.get(i) == text)]
        res["rebuilt"] = True
    else:
        todo = [(i, kind, text) for i, (kind, text) in want.items() if have.get(i) != text]
    todo.sort(key=lambda t: _KIND_ORDER.get(t[1], len(_KIND_ORDER)))
    complete = True
    for start in range(0, len(todo), eb.BATCH):
        part = todo[start:start + eb.BATCH]
        vecs = eb.embed([t for _, _, t in part])
        if not vecs or len(vecs) != len(part):
            complete = False
            break
        res["embedded"] += vx.upsert([{"id": i, "kind": kind, "text": text, "vec": v,
                                       "updated_at": stream_ts.get(i, 0)}   # 流条目带原始时刻
                                      for (i, kind, text), v in zip(part, vecs)])
        if backend_changed:
            done.update(i for i, _, _ in part)
            vx.set_meta("embed_sig_pending", json.dumps({"sig": sig, "ids": sorted(done)}))
    if complete and backend_changed:
        vx.set_meta("embed_sig", sig)   # 全部写完才换指纹;没写完下次按 pending 续
        vx.delete_meta("embed_sig_pending")
    if not complete:
        res["partial"] = True
    # 删除的条目随之清理;知识库页面块(wiki:)由 wiki/wk_search.sync_index 自己维护,不在此 prune
    keep = set(want.keys()) | {i for i in have if i.startswith("wiki:")}
    res["pruned"] = vx.prune_except(keep)
    return res


def reindex_wiki() -> dict:
    """知识库页面块的向量(wk_search.sync_index,自带指纹判断);知识库未启用时跳过。"""
    wiki_dir = os.path.abspath(os.path.join(HERE, "..", "wiki"))
    if not os.path.isdir(wiki_dir):
        return {"skipped": "未找到 tools/wiki"}
    if wiki_dir not in sys.path:
        sys.path.append(wiki_dir)
    try:
        import wk_common
        if not wk_common.load_config().get("enabled"):
            return {"skipped": "知识库未启用"}
        import wk_search
        return wk_search.sync_index()
    except Exception as e:
        log(f"wiki 向量重建失败: {e!r}")
        return {"error": repr(e)}


# ── ⑤½ 知识库 ──────────────────────────────────────────────────────────────
def run_wiki(no_model: bool = False) -> dict:
    """知识库一轮维护(tools/wiki/wk_run)。在本轮已持有的 .lock 内跑;知识库未启用时零开销返回。
    任何异常只记日志,绝不拖垮 evolve 主流程。"""
    wiki_dir = os.path.abspath(os.path.join(HERE, "..", "wiki"))
    if not os.path.isdir(wiki_dir):
        return {"skipped": "未找到 tools/wiki"}
    if wiki_dir not in sys.path:
        sys.path.append(wiki_dir)
    try:
        import wk_run
        res = wk_run.run_round(no_model=no_model)
    except Exception as e:
        log(f"wiki 维护失败: {e!r}")
        return {"error": repr(e)}
    if "skipped" not in res:
        cons = res.get("consume") or {}
        log(f"wiki merged={cons.get('merged', 0)} rejected={cons.get('rejected', 0)} "
            f"held={cons.get('held', 0)} failed={cons.get('failed', 0)} "
            f"ingest={res.get('ingest')} distill={res.get('distill')} mirror={res.get('mirror')}")
    return res


# ── ⑥ 渲染 + 状态 ───────────────────────────────────────────────────────────
def render_cookbook() -> int:
    """重写 COOKBOOK(画像快照 + 常用实体);返回画像条数。"""
    seq = pfl.last_seq()   # 先取序号再读画像,见 render 的 profile_seq
    profile = pfl.load()
    text = rd.render(entities=en.load(), profile=profile, profile_seq=seq)
    rd.write_atomic(os.path.join(EVOLVE, "COOKBOOK.md"), text)
    refresh_memory_summary()
    return len(profile)


def refresh_memory_summary() -> None:
    """重写内核注入的记忆摘要。写不成只记日志,不挡学习一轮。"""
    try:
        import memory_summary
        memory_summary.write(EVOLVE)
    except Exception as e:  # noqa: BLE001
        log(f"memory summary failed: {e!r}")


def _skill_counts() -> dict:
    """evolve 产的 skill 三态计数(草稿与已采纳都被内核加载)。"""
    out = {"draft": 0, "adopted": 0, "verified": 0}
    try:
        names = os.listdir(sks.SKILLS)
    except FileNotFoundError:
        return out
    for name in names:
        m = sks.read_meta(name) if not name.startswith(".") else None
        if m and m.get("origin") == sks.ORIGIN_EVOLVE:
            out[m.get("status", "draft")] = out.get(m.get("status", "draft"), 0) + 1
    return out


def write_status(state: dict, episodes: list[dict], run: dict) -> dict:
    status = {
        "last_run": now_iso(),
        "episodes": len(episodes),
        "struggle_success": sum(1 for e in episodes if sg.is_struggle_success(e)),
        "suspects": len(state.get("suspect_episodes", [])),
        "skills": _skill_counts(),
        "profile": len(pfl.load()),
        "embedding": "online" if eb.available() else "offline",
        "this_run": run,
    }
    tmp = STATUS + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(status, f, ensure_ascii=False, indent=1)
    os.replace(tmp, STATUS)
    return status


def print_status() -> None:
    if not os.path.exists(STATUS):
        print("还没跑过 pipeline。先 ./pipeline.py")
        return
    s = json.load(open(STATUS, encoding="utf-8"))
    print(f"wai 自进化状态  (上次运行 {s['last_run']})")
    print(f"  episodes     : {s['episodes']}(挣扎→成功 {s['struggle_success']} · 可疑 {s['suspects']})")
    sk = s.get("skills", {}) or {}
    print(f"  skills       : 草稿 {sk.get('draft',0)} · 已采纳 {sk.get('adopted',0)} · ✅verified {sk.get('verified',0)}"
          f"(会话蒸馏,采纳后由内核原生加载)")
    print(f"  关于你       : {s.get('profile', 0)} 条事实(profile.jsonl,跨会话固结的「学到的关于你」)")
    print(f"  embedding    : {s.get('embedding', 'offline')}(在线则向量库 index.sqlite 自动建/检索;见 vindex.py)")
    t = s.get("this_run", {})
    p = t.get("profile", {}) or {}
    ix = t.get("indexed", {}) or {}
    print(f"  上轮动作     : 新episode {t.get('captured',0)} · 信号 {t.get('signals',0)} · 新技能草稿 {t.get('distilled',0)}"
          f" · 连招 {t.get('routines',0)} · 实体 {t.get('entities',0)}"
          f" · 关于你[+{p.get('added',0)}/并{p.get('merged',0)}] · 向量[+{ix.get('embedded',0)}]")


# ── main ─────────────────────────────────────────────────────────────────────
def main():
    ap = argparse.ArgumentParser(description="自进化闭环:一次调用 = 一轮固结")
    ap.add_argument("--quiet", action="store_true", help="不打印(island 后台用),只写 log")
    ap.add_argument("--status", action="store_true", help="只看状态")
    ap.add_argument("--no-refine", action="store_true", help="跳过模型精炼(不调网关)")
    ap.add_argument("--no-profile", action="store_true", help="跳过「关于你」模型固结(不调网关)")
    ap.add_argument("--render-only", action="store_true", help="只重建 COOKBOOK,不学习、不调模型")
    ap.add_argument("--all-sources", action="store_true", help="也学非 island 轨迹")
    ap.add_argument("--no-wiki", action="store_true", help="跳过知识库维护(tools/wiki)")
    ap.add_argument("--reindex", action="store_true",
                    help="只按当前 embedding 模型补齐或重建向量库(换模型后由岛和 recall 触发)")
    ap.add_argument("--summary-only", action="store_true",
                    help="只重写内核注入的记忆摘要(岛在设置变化时调,不等学习锁)")
    ap.add_argument("--extract-only", action="store_true",
                    help="只跑记忆 Phase 1 抽取(岛每小时一次,不看 6 小时自动化开关)")
    args = ap.parse_args()

    if args.status:
        print_status()
        return

    if args.summary_only:
        refresh_memory_summary()
        return

    if args.extract_only:
        # 不拿学习管线的 .lock:抽取有自己的锁,只写内核的 memories 库
        if os.environ.get("WAI_MEMORIES_EXTRACT") == "1":
            import extract
            log(f"memories extract {json.dumps(extract.run(log), ensure_ascii=False)}")
        return

    if args.reindex:
        # 不拿学习管线的 .lock:向量库有自己的锁,长时间重建不挡学习一轮
        res = build_vector_index()
        res["wiki"] = reindex_wiki()
        log(f"reindex {json.dumps(res, ensure_ascii=False)}")
        if not args.quiet:
            print(json.dumps(res, ensure_ascii=False))
        return

    os.makedirs(EVOLVE, exist_ok=True)
    lockf = open(os.path.join(EVOLVE, ".lock"), "w")
    try:
        lock_mode = fcntl.LOCK_EX if args.render_only else fcntl.LOCK_EX | fcntl.LOCK_NB
        fcntl.flock(lockf, lock_mode)
    except OSError:
        lockf.close()
        if not args.quiet:
            print("另一轮 pipeline 正在跑,跳过。")
        return

    if args.render_only:
        try:
            rendered = render_cookbook()
            log(f"render-only profile={rendered}")
            if not args.quiet:
                print(f"COOKBOOK 已重建(画像 {rendered} 条)")
        finally:
            lockf.close()
        return

    t0 = time.time()
    try:
        state = load_state()
    except StaleStateError:
        # 升级路径:老安装的 state 还是旧的会话级账本。island 后台拉起时 stdout/stderr 全被
        # 丢弃,靠 raise 提示用户手跑 rebuild 等于静默死亡 → 在已持有的 .lock 内自动重建一次。
        log("state schema 过期(会话级旧账本),自动重建")
        import rebuild
        try:
            info = rebuild.rebuild(EVOLVE, SESSIONS, args.all_sources, lock=False)
        except Exception as e:
            log(f"自动 rebuild 失败: {e!r}")
            raise
        log(f"自动 rebuild 完成: episodes={info['episodes']} backup={info['backup']}")
        state = load_state()
    run: dict = {}

    run["captured"] = capture(state, args.all_sources)
    episodes = _exclude_disabled_episodes(load_episodes())
    run["signals"], run["new_suspects"] = ingest_feedback(state, episodes)
    run["kernel_facts"] = ingest_kernel_facts(state, episodes)
    run["tasks"] = tk.build(os.path.dirname(EPISODES), state, episodes)
    _queue = collect_distill_queue(state, episodes)
    run["skill_distill"] = {} if args.no_refine else distill_episodes(state, _queue)
    run["distilled"] = run["skill_distill"].get("skill", 0)
    run["skill_score"] = score_evolve_skills(state, episodes)
    run["routines"], run["entities"] = learn_routines_entities(episodes)
    run["profile"] = {} if args.no_profile else learn_profile(state, episodes)
    run["indexed"] = build_vector_index()
    run["rendered"] = render_cookbook()
    run["wiki"] = {} if args.no_wiki else run_wiki(no_model=args.no_refine)
    refresh_memory_summary()   # 知识库这一轮可能收了新页面
    run["secs"] = round(time.time() - t0, 1)

    save_state(state)
    write_status(state, episodes, run)
    sd = run.get("skill_distill") or {}
    tasks = run.get("tasks") or {}
    log(f"run captured={run['captured']} signals={run['signals']} distilled={run['distilled']} "
        f"tasks={tasks.get('tasks', 0)}[multi={tasks.get('multi_turn', 0)} "
        f"uncertain={tasks.get('uncertain', 0)}] "
        f"skilldistill={sd.get('attempted',0)}/{sd.get('queued',0)}"
        f"[skill={sd.get('skill',0)} none={sd.get('none',0)} "
        f"timeout={sd.get('timeout',0)} empty={sd.get('empty',0)} "
        f"parsefail={sd.get('parse-fail',0)} failed={sd.get('failed',0)}] "
        f"profile={run['rendered']} secs={run['secs']}")
    if not args.quiet:
        print(f"一轮固结完成({run['secs']}s):新episode {run['captured']} · 信号 {run['signals']}"
              f" · 任务 {tasks.get('tasks', 0)}(多轮 {tasks.get('multi_turn', 0)})"
              f" · 新蒸馏 {run['distilled']}"
              f" · 交模型 {sd.get('attempted',0)}/{sd.get('queued',0)}"
              f"(skill {sd.get('skill',0)} · 拒蒸 {sd.get('none',0)}"
              f" · 超时 {sd.get('timeout',0)} · 空 {sd.get('empty',0)}"
              f" · 解析失败 {sd.get('parse-fail',0)} · 其它失败 {sd.get('failed',0)})"
              f" · COOKBOOK 画像 {run['rendered']} 条")
        print_status()

    # 记忆 Phase 1 抽取:在隔离的后台内核里跑,可能要几分钟,先放掉学习锁,不挡下一轮与 render-only。
    # 抽出的 raw_memory 下一轮由画像(sensor)与知识库的会话整理读。
    lockf.close()
    if os.environ.get("WAI_MEMORIES_EXTRACT") == "1" and not args.no_refine:
        import extract
        res = extract.run(log)
        log(f"memories extract {json.dumps(res, ensure_ascii=False)}")


if __name__ == "__main__":
    main()
