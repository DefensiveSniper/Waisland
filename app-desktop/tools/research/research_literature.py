#!/usr/bin/env python3
"""Tiered literature funnel CLI (L0 Wiki, L1 Open Access, L2 AbleSci queue, L3 Local upload)."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any, Callable

HERE = Path(__file__).resolve().parent
WIKI_TOOLS = HERE.parent / "wiki"
for _p in (str(HERE), str(WIKI_TOOLS)):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import research_board as rb  # noqa: E402
import research_wiki as rw  # noqa: E402
import wk_common as wc  # noqa: E402
import wk_extract as wx  # noqa: E402

DEFAULT_ABLESCI_CAP = 5
USER_AGENT = "WAI-Research-Workflow/1.0 (mailto:wai-research@local)"
ALLOWED_UPLOAD_EXTS = {".pdf", ".md", ".markdown", ".txt", ".html", ".htm"}

_GITHUB_RE = re.compile(r"https?://(?:www\.)?github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", re.I)
_ATOM_NS = {"atom": "http://www.w3.org/2005/Atom", "arxiv": "http://arxiv.org/schemas/atom"}

HttpFetchFn = Callable[[str, dict[str, str] | None], tuple[bytes, str]]


def default_http_fetch(url: str, headers: dict[str, str] | None = None) -> tuple[bytes, str]:
    hdrs = {"User-Agent": USER_AGENT}
    if headers:
        hdrs.update(headers)
    req = urllib.request.Request(url, headers=hdrs, method="GET")
    with urllib.request.urlopen(req, timeout=25) as resp:
        ctype = str(resp.headers.get("Content-Type") or "")
        return resp.read(), ctype


def canonical_paper_id(doi: str = "", arxiv_id: str = "", title: str = "") -> str:
    ndoi = rw.normalize_doi(doi)
    if ndoi:
        return f"doi:{ndoi}"
    narx = rw.normalize_arxiv_id(arxiv_id)
    if narx:
        return f"arxiv:{narx}"
    ntitle = rw.normalize_title(title)
    digest = hashlib.sha1(ntitle.encode("utf-8")).hexdigest()[:12]
    return f"title:{digest}"


def _extract_code_url(text: str) -> str:
    m = _GITHUB_RE.search(text or "")
    if not m:
        return ""
    return m.group(0).rstrip(".,);]")


def _reconstruct_openalex_abstract(inv: dict[str, list[int]] | None) -> str:
    if not isinstance(inv, dict) or not inv:
        return ""
    pairs: list[tuple[int, str]] = []
    for word, positions in inv.items():
        if isinstance(positions, list):
            for pos in positions:
                if isinstance(pos, int):
                    pairs.append((pos, str(word)))
    pairs.sort(key=lambda x: x[0])
    return " ".join(w for _, w in pairs)


def search_openalex(
    query: str,
    limit: int = 15,
    year_from: int | None = None,
    fetch_fn: HttpFetchFn = default_http_fetch,
) -> list[dict[str, Any]]:
    params: dict[str, str] = {
        "search": query,
        "per-page": str(max(1, min(limit, 50))),
        "sort": "relevance_score:desc",
    }
    if year_from:
        params["filter"] = f"from_publication_date:{year_from}-01-01"
    url = "https://api.openalex.org/works?" + urllib.parse.urlencode(params)
    raw, _ = fetch_fn(url, {"Accept": "application/json"})
    data = json.loads(raw.decode("utf-8", "replace"))
    out: list[dict[str, Any]] = []
    for work in data.get("results") or []:
        title = str(work.get("display_name") or work.get("title") or "").strip()
        if not title:
            continue
        doi = rw.normalize_doi(str(work.get("doi") or ""))
        ids = work.get("ids") or {}
        arxiv_id = ""
        for cand_url in (ids.get("openalex"), (work.get("open_access") or {}).get("oa_url")):
            m = re.search(r"arxiv\.org/(?:abs|pdf)/(\d{4}\.\d{4,5}(?:v\d+)?)", str(cand_url or ""), re.I)
            if m:
                arxiv_id = rw.normalize_arxiv_id(m.group(1))
                break
        best_oa = work.get("best_oa_location") or {}
        oa_url = str(best_oa.get("pdf_url") or (work.get("open_access") or {}).get("oa_url") or "").strip()
        primary = work.get("primary_location") or {}
        venue = str(((primary.get("source") or {}).get("display_name")) or "").strip()
        authors = [
            str(((a.get("author") or {}).get("display_name")) or "").strip()
            for a in (work.get("authorships") or [])[:12]
        ]
        authors = [a for a in authors if a]
        abstract = _reconstruct_openalex_abstract(work.get("abstract_inverted_index"))
        out.append(
            {
                "paper_id": canonical_paper_id(doi=doi, arxiv_id=arxiv_id, title=title),
                "title": title,
                "authors": authors,
                "year": work.get("publication_year"),
                "venue": venue,
                "doi": doi,
                "arxiv_id": arxiv_id,
                "abstract": abstract,
                "citation_count": int(work.get("cited_by_count") or 0),
                "oa_url": oa_url,
                "html_url": f"https://arxiv.org/html/{arxiv_id}" if arxiv_id else "",
                "code_url": _extract_code_url(abstract),
                "source_api": "openalex",
            }
        )
    return out


def search_arxiv(
    query: str,
    limit: int = 15,
    year_from: int | None = None,
    fetch_fn: HttpFetchFn = default_http_fetch,
) -> list[dict[str, Any]]:
    params = {
        "search_query": f"all:{query}",
        "start": "0",
        "max_results": str(max(1, min(limit, 50))),
        "sortBy": "relevance",
        "sortOrder": "descending",
    }
    url = "https://export.arxiv.org/api/query?" + urllib.parse.urlencode(params)
    raw, _ = fetch_fn(url, {"Accept": "application/atom+xml"})
    root = ET.fromstring(raw.decode("utf-8", "replace"))
    out: list[dict[str, Any]] = []
    for entry in root.findall("atom:entry", _ATOM_NS):
        title = re.sub(r"\s+", " ", (entry.findtext("atom:title", "", _ATOM_NS) or "")).strip()
        if not title:
            continue
        id_text = (entry.findtext("atom:id", "", _ATOM_NS) or "").strip()
        arxiv_id = rw.normalize_arxiv_id(id_text)
        published = (entry.findtext("atom:published", "", _ATOM_NS) or "").strip()
        year = int(published[:4]) if len(published) >= 4 and published[:4].isdigit() else None
        if year_from and year and year < year_from:
            continue
        abstract = re.sub(r"\s+", " ", (entry.findtext("atom:summary", "", _ATOM_NS) or "")).strip()
        doi = rw.normalize_doi(entry.findtext("arxiv:doi", "", _ATOM_NS) or "")
        authors = [
            (a.findtext("atom:name", "", _ATOM_NS) or "").strip()
            for a in entry.findall("atom:author", _ATOM_NS)[:12]
        ]
        authors = [a for a in authors if a]
        pdf_url = f"https://arxiv.org/pdf/{arxiv_id}.pdf" if arxiv_id else ""
        for link in entry.findall("atom:link", _ATOM_NS):
            if link.attrib.get("title") == "pdf" and link.attrib.get("href"):
                pdf_url = link.attrib["href"]
                break
        out.append(
            {
                "paper_id": canonical_paper_id(doi=doi, arxiv_id=arxiv_id, title=title),
                "title": title,
                "authors": authors,
                "year": year,
                "venue": "arXiv",
                "doi": doi,
                "arxiv_id": arxiv_id,
                "abstract": abstract,
                "citation_count": 0,
                "oa_url": pdf_url,
                "html_url": f"https://arxiv.org/html/{arxiv_id}" if arxiv_id else "",
                "code_url": _extract_code_url(abstract),
                "source_api": "arxiv",
            }
        )
    return out


def search_semantic_scholar(
    query: str,
    limit: int = 15,
    year_from: int | None = None,
    fetch_fn: HttpFetchFn = default_http_fetch,
) -> list[dict[str, Any]]:
    params: dict[str, str] = {
        "query": query,
        "limit": str(max(1, min(limit, 50))),
        "fields": "title,year,venue,authors,externalIds,openAccessPdf,citationCount,abstract",
    }
    if year_from:
        params["year"] = f"{year_from}-"
    url = "https://api.semanticscholar.org/graph/v1/paper/search?" + urllib.parse.urlencode(params)
    raw, _ = fetch_fn(url, {"Accept": "application/json"})
    data = json.loads(raw.decode("utf-8", "replace"))
    out: list[dict[str, Any]] = []
    for row in data.get("data") or []:
        title = str(row.get("title") or "").strip()
        if not title:
            continue
        ext = row.get("externalIds") or {}
        doi = rw.normalize_doi(str(ext.get("DOI") or ""))
        arxiv_id = rw.normalize_arxiv_id(str(ext.get("ArXiv") or ""))
        oa_url = str(((row.get("openAccessPdf") or {}).get("url")) or "").strip()
        if not oa_url and arxiv_id:
            oa_url = f"https://arxiv.org/pdf/{arxiv_id}.pdf"
        authors = [str(a.get("name") or "").strip() for a in (row.get("authors") or [])[:12]]
        authors = [a for a in authors if a]
        abstract = str(row.get("abstract") or "").strip()
        out.append(
            {
                "paper_id": canonical_paper_id(doi=doi, arxiv_id=arxiv_id, title=title),
                "title": title,
                "authors": authors,
                "year": row.get("year"),
                "venue": str(row.get("venue") or "").strip(),
                "doi": doi,
                "arxiv_id": arxiv_id,
                "abstract": abstract,
                "citation_count": int(row.get("citationCount") or 0),
                "oa_url": oa_url,
                "html_url": f"https://arxiv.org/html/{arxiv_id}" if arxiv_id else "",
                "code_url": _extract_code_url(abstract),
                "source_api": "s2",
            }
        )
    return out


def _merge_candidates(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
    merged: list[dict[str, Any]] = []
    by_doi: dict[str, int] = {}
    by_arxiv: dict[str, int] = {}
    by_title: dict[str, int] = {}

    for row in rows:
        doi = rw.normalize_doi(row.get("doi") or "")
        arxiv_id = rw.normalize_arxiv_id(row.get("arxiv_id") or "")
        tkey = rw.normalize_title(row.get("title") or "")
        idx = None
        if doi and doi in by_doi:
            idx = by_doi[doi]
        elif arxiv_id and arxiv_id in by_arxiv:
            idx = by_arxiv[arxiv_id]
        elif tkey and tkey in by_title:
            idx = by_title[tkey]

        if idx is None:
            item = {
                "paper_id": canonical_paper_id(doi=doi, arxiv_id=arxiv_id, title=row.get("title") or ""),
                "title": str(row.get("title") or "").strip(),
                "authors": list(row.get("authors") or []),
                "year": row.get("year"),
                "venue": str(row.get("venue") or "").strip(),
                "doi": doi,
                "arxiv_id": arxiv_id,
                "abstract": str(row.get("abstract") or "").strip(),
                "citation_count": int(row.get("citation_count") or 0),
                "oa_url": str(row.get("oa_url") or "").strip(),
                "html_url": str(row.get("html_url") or "").strip(),
                "code_url": str(row.get("code_url") or "").strip(),
                "channel": "L1" if (row.get("html_url") or row.get("oa_url")) else "L2",
                "state": "discovered",
                "core": False,
                "wiki_path": None,
                "raw_path": None,
                "extracted_path": None,
                "assist_id": None,
            }
            idx = len(merged)
            merged.append(item)
        else:
            cur = merged[idx]
            if doi and not cur["doi"]:
                cur["doi"] = doi
            if arxiv_id and not cur["arxiv_id"]:
                cur["arxiv_id"] = arxiv_id
            cur["paper_id"] = canonical_paper_id(
                doi=cur["doi"], arxiv_id=cur["arxiv_id"], title=cur["title"]
            )
            if row.get("venue") and (not cur["venue"] or cur["venue"] == "arXiv"):
                cur["venue"] = str(row["venue"]).strip()
            if not cur["year"] and row.get("year"):
                cur["year"] = row["year"]
            if len(str(row.get("abstract") or "")) > len(cur["abstract"]):
                cur["abstract"] = str(row["abstract"]).strip()
            if len(row.get("authors") or []) > len(cur["authors"]):
                cur["authors"] = list(row["authors"])
            cur["citation_count"] = max(cur["citation_count"], int(row.get("citation_count") or 0))
            if row.get("html_url") and not cur["html_url"]:
                cur["html_url"] = str(row["html_url"]).strip()
            if row.get("oa_url") and not cur["oa_url"]:
                cur["oa_url"] = str(row["oa_url"]).strip()
            if row.get("code_url") and not cur["code_url"]:
                cur["code_url"] = str(row["code_url"]).strip()
            if cur["html_url"] or cur["oa_url"]:
                cur["channel"] = "L1"

        cur = merged[idx]
        if cur["doi"]:
            by_doi[cur["doi"]] = idx
        if cur["arxiv_id"]:
            by_arxiv[cur["arxiv_id"]] = idx
        if tkey:
            by_title[tkey] = idx
    return merged


def _candidates_path(run_dir: Path) -> Path:
    return run_dir / "00_literature" / "candidates.json"


def _ablesci_pending_path(run_dir: Path) -> Path:
    return run_dir / "00_literature" / "ablesci_pending.json"


def _run_sha1_index_path(run_dir: Path) -> Path:
    return run_dir / "00_literature" / "raw_sha1.json"


def load_candidates(run_dir: Path) -> dict[str, Any]:
    data = rb.read_json(_candidates_path(run_dir), None)
    if not isinstance(data, dict):
        return {"schema_version": 1, "query": "", "updated_at": rb.now_iso(), "items": []}
    data.setdefault("schema_version", 1)
    data.setdefault("items", [])
    return data


def save_candidates(run_dir: Path, doc: dict[str, Any]) -> None:
    doc["schema_version"] = 1
    doc["updated_at"] = rb.now_iso()
    rb.atomic_write_json(_candidates_path(run_dir), doc)


def load_ablesci_pending(run_dir: Path, default_cap: int = DEFAULT_ABLESCI_CAP) -> dict[str, Any]:
    data = rb.read_json(_ablesci_pending_path(run_dir), None)
    if not isinstance(data, dict):
        return {"schema_version": 1, "cap": default_cap, "updated_at": rb.now_iso(), "items": []}
    data.setdefault("schema_version", 1)
    data.setdefault("cap", default_cap)
    data.setdefault("items", [])
    return data


def save_ablesci_pending(run_dir: Path, doc: dict[str, Any]) -> None:
    doc["schema_version"] = 1
    doc["updated_at"] = rb.now_iso()
    rb.atomic_write_json(_ablesci_pending_path(run_dir), doc)


def search_literature(
    run_dir: Path,
    query: str,
    *,
    limit: int = 20,
    sources: list[str] | None = None,
    year_from: int | None = None,
    shortlist: int = 0,
    fetch_fn: HttpFetchFn = default_http_fetch,
) -> dict[str, Any]:
    srcs = [s.strip().lower() for s in (sources or ["openalex", "arxiv", "s2"]) if s.strip()]
    raw_rows: list[dict[str, Any]] = []
    errors: dict[str, str] = {}
    searchers = {
        "openalex": search_openalex,
        "arxiv": search_arxiv,
        "s2": search_semantic_scholar,
    }
    for src in srcs:
        fn = searchers.get(src)
        if fn is None:
            continue
        try:
            raw_rows.extend(fn(query, limit=limit, year_from=year_from, fetch_fn=fetch_fn))
        except Exception as exc:
            errors[src] = str(exc)

    merged = _merge_candidates(raw_rows)
    wiki_hits = 0
    for item in merged:
        hit = rw.lookup_paper(
            doi=item["doi"],
            arxiv_id=item["arxiv_id"],
            paper_id=item["paper_id"],
            title=item["title"],
        )
        if hit["hit"]:
            wiki_hits += 1
            item["channel"] = "L0"
            item["state"] = "indexed_wiki"
            item["wiki_path"] = hit["wiki_path"]

    merged.sort(
        key=lambda x: (
            1 if x["channel"] == "L0" else 0,
            1 if x.get("code_url") else 0,
            int(x.get("citation_count") or 0),
            int(x.get("year") or 0),
        ),
        reverse=True,
    )

    if shortlist > 0:
        for item in merged[:shortlist]:
            if item["state"] == "discovered":
                item["state"] = "shortlisted"
            item["core"] = True

    with rb.run_lock(run_dir):
        doc = load_candidates(run_dir)
        existing_by_id = {it.get("paper_id"): it for it in doc.get("items") or [] if it.get("paper_id")}
        for item in merged:
            pid = item["paper_id"]
            if pid in existing_by_id:
                prev = existing_by_id[pid]
                if prev.get("state") in (
                    "archived_raw",
                    "card_extracted",
                    "indexed_wiki",
                    "waiting_ablesci",
                    "verified_ok",
                    "verify_failed",
                ):
                    item["state"] = prev["state"]
                    item["channel"] = prev.get("channel", item["channel"])
                    item["wiki_path"] = prev.get("wiki_path") or item["wiki_path"]
                    item["raw_path"] = prev.get("raw_path")
                    item["extracted_path"] = prev.get("extracted_path")
                    item["assist_id"] = prev.get("assist_id")
                if prev.get("core"):
                    item["core"] = True
            existing_by_id[pid] = item

        doc["query"] = query
        doc["items"] = list(existing_by_id.values())
        save_candidates(run_dir, doc)
        saved_items = list(doc["items"])

    if rb.board_path(run_dir).is_file():
        for item in saved_items:
            if item["state"] != "discovered":
                rb.upsert_paper(
                    run_dir,
                    {
                        "paper_id": item["paper_id"],
                        "title": item["title"],
                        "year": item.get("year"),
                        "venue": item.get("venue") or "",
                        "channel": item["channel"],
                        "state": item["state"],
                        "wiki_path": item.get("wiki_path"),
                        "raw_path": item.get("raw_path"),
                        "extracted_path": item.get("extracted_path"),
                        "code_url": item.get("code_url") or None,
                    },
                    discovered_total=len(saved_items),
                )
        if not any(it["state"] != "discovered" for it in saved_items):
            with rb.run_lock(run_dir):
                board = rb._load_board_unlocked(run_dir)
                board["literature_stats"]["discovered"] = max(
                    int(board["literature_stats"].get("discovered") or 0),
                    len(saved_items),
                )
                board["updated_at"] = rb.now_iso()
                rb.atomic_write_json(rb.board_path(run_dir), board)

    return {
        "ok": True,
        "query": query,
        "discovered": len(saved_items),
        "new_batch": len(merged),
        "wiki_hits": wiki_hits,
        "errors": errors,
        "candidates_path": str(_candidates_path(run_dir)),
    }


def _pdftotext_extract(path: Path) -> dict[str, Any]:
    title = ""
    pages = 0
    if shutil.which("pdfinfo"):
        try:
            r = subprocess.run(["pdfinfo", str(path)], capture_output=True, text=True, timeout=20)
            if r.returncode == 0:
                for line in r.stdout.splitlines():
                    if line.startswith("Title:"):
                        title = line.split(":", 1)[1].strip()
                    elif line.startswith("Pages:"):
                        val = line.split(":", 1)[1].strip()
                        if val.isdigit():
                            pages = int(val)
        except (OSError, subprocess.TimeoutExpired):
            pass
    text = ""
    if shutil.which("pdftotext"):
        try:
            r = subprocess.run(
                ["pdftotext", "-enc", "UTF-8", str(path), "-"],
                capture_output=True,
                text=True,
                timeout=60,
            )
            if r.returncode == 0:
                text = r.stdout.strip()
        except (OSError, subprocess.TimeoutExpired):
            pass
    return {"kind": "pdf", "title": title, "text": text, "pages": pages, "method": "pdftotext"}


def extract_document(path: Path) -> dict[str, Any]:
    """Extract text via wk_extract first, falling back to pdftotext when island endpoint is offline."""
    try:
        got = wx.extract(str(path))
        got["method"] = "wk_extract"
        return got
    except wx.ExtractUnavailable:
        if path.suffix.lower() == ".pdf":
            return _pdftotext_extract(path)
        raise


def _unique_dest(directory: Path, filename: str) -> Path:
    directory.mkdir(parents=True, exist_ok=True)
    stem, ext = os.path.splitext(filename)
    dst = directory / filename
    n = 1
    while dst.exists():
        dst = directory / f"{stem}-{n}{ext}"
        n += 1
    return dst


def archive_raw_and_extract(
    src_path: Path,
    run_dir: Path,
    *,
    slug_hint: str = "",
    extract_fn: Callable[[Path], dict[str, Any]] = extract_document,
) -> dict[str, Any]:
    """Deduplicate by sha1, archive into run raw/ and Wiki raw/, and write .extracted.md."""
    raw_bytes = src_path.read_bytes()
    sha1 = hashlib.sha1(raw_bytes).hexdigest()
    ext = src_path.suffix.lower() or ".pdf"
    stem = wc.slugify(slug_hint or src_path.stem, limit=40)

    with rb.run_lock(run_dir):
        run_index = rb.read_json(_run_sha1_index_path(run_dir), {})
        if not isinstance(run_index, dict):
            run_index = {}
        prev = run_index.get(sha1)

    if prev:
        prev_raw = run_dir / prev["raw_path"]
        if prev_raw.is_file():
            return {
                "sha1": sha1,
                "duplicate": True,
                "run_raw_path": prev["raw_path"],
                "run_extracted_path": prev["extracted_path"],
                "wiki_raw_rel": prev.get("wiki_raw_rel", ""),
                "wiki_extracted_rel": prev.get("wiki_extracted_rel", ""),
                "title": prev.get("title", ""),
                "kind": prev.get("kind", ext.lstrip(".")),
                "chars": int(prev.get("chars") or 0),
            }

    run_raw_dir = run_dir / "00_literature" / "raw"
    run_raw_dir.mkdir(parents=True, exist_ok=True)
    # Keep files already downloaded into the run raw directory in-place instead of duplicating.
    in_run_raw = (
        os.path.realpath(str(src_path.parent)) == os.path.realpath(str(run_raw_dir))
        and not src_path.name.startswith(".dl-")
    )
    if in_run_raw:
        run_raw_dst = src_path.resolve()
    else:
        run_raw_dst = _unique_dest(run_raw_dir, f"{stem}{ext}")
        if os.path.realpath(str(src_path)) != os.path.realpath(str(run_raw_dst)):
            shutil.copy2(str(src_path), str(run_raw_dst))

    extracted = extract_fn(run_raw_dst)
    extracted_text = str(extracted.get("text") or "")
    run_ext_dst = Path(str(run_raw_dst) + ".extracted.md")
    rb.atomic_write_text(run_ext_dst, extracted_text)

    # Mirror into the Wiki raw store using shared sha1 deduplication.
    wiki_raw_dir = Path(wc.raw_dir())
    wiki_raw_dir.mkdir(parents=True, exist_ok=True)
    wiki_idx_path = wc.state_path("raw_index.json")
    wiki_idx = wc.load_json(wiki_idx_path, {})
    if not isinstance(wiki_idx, dict):
        wiki_idx = {}

    if sha1 in wiki_idx and (Path(wc.root()) / wiki_idx[sha1].get("raw", "")).is_file():
        wiki_raw_rel = wiki_idx[sha1]["raw"]
        wiki_ext_rel = wiki_raw_rel + ".extracted.md"
        wiki_ext_abs = Path(wc.root()) / wiki_ext_rel
        if not wiki_ext_abs.is_file() and extracted_text:
            wc.write_text(str(wiki_ext_abs), extracted_text)
    else:
        dated_name = f"{rb.now().strftime('%Y-%m-%d')}-{stem}{ext}"
        wiki_dst = _unique_dest(wiki_raw_dir, dated_name)
        shutil.copy2(str(run_raw_dst), str(wiki_dst))
        wiki_raw_rel = f"raw/{wiki_dst.name}"
        wiki_ext_rel = wiki_raw_rel + ".extracted.md"
        wc.write_text(str(Path(wc.root()) / wiki_ext_rel), extracted_text)
        wiki_idx[sha1] = {"raw": wiki_raw_rel, "page": "", "ts": rb.now_iso()}
        wc.save_json(wiki_idx_path, wiki_idx)

    run_dir_real = run_dir.resolve()
    run_raw_rel = str(run_raw_dst.resolve().relative_to(run_dir_real))
    run_ext_rel = str(run_ext_dst.resolve().relative_to(run_dir_real))
    record = {
        "sha1": sha1,
        "duplicate": False,
        "run_raw_path": run_raw_rel,
        "run_extracted_path": run_ext_rel,
        "wiki_raw_rel": wiki_raw_rel,
        "wiki_extracted_rel": wiki_ext_rel,
        "title": str(extracted.get("title") or "").strip(),
        "kind": str(extracted.get("kind") or ext.lstrip(".")),
        "chars": len(extracted_text),
    }
    with rb.run_lock(run_dir):
        latest_index = rb.read_json(_run_sha1_index_path(run_dir), {})
        if not isinstance(latest_index, dict):
            latest_index = {}
        latest_index[sha1] = {
            "raw_path": run_raw_rel,
            "extracted_path": run_ext_rel,
            "wiki_raw_rel": wiki_raw_rel,
            "wiki_extracted_rel": wiki_ext_rel,
            "title": record["title"],
            "kind": record["kind"],
            "chars": record["chars"],
            "ts": rb.now_iso(),
        }
        rb.atomic_write_json(_run_sha1_index_path(run_dir), latest_index)
    return record


def _download_open_access(
    item: dict[str, Any],
    run_dir: Path,
    *,
    prefer_html: bool = True,
    fetch_fn: HttpFetchFn = default_http_fetch,
    extract_fn: Callable[[Path], dict[str, Any]] = extract_document,
) -> dict[str, Any] | None:
    slug = wc.slugify(item.get("title") or item.get("paper_id") or "paper", limit=36)
    tmp_dir = run_dir / "00_literature" / "raw"
    tmp_dir.mkdir(parents=True, exist_ok=True)

    attempts: list[tuple[str, str]] = []
    if prefer_html and item.get("html_url"):
        attempts.append(("html", str(item["html_url"])))
    if item.get("oa_url"):
        attempts.append(("pdf", str(item["oa_url"])))
    if not prefer_html and item.get("html_url"):
        attempts.append(("html", str(item["html_url"])))

    for kind, url in attempts:
        try:
            blob, ctype = fetch_fn(url, None)
        except Exception:
            continue
        if not blob:
            continue
        if kind == "html":
            text_head = blob[:4096].decode("utf-8", "replace").lower()
            if "<html" not in text_head and "<article" not in text_head and "<body" not in text_head:
                continue
            tmp_file = _unique_dest(tmp_dir, f".dl-{slug}.html")
            tmp_file.write_bytes(blob)
            try:
                _, plain = wx.html_to_text(blob.decode("utf-8", "replace"))
                if len(plain) < 120:
                    tmp_file.unlink(missing_ok=True)
                    continue
                archived = archive_raw_and_extract(tmp_file, run_dir, slug_hint=slug, extract_fn=extract_fn)
                return archived
            finally:
                tmp_file.unlink(missing_ok=True)
        else:
            # Reject paywall HTML pages masquerading as PDF downloads.
            if not blob.startswith(b"%PDF-"):
                continue
            tmp_file = _unique_dest(tmp_dir, f".dl-{slug}.pdf")
            tmp_file.write_bytes(blob)
            try:
                archived = archive_raw_and_extract(tmp_file, run_dir, slug_hint=slug, extract_fn=extract_fn)
                return archived
            finally:
                tmp_file.unlink(missing_ok=True)
    return None


def _enqueue_ablesci_item(
    pending_doc: dict[str, Any],
    item: dict[str, Any],
    cap: int,
) -> tuple[bool, str]:
    items: list[dict[str, Any]] = pending_doc.setdefault("items", [])
    pid = item.get("paper_id") or ""
    ndoi = rw.normalize_doi(item.get("doi") or "")
    ntitle = rw.normalize_title(item.get("title") or "")
    for row in items:
        if (pid and row.get("paper_id") == pid) or (
            ndoi and rw.normalize_doi(row.get("doi") or "") == ndoi
        ) or (ntitle and rw.normalize_title(row.get("title") or "") == ntitle):
            return True, "already_pending"
    if len(items) >= cap:
        return False, "cap_reached"
    ts = rb.now_iso()
    items.append(
        {
            "assist_id": "",
            "paper_id": pid,
            "title": str(item.get("title") or "").strip(),
            "doi": ndoi,
            "url": str(item.get("oa_url") or "").strip(),
            "state": "queued_for_publish",
            "file_id": "",
            "download_id": "",
            "file_name": "",
            "local_path": "",
            "sha256": "",
            "confidence": "",
            "verify_detail": "",
            "checks": [],
            "unknown_streak": 0,
            "created_at": ts,
            "updated_at": ts,
        }
    )
    return True, "queued_for_publish"


def acquire_literature(
    run_dir: Path,
    *,
    paper_ids: list[str] | None = None,
    acquire_all: bool = False,
    ablesci_cap: int = DEFAULT_ABLESCI_CAP,
    prefer_html: bool = True,
    include_noncore_l2: bool = False,
    fetch_fn: HttpFetchFn = default_http_fetch,
    extract_fn: Callable[[Path], dict[str, Any]] = extract_document,
) -> dict[str, Any]:
    with rb.run_lock(run_dir):
        snap_doc = load_candidates(run_dir)
        snapshot_items = [dict(it) for it in (snap_doc.get("items") or [])]

    want_ids = {p.strip() for p in (paper_ids or []) if p.strip()}
    summary: dict[str, Any] = {
        "ok": True,
        "l0_wiki_hits": [],
        "l1_downloaded": [],
        "l2_queued": [],
        "l2_capped": [],
        "skipped": [],
    }
    cand_updates: dict[str, dict[str, Any]] = {}
    board_updates: list[tuple[dict[str, Any], bool]] = []
    l2_candidates: list[dict[str, Any]] = []

    for item in snapshot_items:
        pid = item.get("paper_id") or ""
        if want_ids and pid not in want_ids:
            continue
        if item.get("state") in (
            "archived_raw",
            "card_extracted",
            "indexed_wiki",
            "waiting_ablesci",
            "verified_ok",
            "verify_failed",
        ):
            if item.get("channel") == "L0" and item.get("wiki_path"):
                if acquire_all or want_ids or item.get("core"):
                    summary["l0_wiki_hits"].append(pid)
            else:
                summary["skipped"].append(pid)
            continue
        if not want_ids and not acquire_all and item.get("state") not in ("shortlisted", "acquiring"):
            continue

        # L0: check Wiki before any network request.
        hit = rw.lookup_paper(
            doi=item.get("doi") or "",
            arxiv_id=item.get("arxiv_id") or "",
            paper_id=pid,
            title=item.get("title") or "",
        )
        if hit["hit"]:
            cand_updates[pid] = {
                "channel": "L0",
                "state": "indexed_wiki",
                "wiki_path": hit["wiki_path"],
            }
            summary["l0_wiki_hits"].append(pid)
            board_updates.append(
                (
                    {
                        "paper_id": pid,
                        "title": item["title"],
                        "year": item.get("year"),
                        "venue": item.get("venue") or "",
                        "channel": "L0",
                        "state": "indexed_wiki",
                        "wiki_path": hit["wiki_path"],
                        "code_url": item.get("code_url") or None,
                        "note": f"L0 Wiki 复用 ({hit['match_by']})",
                    },
                    True,
                )
            )
            continue

        # L1: open access download (prefer arXiv HTML, fallback PDF / OA PDF).
        archived = _download_open_access(
            item,
            run_dir,
            prefer_html=prefer_html,
            fetch_fn=fetch_fn,
            extract_fn=extract_fn,
        )
        if archived is not None:
            cand_updates[pid] = {
                "channel": "L1",
                "state": "archived_raw",
                "raw_path": archived["run_raw_path"],
                "extracted_path": archived["run_extracted_path"],
            }
            summary["l1_downloaded"].append(
                {
                    "paper_id": pid,
                    "raw_path": archived["run_raw_path"],
                    "extracted_path": archived["run_extracted_path"],
                    "wiki_raw_rel": archived["wiki_raw_rel"],
                }
            )
            board_updates.append(
                (
                    {
                        "paper_id": pid,
                        "title": item["title"],
                        "year": item.get("year"),
                        "venue": item.get("venue") or "",
                        "channel": "L1",
                        "state": "archived_raw",
                        "raw_path": archived["run_raw_path"],
                        "extracted_path": archived["run_extracted_path"],
                        "code_url": item.get("code_url") or None,
                        "note": f"L1 开放直下 ({archived['kind']})",
                    },
                    True,
                )
            )
            continue

        # L2: defer queueing to locked merge so concurrent watcher transitions are never lost.
        if item.get("core") or include_noncore_l2 or pid in want_ids:
            l2_candidates.append(item)
        else:
            summary["skipped"].append(pid)

    # Reload and merge under run_lock after network I/O to preserve concurrent watcher updates.
    protected_states = {"waiting_ablesci", "verified_ok", "verify_failed", "archived_raw", "card_extracted", "indexed_wiki"}
    skipped_board_pids: set[str] = set()
    with rb.run_lock(run_dir):
        pending = load_ablesci_pending(run_dir, default_cap=ablesci_cap)
        pending["cap"] = int(ablesci_cap)
        for item in l2_candidates:
            pid = item.get("paper_id") or ""
            ok_q, reason = _enqueue_ablesci_item(pending, item, cap=int(ablesci_cap))
            if ok_q and reason == "queued_for_publish":
                cand_updates[pid] = {"channel": "L2", "state": "acquiring"}
                summary["l2_queued"].append({"paper_id": pid, "title": item["title"], "doi": item.get("doi") or ""})
                board_updates.append(
                    (
                        {
                            "paper_id": pid,
                            "title": item["title"],
                            "year": item.get("year"),
                            "venue": item.get("venue") or "",
                            "channel": "L2",
                            "state": "acquiring",
                            "note": "L2 待发起科研通求助（后台监听，不阻塞）",
                        },
                        False,
                    )
                )
            elif ok_q:
                summary["skipped"].append(pid)
            else:
                summary["l2_capped"].append(pid)
        save_ablesci_pending(run_dir, pending)

        fresh_doc = load_candidates(run_dir)
        for row in fresh_doc.get("items") or []:
            pid = row.get("paper_id") or ""
            patch = cand_updates.get(pid)
            if not patch:
                continue
            if patch.get("state") == "acquiring" and row.get("state") in protected_states:
                skipped_board_pids.add(pid)
                continue
            row.update(patch)
        save_candidates(run_dir, fresh_doc)
        total_candidates = len(fresh_doc.get("items") or [])

    if rb.board_path(run_dir).is_file():
        for payload, emit_ev in board_updates:
            if payload.get("state") == "acquiring" and payload.get("paper_id") in skipped_board_pids:
                continue
            rb.upsert_paper(
                run_dir,
                payload,
                discovered_total=total_candidates,
                emit_event=emit_ev,
                actor="literature-funnel",
            )

    summary["ablesci_pending_path"] = str(_ablesci_pending_path(run_dir))
    summary["ablesci_cap"] = int(ablesci_cap)
    return summary


def register_ablesci_assist(
    run_dir: Path,
    *,
    paper_id: str,
    assist_id: str,
    title: str = "",
    doi: str = "",
    url: str = "",
    cap: int = DEFAULT_ABLESCI_CAP,
) -> dict[str, Any]:
    """Record a published AbleSci assist_id into ablesci_pending.json as waiting."""
    hid = (assist_id or "").strip()
    if not hid:
        raise ValueError("assist_id is required")
    with rb.run_lock(run_dir):
        pending = load_ablesci_pending(run_dir, default_cap=cap)
        eff_cap = int(pending.get("cap") or cap)
        items: list[dict[str, Any]] = pending.setdefault("items", [])
        ts = rb.now_iso()
        target = None
        for row in items:
            if (paper_id and row.get("paper_id") == paper_id) or row.get("assist_id") == hid:
                target = row
                break
        if target is None:
            if len(items) >= eff_cap:
                raise ValueError(f"AbleSci per-run cap ({eff_cap}) reached")
            target = {
                "assist_id": hid,
                "paper_id": paper_id or canonical_paper_id(doi=doi, title=title),
                "title": title,
                "doi": rw.normalize_doi(doi),
                "url": url,
                "state": "waiting",
                "file_id": "",
                "download_id": "",
                "file_name": "",
                "local_path": "",
                "sha256": "",
                "confidence": "",
                "verify_detail": "",
                "checks": [],
                "unknown_streak": 0,
                "created_at": ts,
                "updated_at": ts,
            }
            items.append(target)
        else:
            target["assist_id"] = hid
            if title:
                target["title"] = title
            if doi:
                target["doi"] = rw.normalize_doi(doi)
            if url:
                target["url"] = url
            target["state"] = "waiting"
            target["updated_at"] = ts
        save_ablesci_pending(run_dir, pending)

        doc = load_candidates(run_dir)
        for row in doc.get("items") or []:
            if row.get("paper_id") == target["paper_id"]:
                row["channel"] = "L2"
                row["state"] = "waiting_ablesci"
                row["assist_id"] = hid
        save_candidates(run_dir, doc)
        pending_count = len(items)

    if rb.board_path(run_dir).is_file():
        rb.upsert_paper(
            run_dir,
            {
                "paper_id": target["paper_id"],
                "title": target["title"] or target["paper_id"],
                "channel": "L2",
                "state": "waiting_ablesci",
                "assist_id": hid,
                "note": f"科研通求助 {hid} 已发出（后台监听中）",
            },
        )
        rb.append_event(
            run_dir,
            stage="stage_0",
            actor="coordinator",
            kind="ablesci_published",
            title=f"已发布科研通求助 {hid}",
            detail=target["title"] or target["paper_id"],
            verdict="waiting",
            artifacts=["00_literature/ablesci_pending.json"],
        )
    return {"ok": True, "item": target, "pending_count": pending_count}


def ingest_ablesci(
    run_dir: Path,
    *,
    assist_id: str = "",
    paper_id: str = "",
    file_path: Path | None = None,
    extract_fn: Callable[[Path], dict[str, Any]] = extract_document,
) -> dict[str, Any]:
    """L2: extract an accepted AbleSci PDF in-place and update the existing L2 paper record."""
    hid = (assist_id or "").strip()
    pid = (paper_id or "").strip()
    if not hid and not pid:
        raise ValueError("must provide assist_id or paper_id")

    with rb.run_lock(run_dir):
        pending = load_ablesci_pending(run_dir)
        matched = None
        for row in pending.get("items") or []:
            if (hid and row.get("assist_id") == hid) or (pid and row.get("paper_id") == pid):
                matched = dict(row)
                break
    if matched is None and file_path is None:
        raise FileNotFoundError(f"AbleSci item not found for assist_id={hid!r} paper_id={pid!r}")

    eff_hid = hid or str((matched or {}).get("assist_id") or "")
    eff_pid = pid or str((matched or {}).get("paper_id") or "") or f"ablesci:{eff_hid}"
    eff_title = str((matched or {}).get("title") or "").strip()
    src = (
        file_path.expanduser().resolve()
        if file_path is not None
        else Path(str((matched or {}).get("local_path") or "")).expanduser().resolve()
    )
    if not src.is_file():
        raise FileNotFoundError(f"AbleSci PDF file not found: {src}")

    archived = archive_raw_and_extract(src, run_dir, slug_hint=eff_title or src.stem, extract_fn=extract_fn)
    title = eff_title or archived["title"] or src.stem

    with rb.run_lock(run_dir):
        ts = rb.now_iso()
        pending = load_ablesci_pending(run_dir)
        for row in pending.get("items") or []:
            if (eff_hid and row.get("assist_id") == eff_hid) or (eff_pid and row.get("paper_id") == eff_pid):
                row["state"] = "accepted"
                row["local_path"] = str((run_dir / archived["run_raw_path"]).resolve())
                row["updated_at"] = ts
                break
        save_ablesci_pending(run_dir, pending)

        doc = load_candidates(run_dir)
        found_cand = False
        for row in doc.get("items") or []:
            if row.get("paper_id") == eff_pid or (eff_hid and row.get("assist_id") == eff_hid):
                row["channel"] = "L2"
                row["state"] = "archived_raw"
                row["assist_id"] = eff_hid or row.get("assist_id")
                row["raw_path"] = archived["run_raw_path"]
                row["extracted_path"] = archived["run_extracted_path"]
                found_cand = True
                break
        if not found_cand:
            doc["items"].append(
                {
                    "paper_id": eff_pid,
                    "title": title,
                    "authors": [],
                    "year": None,
                    "venue": "",
                    "doi": str((matched or {}).get("doi") or ""),
                    "arxiv_id": "",
                    "abstract": "",
                    "citation_count": 0,
                    "oa_url": "",
                    "html_url": "",
                    "code_url": "",
                    "channel": "L2",
                    "state": "archived_raw",
                    "core": True,
                    "wiki_path": None,
                    "raw_path": archived["run_raw_path"],
                    "extracted_path": archived["run_extracted_path"],
                    "assist_id": eff_hid or None,
                }
            )
        save_candidates(run_dir, doc)
        total_candidates = len(doc.get("items") or [])

    if rb.board_path(run_dir).is_file():
        rb.upsert_paper(
            run_dir,
            {
                "paper_id": eff_pid,
                "title": title,
                "channel": "L2",
                "state": "archived_raw",
                "assist_id": eff_hid or None,
                "raw_path": archived["run_raw_path"],
                "extracted_path": archived["run_extracted_path"],
                "note": f"科研通 {eff_hid} 已采纳并抽取，待精读",
            },
            discovered_total=total_candidates,
        )
        rb.append_event(
            run_dir,
            stage="stage_0",
            actor="coordinator",
            kind="ablesci_accepted",
            title=f"科研通 {eff_hid} 已采纳并抽取",
            detail=title,
            verdict="accepted",
            artifacts=[archived["run_raw_path"], archived["run_extracted_path"]],
        )

    return {
        "ok": True,
        "paper_id": eff_pid,
        "assist_id": eff_hid,
        "title": title,
        "channel": "L2",
        "sha1": archived["sha1"],
        "raw_path": archived["run_raw_path"],
        "extracted_path": archived["run_extracted_path"],
        "wiki_raw_rel": archived["wiki_raw_rel"],
        "chars": archived["chars"],
    }


def ingest_upload(
    run_dir: Path,
    *,
    file_path: Path | None = None,
    extract_fn: Callable[[Path], dict[str, Any]] = extract_document,
) -> dict[str, Any]:
    """L3: ingest user-dropped local PDFs/text from <run-dir>/inbox/ with sha1 dedup."""
    inbox_dir = run_dir / "inbox"
    inbox_dir.mkdir(parents=True, exist_ok=True)
    targets: list[tuple[Path, bool]] = []
    if file_path is not None:
        src = file_path.expanduser().resolve()
        if not src.is_file():
            raise FileNotFoundError(f"upload file not found: {src}")
        in_inbox = os.path.realpath(str(src)).startswith(os.path.realpath(str(inbox_dir)) + os.sep)
        targets.append((src, in_inbox))
    else:
        for name in sorted(os.listdir(inbox_dir)):
            if name.startswith("."):
                continue
            p = inbox_dir / name
            if p.is_file() and p.suffix.lower() in ALLOWED_UPLOAD_EXTS:
                targets.append((p, True))

    has_board = rb.board_path(run_dir).is_file()
    ingested: list[dict[str, Any]] = []
    duplicates: list[dict[str, Any]] = []
    new_rows: list[dict[str, Any]] = []

    for src, remove_after in targets:
        archived = archive_raw_and_extract(src, run_dir, slug_hint=src.stem, extract_fn=extract_fn)
        if remove_after:
            src.unlink(missing_ok=True)
        if archived["duplicate"]:
            duplicates.append({"file": src.name, "sha1": archived["sha1"], "raw_path": archived["run_raw_path"]})
            continue

        title = archived["title"] or src.stem.replace("_", " ").replace("-", " ").strip()
        paper_id = f"local:{archived['sha1'][:12]}"
        cand_row = {
            "paper_id": paper_id,
            "title": title,
            "authors": [],
            "year": None,
            "venue": "Local Upload",
            "doi": "",
            "arxiv_id": "",
            "abstract": "",
            "citation_count": 0,
            "oa_url": "",
            "html_url": "",
            "code_url": "",
            "channel": "L3",
            "state": "archived_raw",
            "core": True,
            "wiki_path": None,
            "raw_path": archived["run_raw_path"],
            "extracted_path": archived["run_extracted_path"],
            "assist_id": None,
        }
        new_rows.append(cand_row)
        ingested.append(
            {
                "paper_id": paper_id,
                "title": title,
                "sha1": archived["sha1"],
                "raw_path": archived["run_raw_path"],
                "extracted_path": archived["run_extracted_path"],
                "wiki_raw_rel": archived["wiki_raw_rel"],
                "chars": archived["chars"],
            }
        )

    if new_rows:
        with rb.run_lock(run_dir):
            doc = load_candidates(run_dir)
            new_ids = {r["paper_id"] for r in new_rows}
            doc["items"] = [it for it in doc["items"] if it.get("paper_id") not in new_ids]
            doc["items"].extend(new_rows)
            save_candidates(run_dir, doc)
            total_candidates = len(doc["items"])
        if has_board:
            for row in new_rows:
                rb.upsert_paper(
                    run_dir,
                    {
                        "paper_id": row["paper_id"],
                        "title": row["title"],
                        "venue": "Local Upload",
                        "channel": "L3",
                        "state": "archived_raw",
                        "raw_path": row["raw_path"],
                        "extracted_path": row["extracted_path"],
                        "note": "L3 本机自传已抽取，待精读",
                    },
                    discovered_total=total_candidates,
                    emit_event=True,
                    actor="inbox-ingest",
                )

    return {"ok": True, "ingested": ingested, "duplicates": duplicates}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="WAI Research tiered literature funnel CLI")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_s = sub.add_parser("search", help="Search OpenAlex / arXiv / Semantic Scholar with L0 Wiki check")
    p_s.add_argument("--run-dir", required=True)
    p_s.add_argument("--query", required=True)
    p_s.add_argument("--limit", type=int, default=20)
    p_s.add_argument("--sources", default="openalex,arxiv,s2")
    p_s.add_argument("--year-from", type=int)
    p_s.add_argument("--shortlist", type=int, default=0)

    p_a = sub.add_parser("acquire", help="Run L0 -> L1 -> L2 acquisition funnel on candidates")
    p_a.add_argument("--run-dir", required=True)
    p_a.add_argument("--paper-ids", default="")
    p_a.add_argument("--all", action="store_true", dest="acquire_all")
    p_a.add_argument("--ablesci-cap", type=int, default=DEFAULT_ABLESCI_CAP)
    p_a.add_argument("--no-prefer-html", action="store_true")
    p_a.add_argument("--include-noncore-l2", action="store_true")

    p_r = sub.add_parser("register-ablesci", help="Register published AbleSci assist_id as waiting")
    p_r.add_argument("--run-dir", required=True)
    p_r.add_argument("--paper-id", required=True)
    p_r.add_argument("--assist-id", required=True)
    p_r.add_argument("--title", default="")
    p_r.add_argument("--doi", default="")
    p_r.add_argument("--url", default="")
    p_r.add_argument("--ablesci-cap", type=int, default=DEFAULT_ABLESCI_CAP)

    p_ia = sub.add_parser("ingest-ablesci", help="L2: extract accepted AbleSci PDF in-place and update L2 paper")
    p_ia.add_argument("--run-dir", required=True)
    p_ia.add_argument("--assist-id", default="")
    p_ia.add_argument("--paper-id", default="")
    p_ia.add_argument("--file", dest="file_path")

    p_u = sub.add_parser("ingest-upload", help="L3: ingest local PDFs from <run-dir>/inbox/")
    p_u.add_argument("--run-dir", required=True)
    p_u.add_argument("--file", dest="file_path")

    args = ap.parse_args(argv)
    try:
        rdir = Path(args.run_dir).expanduser().resolve()
        if args.cmd == "search":
            out = search_literature(
                rdir,
                args.query,
                limit=args.limit,
                sources=[x for x in args.sources.split(",") if x.strip()],
                year_from=args.year_from,
                shortlist=args.shortlist,
            )
        elif args.cmd == "acquire":
            pids = [x for x in args.paper_ids.split(",") if x.strip()]
            out = acquire_literature(
                rdir,
                paper_ids=pids or None,
                acquire_all=args.acquire_all,
                ablesci_cap=args.ablesci_cap,
                prefer_html=not args.no_prefer_html,
                include_noncore_l2=args.include_noncore_l2,
            )
        elif args.cmd == "register-ablesci":
            out = register_ablesci_assist(
                rdir,
                paper_id=args.paper_id,
                assist_id=args.assist_id,
                title=args.title,
                doi=args.doi,
                url=args.url,
                cap=args.ablesci_cap,
            )
        elif args.cmd == "ingest-ablesci":
            fpath = Path(args.file_path) if args.file_path else None
            out = ingest_ablesci(
                rdir,
                assist_id=args.assist_id,
                paper_id=args.paper_id,
                file_path=fpath,
            )
        elif args.cmd == "ingest-upload":
            fpath = Path(args.file_path) if args.file_path else None
            out = ingest_upload(rdir, file_path=fpath)
        else:
            raise ValueError(f"unknown command: {args.cmd}")
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False), file=sys.stderr)
        return 1

    print(json.dumps(out, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
