"""wk_lint.py — 体检 + 自动修复。

修复一律以提案形式进队列(agent=wai-lint),与人工投稿同一通道、同一回执。唯一由 lint
直接执行的写操作是清理 .trash/ 里超过 30 天的页面(不涉及页面内容)。
矛盾/过时说法每周查一次,修订一律先给用户看(review_after_merge → held)。
"""
from __future__ import annotations

import os
import time

import wk_common as c
import wk_nav
import wk_queue as q
import wk_search

MAX_FIX_PER_RUN = 5
OVERSIZE_BYTES = 20 * 1024
TRASH_DAYS = 30
HELD_STALE_DAYS = 7
REPROPOSE_DAYS = 7
CONTRADICTION_EVERY_DAYS = 7
CLUSTER_MAX = 3


def _trash_dir() -> str:
    return os.path.join(c.wiki_dir(), ".trash")


def clean_trash() -> int:
    d = _trash_dir()
    if not os.path.isdir(d):
        return 0
    cutoff = time.time() - TRASH_DAYS * 86400
    n = 0
    for root, _dirs, files in os.walk(d):
        for name in files:
            path = os.path.join(root, name)
            if os.path.getmtime(path) < cutoff:
                os.remove(path)
                n += 1
    return n


def check(recs: list[dict] | None = None) -> dict:
    recs = recs if recs is not None else wk_search.page_records()
    paths = {r["path"] for r in recs}
    inbound = wk_nav.backlinks(recs)
    issues = {"orphans": [], "broken": [], "oversize": [], "missing_raw": []}
    for r in recs:
        if r["path"].endswith("_overview.md"):
            continue
        if not inbound.get(r["path"]):
            issues["orphans"].append(r["path"])
        for target in dict.fromkeys(c.links_of(r["body"])):
            if target not in paths and not target.endswith("_overview.md"):
                issues["broken"].append([r["path"], target])
        size = os.path.getsize(c.abs_page(r["path"]))
        if size > OVERSIZE_BYTES:
            issues["oversize"].append(r["path"])
        meta, _ = c.load_page(r["path"]) or ({}, "")
        for src in c.as_list(meta.get("sources")):
            if src.startswith("raw/") and not os.path.exists(os.path.join(c.root(), src.split("#", 1)[0])):
                issues["missing_raw"].append([r["path"], src])
    issues["image_broken"], issues["image_unlicensed"] = image_issues(recs)
    held = q.held_items()
    stale = 0
    for h in held:
        t = c.parse_time(h.get("ts"))
        if t and time.time() - t > HELD_STALE_DAYS * 86400:
            stale += 1
    issues["held_stale"] = stale
    return issues


def image_issues(recs: list[dict]) -> tuple[list, list]:
    """死链按页面所在目录解析;assets/<slug>/ 里的每张图都要在同 slug 页面登记来源与许可证。"""
    broken, reg = [], {}
    for r in recs:
        base = os.path.dirname(c.abs_page(r["path"]))
        for ref in dict.fromkeys(c.image_refs(r["body"])):
            if "://" not in ref and not ref.startswith("data:") and not os.path.isfile(
                    os.path.normpath(os.path.join(base, ref.split("#", 1)[0]))):
                broken.append([r["path"], ref])
        for a in r.get("assets", []):
            reg.setdefault(f"{c.page_slug(r['path'])}/{a['file']}", []).append(a)
    unlicensed = []
    root = os.path.join(c.wiki_dir(), "assets")
    for base, _dirs, names in os.walk(root):
        for name in sorted(names):
            key = os.path.relpath(os.path.join(base, name), root)
            if not name.startswith(".") and not any(a["source"] and a["license"] for a in reg.get(key, [])):
                unlicensed.append("wiki/assets/" + key)
    return broken, unlicensed


def staged_issues(pages: list[tuple[str, str]], added: set[str]) -> list[str]:
    """投稿分支上的检查:图片死链、图片缺来源或许可证。added 是分支新带进来的文件。"""
    out = []
    for rel, text in pages:
        meta, body = c.parse_doc(text)
        for a in map(c.parse_asset, c.as_list(meta.get("assets"))):
            if not (a["source"] and a["license"]):
                out.append(f"{rel} 的图片 {a['file']} 缺少来源或许可证")
        for ref in dict.fromkeys(c.image_refs(body)):
            path = os.path.normpath(os.path.join(os.path.dirname(c.abs_page(rel)), ref.split("#", 1)[0]))
            if "://" not in ref and not ref.startswith("data:") and not os.path.isfile(path) \
                    and os.path.relpath(path, c.root()) not in added:
                out.append(f"{rel} 引用的图片 {ref} 不存在")
    return out


def _related(rec_path: str, recs: list[dict], k: int = 1) -> list[str]:
    rec = next((r for r in recs if r["path"] == rec_path), None)
    if not rec:
        return []
    query = " ".join([rec["title"], rec["summary"], *rec["aliases"], *rec["keywords"]])
    others = [r for r in recs if r["path"] != rec_path and not r["path"].endswith("_overview.md")]
    return [h["path"] for h in wk_search.lexical(query, others, k=k)]


