"""wk_ingest.py — inbox/raw 资料 → raw/(只追加)+ 一条内部 ingest 提案。

先抽取再搬运:抽取因岛端点暂不可用失败时文件留在 inbox 原地,下一轮重试;
不支持的类型直接回执 rejected。同一份资料(按 sha1)只收一次。
"""
from __future__ import annotations

import os

import wk_common as c
import wk_extract as ex
import wk_queue as q

MAX_PER_RUN = 3


def _raw_index() -> dict:
    return c.load_json(c.state_path("raw_index.json"), {})


def scan(cfg: dict | None = None, limit: int = MAX_PER_RUN) -> dict:
    res = {"queued": 0, "rejected": 0, "deferred": 0, "duplicate": 0}
    index = _raw_index()
    qs = q.load_state()
    touched: list[str] = []
    for path in q.stable_files(c.inbox("raw", cfg), "raw"):
        if res["queued"] >= limit:
            break
        name = os.path.basename(path)
        sha = c.sha1_file(path) or ""
        pid = f"raw-{sha[:12]}"
        # 事件用的最小提案:资料来自收件箱,标题是原文件名
        ev = {"id": pid, "origin": "inbox", "op": "ingest", "agent": "inbox-raw", "raw_name": name}
        if sha in index:
            q.write_receipt(pid, "rejected", pages=[index[sha].get("page", "")],
                            reason=f"重复资料：已于 {index[sha].get('ts', '')} 收录为 {index[sha].get('raw', '')}",
                            agent="inbox-raw", cfg=cfg,
                            source="inbox", proposal=ev)
            c.move(path, c.inbox("processed", cfg))
            res["duplicate"] += 1
            continue
        try:
            got = ex.extract(path)
        except ex.Unsupported as e:
            q.write_receipt(pid, "rejected", reason=str(e), agent="inbox-raw", cfg=cfg,
                            source="inbox", proposal=ev)
            c.move(path, c.inbox("processed", cfg))
            res["rejected"] += 1
            continue
        except ex.ExtractUnavailable as e:
            touched.append(pid)
            row = q.record(qs, pid, status="failed", last_error=str(e))
            row["attempts"] = row.get("attempts", 0) + 1
            if row["attempts"] >= q.MAX_ATTEMPTS:
                q.write_receipt(pid, "rejected", reason=f"多次抽取失败：{e}", agent="inbox-raw", cfg=cfg,
                            source="inbox", proposal=ev)
                c.move(path, c.inbox("processed", cfg))
                row["status"] = "rejected"
            else:
                q.write_receipt(pid, "failed", reason=str(e), agent="inbox-raw", cfg=cfg,
                                source="inbox", proposal=ev, attempt=row["attempts"])
            res["deferred"] += 1
            continue
        if not (got.get("text") or "").strip() and got["kind"] != "image":
            q.write_receipt(pid, "rejected", reason="没有抽取到任何文字", agent="inbox-raw", cfg=cfg,
                            source="inbox", proposal=ev)
            c.move(path, c.inbox("processed", cfg))
            res["rejected"] += 1
            continue
        stem, ext = os.path.splitext(name)
        title = got.get("title") or stem
        dated = f"{c.now().strftime('%Y-%m-%d')}-{c.slugify(stem)}{ext.lower()}"
        dst = c.move(path, c.raw_dir(), dated)
        raw_rel = "raw/" + os.path.basename(dst)
        extracted_rel = raw_rel
        if got["kind"] in ("pdf", "image", "html"):
            extracted_rel = raw_rel + ".extracted.md"
            c.write_text(os.path.join(c.root(), extracted_rel), got.get("text") or "")
        slug = c.slugify(title)
        target = f"wiki/sources/{slug}.md"
        n = 1
        while os.path.exists(c.abs_page(target)):
            target = f"wiki/sources/{slug}-{n}.md"
            n += 1
        # origin/raw_name:内部 ingest 提案仍记着「资料是从收件箱来的」,后续纳入事件才会标 source=inbox
        meta = {"id": pid, "agent": "wai-ingest", "op": "ingest", "target": target, "raw": raw_rel,
                "extracted": extracted_rel, "kind": got["kind"], "title": title,
                "origin": "inbox", "raw_name": name}
        if got.get("image"):
            meta["image"] = raw_rel
        if got.get("ocr_pages"):
            meta["ocr_pages"] = [str(x) for x in got["ocr_pages"]]
        q.submit_internal(meta, f"新资料《{title}》（{got['kind']}），原文见 {raw_rel}。")
        q.emit_once("enqueued", ev)
        index[sha] = {"raw": raw_rel, "page": target, "ts": c.now_iso()}
        c.save_json(c.state_path("raw_index.json"), index)
        res["queued"] += 1
    q.commit(qs, touched)
    return res
