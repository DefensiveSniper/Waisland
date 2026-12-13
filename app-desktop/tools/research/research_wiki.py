#!/usr/bin/env python3
"""Dual-layer single-file Wiki paper card helper and matrix builder."""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
WIKI_TOOLS = HERE.parent / "wiki"
for _p in (str(HERE), str(WIKI_TOOLS)):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import research_board as rb  # noqa: E402
import wk_common as wc  # noqa: E402
import wk_nav  # noqa: E402
import wk_run  # noqa: E402

READING_SCHEMA_VERSION = 1

REQUIRED_SECTIONS = (
    ("core_problem", "Core Problem & Thesis"),
    ("method", "Method & Key Formulations"),
    ("experiments", "Experimental Setup & Baselines"),
    ("limitations_raw", "Methodological Limitations"),
    ("open_questions", "Open Questions & Code Notes"),
)

_SECTION_ALIASES = {
    "core problem & thesis": "core_problem",
    "core problem and thesis": "core_problem",
    "method & key formulations": "method",
    "method and key formulations": "method",
    "experimental setup & baselines": "experiments",
    "experimental setup and baselines": "experiments",
    "methodological limitations": "limitations_raw",
    "open questions & code notes": "open_questions",
    "open questions and code notes": "open_questions",
}

_DOI_PREFIX = re.compile(r"^(?:https?://(?:dx\.)?doi\.org/|doi:)\s*", re.I)
_ARXIV_PREFIX = re.compile(r"^(?:https?://arxiv\.org/(?:abs|pdf|html)/|arxiv:)\s*", re.I)
_ARXIV_VER = re.compile(r"v\d+$", re.I)
_TITLE_CLEAN = re.compile(r"[^0-9a-z\u4e00-\u9fff]+")

_FLAW_RE = re.compile(
    r"^\s*(?:[-*+]|\d+[.)])?\s*\*{0,2}(?:Methodological\s+Flaw|Flaw)\*{0,2}\s*[:：]\s*(.+)$",
    re.I,
)
_WHY_RE = re.compile(
    r"^\s*(?:[-*+]|\d+[.)])?\s*\*{0,2}(?:Why(?:\s+it\s+limits\s+the\s+method)?)\*{0,2}\s*[:：]\s*(.+)$",
    re.I,
)
_OPP_RE = re.compile(
    r"^\s*(?:[-*+]|\d+[.)])?\s*\*{0,2}(?:Opportunity(?:\s+for\s+Improvement)?)\*{0,2}\s*[:：]\s*(.+)$",
    re.I,
)


def normalize_doi(doi: str) -> str:
    s = _DOI_PREFIX.sub("", (doi or "").strip())
    return s.strip().rstrip(".").lower()


def normalize_arxiv_id(arxiv_id: str, strip_version: bool = True) -> str:
    s = _ARXIV_PREFIX.sub("", (arxiv_id or "").strip())
    if s.lower().endswith(".pdf"):
        s = s[:-4]
    s = s.strip().strip("/")
    if strip_version:
        s = _ARXIV_VER.sub("", s)
    return s.lower()


def normalize_title(title: str) -> str:
    s = _TITLE_CLEAN.sub(" ", (title or "").strip().lower())
    return re.sub(r"\s+", " ", s).strip()


def paper_slug(title_or_slug: str, year: int | str | None = None) -> str:
    raw = (title_or_slug or "").strip()
    if raw.lower().startswith("paper-"):
        raw = raw[6:]
    base = wc.slugify(raw, limit=36)
    yr = str(year or "").strip()
    if yr and yr.isdigit() and not base.endswith(f"-{yr}"):
        candidate = f"{base}-{yr}"
    else:
        candidate = base
    candidate = wc.slugify(candidate, limit=42)
    return f"paper-{candidate}"


def _clean_scalar(value: Any) -> str:
    # wk_common.parse_doc parses empty YAML scalars as []; normalize back to empty string.
    if value is None or value == []:
        return ""
    if isinstance(value, list):
        return ", ".join(str(x) for x in value if str(x).strip())
    return str(value).strip()


