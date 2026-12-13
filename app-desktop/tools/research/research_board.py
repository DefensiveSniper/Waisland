#!/usr/bin/env python3
"""File-locked atomic CLI for research run board.json and events.jsonl."""
from __future__ import annotations

import argparse
import datetime as _dt
import fcntl
import hashlib
import json
import math
import os
import re
import sys
import tempfile
from contextlib import contextmanager
from pathlib import Path
from typing import Any

SCHEMA_VERSION = 1

STAGE_CANONICAL = {
    "stage_0": "stage_0_literature",
    "stage_0_literature": "stage_0_literature",
    "stage_1": "stage_1_ideation",
    "stage_1_ideation": "stage_1_ideation",
    "stage_2": "stage_2_validation",
    "stage_2_validation": "stage_2_validation",
    "completed": "completed",
}

STAGE_SHORT = {
    "stage_0": "stage_0",
    "stage_0_literature": "stage_0",
    "stage_1": "stage_1",
    "stage_1_ideation": "stage_1",
    "stage_2": "stage_2",
    "stage_2_validation": "stage_2",
    "system": "system",
    "completed": "stage_2",
}

STAGE_STATES = ("pending", "running", "done", "failed")
BOARD_STATUSES = ("running", "completed", "failed", "paused")
WORKER_STATES = ("working", "waiting", "background", "done", "failed")
PAPER_CHANNELS = ("L0", "L1", "L2", "L3")
PAPER_STATES = (
    "discovered",
    "shortlisted",
    "acquiring",
    "waiting_ablesci",
    "verified_ok",
    "verify_failed",
    "archived_raw",
    "card_extracted",
    "indexed_wiki",
    "failed",
)
EVENT_KINDS = (
    "run_initialized",
    "stage_changed",
    "worker_spawned",
    "worker_finished",
    "paper_acquired",
    "ablesci_published",
    "ablesci_verified",
    "ablesci_accepted",
    "wiki_indexed",
    "limitation_verified",
    "idea_ranked",
    "baseline_reproduced",
    "critic_verdict",
    "engineer_refined",
    "spec_audited",
    "user_steered",
    "run_completed",
)

RUN_SUBDIRS = (
    "inbox",
    "00_literature/raw",
    "01_ideation/ideas",
    "02_subset_validation/trials",
)

_SLUG_RE = re.compile(r"[^0-9a-z\u4e00-\u9fff-]+")


def now() -> _dt.datetime:
    fixed = os.environ.get("WAI_RESEARCH_NOW", "").strip()
    if fixed:
        return _dt.datetime.fromisoformat(fixed)
    return _dt.datetime.now().astimezone()


def now_iso() -> str:
    return now().replace(microsecond=0).isoformat()


def research_root() -> Path:
    override = os.environ.get("WAI_RESEARCH_ROOT", "").strip()
    if override:
        return Path(override).expanduser()
    home = os.environ.get("WAI_HOME", "").strip()
    if home:
        return Path(home).expanduser() / "research"
    return Path.home() / ".wai" / "research"


def slugify(text: str, limit: int = 32) -> str:
    s = (text or "").strip().lower()
    s = re.sub(r"\s+", "-", s)
    s = _SLUG_RE.sub("-", s)
    s = re.sub(r"-{2,}", "-", s).strip("-")
    return s[:limit].strip("-") or "topic"


def make_run_id(direction: str) -> str:
    date_part = now().strftime("%Y%m%d")
    slug = slugify(direction, limit=24)
    digest = hashlib.sha1(f"{direction}|{now_iso()}|{os.getpid()}".encode("utf-8")).hexdigest()[:4]
    return f"{date_part}-{slug}-{digest}"


def resolve_run_dir(run_dir: str | Path | None = None, run_id: str | None = None) -> Path:
    if run_dir:
        return Path(run_dir).expanduser().resolve()
    if run_id:
        return (research_root() / run_id).resolve()
    raise ValueError("must provide --run-dir or --run-id")