def propose_fixes(issues: dict, recs: list[dict] | None = None, limit: int = MAX_FIX_PER_RUN) -> int:
    recs = recs if recs is not None else wk_search.page_records()
    state = c.load_json(c.state_path("lint_proposed.json"), {})
    qs = q.load_state()
    now = time.time()
    made = 0

    def fresh(key: str) -> bool:
        row = state.get(key)
        if not row:
            return True
        status = qs.get(row["pid"], {}).get("status")
        if status in (None, "approved", "failed", "held"):
            return False      # 还在路上
        return now - row["ts"] > REPROPOSE_DAYS * 86400

    def submit(key: str, target: str, op: str, body: str, **extra) -> None:
        nonlocal made
        pid = q.submit_internal({"agent": "wai-lint", "op": op, "target": target, **extra}, body)
        state[key] = {"pid": pid, "ts": now}
        made += 1

    for page, target in issues.get("broken", []):
        if made >= limit:
            break
        key = f"broken:{page}:{target}"
        if fresh(key):
            submit(key, page, "revise",
                   f"本页链接 [[{target[5:-3]}]] 指向的页面不存在。请把它改成指向最相关的现有页面"
                   f"（参考目录），没有合适页面就改成纯文本。不要改动其他内容。")
    for page, src in issues.get("missing_raw", []):
        if made >= limit:
            break
        key = f"raw:{page}:{src}"
        if fresh(key):
            submit(key, page, "revise",
                   f"frontmatter 的 sources 引用了不存在的资料 {src}。请把它从 sources 和正文引用中移除，"
                   f"其余内容保持不变。")
    for page in issues.get("orphans", []):
        if made >= limit:
            break
        rel = _related(page, recs)
        if not rel:
            continue
        key = f"orphan:{page}"
        if fresh(key):
            submit(key, rel[0], "revise",
                   f"页面 [[{page[5:-3]}]] 没有任何页面链接到它。如果它和本页相关，请在本页合适的位置"
                   f"加一句提到它并链接过去；不相关就判 rejected。不要改动其他内容。")
    for page in issues.get("oversize", []):
        if made >= limit:
            break
        key = f"oversize:{page}"
        if fresh(key):
            submit(key, page, "revise",
                   "本页超过 20KB。请拆成一个主页加若干子页：主页保留概述和指向子页的链接，"
                   "细节移到新建的子页（同目录、新 slug）。内容不得丢失。", max_pages="4")
    c.save_json(c.state_path("lint_proposed.json"), state)
    return made


def clusters(recs: list[dict]) -> list[list[str]]:
    """按关键词近邻把相关页面分簇(每簇 ≤ CLUSTER_MAX,页面不重复入簇)。"""
    used, out = set(), []
    pages = [r for r in recs if not r["path"].endswith("_overview.md")]
    for r in pages:
        if r["path"] in used:
            continue
        rel = [p for p in _related(r["path"], pages, k=CLUSTER_MAX - 1) if p not in used]
        if not rel:
            continue
        group = [r["path"]] + rel
        used.update(group)
        out.append(group)
    return out


def propose_contradiction_checks(recs: list[dict] | None = None, limit: int = 3) -> int:
    state = c.load_json(c.state_path("lint_proposed.json"), {})
    last = state.get("_contradiction_ts", 0)
    if time.time() - last < CONTRADICTION_EVERY_DAYS * 86400:
        return 0
    recs = recs if recs is not None else wk_search.page_records()
    made = 0
    for group in clusters(recs)[:limit]:
        others = ", ".join(f"[[{p[5:-3]}]]" for p in group[1:])
        pid = q.submit_internal(
            {"agent": "wai-lint", "op": "revise", "target": group[0], "review_after_merge": True,
             "related": group[1:], "max_pages": str(len(group))},
            f"体检：对照本页与 {others}，检查是否有相互矛盾或明显过时的说法。"
            "没有就判 rejected（理由写 no-issue）。有的话在相关页面对应位置标「⚠ 待核实」并写明冲突双方，"
            "不要自行裁定哪方正确，不要删除原有说法。")
        made += 1
        state[f"contradiction:{pid}"] = {"pid": pid, "ts": time.time()}
    state["_contradiction_ts"] = time.time()
    c.save_json(c.state_path("lint_proposed.json"), state)
    return made


def run(limit: int = MAX_FIX_PER_RUN) -> dict:
    recs = wk_search.page_records()
    issues = check(recs)
    summary = {k: (len(v) if isinstance(v, list) else v) for k, v in issues.items()}
    summary["trash_cleaned"] = clean_trash()
    summary["fix_proposals"] = propose_fixes(issues, recs, limit)
    summary["contradiction_checks"] = propose_contradiction_checks(recs)
    summary["checked_at"] = c.now_iso()
    c.save_json(c.state_path("lint.json"), {"summary": summary, "issues": issues})
    return summary
