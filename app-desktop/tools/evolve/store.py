"""store.py — 本地存储:episodes.jsonl / turns.jsonl(append-only,支持按 id 原地替换)。

WAI_EVOLVE_ROOT 可覆盖根目录(测试用)。
"""
from __future__ import annotations

import json
import os



def root() -> str:
    p = os.path.expanduser(os.environ.get("WAI_EVOLVE_ROOT", "~/.wai/evolve"))
    os.makedirs(p, exist_ok=True)
    return p


def append_episode(ep: dict, path: str | None = None) -> str:
    p = path or os.path.join(root(), "episodes.jsonl")
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "a", encoding="utf-8") as f:
        f.write(json.dumps(ep, ensure_ascii=False) + "\n")
    return p


def replace_episodes(replacements: dict, path: str | None = None, key: str = "episode_id") -> set:
    """按 key 原地替换账本行(临时文件+原子换入),返回实际替换到的 id 集合。
    复活通道用:被定性「放弃」的轮后来真完成了,用完成版覆盖同 id 的旧行。"""
    p = path or os.path.join(root(), "episodes.jsonl")
    replaced: set = set()
    if not replacements or not os.path.exists(p):
        return replaced
    tmp = p + ".tmp"
    with open(p, encoding="utf-8") as src, open(tmp, "w", encoding="utf-8") as dst:
        for line in src:
            raw = line.strip()
            if raw:
                try:
                    eid = json.loads(raw).get(key)
                except Exception:
                    eid = None
                if eid in replacements:
                    dst.write(json.dumps(replacements[eid], ensure_ascii=False) + "\n")
                    replaced.add(eid)
                    continue
            dst.write(line if line.endswith("\n") else line + "\n")
    os.replace(tmp, p)
    return replaced
