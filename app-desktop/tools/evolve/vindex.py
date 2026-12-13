"""vindex.py — 个人向量库(设计 §9 的 index.sqlite),embedding 的「写进去/读出来」底座。

之前 embed.py(客户端)+ EmbeddingService(本机 llama-server 生命周期)都齐了,唯独缺
**产出(把事实/实体写成向量)** 和 **消费(按相似度取回)** 这两段。本模块就是这两段的
存储层,被三处复用:
  · 生产者:pipeline.build_vector_index() —— 每轮把 profile/entities 的新/改条目写进来
  · 消费者:recall.py —— embed 当轮问题 → search() 取 top-K(recall 工具的后端)
  · 去重:  profile.py —— 新候选事实 embed 后与库内余弦比对,>τ 视为同一条

设计要点:
  · 纯标准库(array 打包 float32 进 BLOB + math 算余弦),无 numpy 依赖;条目是「事实/实体」
    级别(几十~几百条),全量加载算余弦即可,无需 ANN。
  · 幂等:upsert 按 id 覆盖,只在 text 变化时重算向量(向量计算交给调用方,本模块只存取)。
  · 可删:delete(ids) —— 面板删一条时的两处归位之一(profile.jsonl 删行 / 本库抽向量)。

上游:embed.py(产向量)· profile.py / entities.py(产条目)
下游:recall.py(检索)· render.py(静态核心块不读本库,只读 profile.jsonl)
"""
from __future__ import annotations

import array
import math
import os
import sqlite3

EVOLVE = os.path.expanduser(os.environ.get("WAI_EVOLVE_ROOT", "~/.wai/evolve"))
INDEX = os.path.join(EVOLVE, "index.sqlite")


def _conn() -> sqlite3.Connection:
    os.makedirs(EVOLVE, exist_ok=True)
    c = sqlite3.connect(INDEX)
    c.execute(
        "CREATE TABLE IF NOT EXISTS vectors ("
        " id TEXT PRIMARY KEY,"          # profile: pf_xxx;entity: en_xxx
        " kind TEXT NOT NULL,"           # 'fact' | 'entity'
        " text TEXT NOT NULL,"           # 被 embed 的原文(去重/兜底展示用)
        " dim INTEGER NOT NULL,"
        " vec BLOB NOT NULL,"            # array('f') 打包的 float32
        " updated_at INTEGER NOT NULL DEFAULT 0)"
    )
    # 索引级元数据:存当前向量所用 embedding 后端的指纹(维度+端点+模型),
    # 换 backend(指纹变)时 pipeline 据此整表重 embed,避免新旧维度/向量空间混用。
    c.execute("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT)")
    return c


def get_meta(key: str) -> str | None:
    c = _conn()
    try:
        row = c.execute("SELECT value FROM meta WHERE key = ?", (key,)).fetchone()
        return row[0] if row else None
    finally:
        c.close()


def set_meta(key: str, value: str) -> None:
    c = _conn()
    try:
        c.execute(
            "INSERT INTO meta(key, value) VALUES(?, ?)"
            " ON CONFLICT(key) DO UPDATE SET value=excluded.value", (key, value))
        c.commit()
    finally:
        c.close()


def delete_meta(key: str) -> None:
    c = _conn()
    try:
        c.execute("DELETE FROM meta WHERE key = ?", (key,))
        c.commit()
    finally:
        c.close()


def mismatched(dim: int, kinds: list[str] | None = None,
               exclude_kinds: list[str] | None = None) -> int:
    """维度不等于 dim 的条目数。它们是换模型前算的向量,和当前查询向量没法比(余弦判 -1)。"""
    sql = "SELECT COUNT(*) FROM vectors WHERE dim != ?"
    args: list = [dim]
    if kinds:
        sql += " AND kind IN (%s)" % ",".join("?" * len(kinds))
        args += list(kinds)
    elif exclude_kinds:
        sql += " AND kind NOT IN (%s)" % ",".join("?" * len(exclude_kinds))
        args += list(exclude_kinds)
    c = _conn()
    try:
        return int(c.execute(sql, args).fetchone()[0])
    finally:
        c.close()


