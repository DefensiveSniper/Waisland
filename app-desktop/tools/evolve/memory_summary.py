#!/usr/bin/env python3
"""memory_summary.py — 渲染内核注入的记忆摘要 `<evolve>/memory/memory_summary.md`。

这是学到的东西进模型的唯一入口:内核的读路径(ContextContributor)在新线程和压缩后读这份文件。
内容由已有产物拼成,不调模型,随时可重写:

  1. 关于你、常用实体:COOKBOOK.md(render.py 渲染,首行 profile_seq 是画像快照的序号)
  2. 最近在做:skysight/CURRENT.md
  3. 知识库:各类页数和最近更新的页面标题,全文走 wiki_search / wiki_read

内核按 2500 token(4 字节一 token)掐中间,所以这里自己裁到预算内:先裁知识库,再裁最近在做,
再裁常用实体,「关于你」不裁。技能清单内核自己注入,这里不列。

哪些部分能进由设置决定:岛把开关写在同目录的 sections.json({"profile": bool, "skysight": bool}),
关掉的部分不进摘要。

  ./memory_summary.py        # 重写一次
  ./memory_summary.py --dry  # 只打印
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.append(os.path.join(HERE, "..", "runtime"))
from learned_paths import learned_dir  # noqa: E402

BUDGET_BYTES = 9600     # 内核上限 2500 token = 10000 字节,留一点余量
WIKI_RECENT = 12
WIKI_TITLE_CHARS = 48
_WIKI_NAMES = {"projects": "项目", "topics": "主题", "sources": "资料"}


def evolve_root() -> str:
    return os.path.expanduser(os.environ.get("WAI_EVOLVE_ROOT", "~/.wai/evolve"))


def skysight_root() -> str:
    return learned_dir("skysight", "WAI_SKYSIGHT_ROOT")


def _read(path: str) -> str:
    try:
        with open(path, encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return ""


def sections(root: str) -> dict:
    """岛写的开关。文件还没有时只放画像:被动感知默认不进。"""
    try:
        with open(os.path.join(root, "memory", "sections.json"), encoding="utf-8") as f:
            data = json.load(f)
        return {"profile": bool(data.get("profile")), "skysight": bool(data.get("skysight"))}
    except (OSError, ValueError, AttributeError):
        return {"profile": True, "skysight": False}


def split_cookbook(text: str) -> tuple[str, str, str]:
    """COOKBOOK → (序号行, 关于你, 常用实体)。"""
    marker, profile, entities = "", [], []
    current = None
    for line in text.split("\n"):
        if line.startswith("<!-- profile_seq:"):
            marker = line
        elif line.startswith("## 关于你"):
            current = profile
            current.append(line)
        elif line.startswith("## 常用实体"):
            current = entities
            current.append(line)
        elif current is not None:
            current.append(line)
    return marker, "\n".join(profile).strip(), "\n".join(entities).strip()


def wiki_lines() -> list[str]:
    """知识库概览:标题行加最近更新的页面,新的在前。知识库没开或读不了就没有这一块。"""
    wiki = os.path.abspath(os.path.join(HERE, "..", "wiki"))
    if wiki not in sys.path:
        sys.path.append(wiki)
    try:
        import wk_common as c
        if not c.load_config().get("enabled"):
            return []
        rows = []
        counts: dict[str, int] = {}
        for rel in c.list_pages(include_overview=False):
            page = c.load_page(rel)
            if not page:
                continue
            meta = page[0]
            kind = rel.split("/")[1]
            counts[kind] = counts.get(kind, 0) + 1
            rows.append((str(meta.get("updated") or ""), str(meta.get("title") or rel)))
    except Exception:  # noqa: BLE001 知识库的问题不能挡住摘要
        return []
    if not rows:
        return []
    parts = "、".join(f"{_WIKI_NAMES[k]} {counts[k]}" for k in c.PAGE_KINDS if counts.get(k))
    lines = [f"## 知识库(共 {len(rows)} 页:{parts}。下面是最近更新的,全文用 wiki_search 查)"]
    for _, title in sorted(rows, key=lambda r: r[0], reverse=True)[:WIKI_RECENT]:
        title = " ".join(title.split())
        lines.append("- " + (title if len(title) <= WIKI_TITLE_CHARS else title[:WIKI_TITLE_CHARS] + "…"))
    return lines


def _size(blocks: list[str]) -> int:
    return len("\n\n".join(b for b in blocks if b).encode("utf-8"))


def _shrink(block: str, keep_head: int, over: int) -> str:
    """从末尾按行删,直到少了 over 字节;只剩头几行时整块不要。"""
    lines = block.split("\n")
    while over > 0 and len(lines) > keep_head:
        over -= len(lines.pop().encode("utf-8")) + 1
    return "\n".join(lines) if len(lines) > keep_head else ""


def compose(cookbook: str, current: str, wiki: list[str], budget: int = BUDGET_BYTES) -> str:
    """拼摘要并裁到预算内:知识库 → 最近在做 → 常用实体,「关于你」不裁。"""
    marker, profile, entities = split_cookbook(cookbook)
    wiki_block = "\n".join(wiki)
    head = "\n".join(x for x in (marker, profile) if x)

    def blocks() -> list[str]:
        return [head, entities, current, wiki_block]

    if _size(blocks()) > budget:
        wiki_block = _shrink(wiki_block, 1, _size(blocks()) - budget)
    if _size(blocks()) > budget:
        current = _shrink(current, 2, _size(blocks()) - budget)
    if _size(blocks()) > budget:
        entities = _shrink(entities, 1, _size(blocks()) - budget)
    return "\n\n".join(b for b in blocks() if b)


def render(root: str | None = None) -> str:
    root = root or evolve_root()
    on = sections(root)
    cookbook = _read(os.path.join(root, "COOKBOOK.md")) if on["profile"] else ""
    current = _read(os.path.join(skysight_root(), "CURRENT.md")) if on["skysight"] else ""
    wiki = wiki_lines() if on["profile"] else []
    return compose(cookbook, current, wiki)


def write(root: str | None = None) -> int:
    """原子重写摘要,返回字节数。读产物到替换文件全程持锁:后读到新内容的一定后落盘。"""
    root = root or evolve_root()
    directory = os.path.join(root, "memory")
    os.makedirs(directory, exist_ok=True)
    with open(os.path.join(directory, ".lock"), "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        text = render(root)
        fd, temporary = tempfile.mkstemp(prefix=".memory_summary.", dir=directory, text=True)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as output:
                output.write(text + "\n" if text else "")
                output.flush()
                os.fsync(output.fileno())
            os.replace(temporary, os.path.join(directory, "memory_summary.md"))
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
    return len(text.encode("utf-8"))


def main() -> None:
    ap = argparse.ArgumentParser(description="渲染内核注入的记忆摘要")
    ap.add_argument("--dry", action="store_true", help="只打印,不写文件")
    args = ap.parse_args()
    if args.dry:
        print(render())
        return
    print(f"memory_summary.md {write()} 字节")


if __name__ == "__main__":
    main()
