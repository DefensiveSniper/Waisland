#!/usr/bin/env python3
"""rebuild.py — 从原始 rollout 一次性重建轮级(turn)自进化派生数据。

保留用户治理数据(feedback/approvals)、现有 profile 与不可再生的水位(蒸馏、内核事实、
画像消费)；替换旧的会话级 episodes、routines、entities 和 state。旧派生数据只进入时间戳备份，
不再参与运行。
装载完成后立即重渲染 COOKBOOK/status，不给 bridge 留「失忆窗口」。
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import shutil
import tempfile
import time
from datetime import datetime, timezone

import entities as en
import episode as epm
import pipeline as pl
import routines as rt
import tasks as tk
import turns


DERIVED_FILES = ("episodes.jsonl", "turns.jsonl", "tasks.jsonl", "routines.jsonl", "entities.jsonl",
                 "state.json", "status.json", "COOKBOOK.md")


def _write_jsonl(path: str, rows: list[dict]) -> None:
    """原子写入一个 JSONL 派生文件。"""
    with open(path, "w", encoding="utf-8") as handle:
        for row in rows:
            handle.write(json.dumps(row, ensure_ascii=False) + "\n")


def _write_json(path: str, value: dict) -> None:
    """写入格式稳定的 JSON 状态文件。"""
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(value, handle, ensure_ascii=False, indent=1)


def _load_live_state(root: str) -> dict:
    """读取旧状态中仍需保留的 profile 消费 watermark。"""
    try:
        with open(os.path.join(root, "state.json"), encoding="utf-8") as handle:
            return json.load(handle)
    except Exception:
        return {}


def collect_turn_data(session_root: str, all_sources: bool
                      ) -> tuple[list[dict], list[dict], set[str], dict[str, str], set[str]]:
    """扫描所有 rollout，返回可学习 episodes、回合层记录、已定性 turn_id、文件版本与仍为
    「放弃」态的 turn_id(与 capture 同一套规则,含复活通道)。"""
    episodes: list[dict] = []
    turn_rows: list[dict] = []
    processed_turns: set[str] = set()
    versions: dict[str, str] = {}
    abandoned_idx: dict[str, int] = {}   # 仍为「放弃」态的 turn_id → episodes 下标
    turn_idx: dict[str, int] = {}        # turn_id → turn_rows 下标
    disabled_ids, disabled_paths = turns.disabled_memory_threads()
    for path in turns.rollout_paths(session_root):
        version = turns.rollout_version(path)
        trace = turns.load_rollout(path)
        if trace is None or (not all_sources and not trace.is_real) or not trace.memory_enabled or (
            trace.session_id and trace.session_id in disabled_ids
        ) or turns.is_path_disabled(path, disabled_paths):
            if version is not None:
                versions[path] = version
            continue
        try:
            session_dead = (time.time() - os.stat(path).st_mtime) > pl.ABANDON_AFTER_S
        except OSError:
            session_dead = False
        deferred = False
        for turn in trace.turns:
            prev_turn_id = trace.turns[turn.index - 1].turn_id if turn.index else None
            # 同一 turn 可能出现在 rollout 副本/续写文件里,按 turn_id 去重(与 capture 同约定)
            if turn.turn_id in processed_turns:
                # 复活通道:另一份副本已把该轮定性为放弃,本份里它真的完成了 → 完成版原地替换
                if turn.completed and turn.turn_id in abandoned_idx:
                    episode = epm.episode_from_turn(turn)
                    if episode:
                        episodes[abandoned_idx.pop(turn.turn_id)] = episode
                        if turn.turn_id in turn_idx:
                            turn_rows[turn_idx[turn.turn_id]] = epm.turn_record(
                                turn, prev_turn_id, episode["episode_id"], abandoned=False)
                continue
            if turn.completed:
                episode = epm.episode_from_turn(turn)
            elif session_dead:
                episode = epm.episode_from_turn(turn, abandoned=True)
                if episode:
                    abandoned_idx[turn.turn_id] = len(episodes)
            else:
                deferred = True   # 活会话的未完成轮悬置,留给后续 capture 定性
                continue
            processed_turns.add(turn.turn_id)
            if episode:
                episodes.append(episode)
            if turn.prompt:
                turn_idx[turn.turn_id] = len(turn_rows)
                turn_rows.append(epm.turn_record(turn, prev_turn_id,
                                                 episode["episode_id"] if episode else None,
                                                 abandoned=not turn.completed))
        if not deferred and version is not None:
            versions[path] = version
    episodes.sort(key=lambda item: (item.get("created_at", ""), item["episode_id"]))
    return episodes, turn_rows, processed_turns, versions, set(abandoned_idx)


def _backup_live(root: str, backup: str) -> None:
    """备份即将被替换的旧派生数据，但不把它们留在运行路径。"""
    os.makedirs(backup, exist_ok=True)
    for name in DERIVED_FILES:
        source = os.path.join(root, name)
        if os.path.isfile(source):
            shutil.copy2(source, os.path.join(backup, name))


def _load_legacy_ledger(root: str) -> list[dict]:
    """读取即将被替换的旧会话级账本(episodes.jsonl);读不了返回空。"""
    rows: list[dict] = []
    try:
        with open(os.path.join(root, "episodes.jsonl"), encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if line:
                    rows.append(json.loads(line))
    except Exception:
        return []
    return rows


def _map_legacy_profile_seen(previous: dict, old_rows: list[dict], episodes: list[dict]) -> list[str]:
    """把旧的会话级 profile 水位映射到轮级(按原话逐字对齐)。

    旧版大脑只读过每个会话的**第一句话**(旧账本行的 intent_raw)。仅当新 episode 的
    intent_raw 与它逐字相等才标已读(每会话至多一条)——用「首轮 episode」近似会在
    会话以纯聊天轮开头(不产 episode)时错标第 2 轮,那句话就永远进不了「关于你」。
    对不上宁可不标:大脑重读一遍有语义去重兜底,错标才是不可恢复的丢失。"""
    seen_ids = set(previous.get("profile_seen", []))
    consumed: dict[str, str] = {}
    for row in old_rows:
        if row.get("episode_id") in seen_ids and row.get("session_path"):
            consumed.setdefault(row["session_path"], row.get("intent_raw") or "")
    out: list[str] = []
    for ep in episodes:   # episodes 已按 created_at 排序,首个匹配即旧大脑读过的那句
        path = ep.get("session_path", "")
        if path in consumed and consumed[path] and ep.get("intent_raw") == consumed[path]:
            out.append(ep["episode_id"])
            del consumed[path]
    return sorted(out)


def _install_stage(root: str, stage: str) -> None:
    """把 staged 轮级派生数据替换进正式运行目录。"""
    for name in ("episodes.jsonl", "turns.jsonl", "routines.jsonl", "entities.jsonl", "state.json"):
        os.replace(os.path.join(stage, name), os.path.join(root, name))


def rebuild(root: str, session_root: str, all_sources: bool = False, lock: bool = True) -> dict:
    """在 pipeline 全局锁内完成轮级重建，并返回重建统计。

    lock=False 供 pipeline 升级路径复用:调用方已持有同一 .lock(flock 按打开文件描述计,
    同进程二次加锁也会死锁),此时不得重复加锁。"""
    os.makedirs(root, exist_ok=True)
    lockf = None
    if lock:
        lockf = open(os.path.join(root, ".lock"), "w")
        fcntl.flock(lockf, fcntl.LOCK_EX)
    stage = tempfile.mkdtemp(prefix=".rebuild-stage-", dir=root)
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    backup = os.path.join(root, "backups", f"legacy-session-{stamp}")
    try:
        previous = _load_live_state(root)
        # 旧的会话级账本仅在迁移时需要(profile 水位映射 + 墓碑换算),趁替换前读一次
        legacy = previous.get("schema") != pl.STATE_SCHEMA
        old_rows = _load_legacy_ledger(root) if legacy else []
        episodes, turn_rows, completed_turns, versions, abandoned = collect_turn_data(session_root, all_sources)
        state = pl.new_state()
        state["processed_turns"] = sorted(completed_turns)
        state["abandoned_turns"] = sorted(abandoned)
        state["rollout_versions"] = versions
        # 蒸馏水位按 episode_id / 意图记账,重建不改 id:不带过会把蒸馏过的轨迹整批再送模型
        state["distilled"] = previous.get("distilled", {})
        state["skill_distilled"] = previous.get("skill_distilled", [])
        state["skill_distill_tries"] = previous.get("skill_distill_tries", {})
        # 内核事实按 turn_id 记账,轮转出去的旧行重读不到;偏移不带,重读由列表键去重
        state["kernel_facts"] = previous.get("kernel_facts", {})
        state["thread_facts"] = previous.get("thread_facts", {})
        state["kf_background_threads"] = previous.get("kf_background_threads", [])
        if legacy:
            state["profile_seen"] = _map_legacy_profile_seen(previous, old_rows, episodes)
        else:
            # 已是轮级账本的重放:profile 真实消费过哪些轮,水位原样保留
            state["profile_seen"] = previous.get("profile_seen", [])
        state["profile_sensor_seen"] = previous.get("profile_sensor_seen", [])
        state["profile_skysight_seen"] = previous.get("profile_skysight_seen", [])
        pl.ingest_feedback(state, episodes)

        # 重建只还原派生态。技能需模型蒸馏,不在重建范围内。
        routines = rt.mine(episodes)
        entities = en.extract(episodes)

        _write_jsonl(os.path.join(stage, "episodes.jsonl"), episodes)
        _write_jsonl(os.path.join(stage, "turns.jsonl"), turn_rows)
        _write_jsonl(os.path.join(stage, "routines.jsonl"), routines)
        _write_jsonl(os.path.join(stage, "entities.jsonl"), entities)
        _write_json(os.path.join(stage, "state.json"), state)

        _backup_live(root, backup)
        _install_stage(root, stage)
        task_stats = tk.build(root, state, episodes)
        result = {
            "episodes": len(episodes),
            "turns": len(turn_rows),
            "tasks": task_stats["tasks"],
            "completed_turns": len(completed_turns),
            "routines": len(routines),
            "entities": len(entities),
            "backup": backup,
        }
        # bridge 每次启动都读 COOKBOOK.md 注入,装载后立即重渲染,不留失忆窗口。
        # render/status 走 pipeline 的全局 EVOLVE 路径,自定义 root(测试)时跳过。
        if os.path.realpath(root) == os.path.realpath(pl.EVOLVE):
            result["cookbook"] = pl.render_cookbook()
            pl.write_status(state, episodes, {"rebuild": {k: v for k, v in result.items() if k != "backup"}})
        return result
    finally:
        shutil.rmtree(stage, ignore_errors=True)
        if lockf is not None:
            fcntl.flock(lockf, fcntl.LOCK_UN)
            lockf.close()


def main() -> None:
    """解析命令行并执行一次轮级全量重建。"""
    parser = argparse.ArgumentParser(description="从原始 rollout 重建轮级自进化数据")
    parser.add_argument("--sessions", default=pl.SESSIONS)
    parser.add_argument("--all-sources", action="store_true")
    args = parser.parse_args()
    result = rebuild(pl.EVOLVE, os.path.expanduser(args.sessions), args.all_sources)
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
