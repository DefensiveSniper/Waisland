"""wk_mirror.py — 单向镜像到 Drive + 外部改动转提案。

推出去:wiki/ 全量(页面带反链)、index、catalog、START_HERE、status;raw/ 可选。
收进来:只有 inbox/。镜像端被直接改的页面不直接生效——转成 drive-edit 提案走三方合并
(base = 上次推送的版本,存 state/mirror-base/),该文件本轮不推,等合并结果出来再推,
免得用户刚在 Obsidian 改完就被冲掉。
"""
from __future__ import annotations

import difflib
import os
import shutil

import wk_common as c
import wk_nav
import wk_queue as q
import wk_search

DIFF_LIMIT = 60_000


def _record() -> dict:
    data = c.load_json(c.state_path("mirror.json"), {})
    data.setdefault("files", {})
    data.setdefault("pending", {})
    data.setdefault("stat", {})
    return data


def _save(data: dict) -> None:
    c.save_json(c.state_path("mirror.json"), data)


def check_destination(cfg: dict | None = None) -> dict:
    """镜像目录换了(或第一次记录)就把推送记录清零。

    推送记录(files/stat/mirror-base)描述的是「上次推到哪个目录的什么内容」。目录一换,
    新目录里缺的页面会被误读成「外部删除」、未改动的页面会被误读成「外部修改」。
    所以换目录时:清空记录,并作废还没处理完的 drive-edit 提案(它们是对旧目录的误判)。
    """
    cfg = cfg or c.load_config()
    drive = c.drive_root(cfg)
    data = _record()
    dest = os.path.realpath(drive) if drive else ""
    if data.get("dest") == dest:
        return {"changed": False}
    cancelled = []
    d = q.internal_dir()
    for name in sorted(os.listdir(d)):
        path = os.path.join(d, name)
        if not os.path.isfile(path):
            continue
        p = q.parse_proposal(path, "internal")
        if p.get("agent") != "drive-edit":
            continue
        reason = "镜像目录已更换，这条基于旧目录的改动判断作废"
        q.mutate_state(lambda st, pid=p["id"]: (q.record(st, pid, status="rejected", reason=reason),
                                                 st[pid].pop("approved", None)))
        q.write_receipt(p["id"], "rejected", reason=reason, agent="drive-edit", cfg=cfg, proposal=p)
        q.finish(p, cfg)
        cancelled.append(p["id"])
    held = c.state_path("held")
    if os.path.isdir(held):
        for name in os.listdir(held):
            path = os.path.join(held, name)
            p = q.parse_proposal(path, "internal")
            if p.get("agent") == "drive-edit":
                q.mutate_state(lambda st, pid=p["id"]: q.record(st, pid, status="rejected",
                                                                 reason="镜像目录已更换，作废"))
                c.move(path, c.state_path("processed"))
                cancelled.append(p["id"])
    shutil.rmtree(c.state_path("mirror-base"), ignore_errors=True)
    previous = data.get("dest", "")
    _save({"dest": dest, "files": {}, "stat": {}, "pending": {}})
    if previous or cancelled:
        c.log_event("-", "wai", "mirror-dest", dest or "(无)",
                    f"镜像目录从 {previous or '(未记录)'} 更换，推送记录清零，作废 {len(cancelled)} 条 drive-edit 提案")
    return {"changed": True, "previous": previous, "cancelled": cancelled}


def _stat(path: str) -> list | None:
    try:
        st = os.stat(path)
    except OSError:
        return None
    return [st.st_size, st.st_mtime_ns]


def _base_path(rel: str) -> str:
    return os.path.join(c.state_path("mirror-base"), rel)


def _is_page(rel: str) -> bool:
    return c.page_path_ok(rel)


def _mirror_pages(drive: str) -> list[str]:
    out = []
    for kind in c.PAGE_KINDS:
        d = os.path.join(drive, "wiki", kind)
        if not os.path.isdir(d):
            continue
        for name in os.listdir(d):
            if name.endswith(".md") and not q.ignorable(name):
                out.append(f"wiki/{kind}/{name}")
    return out


