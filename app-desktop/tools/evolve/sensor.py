"""sensor.py — 读 Codex memories「传感器」的产出(stage1_outputs.raw_memory)。

记忆架构:memories 当传感器,evolve 当大脑。岛开启传感器后(features.memories +
memories.generate_memories,且 use_memories=false 只写不注入),内核在每次会话启动时
对空闲 rollout 跑 Phase 1,用模型把那次会话抽成一段 raw_memory,落
~/.wai/memories_1.sqlite::stage1_outputs。这段比 episode 的 intent_raw(只有首句)
丰富得多 —— 是「整场会话里我观察到的关于用户的事」。

本模块只负责**只读**取出这些原始观测(只读连接,绝不写、绝不锁内核的库),按「线程号@抽取时
的线程更新时间」增量交给 profile.py 大脑做跨会话固结:同一条线程后来又聊了、被重抽,新的那份
照样交出去。传感器没开/库不存在/空 → 返回 [],大脑回退吃 episodes(优雅降级,不报错)。

上游:内核 wai-memories-write(Phase 1)
下游:profile.py(distill 优先吃 raw_memory)
"""
from __future__ import annotations

import os
import sqlite3

MEMORIES_DB = os.path.expanduser(
    os.environ.get("WAI_MEMORIES_DB", "~/.wai/memories_1.sqlite"))


def _state_db_path(state_db: str | None = None) -> str:
    return os.path.expanduser(state_db or os.environ.get("WAI_STATE_DB", "~/.wai/state_5.sqlite"))


def disabled_memory_threads(state_db: str | None = None) -> tuple[set[str], set[str]]:
    """从 state_5.sqlite 只读查询 memory_mode='disabled' 的线程 id 与 rollout 路径集合。"""
    path = _state_db_path(state_db)
    if not os.path.exists(path):
        return set(), set()
    try:
        con = sqlite3.connect(path, timeout=2.0)
        con.execute("PRAGMA query_only = ON")
    except sqlite3.Error:
        return set(), set()
    try:
        rows = con.execute(
            "SELECT id, rollout_path FROM threads WHERE memory_mode = 'disabled'"
        ).fetchall()
    except sqlite3.Error:
        return set(), set()
    finally:
        con.close()
    ids: set[str] = set()
    paths: set[str] = set()
    for tid, rpath in rows:
        if tid:
            ids.add(str(tid))
        if rpath:
            raw = str(rpath)
            expanded = os.path.expanduser(raw)
            paths.add(raw)
            paths.add(os.path.abspath(expanded))
            paths.add(os.path.realpath(expanded))
    return ids, paths


def is_path_disabled(path: str | None, disabled_paths: set[str]) -> bool:
    """检查给定 rollout 路径是否命中已关闭记忆的线程路径集合（兼容符号链接）。"""
    if not path or not disabled_paths:
        return False
    return (
        path in disabled_paths
        or os.path.abspath(path) in disabled_paths
        or os.path.realpath(path) in disabled_paths
    )


def is_thread_memory_disabled(thread_id: str | None, state_db: str | None = None) -> bool:
    """按主键查单条线程是否关闭记忆生成；库不可读或未命中时按启用处理。"""
    tid = (thread_id or "").strip()
    if not tid:
        return False
    path = _state_db_path(state_db)
    if not os.path.exists(path):
        return False
    try:
        con = sqlite3.connect(path, timeout=2.0)
        con.execute("PRAGMA query_only = ON")
    except sqlite3.Error:
        return False
    try:
        row = con.execute("SELECT memory_mode FROM threads WHERE id = ?", (tid,)).fetchone()
    except sqlite3.Error:
        return False
    finally:
        con.close()
    return bool(row and row[0] == "disabled")


def available() -> bool:
    """返回 memories 数据库是否存在。"""
    return os.path.exists(MEMORIES_DB)


def _connect_readonly() -> sqlite3.Connection:
    """以正常 SQLite 锁语义打开数据库，再用 query_only 从连接层禁止任何写入。"""
    con = sqlite3.connect(MEMORIES_DB, timeout=2.0)
    con.execute("PRAGMA query_only = ON")
    return con


def row_key(thread_id: str, source_updated_at) -> str:
    """一份 raw_memory 的水位键:线程号@抽取时的线程更新时间。重抽后键就变了。"""
    return f"{thread_id}@{int(source_updated_at or 0)}"


def _rows() -> list[tuple]:
    if not available():
        return []
    try:
        con = _connect_readonly()
    except Exception:
        return []
    try:
        rows = con.execute(
            "SELECT thread_id, source_updated_at, raw_memory, generated_at "
            "FROM stage1_outputs ORDER BY generated_at ASC"
        ).fetchall()
    except Exception:
        return []   # 表不存在(传感器从没跑过)等
    finally:
        con.close()
    disabled_ids, _ = disabled_memory_threads()
    if not disabled_ids:
        return rows
    return [r for r in rows if r[0] not in disabled_ids]


def upgrade_seen(seen: set) -> set:
    """旧水位只记线程号:换成那条线程现存那份的键,之后再重抽的才算新的。"""
    bare = {s for s in seen if "@" not in s}
    if not bare:
        return set(seen)
    out = set(seen)
    for tid, sua, _raw, _gen in _rows():
        if tid in bare:
            out.discard(tid)
            out.add(row_key(tid, sua))
    return out


def load_new(seen_keys: set, cap: int = 15) -> list[dict]:
    """stage1_outputs 里键不在 seen 的新行 → [{key, thread_id, raw_memory, generated_at}]。
    query_only 连接保留 SQLite 正常并发锁语义，同时从连接层禁止写入；库锁/缺表/损坏都吞掉返回 []。
    取最早的 cap 条(先消费旧的,其余下轮),保证不漏。"""
    out = []
    for tid, sua, raw, gen in _rows():
        key = row_key(tid, sua)
        if key in seen_keys or not (raw or "").strip():
            continue
        out.append({"key": key, "thread_id": tid, "raw_memory": raw, "generated_at": gen})
        if len(out) >= cap:
            break
    return out