def _clean_int(value: Any) -> int | None:
    s = _clean_scalar(value)
    if not s:
        return None
    try:
        return int(s)
    except ValueError:
        return None


def _sanitize_list_item(text: str) -> str:
    return str(text or "").replace('"', "'").replace("\n", " ").strip()


def _scalar_or_quoted(text: str) -> str:
    s = str(text or "").replace("\n", " ").strip()
    return '""' if not s else s


def parse_limitations(section_text: str) -> list[dict[str, str]]:
    """Extract ScientistTwo 3-part limitations (Flaw / Why / Opportunity)."""
    items: list[dict[str, str]] = []
    cur: dict[str, str] | None = None
    pending_title = ""
    for line in (section_text or "").splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        if stripped.startswith("### "):
            pending_title = stripped[4:].strip()
            continue
        m_flaw = _FLAW_RE.match(line)
        if m_flaw:
            if cur is not None:
                items.append(cur)
            cur = {
                "title": pending_title,
                "flaw": m_flaw.group(1).strip(),
                "why": "",
                "opportunity": "",
            }
            pending_title = ""
            continue
        m_why = _WHY_RE.match(line)
        if m_why:
            if cur is None:
                cur = {"title": pending_title, "flaw": "", "why": "", "opportunity": ""}
                pending_title = ""
            cur["why"] = m_why.group(1).strip()
            continue
        m_opp = _OPP_RE.match(line)
        if m_opp:
            if cur is None:
                cur = {"title": pending_title, "flaw": "", "why": "", "opportunity": ""}
                pending_title = ""
            cur["opportunity"] = m_opp.group(1).strip()
            continue
    if cur is not None:
        items.append(cur)
    return items


def parse_sections(body: str) -> dict[str, str]:
    sections: dict[str, str] = {key: "" for key, _ in REQUIRED_SECTIONS}
    cur_key: str | None = None
    buf: list[str] = []

    def flush() -> None:
        if cur_key is not None:
            sections[cur_key] = "\n".join(buf).strip()

    for line in (body or "").splitlines():
        if line.startswith("## "):
            flush()
            heading = line[3:].strip().lower()
            cur_key = _SECTION_ALIASES.get(heading)
            buf = []
        elif cur_key is not None:
            buf.append(line)
    flush()
    return sections


def parse_paper_card(text: str, rel_path: str) -> dict[str, Any]:
    meta, body = wc.parse_doc(wc.strip_backlinks(text or ""))
    sections = parse_sections(body)
    slug = Path(rel_path).stem
    year = _clean_int(meta.get("year"))
    schema_ver = _clean_int(meta.get("reading_schema_version")) or READING_SCHEMA_VERSION
    return {
        "slug": slug,
        "wiki_path": rel_path,
        "paper_id": _clean_scalar(meta.get("paper_id")),
        "title": _clean_scalar(meta.get("title")) or slug,
        "summary": _clean_scalar(meta.get("summary")),
        "year": year,
        "venue": _clean_scalar(meta.get("venue")),
        "authors": wc.as_list(meta.get("authors")),
        "aliases": wc.as_list(meta.get("aliases")),
        "keywords": wc.as_list(meta.get("keywords")),
        "questions": wc.as_list(meta.get("questions")),
        "sources": wc.as_list(meta.get("sources")),
        "provenance": wc.as_list(meta.get("provenance")),
        "code_url": _clean_scalar(meta.get("code_url")),
        "datasets": wc.as_list(meta.get("datasets")),
        "metrics": wc.as_list(meta.get("metrics")),
        "assumptions": wc.as_list(meta.get("assumptions")),
        "limitation_tags": wc.as_list(meta.get("limitation_tags")),
        "raw_pdf": _clean_scalar(meta.get("raw_pdf")),
        "extracted_md": _clean_scalar(meta.get("extracted_md")),
        "reading_schema_version": schema_ver,
        "updated": _clean_scalar(meta.get("updated")),
        "sections": sections,
        "limitations": parse_limitations(sections.get("limitations_raw", "")),
    }


