"""profile_graph.py — 只读计算用户画像事实之间的语义相似关系。

本模块只读取 index.sqlite 中已经存在的 fact 向量，不创建数据库、不触发 embedding、
不修改 profile 或 recall。输出供 Waisland 的记忆图谱做视觉观测。
"""
from __future__ import annotations

import argparse
import array
import json
import math
import os
import sqlite3
from pathlib import Path

EVOLVE = os.path.expanduser(os.environ.get("WAI_EVOLVE_ROOT", "~/.wai/evolve"))
INDEX = os.path.join(EVOLVE, "index.sqlite")


def load_fact_vectors(index_path: str = INDEX) -> list[tuple[str, array.array]]:
    """以 SQLite 只读模式加载 fact 向量；索引不存在或结构不可读时返回空列表。"""
    if not os.path.isfile(index_path):
        return []
    uri = Path(index_path).resolve().as_uri() + "?mode=ro"
    try:
        connection = sqlite3.connect(uri, uri=True)
        rows = connection.execute(
            "SELECT id, dim, vec FROM vectors WHERE kind = 'fact' ORDER BY id"
        ).fetchall()
    except sqlite3.Error:
        return []
    finally:
        if "connection" in locals():
            connection.close()

    result: list[tuple[str, array.array]] = []
    for fact_id, dimension, blob in rows:
        vector = array.array("f")
        try:
            vector.frombytes(blob)
        except (TypeError, ValueError):
            continue
        if fact_id and dimension > 0 and len(vector) == dimension:
            result.append((fact_id, vector))
    return result


def cosine(left: array.array, right: array.array) -> float:
    """计算两个同维向量的余弦相似度，非法输入返回 -1。"""
    if not left or len(left) != len(right):
        return -1.0
    dot = left_norm = right_norm = 0.0
    for left_value, right_value in zip(left, right):
        dot += left_value * right_value
        left_norm += left_value * left_value
        right_norm += right_value * right_value
    if left_norm == 0 or right_norm == 0:
        return -1.0
    return dot / math.sqrt(left_norm * right_norm)


def semantic_links(vectors: list[tuple[str, array.array]], min_score: float = 0.64,
                   max_degree: int = 2, max_edges: int = 24) -> list[dict]:
    """生成稀疏无向关系：先按相似度排序，再限制每个事实的连线数量和全局边数。"""
    candidates: list[tuple[float, str, str]] = []
    for left_index, (left_id, left_vector) in enumerate(vectors):
        for right_id, right_vector in vectors[left_index + 1:]:
            score = cosine(left_vector, right_vector)
            if score >= min_score:
                source_id, target_id = sorted((left_id, right_id))
                candidates.append((score, source_id, target_id))
    candidates.sort(key=lambda item: (-item[0], item[1], item[2]))

    degree: dict[str, int] = {}
    result: list[dict] = []
    for score, source_id, target_id in candidates:
        if degree.get(source_id, 0) >= max_degree or degree.get(target_id, 0) >= max_degree:
            continue
        result.append({
            "source_id": source_id,
            "target_id": target_id,
            "score": round(score, 4),
        })
        degree[source_id] = degree.get(source_id, 0) + 1
        degree[target_id] = degree.get(target_id, 0) + 1
        if len(result) >= max_edges:
            break
    return result


def main() -> None:
    """解析只读投影参数并把语义关系输出为 JSON。"""
    parser = argparse.ArgumentParser(description="只读输出画像事实的语义相似关系")
    parser.add_argument("--min-score", type=float, default=0.64)
    parser.add_argument("--max-degree", type=int, default=2)
    parser.add_argument("--max-edges", type=int, default=24)
    args = parser.parse_args()
    links = semantic_links(
        load_fact_vectors(),
        min_score=max(0.0, min(1.0, args.min_score)),
        max_degree=max(1, args.max_degree),
        max_edges=max(1, args.max_edges),
    )
    print(json.dumps(links, ensure_ascii=False, separators=(",", ":")))


if __name__ == "__main__":
    main()