def detect_external(cfg: dict | None = None) -> dict:
    """比对镜像端与上次推送记录,外部改动 → 内部提案。返回统计。"""
    cfg = cfg or c.load_config()
    drive = c.drive_root(cfg)
    res = {"edited": 0, "created": 0, "deleted": 0, "overwritten": 0}
    if not drive or not c.drive_usable(cfg):
        return res
    res["destination"] = check_destination(cfg)
    data = _record()
    files, pending = data["files"], data["pending"]
    stamp = c.now().strftime("%Y%m%d-%H%M%S")
    qs = q.load_state()

    def _save_copy(rel: str, text: str) -> None:
        c.write_text(os.path.join(c.state_path("overwritten"), stamp, rel), text)

    seen_mirror = set(_mirror_pages(drive))
    for rel, sha in list(files.items()):
        if rel in pending:
            continue
        mpath = os.path.join(drive, rel)
        if not os.path.exists(mpath):
            if _is_page(rel) and os.path.exists(c.abs_page(rel)):
                pid = q.submit_internal({"agent": "drive-edit", "op": "delete", "target": rel,
                                         "external_edit": True}, f"镜像端删除了 {rel}。")
                pending[rel] = pid
                res["deleted"] += 1
            continue
        # 先比大小+修改时间:Drive「在线访问文件」模式下读文件会触发下载,没变就不读
        if _stat(mpath) == data["stat"].get(rel):
            continue
        cur = c.sha1_file(mpath)
        if cur == sha:
            data["stat"][rel] = _stat(mpath)
            continue
        ext_text = c.read_text(mpath)
        if ext_text is None:
            continue
        if not _is_page(rel):
            # 目录、catalog、you/ 等派生文件:外部改动没有意义,保存一份后照常覆盖
            _save_copy(rel, ext_text)
            res["overwritten"] += 1
            c.log_event("-", "drive-edit", "overwrite", rel, "派生文件被外部修改，已保存副本后覆盖")
            continue
        ext_clean = c.strip_backlinks(ext_text)
        base = c.read_text(_base_path(rel)) or ""
        if c.strip_backlinks(base) == ext_clean:
            continue   # 只是反链小节变了
        _save_copy(rel, ext_text)
        pid = f"ext-{stamp}-{c.sha1_text(rel)[:6]}"
        att = q.attachments_dir(pid)
        c.write_text(os.path.join(att, "base.md"), base)
        c.write_text(os.path.join(att, "external.md"), ext_clean)
        diff = "".join(difflib.unified_diff(base.splitlines(True), ext_clean.splitlines(True),
                                            "base", "external", n=2))[:DIFF_LIMIT]
        q.submit_internal({"id": pid, "agent": "drive-edit", "op": "revise", "target": rel,
                           "external_edit": True},
                          f"有人在 Drive 镜像里直接修改了 {rel}。改动如下（unified diff）：\n\n{diff}")
        pending[rel] = pid
        res["edited"] += 1
    for rel in seen_mirror - set(files):
        if rel in pending or os.path.exists(c.abs_page(rel)):
            continue
        text = c.read_text(os.path.join(drive, rel))
        if not text:
            continue
        pid = q.submit_internal({"agent": "drive-edit", "op": "new", "target": rel, "external_edit": True},
                                c.strip_backlinks(text))
        pending[rel] = pid
        res["created"] += 1
    _save(data)
    return res


# 只留在本地、永不推到 Drive 的文件;镜像端已有的副本在推送时删除
LOCAL_ONLY = {"wiki/you/identity.md"}