def _format_limitations_section(raw_or_list: Any) -> str:
    if isinstance(raw_or_list, str):
        return raw_or_list.strip()
    if isinstance(raw_or_list, list):
        blocks: list[str] = []
        for idx, item in enumerate(raw_or_list, start=1):
            if not isinstance(item, dict):
                continue
            title = str(item.get("title") or f"Limitation {idx}").strip()
            flaw = str(item.get("flaw") or item.get("methodological_flaw") or "").strip()
            why = str(item.get("why") or item.get("why_it_limits") or "").strip()
            opp = str(item.get("opportunity") or item.get("opportunity_for_improvement") or "").strip()
            lines = [f"### L{idx}: {title}"]
            lines.append(f"- **Methodological Flaw**: {flaw}")
            lines.append(f"- **Why it limits the method**: {why}")
            lines.append(f"- **Opportunity for Improvement**: {opp}")
            blocks.append("\n".join(lines))
        return "\n\n".join(blocks).strip()
    return ""


def render_paper_card(card: dict[str, Any]) -> tuple[str, str]:
    """Validate and render a single-file dual-layer paper card. Returns (rel_path, markdown)."""
    title = str(card.get("title") or "").strip()
    paper_id = str(card.get("paper_id") or "").strip()
    if not title:
        raise ValueError("paper card requires title")
    if not paper_id:
        raise ValueError("paper card requires paper_id (e.g. doi:... or arxiv:...)")

    slug = str(card.get("slug") or "").strip()
    slug = paper_slug(slug or title, year=card.get("year"))
    rel_path = f"wiki/sources/{slug}.md"
    if not wc.page_path_ok(rel_path):
        raise ValueError(f"invalid wiki paper path: {rel_path}")

    sec_in = card.get("sections") if isinstance(card.get("sections"), dict) else {}
    sec_core = str(sec_in.get("core_problem") or card.get("core_problem") or "").strip()
    sec_method = str(sec_in.get("method") or card.get("method") or "").strip()
    sec_exp = str(sec_in.get("experiments") or card.get("experiments") or "").strip()
    sec_lim = _format_limitations_section(
        sec_in.get("limitations_raw")
        or card.get("limitations_raw")
        or card.get("limitations")
        or ""
    )
    sec_open = str(sec_in.get("open_questions") or card.get("open_questions") or "").strip()

    section_bodies = {
        "core_problem": sec_core,
        "method": sec_method,
        "experiments": sec_exp,
        "limitations_raw": sec_lim,
        "open_questions": sec_open,
    }
    missing = [heading for key, heading in REQUIRED_SECTIONS if not section_bodies[key]]
    if missing:
        raise ValueError(f"paper card missing required sections: {', '.join(missing)}")
    if not parse_limitations(sec_lim):
        raise ValueError(
            "Methodological Limitations must include Flaw / Why / Opportunity structured entries"
        )

    raw_pdf = str(card.get("raw_pdf") or "").strip()
    extracted_md = str(card.get("extracted_md") or "").strip()
    sources = [_sanitize_list_item(x) for x in wc.as_list(card.get("sources"))]
    for src in (raw_pdf, extracted_md):
        if src and src not in sources:
            sources.append(_sanitize_list_item(src))

    aliases = [_sanitize_list_item(x) for x in wc.as_list(card.get("aliases"))]
    if paper_id not in aliases:
        aliases.append(_sanitize_list_item(paper_id))

    provenance = [_sanitize_list_item(x) for x in wc.as_list(card.get("provenance"))] or ["wai-research"]
    meta = {
        "title": title,
        "kind": "source",
        "summary": _scalar_or_quoted(card.get("summary") or sec_core[:160]),
        "aliases": aliases,
        "keywords": [_sanitize_list_item(x) for x in wc.as_list(card.get("keywords"))],
        "questions": [_sanitize_list_item(x) for x in wc.as_list(card.get("questions"))],
        "sources": sources,
        "provenance": provenance,
        "updated": wc.now_iso(),
        "paper_id": paper_id,
        "year": str(card.get("year") or "").strip() or '""',
        "venue": _scalar_or_quoted(card.get("venue") or ""),
        "authors": [_sanitize_list_item(x) for x in wc.as_list(card.get("authors"))],
        "code_url": _scalar_or_quoted(card.get("code_url") or ""),
        "datasets": [_sanitize_list_item(x) for x in wc.as_list(card.get("datasets"))],
        "metrics": [_sanitize_list_item(x) for x in wc.as_list(card.get("metrics"))],
        "assumptions": [_sanitize_list_item(x) for x in wc.as_list(card.get("assumptions"))],
        "limitation_tags": [_sanitize_list_item(x) for x in wc.as_list(card.get("limitation_tags"))],
        "raw_pdf": _scalar_or_quoted(raw_pdf),
        "extracted_md": _scalar_or_quoted(extracted_md),
        "reading_schema_version": str(READING_SCHEMA_VERSION),
    }

    body_blocks = [f"## {heading}\n\n{section_bodies[key]}" for key, heading in REQUIRED_SECTIONS]
    body = "\n\n".join(body_blocks)
    return rel_path, wc.dump_doc(meta, body)