def atomic_write_text(path: Path, text: str) -> None:
    """Write via same-directory temp file + os.replace so readers never see partial content."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".tmp-", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_name, path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def atomic_write_json(path: Path, data: Any) -> None:
    atomic_write_text(path, json.dumps(data, ensure_ascii=False, indent=2) + "\n")


def read_json(path: Path, default: Any) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return default


@contextmanager
def run_lock(run_dir: Path):
    """Serialize concurrent board/event updates across subagents and background watchers."""
    run_dir.mkdir(parents=True, exist_ok=True)
    lock_path = run_dir / ".board.lock"
    with open(lock_path, "a+", encoding="utf-8") as lk:
        fcntl.flock(lk.fileno(), fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(lk.fileno(), fcntl.LOCK_UN)


def board_path(run_dir: Path) -> Path:
    return run_dir / "board.json"


def events_path(run_dir: Path) -> Path:
    return run_dir / "events.jsonl"


def _empty_stats() -> dict[str, int]:
    return {
        "discovered": 0,
        "shortlisted": 0,
        "wiki_hit": 0,
        "oa_done": 0,
        "ablesci_pending": 0,
        "user_upload": 0,
        "cards_ready": 0,
    }


def _normalize_worker_state(state: str) -> str:
    s = (state or "").strip().lower()
    if s == "running":
        s = "working"
    if s not in WORKER_STATES:
        raise ValueError(f"invalid worker state: {state!r}")
    return s


def _normalize_stage_short(stage: str) -> str:
    s = (stage or "").strip().lower()
    if s not in STAGE_SHORT:
        raise ValueError(f"invalid stage: {stage!r}")
    return STAGE_SHORT[s]


def _normalize_stage_canonical(stage: str) -> str:
    s = (stage or "").strip().lower()
    if s not in STAGE_CANONICAL:
        raise ValueError(f"invalid stage: {stage!r}")
    return STAGE_CANONICAL[s]


def is_go_decision(decision: Any) -> bool:
    s = str(decision or "").strip().lower().replace("-", "_")
    return s in ("go", "go_to_full_experiment", "pass") or s.startswith("go_")


def is_no_go_decision(decision: Any) -> bool:
    s = str(decision or "").strip().lower().replace("-", "_")
    return s in ("no_go", "nogo", "reject") or s.startswith("no_go_")


def normalize_decision(decision: Any) -> str:
    s = str(decision or "pending").strip().lower().replace("-", "_")
    if not s:
        return "pending"
    if is_go_decision(s):
        return "go"
    if is_no_go_decision(s):
        return "no_go"
    return s


def _sanitize_metrics(raw: Any) -> tuple[dict[str, float | int], dict[str, str]]:
    """Strip non-numeric values from metrics maps so board.json stays strictly numeric."""
    if not isinstance(raw, dict):
        return {}, {}
    clean: dict[str, float | int] = {}
    extras: dict[str, str] = {}
    for k, v in raw.items():
        key = str(k).strip()
        if not key:
            continue
        if isinstance(v, bool) or v is None:
            continue
        if isinstance(v, (int, float)):
            if math.isfinite(float(v)):
                clean[key] = v
            continue
        if isinstance(v, str):
            text = v.strip()
            if not text:
                continue
            try:
                num = float(text)
                if math.isfinite(num):
                    clean[key] = int(num) if num.is_integer() and "." not in text and "e" not in text.lower() else num
                    continue
            except ValueError:
                pass
            extras[key] = text
    return clean, extras


def _settle_workers_on_completion(board: dict[str, Any], ts: str) -> None:
    """Settle remaining non-terminal active workers to done once a run completes."""
    for worker in board.get("active_workers") or []:
        if worker.get("state") not in ("done", "failed"):
            worker["state"] = "done"
            worker["updated_at"] = ts


def _default_board(run_id: str, direction: str, ts: str, status: str = "running") -> dict[str, Any]:
    return {
        "schema_version": SCHEMA_VERSION,
        "run_id": run_id,
        "direction": direction,
        "status": status,
        "current_stage": "stage_0_literature",
        "started_at": ts,
        "updated_at": ts,
        "stages": {
            "stage_0": {"state": "running", "summary": "", "started_at": ts, "updated_at": ts},
            "stage_1": {"state": "pending", "summary": "", "started_at": None, "updated_at": None},
            "stage_2": {"state": "pending", "summary": "", "started_at": None, "updated_at": None},
        },
        "active_workers": [],
        "literature_stats": _empty_stats(),
        "literature_items": [],
        "selected_baseline": None,
        "ideas_summary": [],
        "validation_summary": None,
    }


def _recompute_literature_stats(board: dict[str, Any], discovered_total: int | None = None) -> dict[str, int]:
    items = board.get("literature_items") or []
    prev = board.get("literature_stats") or _empty_stats()
    prev_disc = int(prev.get("discovered") or 0)
    discovered = max(prev_disc, int(discovered_total or 0), len(items))
    shortlisted = sum(1 for it in items if it.get("state") != "discovered")
    wiki_hit = sum(1 for it in items if it.get("channel") == "L0")
    oa_done = sum(
        1
        for it in items
        if it.get("channel") == "L1"
        and it.get("state") in ("archived_raw", "card_extracted", "indexed_wiki")
    )
    ablesci_pending = sum(
        1
        for it in items
        if it.get("channel") == "L2"
        and it.get("state") in ("acquiring", "waiting_ablesci")
    )
    user_upload = sum(1 for it in items if it.get("channel") == "L3")
    cards_ready = sum(
        1 for it in items if it.get("state") in ("card_extracted", "indexed_wiki")
    )
    stats = {
        "discovered": discovered,
        "shortlisted": shortlisted,
        "wiki_hit": wiki_hit,
        "oa_done": oa_done,
        "ablesci_pending": ablesci_pending,
        "user_upload": user_upload,
        "cards_ready": cards_ready,
    }
    board["literature_stats"] = stats
    return stats


def _read_events_unlocked(run_dir: Path, after: int = 0) -> list[dict[str, Any]]:
    path = events_path(run_dir)
    if not path.is_file():
        return []
    out: list[dict[str, Any]] = []
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            ev = json.loads(line)
        except ValueError:
            continue
        if isinstance(ev, dict) and int(ev.get("seq") or 0) > after:
            out.append(ev)
    out.sort(key=lambda e: int(e.get("seq") or 0))
    return out


def _append_event_unlocked(
    run_dir: Path,
    *,
    stage: str,
    actor: str,
    kind: str,
    title: str,
    detail: str = "",
    verdict: str = "",
    artifacts: list[str] | None = None,
    ts: str | None = None,
) -> dict[str, Any]:
    existing = _read_events_unlocked(run_dir, after=0)
    next_seq = max((int(e.get("seq") or 0) for e in existing), default=0) + 1
    stage_short = _normalize_stage_short(stage)
    event = {
        "ts": ts or now_iso(),
        "seq": next_seq,
        "stage": stage_short,
        "actor": str(actor or "coordinator").strip(),
        "kind": str(kind or "").strip(),
        "title": str(title or "").strip(),
        "detail": str(detail or "").strip(),
        "verdict": str(verdict or "").strip(),
        "artifacts": [str(a) for a in (artifacts or []) if str(a).strip()],
    }
    path = events_path(run_dir)
    line_bytes = (json.dumps(event, ensure_ascii=False) + "\n").encode("utf-8")
    # Hold run_lock + O_APPEND single write so append-only readers never see interleaved lines.
    fd = os.open(str(path), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
    try:
        os.write(fd, line_bytes)
        os.fsync(fd)
    finally:
        os.close(fd)
    return event


def _load_board_unlocked(run_dir: Path) -> dict[str, Any]:
    data = read_json(board_path(run_dir), None)
    if not isinstance(data, dict):
        raise FileNotFoundError(f"board.json not initialized in {run_dir}")
    data.setdefault("schema_version", SCHEMA_VERSION)
    data.setdefault("stages", _default_board("", "", now_iso())["stages"])
    data.setdefault("active_workers", [])
    data.setdefault("literature_stats", _empty_stats())
    data.setdefault("literature_items", [])
    data.setdefault("selected_baseline", None)
    data.setdefault("ideas_summary", [])
    data.setdefault("validation_summary", None)
    return data


def load_board(run_dir: Path) -> dict[str, Any]:
    with run_lock(run_dir):
        return _load_board_unlocked(run_dir)


def read_events(run_dir: Path, after: int = 0) -> list[dict[str, Any]]:
    with run_lock(run_dir):
        return _read_events_unlocked(run_dir, after=after)


def init_run(
    run_dir: Path,
    direction: str,
    run_id: str | None = None,
    status: str = "running",
) -> dict[str, Any]:
    if status not in BOARD_STATUSES:
        raise ValueError(f"invalid board status: {status!r}")
    for sub in RUN_SUBDIRS:
        (run_dir / sub).mkdir(parents=True, exist_ok=True)
    with run_lock(run_dir):
        ts = now_iso()
        rid = (run_id or run_dir.name).strip()
        if board_path(run_dir).is_file():
            board = _load_board_unlocked(run_dir)
            if direction and not board.get("direction"):
                board["direction"] = direction
                board["updated_at"] = ts
                atomic_write_json(board_path(run_dir), board)
            return board
        board = _default_board(rid, direction.strip(), ts, status=status)
        atomic_write_json(board_path(run_dir), board)
        if not events_path(run_dir).is_file() or events_path(run_dir).stat().st_size == 0:
            _append_event_unlocked(
                run_dir,
                stage="stage_0",
                actor="coordinator",
                kind="run_initialized",
                title="科研工作区已初始化",
                detail=f"研究方向：{direction.strip()}",
                artifacts=["board.json"],
                ts=ts,
            )
        return board


def append_event(
    run_dir: Path,
    *,
    stage: str,
    actor: str,
    kind: str,
    title: str,
    detail: str = "",
    verdict: str = "",
    artifacts: list[str] | None = None,
) -> dict[str, Any]:
    with run_lock(run_dir):
        return _append_event_unlocked(
            run_dir,
            stage=stage,
            actor=actor,
            kind=kind,
            title=title,
            detail=detail,
            verdict=verdict,
            artifacts=artifacts,
        )


def set_stage(
    run_dir: Path,
    stage: str,
    *,
    state: str | None = None,
    summary: str | None = None,
    current: bool = True,
    status: str | None = None,
    actor: str = "coordinator",
    emit_event: bool = True,
) -> dict[str, Any]:
    canon = _normalize_stage_canonical(stage)
    if state is not None and state not in STAGE_STATES:
        raise ValueError(f"invalid stage state: {state!r}")
    if status is not None and status not in BOARD_STATUSES:
        raise ValueError(f"invalid board status: {status!r}")
    with run_lock(run_dir):
        board = _load_board_unlocked(run_dir)
        ts = now_iso()
        if canon == "completed":
            board["current_stage"] = "completed"
            board["status"] = status or "completed"
            s2 = board["stages"].setdefault("stage_2", {"state": "done", "summary": ""})
            s2["state"] = state if state is not None else "done"
            if summary is not None:
                s2["summary"] = summary
            s2["updated_at"] = ts
        else:
            short = STAGE_SHORT[canon]
            slot = board["stages"].setdefault(
                short, {"state": "pending", "summary": "", "started_at": None, "updated_at": None}
            )
            if state is not None:
                slot["state"] = state
                if state == "running" and not slot.get("started_at"):
                    slot["started_at"] = ts
            if summary is not None:
                slot["summary"] = summary
            slot["updated_at"] = ts
            if current:
                board["current_stage"] = canon
            if status is not None:
                board["status"] = status
        if board.get("status") == "completed" or board.get("current_stage") == "completed":
            _settle_workers_on_completion(board, ts)
        board["updated_at"] = ts
        atomic_write_json(board_path(run_dir), board)
        if emit_event:
            ev_kind = "run_completed" if canon == "completed" else "stage_changed"
            ev_stage = "stage_2" if canon == "completed" else STAGE_SHORT[canon]
            ev_title = (
                "科研流程已完成"
                if canon == "completed"
                else f"{ev_stage} 状态更新为 {board['stages'][ev_stage]['state']}"
            )
            ev_detail = summary if summary is not None else board["stages"].get(ev_stage, {}).get("summary", "")
            _append_event_unlocked(
                run_dir,
                stage=ev_stage,
                actor=actor,
                kind=ev_kind,
                title=ev_title,
                detail=ev_detail,
                verdict=state or board["status"],
                ts=ts,
            )
        return board


def upsert_worker(
    run_dir: Path,
    *,
    worker_id: str,
    role: str,
    stage: str,
    target: str,
    state: str,
    detail: str | None = None,
    doc_ref: str | None = None,
    emit_event: bool = True,
) -> dict[str, Any]:
    wid = (worker_id or "").strip()
    if not wid:
        raise ValueError("worker id is required")
    norm_state = _normalize_worker_state(state)
    short_stage = _normalize_stage_short(stage)
    with run_lock(run_dir):
        board = _load_board_unlocked(run_dir)
        ts = now_iso()
        workers: list[dict[str, Any]] = board.get("active_workers") or []
        prev_state = None
        found = None
        for w in workers:
            if w.get("id") == wid:
                found = w
                prev_state = w.get("state")
                break
        if found is None:
            entry = {
                "id": wid,
                "role": role.strip(),
                "stage": short_stage,
                "target": target.strip(),
                "state": norm_state,
                "detail": (detail or "").strip(),
                "doc_ref": doc_ref if doc_ref else None,
                "started_at": ts,
                "updated_at": ts,
            }
            workers.append(entry)
        else:
            found["role"] = role.strip() or found.get("role", "")
            found["stage"] = short_stage
            found["target"] = target.strip()
            found["state"] = norm_state
            if detail is not None:
                found["detail"] = detail.strip()
            if doc_ref is not None:
                found["doc_ref"] = doc_ref or None
            found.setdefault("started_at", ts)
            found["updated_at"] = ts
        board["active_workers"] = workers
        board["updated_at"] = ts
        atomic_write_json(board_path(run_dir), board)
        if emit_event:
            if prev_state is None and norm_state in ("working", "background"):
                _append_event_unlocked(
                    run_dir,
                    stage=short_stage,
                    actor=wid,
                    kind="worker_spawned",
                    title=f"{role} 启动：{target}",
                    detail=detail or "",
                    verdict=norm_state,
                    artifacts=[doc_ref] if doc_ref else [],
                    ts=ts,
                )
            elif prev_state != norm_state and norm_state in ("done", "failed"):
                _append_event_unlocked(
                    run_dir,
                    stage=short_stage,
                    actor=wid,
                    kind="worker_finished",
                    title=f"{role} 结束：{target}",
                    detail=detail or "",
                    verdict=norm_state,
                    artifacts=[doc_ref] if doc_ref else [],
                    ts=ts,
                )
        return board


def _normalize_title_key(title: str) -> str:
    return re.sub(r"\s+", " ", re.sub(r"[^0-9a-z\u4e00-\u9fff]+", " ", (title or "").lower())).strip()


def upsert_paper(
    run_dir: Path,
    item: dict[str, Any],
    *,
    discovered_total: int | None = None,
    emit_event: bool = False,
    actor: str = "literature",
) -> dict[str, Any]:
    paper_id = str(item.get("paper_id") or "").strip()
    title = str(item.get("title") or "").strip()
    if not paper_id and not title:
        raise ValueError("paper_id or title is required")
    if not paper_id:
        paper_id = f"title:{hashlib.sha1(_normalize_title_key(title).encode('utf-8')).hexdigest()[:12]}"
    raw_channel = item.get("channel")
    has_channel = raw_channel is not None and str(raw_channel).strip() != ""
    channel = str(raw_channel).strip().upper() if has_channel else ""
    if has_channel and channel not in PAPER_CHANNELS:
        raise ValueError(f"invalid paper channel: {raw_channel!r}")
    state = str(item.get("state") or "discovered").strip()
    if state not in PAPER_STATES:
        raise ValueError(f"invalid paper state: {state!r}")

    with run_lock(run_dir):
        board = _load_board_unlocked(run_dir)
        ts = now_iso()
        items: list[dict[str, Any]] = board.get("literature_items") or []
        title_key = _normalize_title_key(title)
        existing = None
        for row in items:
            if row.get("paper_id") == paper_id or (
                title_key and _normalize_title_key(str(row.get("title") or "")) == title_key
            ):
                existing = row
                break
        if existing is None:
            record = {
                "paper_id": paper_id,
                "title": title or paper_id,
                "year": int(item["year"]) if item.get("year") not in (None, "") else None,
                "venue": str(item.get("venue") or "").strip(),
                "channel": channel or "L1",
                "state": state,
                "assist_id": item.get("assist_id") or None,
                "wiki_path": item.get("wiki_path") or None,
                "raw_path": item.get("raw_path") or None,
                "extracted_path": item.get("extracted_path") or None,
                "code_url": item.get("code_url") or None,
                "note": str(item.get("note") or "").strip(),
            }
            items.append(record)
        else:
            existing["paper_id"] = paper_id
            if title:
                existing["title"] = title
            if item.get("year") not in (None, ""):
                existing["year"] = int(item["year"])
            if item.get("venue") not in (None, ""):
                existing["venue"] = str(item["venue"]).strip()
            if has_channel:
                existing["channel"] = channel
            existing["state"] = state
            for opt in ("assist_id", "wiki_path", "raw_path", "extracted_path", "code_url"):
                if opt in item and item[opt] is not None:
                    existing[opt] = item[opt] or None
            if "note" in item and item["note"] is not None:
                existing["note"] = str(item["note"]).strip()
            record = existing
        board["literature_items"] = items
        _recompute_literature_stats(board, discovered_total=discovered_total)
        board["updated_at"] = ts
        atomic_write_json(board_path(run_dir), board)
        if emit_event:
            ev_kind = "wiki_indexed" if state == "indexed_wiki" else "paper_acquired"
            artifacts = [p for p in (record.get("wiki_path"), record.get("raw_path")) if p]
            _append_event_unlocked(
                run_dir,
                stage="stage_0",
                actor=actor,
                kind=ev_kind,
                title=f"[{record['channel']}] {record['title']}",
                detail=record.get("note") or f"状态更新：{state}",
                verdict=state,
                artifacts=artifacts,
                ts=ts,
            )
        return board


def set_baseline(
    run_dir: Path,
    baseline: dict[str, Any] | None,
    *,
    actor: str = "coordinator",
    emit_event: bool = True,
) -> dict[str, Any]:
    with run_lock(run_dir):
        board = _load_board_unlocked(run_dir)
        ts = now_iso()
        if baseline is None:
            board["selected_baseline"] = None
        else:
            metrics, extras = _sanitize_metrics(baseline.get("metrics"))
            branch = str(baseline.get("branch") or extras.get("branch") or "baseline").strip()
            reason = str(baseline.get("reason") or "").strip()
            if extras.get("commit") and extras["commit"] not in reason:
                reason = f"{reason} (commit: {extras['commit']})".strip()
            norm = {
                "paper_id": str(baseline.get("paper_id") or "").strip(),
                "title": str(baseline.get("title") or "").strip(),
                "code_url": str(baseline.get("code_url") or "").strip(),
                "wiki_path": baseline.get("wiki_path") or None,
                "branch": branch,
                "repro_cmd": str(baseline.get("repro_cmd") or "").strip(),
                "metrics": metrics,
                "status": str(baseline.get("status") or "selected").strip(),
                "reason": reason,
            }
            board["selected_baseline"] = norm
            if emit_event:
                ev_kind = "baseline_reproduced" if norm["status"] == "reproduced" else "stage_changed"
                ev_stage = "stage_2" if norm["status"] in ("reproducing", "reproduced", "fallback") else "stage_0"
                artifacts = [norm["wiki_path"]] if norm.get("wiki_path") else []
                _append_event_unlocked(
                    run_dir,
                    stage=ev_stage,
                    actor=actor,
                    kind=ev_kind,
                    title=f"基线 {norm['title'] or norm['paper_id']}（{norm['status']}）",
                    detail=norm["reason"] or norm["repro_cmd"],
                    verdict=norm["status"],
                    artifacts=artifacts,
                    ts=ts,
                )
        board["updated_at"] = ts
        atomic_write_json(board_path(run_dir), board)
        return board


def set_ideas(
    run_dir: Path,
    ideas: list[dict[str, Any]],
    *,
    actor: str = "coordinator",
    emit_event: bool = True,
) -> dict[str, Any]:
    normalized: list[dict[str, Any]] = []
    for idx, raw in enumerate(ideas or [], start=1):
        metrics, extras = _sanitize_metrics(raw.get("metrics"))
        branch = raw.get("branch") or extras.get("branch") or None
        normalized.append(
            {
                "id": str(raw.get("id") or f"idea-{idx:02d}").strip(),
                "title": str(raw.get("title") or "").strip(),
                "summary": str(raw.get("summary") or "").strip(),
                "addresses": [str(x) for x in (raw.get("addresses") or []) if str(x).strip()],
                "novelty_score": float(raw["novelty_score"]) if raw.get("novelty_score") not in (None, "") else None,
                "rank": int(raw["rank"]) if raw.get("rank") not in (None, "") else idx,
                "status": str(raw.get("status") or "proposed").strip(),
                "doc_path": raw.get("doc_path") or None,
                "branch": branch,
                "metrics": metrics,
                "verdict": str(raw.get("verdict") or "").strip(),
            }
        )
    normalized.sort(key=lambda x: (x["rank"] if x["rank"] is not None else 9999, x["id"]))
    with run_lock(run_dir):
        board = _load_board_unlocked(run_dir)
        ts = now_iso()
        board["ideas_summary"] = normalized
        board["updated_at"] = ts
        atomic_write_json(board_path(run_dir), board)
        if emit_event and normalized:
            top = normalized[0]
            score_txt = f"（{top['novelty_score']:.1f}/10）" if top.get("novelty_score") is not None else ""
            artifacts = [top["doc_path"]] if top.get("doc_path") else []
            _append_event_unlocked(
                run_dir,
                stage="stage_1",
                actor=actor,
                kind="idea_ranked",
                title=f"候选提案排榜更新（共 {len(normalized)} 项）",
                detail=f"#1 {top['title']}{score_txt}",
                verdict=top.get("verdict") or top.get("status") or "",
                artifacts=artifacts,
                ts=ts,
            )
        return board


def set_validation(
    run_dir: Path,
    validation: dict[str, Any] | None,
    *,
    actor: str = "coordinator",
    emit_event: bool = True,
) -> dict[str, Any]:
    with run_lock(run_dir):
        board = _load_board_unlocked(run_dir)
        ts = now_iso()
        if validation is None:
            board["validation_summary"] = None
        else:
            decision = normalize_decision(validation.get("decision"))
            base_metrics, _base_extras = _sanitize_metrics(validation.get("baseline_metrics"))
            best_metrics, best_extras = _sanitize_metrics(validation.get("best_metrics"))
            summary = str(validation.get("summary") or "").strip()
            ref_parts = [
                f"{k}={best_extras[k]}"
                for k in ("branch", "commit")
                if best_extras.get(k) and best_extras[k] not in summary
            ]
            if ref_parts:
                ref_note = ", ".join(ref_parts)
                summary = f"{summary} ({ref_note})" if summary else ref_note
            norm = {
                "decision": decision,
                "selected_idea_id": validation.get("selected_idea_id") or None,
                "baseline_metrics": base_metrics,
                "best_metrics": best_metrics,
                "delta_summary": str(validation.get("delta_summary") or "").strip(),
                "rounds_completed": int(validation.get("rounds_completed") or 0),
                "critic_verdict": str(validation.get("critic_verdict") or "").strip(),
                "spec_audit": str(validation.get("spec_audit") or "").strip(),
                "report_path": validation.get("report_path") or None,
                "summary": summary,
            }
            board["validation_summary"] = norm
            if emit_event:
                ev_kind = "run_completed" if (is_go_decision(decision) or is_no_go_decision(decision)) else "critic_verdict"
                artifacts = [norm["report_path"]] if norm.get("report_path") else []
                _append_event_unlocked(
                    run_dir,
                    stage="stage_2",
                    actor=actor,
                    kind=ev_kind,
                    title=f"子集验证结论：{decision.upper()}",
                    detail=norm["delta_summary"] or norm["summary"],
                    verdict=norm["critic_verdict"] or decision,
                    artifacts=artifacts,
                    ts=ts,
                )
        board["updated_at"] = ts
        atomic_write_json(board_path(run_dir), board)
        return board


def get_status(run_dir: Path) -> dict[str, Any]:
    with run_lock(run_dir):
        board = _load_board_unlocked(run_dir)
        events = _read_events_unlocked(run_dir, after=0)
        return {
            "run_dir": str(run_dir),
            "board": board,
            "event_count": len(events),
            "latest_event": events[-1] if events else None,
        }


def _load_json_arg(raw_json: str | None, file_path: str | None) -> Any:
    if raw_json is not None:
        return json.loads(raw_json)
    if file_path is not None:
        return json.loads(Path(file_path).expanduser().read_text(encoding="utf-8"))
    if not sys.stdin.isatty():
        text = sys.stdin.read().strip()
        if text:
            return json.loads(text)
    raise ValueError("must provide --json, --file, or JSON via stdin")


def _add_run_target(p: argparse.ArgumentParser) -> None:
    p.add_argument("--run-dir", help="Absolute or relative path to research run directory")
    p.add_argument("--run-id", help="Run ID under WAI_RESEARCH_ROOT")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="WAI Research Board atomic CLI")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_init = sub.add_parser("init", help="Initialize research run directory and board.json")
    _add_run_target(p_init)
    p_init.add_argument("--direction", required=True, help="Vertical research direction")
    p_init.add_argument("--status", default="running", choices=BOARD_STATUSES)

    p_stage = sub.add_parser("set-stage", help="Update stage status/summary and current stage")
    _add_run_target(p_stage)
    p_stage.add_argument("--stage", required=True)
    p_stage.add_argument("--state", choices=STAGE_STATES)
    p_stage.add_argument("--summary")
    p_stage.add_argument("--status", choices=BOARD_STATUSES)
    p_stage.add_argument("--no-current", action="store_true")
    p_stage.add_argument("--actor", default="coordinator")
    p_stage.add_argument("--no-event", action="store_true")

    p_worker = sub.add_parser("upsert-worker", help="Add or update a worker on board.json")
    _add_run_target(p_worker)
    p_worker.add_argument("--id", required=True, dest="worker_id")
    p_worker.add_argument("--role", required=True)
    p_worker.add_argument("--stage", required=True)
    p_worker.add_argument("--target", required=True)
    p_worker.add_argument("--state", required=True)
    p_worker.add_argument("--detail")
    p_worker.add_argument("--doc-ref")
    p_worker.add_argument("--no-event", action="store_true")

    p_paper = sub.add_parser("upsert-paper", help="Add or update a literature item and refresh stats")
    _add_run_target(p_paper)
    p_paper.add_argument("--json", dest="json_str")
    p_paper.add_argument("--paper-id")
    p_paper.add_argument("--title")
    p_paper.add_argument("--year", type=int)
    p_paper.add_argument("--venue")
    p_paper.add_argument("--channel", choices=PAPER_CHANNELS)
    p_paper.add_argument("--state", choices=PAPER_STATES)
    p_paper.add_argument("--assist-id")
    p_paper.add_argument("--wiki-path")
    p_paper.add_argument("--raw-path")
    p_paper.add_argument("--extracted-path")
    p_paper.add_argument("--code-url")
    p_paper.add_argument("--note")
    p_paper.add_argument("--discovered", type=int)
    p_paper.add_argument("--emit-event", action="store_true")
    p_paper.add_argument("--actor", default="literature")

    p_ev = sub.add_parser("append-event", help="Append an immutable event to events.jsonl")
    _add_run_target(p_ev)
    p_ev.add_argument("--stage", required=True)
    p_ev.add_argument("--actor", required=True)
    p_ev.add_argument("--kind", required=True)
    p_ev.add_argument("--title", required=True)
    p_ev.add_argument("--detail", default="")
    p_ev.add_argument("--verdict", default="")
    p_ev.add_argument("--artifact", action="append", default=[])

    p_base = sub.add_parser("set-baseline", help="Set or clear selected_baseline")
    _add_run_target(p_base)
    p_base.add_argument("--json", dest="json_str")
    p_base.add_argument("--file", dest="file_path")
    p_base.add_argument("--clear", action="store_true")
    p_base.add_argument("--actor", default="coordinator")
    p_base.add_argument("--no-event", action="store_true")

    p_ideas = sub.add_parser("set-ideas", help="Set ideas_summary list")
    _add_run_target(p_ideas)
    p_ideas.add_argument("--json", dest="json_str")
    p_ideas.add_argument("--file", dest="file_path")
    p_ideas.add_argument("--actor", default="coordinator")
    p_ideas.add_argument("--no-event", action="store_true")

    p_val = sub.add_parser("set-validation", help="Set or clear validation_summary")
    _add_run_target(p_val)
    p_val.add_argument("--json", dest="json_str")
    p_val.add_argument("--file", dest="file_path")
    p_val.add_argument("--clear", action="store_true")
    p_val.add_argument("--actor", default="coordinator")
    p_val.add_argument("--no-event", action="store_true")

    p_st = sub.add_parser("status", help="Show current board snapshot and event count")
    _add_run_target(p_st)

    args = ap.parse_args(argv)
    try:
        if args.cmd == "init":
            rid = args.run_id or (Path(args.run_dir).name if args.run_dir else make_run_id(args.direction))
            rdir = resolve_run_dir(args.run_dir, rid)
            out = init_run(rdir, args.direction, run_id=rid, status=args.status)
        else:
            rdir = resolve_run_dir(args.run_dir, args.run_id)
            if args.cmd == "set-stage":
                out = set_stage(
                    rdir,
                    args.stage,
                    state=args.state,
                    summary=args.summary,
                    current=not args.no_current,
                    status=args.status,
                    actor=args.actor,
                    emit_event=not args.no_event,
                )
            elif args.cmd == "upsert-worker":
                out = upsert_worker(
                    rdir,
                    worker_id=args.worker_id,
                    role=args.role,
                    stage=args.stage,
                    target=args.target,
                    state=args.state,
                    detail=args.detail,
                    doc_ref=args.doc_ref,
                    emit_event=not args.no_event,
                )
            elif args.cmd == "upsert-paper":
                item = json.loads(args.json_str) if args.json_str else {}
                for field, val in (
                    ("paper_id", args.paper_id),
                    ("title", args.title),
                    ("year", args.year),
                    ("venue", args.venue),
                    ("channel", args.channel),
                    ("state", args.state),
                    ("assist_id", args.assist_id),
                    ("wiki_path", args.wiki_path),
                    ("raw_path", args.raw_path),
                    ("extracted_path", args.extracted_path),
                    ("code_url", args.code_url),
                    ("note", args.note),
                ):
                    if val is not None:
                        item[field] = val
                out = upsert_paper(
                    rdir,
                    item,
                    discovered_total=args.discovered,
                    emit_event=args.emit_event,
                    actor=args.actor,
                )
            elif args.cmd == "append-event":
                out = append_event(
                    rdir,
                    stage=args.stage,
                    actor=args.actor,
                    kind=args.kind,
                    title=args.title,
                    detail=args.detail,
                    verdict=args.verdict,
                    artifacts=args.artifact,
                )
            elif args.cmd == "set-baseline":
                payload = None if args.clear else _load_json_arg(args.json_str, args.file_path)
                out = set_baseline(rdir, payload, actor=args.actor, emit_event=not args.no_event)
            elif args.cmd == "set-ideas":
                payload = _load_json_arg(args.json_str, args.file_path)
                if not isinstance(payload, list):
                    raise ValueError("ideas payload must be a JSON list")
                out = set_ideas(rdir, payload, actor=args.actor, emit_event=not args.no_event)
            elif args.cmd == "set-validation":
                payload = None if args.clear else _load_json_arg(args.json_str, args.file_path)
                out = set_validation(rdir, payload, actor=args.actor, emit_event=not args.no_event)
            elif args.cmd == "status":
                out = get_status(rdir)
            else:
                raise ValueError(f"unknown command: {args.cmd}")
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False), file=sys.stderr)
        return 1

    print(json.dumps(out, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