def push(cfg: dict | None = None, extra_status: dict | None = None) -> dict:
    cfg = cfg or c.load_config()
    drive = c.drive_root(cfg)
    if not drive:
        return {"skipped": "未配置 Drive"}
    if not c.drive_usable(cfg):
        return {"skipped": f"Drive 路径不可写：{drive}"}
    check_destination(cfg)
    data = _record()
    files, pending = data["files"], data["pending"]
    qs = q.load_state()
    for rel, pid in list(pending.items()):
        if qs.get(pid, {}).get("status") in ("merged", "rejected"):
            pending.pop(rel)
    recs = wk_search.page_records()
    inbound = wk_nav.backlinks(recs)
    rows = wk_nav.catalog_rows(recs)
    out: dict[str, str] = {}
    for rec in recs:
        text = c.read_text(c.abs_page(rec["path"])) or ""
        out[rec["path"]] = wk_nav.with_backlinks(text, inbound.get(rec["path"], []))
    for sub in ("you",):
        d = os.path.join(c.wiki_dir(), sub)
        if os.path.isdir(d):
            for name in os.listdir(d):
                if name.endswith(".md") and f"wiki/{sub}/{name}" not in LOCAL_ONLY:
                    out[f"wiki/{sub}/{name}"] = c.read_text(os.path.join(d, name)) or ""
    for name in ("index.md", "log.md"):
        text = c.read_text(os.path.join(c.wiki_dir(), name))
        if text is not None:
            out[f"wiki/{name}"] = text
    out["index.md"] = c.read_text(os.path.join(c.wiki_dir(), "index.md")) or ""
    out["catalog.jsonl"] = wk_nav.catalog_text(rows)
    guide = c.read_text(os.path.join(c.root(), "START_HERE.md")) or ""
    out["START_HERE.md"] = guide
    out["inbox/README.md"] = guide
    import json
    out["status.json"] = json.dumps(wk_nav.status(extra_status), ensure_ascii=False, indent=1) + "\n"
    if cfg.get("push_raw") and os.path.isdir(c.raw_dir()):
        for name in os.listdir(c.raw_dir()):
            src = os.path.join(c.raw_dir(), name)
            if os.path.isfile(src) and not name.startswith("."):
                dst = os.path.join(drive, "raw", name)
                if not os.path.exists(dst) or os.path.getsize(dst) != os.path.getsize(src):
                    os.makedirs(os.path.dirname(dst), exist_ok=True)
                    shutil.copy2(src, dst)
    written = skipped = 0
    # 图片是二进制,不进 out;登记进 files,免得下面的清理把镜像端副本当孤儿删掉
    asset_rels = set()
    assets_root = os.path.join(c.wiki_dir(), "assets")
    for base, _dirs, names in os.walk(assets_root):
        for name in names:
            if name.startswith("."):
                continue
            src = os.path.join(base, name)
            rel = os.path.relpath(src, c.root())
            dst, sha = os.path.join(drive, rel), c.sha1_file(src)
            if c.sha1_file(dst) != sha:
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                shutil.copy2(src, dst)
                written += 1
            files[rel] = sha
            data["stat"][rel] = _stat(dst)
            asset_rels.add(rel)
    for rel, text in out.items():
        if rel in pending:
            skipped += 1
            continue
        dst = os.path.join(drive, rel)
        sha = c.sha1_text(text)
        if c.sha1_file(dst) != sha:
            c.write_text(dst, text)
            written += 1
        files[rel] = sha
        data["stat"][rel] = _stat(dst)
        if _is_page(rel):
            c.write_text(_base_path(rel), c.strip_backlinks(text))
    # 本地已删除(移进 .trash)的页面:镜像端一并移除,记录清掉
    for rel in list(files):
        if rel not in out and rel not in asset_rels and rel not in pending and rel.startswith("wiki/"):
            dst = os.path.join(drive, rel)
            if os.path.exists(dst) and c.sha1_file(dst) == files[rel]:
                os.remove(dst)
            files.pop(rel)
            data["stat"].pop(rel, None)
            try:
                os.remove(_base_path(rel))
            except OSError:
                pass
    for rel in LOCAL_ONLY:
        dst = os.path.join(drive, rel)
        if os.path.exists(dst):
            os.remove(dst)
    data["last_push"] = c.now_iso()
    _save(data)
    return {"written": written, "skipped_pending": skipped, "files": len(out)}