def write_card(
    card: dict[str, Any],
    *,
    submit_to_queue: bool = False,
    submit_only: bool = False,
    run_dir: Path | None = None,
) -> dict[str, Any]:
    rel_path, md_text = render_paper_card(card)
    abs_path = Path(wc.abs_page(rel_path))
    existed = abs_path.is_file()

    if not submit_only:
        abs_path.parent.mkdir(parents=True, exist_ok=True)
        wc.write_text(str(abs_path), md_text)
        if os.path.isdir(wc.wiki_dir()):
            try:
                wk_nav.write_index()
            except OSError:
                pass

    submit_res = None
    if submit_to_queue or submit_only:
        submit_res = wk_run.submit(
            {
                "target": rel_path,
                "op": "revise" if existed else "new",
                "body": md_text,
                "agent": "wai-island",
            }
        )

    if run_dir is not None and rb.board_path(run_dir).is_file():
        paper_update: dict[str, Any] = {
            "paper_id": str(card.get("paper_id") or ""),
            "title": str(card.get("title") or ""),
            "year": card.get("year"),
            "venue": card.get("venue") or "",
            "state": "indexed_wiki",
            "wiki_path": rel_path,
            "raw_path": card.get("raw_pdf") or None,
            "extracted_path": card.get("extracted_md") or None,
            "code_url": card.get("code_url") or None,
            "note": "精读页已入 Wiki",
        }
        explicit_ch = str(card.get("channel") or "").strip()
        if explicit_ch:
            paper_update["channel"] = explicit_ch
        rb.upsert_paper(
            run_dir,
            paper_update,
            emit_event=True,
            actor="paper-reader",
        )

    return {
        "ok": True,
        "wiki_path": rel_path,
        "abs_path": str(abs_path),
        "written": not submit_only,
        "submitted": submit_res,
        "card": parse_paper_card(md_text, rel_path),
    }


def _iter_source_pages() -> list[tuple[str, Path]]:
    found: list[tuple[str, Path]] = []
    seen_abs: set[str] = set()
    primary = Path(wc.wiki_dir()) / "sources"
    fallback = Path(wc.root()) / "sources"
    for directory in (primary, fallback):
        if not directory.is_dir():
            continue
        for name in sorted(os.listdir(directory)):
            if not name.endswith(".md") or name.startswith(".") or name == "_overview.md":
                continue
            p = directory / name
            if not p.is_file():
                continue
            real = os.path.realpath(str(p))
            if real in seen_abs:
                continue
            seen_abs.add(real)
            found.append((f"wiki/sources/{name}", p))
    return found


def list_paper_cards(*, only_paper_prefix: bool = False) -> list[dict[str, Any]]:
    cards: list[dict[str, Any]] = []
    for rel, path in _iter_source_pages():
        if only_paper_prefix and not path.name.startswith("paper-"):
            continue
        text = wc.read_text(str(path))
        if text is None:
            continue
        parsed = parse_paper_card(text, rel)
        parsed["abs_path"] = str(path)
        cards.append(parsed)
    return cards