def _pack(vec: list[float]) -> bytes:
    return array.array("f", vec).tobytes()


def _unpack(blob: bytes) -> array.array:
    a = array.array("f")
    a.frombytes(blob)
    return a


def existing() -> dict[str, str]:
    """返回 {id: text}——调用方据此判断哪些条目的文本没变、可跳过重算向量。"""
    c = _conn()
    try:
        return {r[0]: r[1] for r in c.execute("SELECT id, text FROM vectors")}
    finally:
        c.close()


def upsert(rows: list[dict]) -> int:
    """rows = [{id, kind, text, vec}]。vec 为 embedding 浮点列表。按 id 覆盖。返回写入条数。"""
    if not rows:
        return 0
    c = _conn()
    try:
        for r in rows:
            vec = r.get("vec") or []
            if not vec:
                continue
            c.execute(
                "INSERT INTO vectors(id, kind, text, dim, vec, updated_at) VALUES(?,?,?,?,?,?)"
                " ON CONFLICT(id) DO UPDATE SET kind=excluded.kind, text=excluded.text,"
                " dim=excluded.dim, vec=excluded.vec, updated_at=excluded.updated_at",
                (r["id"], r.get("kind", "fact"), r["text"], len(vec), _pack(vec), r.get("updated_at", 0)),
            )
        c.commit()
        return len(rows)
    finally:
        c.close()


def delete(ids: list[str]) -> int:
    """把这些 id 的向量从库里抹掉(面板删一条时调用)。"""
    if not ids:
        return 0
    c = _conn()
    try:
        c.executemany("DELETE FROM vectors WHERE id = ?", [(i,) for i in ids])
        c.commit()
        return c.total_changes
    finally:
        c.close()


def prune_except(keep_ids: set[str]) -> int:
    """把不在 keep_ids 里的向量删掉(profile/entities 已删除的条目随之清理)。"""
    c = _conn()
    try:
        all_ids = [r[0] for r in c.execute("SELECT id FROM vectors")]
        dead = [i for i in all_ids if i not in keep_ids]
        c.executemany("DELETE FROM vectors WHERE id = ?", [(i,) for i in dead])
        c.commit()
        return len(dead)
    finally:
        c.close()


def _cosine(a: array.array, b: array.array) -> float:
    if len(a) != len(b) or not a:
        return -1.0
    dot = sa = sb = 0.0
    for x, y in zip(a, b):
        dot += x * y
        sa += x * x
        sb += y * y
    if sa == 0 or sb == 0:
        return -1.0
    return dot / math.sqrt(sa * sb)


def search(query_vec: list[float], top_k: int = 5, kinds: list[str] | None = None,
           min_score: float = 0.0, exclude_kinds: list[str] | None = None) -> list[dict]:
    """全量余弦检索,返回 [{id, kind, text, score}](按 score 降序,top_k 条)。
    exclude_kinds:排除的 kind(recall 用它挡掉知识库页面块 kind="wiki")。"""
    if not query_vec:
        return []
    q = array.array("f", query_vec)
    c = _conn()
    try:
        sql = "SELECT id, kind, text, vec, updated_at FROM vectors"
        args: list = []
        if kinds:
            sql += " WHERE kind IN (%s)" % ",".join("?" * len(kinds))
            args = list(kinds)
        elif exclude_kinds:
            sql += " WHERE kind NOT IN (%s)" % ",".join("?" * len(exclude_kinds))
            args = list(exclude_kinds)
        hits = []
        for _id, kind, text, blob, updated_at in c.execute(sql, args):
            s = _cosine(q, _unpack(blob))
            if s >= min_score:
                hits.append({"id": _id, "kind": kind, "text": text,
                             "score": round(s, 4), "updated_at": updated_at or 0})
    finally:
        c.close()
    hits.sort(key=lambda h: -h["score"])
    return hits[:top_k]
