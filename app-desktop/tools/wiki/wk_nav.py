"""wk_nav.py — 导航面:index.md、catalog.jsonl、反链、status.json。

index 由程序按 frontmatter 机械重建,不交给模型写(模型会漏行)。catalog 与反链主要服务
「只能读 Drive 文件」的外部智能体:它们没有向量库,按 START_HERE 手册读 catalog 自助检索。
"""
from __future__ import annotations

import json
import os

import wk_common as c
import wk_search


def backlinks(recs: list[dict] | None = None) -> dict[str, list[str]]:
    recs = recs if recs is not None else wk_search.page_records()
    existing = {r["path"] for r in recs}
    inbound: dict[str, list[str]] = {r["path"]: [] for r in recs}
    for r in recs:
        for target in dict.fromkeys(c.links_of(r["body"])):
            if target in existing and target != r["path"]:
                inbound[target].append(r["path"])
    return inbound


def _summary(rec: dict) -> str:
    if rec["summary"]:
        return rec["summary"]
    for line in rec["body"].split("\n"):
        line = line.strip().lstrip("#").strip()
        if line:
            return line[:80]
    return ""


def build_index(recs: list[dict] | None = None) -> str:
    recs = recs if recs is not None else wk_search.page_records()
    lines = ["# 知识库目录", "", f"共 {len([r for r in recs if not r['path'].endswith('_overview.md')])} 页，"
             f"由程序按页面 frontmatter 重建（{c.now_iso()}）。", ""]
    names = {"projects": "项目", "topics": "主题", "sources": "资料"}
    for kind in c.PAGE_KINDS:
        rows = [r for r in recs if r["path"].startswith(f"wiki/{kind}/")]
        if not rows:
            continue
        lines += [f"## {names[kind]}", ""]
        overview = [r for r in rows if r["path"].endswith("_overview.md")]
        for r in overview:
            lines.append(f"- [[{kind}/_overview]] — 本类概览")
        for r in sorted((r for r in rows if not r["path"].endswith("_overview.md")), key=lambda r: r["title"]):
            slug = os.path.basename(r["path"])[:-3]
            lines.append(f"- [[{kind}/{slug}]] {r['title']} — {_summary(r)}")
        lines.append("")
    return "\n".join(lines).rstrip() + "\n"


def write_index(recs: list[dict] | None = None) -> None:
    c.write_text(os.path.join(c.wiki_dir(), "index.md"), build_index(recs))


def catalog_rows(recs: list[dict] | None = None) -> list[dict]:
    recs = recs if recs is not None else wk_search.page_records()
    inbound = backlinks(recs)
    rows = []
    for r in recs:
        rows.append({"path": r["path"], "title": r["title"], "kind": r["path"].split("/")[1][:-1],
                     "summary": _summary(r), "aliases": r["aliases"], "keywords": r["keywords"],
                     "questions": r["questions"],
                     "links_out": [t for t in dict.fromkeys(c.links_of(r["body"]))],
                     "links_in": inbound.get(r["path"], []), "updated": r["updated"],
                     "assets": [{"path": f"wiki/assets/{c.page_slug(r['path'])}/{a['file']}", **a}
                                for a in r.get("assets", [])]})
    return rows


def catalog_text(rows: list[dict]) -> str:
    return "".join(json.dumps(row, ensure_ascii=False) + "\n" for row in rows)


def with_backlinks(text: str, links_in: list[str]) -> str:
    """镜像端页末附反链;本地页面不带(比对外部改动前会剥掉)。"""
    text = c.strip_backlinks(text).rstrip() + "\n"
    if not links_in:
        return text
    items = "\n".join(f"- [[{p[5:-3]}]]" for p in links_in)
    return f"{text}\n{c.BACKLINK_MARK}\n## 反向链接\n\n{items}\n"


def status(extra: dict | None = None) -> dict:
    data = {"last_online": c.now_iso(), "note": "wai 在用户的 Mac 上运行；Mac 睡眠时投稿排队，上线后按时间顺序处理。"}
    data.update(extra or {})
    return data
