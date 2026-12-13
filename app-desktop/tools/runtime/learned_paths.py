"""学到的数据目录。规则与岛的 DataLayout、内核的 learned_data_dir 相同:

岛启动时把知识库、技能、活动流搬进 `evolve/`,搬完写 `evolve/.layout`。没写标记时还在原处的目录
继续用原处,所以这些脚本在迁移之前跑也不会造出一份新目录。
"""
from __future__ import annotations

import os


def learned_dir(name: str, env_key: str) -> str:
    override = os.environ.get(env_key)
    if override:
        return os.path.expanduser(override)
    home = os.path.expanduser(os.environ.get("WAI_HOME") or "~/.wai")
    evolve = os.path.join(home, "evolve")
    moved = os.path.join(evolve, name)
    legacy = os.path.join(home, name)
    if os.path.exists(os.path.join(evolve, ".layout")) or (os.path.isdir(moved) and not os.path.exists(legacy)):
        return moved
    return legacy
