"""wk_you.py — 画像(profile.jsonl)→ wiki/you/ 的只读渲染。

画像仍是「关于你」的唯一真相源与唯一注入者;这里只是方便在 Obsidian/手机上翻看的视图。
任何对 wiki/you/ 的提案都会被 gate 拒绝。不进向量索引(避免与 recall 双份命中)。
"""
from __future__ import annotations

import json
import os

import wk_common as c

NAMES = {"identity": "身份", "preference": "偏好", "communication": "沟通方式", "context": "长期在做的事",
         "tool": "常用工具", "decision": "决定", "person": "人物关系"}
HEADER = "> 只读视图，由画像（profile.jsonl）每轮重新渲染。修改请在岛内用 remember，或在 设置 ▸ 学到的关于我 删除。"


def _profile_path() -> str:
    root = os.path.expanduser(os.environ.get("WAI_EVOLVE_ROOT", "~/.wai/evolve"))
    return os.path.join(root, "profile.jsonl")


def load_facts() -> list[dict]:
    out = []
    try:
        with open(_profile_path(), encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    out.append(json.loads(line))
                except ValueError:
                    continue
    except OSError:
        pass
    return out


def render() -> int:
    """重写 wiki/you/;返回文件数。内容没变的文件不重写(不扰动镜像 sha)。"""
    facts = load_facts()
    you = os.path.join(c.wiki_dir(), "you")
    os.makedirs(you, exist_ok=True)
    by_cat: dict[str, list[dict]] = {}
    for f in facts:
        by_cat.setdefault(f.get("category") or "context", []).append(f)
    written = set()
    for cat, rows in by_cat.items():
        name = NAMES.get(cat, cat)
        rows.sort(key=lambda f: (-(f.get("confidence") or 0), f.get("key") or ""))
        lines = [f"# 关于你：{name}", "", HEADER, ""]
        for f in rows:
            conf = f.get("confidence")
            conf_s = f"（置信 {conf:.2f}）" if isinstance(conf, (int, float)) else ""
            lines.append(f"- **{f.get('key', '')}**：{f.get('value', '')}{conf_s}")
        text = "\n".join(lines) + "\n"
        rel = f"{c.slugify(cat)}.md"
        path = os.path.join(you, rel)
        if c.read_text(path) != text:
            c.write_text(path, text)
        written.add(rel)
    for name in os.listdir(you):
        if name.endswith(".md") and name not in written:
            os.remove(os.path.join(you, name))
    return len(written)