def _extract_card_ids(card: dict[str, Any]) -> tuple[set[str], set[str], set[str], set[str]]:
    dois: set[str] = set()
    arxivs: set[str] = set()
    raw_ids: set[str] = set()
    titles: set[str] = set()

    pid = card.get("paper_id") or ""
    if pid:
        raw_ids.add(pid.strip().lower())
        if pid.lower().startswith("doi:"):
            dois.add(normalize_doi(pid))
        elif pid.lower().startswith("arxiv:"):
            arxivs.add(normalize_arxiv_id(pid))
    if card.get("title"):
        titles.add(normalize_title(card["title"]))
    for alias in card.get("aliases") or []:
        al = str(alias or "").strip()
        if not al:
            continue
        raw_ids.add(al.lower())
        if al.lower().startswith("doi:") or al.startswith("10."):
            dois.add(normalize_doi(al))
        elif al.lower().startswith("arxiv:") or re.match(r"^\d{4}\.\d{4,5}(?:v\d+)?$", al):
            arxivs.add(normalize_arxiv_id(al))
        else:
            titles.add(normalize_title(al))
    return dois, arxivs, raw_ids, titles


def lookup_paper(
    *,
    doi: str = "",
    arxiv_id: str = "",
    paper_id: str = "",
    title: str = "",
) -> dict[str, Any]:
    want_doi = normalize_doi(doi)
    want_arxiv = normalize_arxiv_id(arxiv_id)
    want_pid = (paper_id or "").strip().lower()
    if want_pid.startswith("doi:") and not want_doi:
        want_doi = normalize_doi(want_pid)
    if want_pid.startswith("arxiv:") and not want_arxiv:
        want_arxiv = normalize_arxiv_id(want_pid)
    want_title = normalize_title(title)

    cards = list_paper_cards(only_paper_prefix=False)
    for card in cards:
        dois, arxivs, raw_ids, titles = _extract_card_ids(card)
        if want_doi and want_doi in dois:
            return {
                "hit": True,
                "match_by": "doi",
                "wiki_path": card["wiki_path"],
                "abs_path": card["abs_path"],
                "paper": card,
            }
        if want_arxiv and want_arxiv in arxivs:
            return {
                "hit": True,
                "match_by": "arxiv_id",
                "wiki_path": card["wiki_path"],
                "abs_path": card["abs_path"],
                "paper": card,
            }
        if want_pid and want_pid in raw_ids:
            return {
                "hit": True,
                "match_by": "paper_id",
                "wiki_path": card["wiki_path"],
                "abs_path": card["abs_path"],
                "paper": card,
            }
        if want_title and want_title in titles:
            return {
                "hit": True,
                "match_by": "title",
                "wiki_path": card["wiki_path"],
                "abs_path": card["abs_path"],
                "paper": card,
            }
    return {"hit": False, "match_by": "", "wiki_path": None, "abs_path": None, "paper": None}


