"""entities.py — 个人语义层(设计 §9 entity/alias)的确定性起步。

⚠️ 前置条件说明:完整的 entity 层需要 embedding 检索(「那个文档」→ 模糊匹配),
而 embedding 端点是否可用取决于设置(见 embed.py 的端点解析)。所以 Phase 1 形态是**确定性提取 +
关键词检索**:从 episodes 里挖「反复出现的具体指代物」——绝对路径、App 名——
按真实任务轮次统计出现/触发频次；出现 ≥MIN_N 次就是用户世界里的常驻实体，
渲染进 cookbook(「常用实体」),
让模型解「我的下载目录」「那个项目」时有锚点。embedding 到位后升级为向量检索。

隐私:只存路径/名称字符串,不读文件内容;面板可见可删。
"""
from __future__ import annotations

import json
import os
import re
from collections import Counter

EVOLVE = os.path.expanduser(os.environ.get("WAI_EVOLVE_ROOT", "~/.wai/evolve"))
ENTITIES = os.path.join(EVOLVE, "entities.jsonl")

MIN_N = 2
# 绝对路径(~ 或 /Users 开头,排除系统噪声目录)
_PATH = re.compile(r"(?:~|/Users/\w+)/[\w\-./一-鿿]+")
_NOISE = ("/tmp", "/private", "/.wai", "/Library", "/Applications", ".app")


def extract(episodes: list[dict]) -> list[dict]:
    """从 turn 级 episode 统计全部稳定路径与 App，不在存储层截断频率信息。"""
    paths: Counter = Counter()
    apps: Counter = Counter()
    for ep in episodes:
        cmd = ((ep.get("winning") or {}).get("command") or "")
        text = ep.get("intent_raw", "") + " " + cmd
        for m in _PATH.findall(text):
            p = m.rstrip("/.,;:'\"")
            if len(p) > 8 and not any(n in p for n in _NOISE):
                paths[p] += 1
        app = ep.get("app", "")
        if app and app != "(frontmost)":
            apps[app] += 1
    out = []
    for p, n in paths.most_common():
        if n >= MIN_N:
            out.append({"name": p, "type": "path", "n": n})
    for a, n in apps.most_common():
        if n >= max(MIN_N, 3):
            out.append({"name": a, "type": "app", "n": n})
    out.sort(key=lambda item: (-item["n"], item["type"], item["name"]))
    return out


def write(items: list[dict]) -> None:
    os.makedirs(EVOLVE, exist_ok=True)
    tmp = ENTITIES + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        for x in items:
            f.write(json.dumps(x, ensure_ascii=False) + "\n")
    os.replace(tmp, ENTITIES)


def load() -> list[dict]:
    out = []
    if os.path.exists(ENTITIES):
        for line in open(ENTITIES, encoding="utf-8"):
            line = line.strip()
            if line:
                try:
                    out.append(json.loads(line))
                except Exception:
                    continue
    return out