def build_matrix(
    run_dir: Path | None = None,
    *,
    out_path: Path | None = None,
    paper_ids: list[str] | None = None,
    slugs: list[str] | None = None,
    from_run: bool = False,
) -> dict[str, Any]:
    cards = list_paper_cards(only_paper_prefix=True)
    want_ids = {p.strip().lower() for p in (paper_ids or []) if p.strip()}
    want_slugs = {s.strip().lower().removesuffix(".md") for s in (slugs or []) if s.strip()}

    if from_run and run_dir is not None:
        board = rb.read_json(rb.board_path(run_dir), {})
        for row in board.get("literature_items") or []:
            if row.get("paper_id"):
                want_ids.add(str(row["paper_id"]).strip().lower())
            if row.get("wiki_path"):
                want_slugs.add(Path(str(row["wiki_path"])).stem.lower())
        cand = rb.read_json(run_dir / "00_literature" / "candidates.json", {})
        for row in cand.get("items") or []:
            if row.get("paper_id"):
                want_ids.add(str(row["paper_id"]).strip().lower())
            if row.get("wiki_path"):
                want_slugs.add(Path(str(row["wiki_path"])).stem.lower())

    if want_ids or want_slugs:
        filtered = []
        for card in cards:
            pid = (card.get("paper_id") or "").strip().lower()
            slug = (card.get("slug") or "").strip().lower()
            if pid in want_ids or slug in want_slugs:
                filtered.append(card)
        cards = filtered

    clean_cards = []
    for card in cards:
        entry = {k: v for k, v in card.items() if k != "abs_path"}
        clean_cards.append(entry)

    clean_cards.sort(
        key=lambda c: (-(c.get("year") or 0), c.get("paper_id") or "", c.get("slug") or "")
    )

    matrix = {
        "schema_version": READING_SCHEMA_VERSION,
        "generated_at": rb.now_iso(),
        "wiki_root": wc.root(),
        "count": len(clean_cards),
        "papers": clean_cards,
    }

    target = out_path
    if target is None and run_dir is not None:
        target = run_dir / "00_literature" / "papers_matrix.json"
    if target is not None:
        # Matrix lives strictly in run_dir, never inside the Wiki directory.
        wiki_real = os.path.realpath(wc.root())
        target_real = os.path.realpath(str(target))
        if target_real == wiki_real or target_real.startswith(wiki_real + os.sep):
            raise ValueError("papers_matrix.json must not be written inside the Wiki directory")
        rb.atomic_write_json(target, matrix)
    return matrix


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="WAI Research dual-layer Wiki paper card helper")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_wr = sub.add_parser("write-card", help="Write/submit a single-file dual-layer paper card")
    p_wr.add_argument("--json", dest="json_str", help="Card payload JSON string")
    p_wr.add_argument("--file", dest="file_path", help="Card payload JSON file (or stdin)")
    p_wr.add_argument("--submit", action="store_true", help="Also submit proposal via wk_run.submit")
    p_wr.add_argument("--submit-only", action="store_true", help="Only queue proposal via wk_run.submit")
    p_wr.add_argument("--run-dir", help="Optional run dir to update board.json paper state")

    p_lk = sub.add_parser("lookup", help="Check Wiki L0 hit by DOI / arXiv ID / paper_id / title")
    p_lk.add_argument("--doi", default="")
    p_lk.add_argument("--arxiv-id", default="")
    p_lk.add_argument("--paper-id", default="")
    p_lk.add_argument("--title", default="")

    p_mx = sub.add_parser("build-matrix", help="Derive 00_literature/papers_matrix.json from Wiki cards")
    p_mx.add_argument("--run-dir", help="Research run directory")
    p_mx.add_argument("--out", help="Explicit output path for papers_matrix.json")
    p_mx.add_argument("--paper-ids", default="", help="Comma-separated paper_ids filter")
    p_mx.add_argument("--slugs", default="", help="Comma-separated slugs filter")
    p_mx.add_argument("--from-run", action="store_true", help="Filter to papers referenced in run dir")

    args = ap.parse_args(argv)
    try:
        if args.cmd == "write-card":
            payload = rb._load_json_arg(args.json_str, args.file_path)
            rdir = Path(args.run_dir).expanduser().resolve() if args.run_dir else None
            out = write_card(
                payload,
                submit_to_queue=args.submit,
                submit_only=args.submit_only,
                run_dir=rdir,
            )
        elif args.cmd == "lookup":
            out = lookup_paper(
                doi=args.doi,
                arxiv_id=args.arxiv_id,
                paper_id=args.paper_id,
                title=args.title,
            )
        elif args.cmd == "build-matrix":
            rdir = Path(args.run_dir).expanduser().resolve() if args.run_dir else None
            out_p = Path(args.out).expanduser().resolve() if args.out else None
            pids = [x for x in args.paper_ids.split(",") if x.strip()]
            slugs = [x for x in args.slugs.split(",") if x.strip()]
            out = build_matrix(
                rdir,
                out_path=out_p,
                paper_ids=pids or None,
                slugs=slugs or None,
                from_run=args.from_run,
            )
        else:
            raise ValueError(f"unknown command: {args.cmd}")
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False), file=sys.stderr)
        return 1

    print(json.dumps(out, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
