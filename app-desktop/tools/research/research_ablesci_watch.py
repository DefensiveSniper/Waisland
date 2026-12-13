#!/usr/bin/env python3
"""Zero-LLM-token background watcher for AbleSci literature assists."""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Callable

HERE = Path(__file__).resolve().parent
ABLESCI_MCP = HERE.parent / "ablesci" / "ablesci_mcp.py"
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import research_board as rb  # noqa: E402
import research_literature as rl  # noqa: E402

DEFAULT_INTERVAL_SECONDS = 180
MAX_UNKNOWN_STREAK = 3
ALLOWED_WATCHER_TOOLS = frozenset({"assist_status", "assist_download", "assist_verify"})

CommandRunner = Callable[[str, dict[str, Any]], dict[str, Any]]
SleepFn = Callable[[float], None]


def default_ablesci_runner(tool_name: str, payload: dict[str, Any]) -> dict[str, Any]:
    """Invoke ablesci_mcp.py via stdin/stdout JSON, restricted to read/download/verify tools."""
    if tool_name not in ALLOWED_WATCHER_TOOLS:
        raise ValueError(f"watcher refuses disallowed AbleSci tool: {tool_name}")
    proc = subprocess.run(
        [sys.executable, str(ABLESCI_MCP), tool_name],
        input=json.dumps(payload, ensure_ascii=False),
        capture_output=True,
        text=True,
        timeout=120,
    )
    raw = (proc.stdout or "").strip()
    if not raw:
        return {
            "ok": False,
            "error": "empty_output",
            "msg": (proc.stderr or "").strip() or f"ablesci_mcp exit={proc.returncode}",
        }
    try:
        data = json.loads(raw)
        if isinstance(data, dict):
            return data
    except ValueError:
        pass
    return {"ok": False, "error": "invalid_json", "msg": raw[:240]}


def _rel_or_str(path_str: str, run_dir: Path) -> str:
    if not path_str:
        return ""
    try:
        return str(Path(path_str).resolve().relative_to(run_dir.resolve()))
    except ValueError:
        return path_str


def _current_short_stage(run_dir: Path) -> str:
    if not rb.board_path(run_dir).is_file():
        return "stage_0"
    board = rb.load_board(run_dir)
    return rb.STAGE_SHORT.get(str(board.get("current_stage") or "stage_0"), "stage_0")


def _merge_save_pending(run_dir: Path, updated_by_id: dict[str, dict[str, Any]]) -> list[dict[str, Any]]:
    with rb.run_lock(run_dir):
        doc = rl.load_ablesci_pending(run_dir)
        items: list[dict[str, Any]] = doc.get("items") or []
        for idx, row in enumerate(items):
            hid = str(row.get("assist_id") or "").strip()
            if hid and hid in updated_by_id:
                items[idx] = updated_by_id[hid]
        doc["items"] = items
        rl.save_ablesci_pending(run_dir, doc)
        return items


def _update_board_for_item(
    run_dir: Path,
    item: dict[str, Any],
    *,
    paper_state: str,
    note: str,
    verdict: str,
    event_title: str,
    event_detail: str,
    artifacts: list[str],
) -> None:
    if not rb.board_path(run_dir).is_file():
        return
    rb.upsert_paper(
        run_dir,
        {
            "paper_id": item.get("paper_id") or f"ablesci:{item.get('assist_id')}",
            "title": item.get("title") or item.get("assist_id") or "",
            "channel": "L2",
            "state": paper_state,
            "assist_id": item.get("assist_id") or None,
            "raw_path": _rel_or_str(item.get("local_path") or "", run_dir) or None,
            "note": note,
        },
    )
    rb.append_event(
        run_dir,
        stage=_current_short_stage(run_dir),
        actor="ablesci-watch",
        kind="ablesci_verified",
        title=event_title,
        detail=event_detail,
        verdict=verdict,
        artifacts=artifacts,
    )


def poll_once(
    run_dir: Path,
    *,
    runner: CommandRunner = default_ablesci_runner,
) -> tuple[list[dict[str, Any]], int]:
    """Run one poll cycle over waiting items. Returns (transitions, remaining_waiting)."""
    with rb.run_lock(run_dir):
        doc = rl.load_ablesci_pending(run_dir)
        waiting = [
            dict(it)
            for it in (doc.get("items") or [])
            if it.get("state") == "waiting" and str(it.get("assist_id") or "").strip()
        ]

    if not waiting:
        return [], 0

    raw_dir = run_dir / "00_literature" / "raw"
    raw_dir.mkdir(parents=True, exist_ok=True)
    updated_by_id: dict[str, dict[str, Any]] = {}
    transitions: list[dict[str, Any]] = []

    for item in waiting:
        hid = str(item["assist_id"]).strip()
        ts = rb.now_iso()
        st = runner("assist_status", {"id": hid})
        if not st.get("ok"):
            err_code = str(st.get("error") or "error")
            err_msg = str(st.get("msg") or "status query failed")
            item["verify_detail"] = err_msg
            item["updated_at"] = ts
            if err_code in ("need_credentials", "login_failed"):
                item["state"] = "auth_error"
                updated_by_id[hid] = item
                _update_board_for_item(
                    run_dir,
                    item,
                    paper_state="waiting_ablesci",
                    note=f"科研通登录失效：{err_msg}",
                    verdict="auth_error",
                    event_title=f"科研通会话需重新登录（{hid}）",
                    event_detail=err_msg,
                    artifacts=["00_literature/ablesci_pending.json"],
                )
                transitions.append(
                    {
                        "assist_id": hid,
                        "paper_id": item.get("paper_id", ""),
                        "title": item.get("title", ""),
                        "state": "auth_error",
                        "error": err_code,
                        "detail": err_msg,
                    }
                )
            else:
                updated_by_id[hid] = item
            continue

        remote_state = str(st.get("state") or "unknown").strip().lower()
        item["file_id"] = str(st.get("file_id") or st.get("download_id") or item.get("file_id") or "")
        item["download_id"] = str(st.get("download_id") or item.get("download_id") or "")
        item["file_name"] = str(st.get("file_name") or item.get("file_name") or "")
        item["updated_at"] = ts

        if remote_state == "waiting":
            item["unknown_streak"] = 0
            updated_by_id[hid] = item
            continue

        if remote_state == "unknown":
            streak = int(item.get("unknown_streak") or 0) + 1
            item["unknown_streak"] = streak
            if streak >= MAX_UNKNOWN_STREAK:
                item["state"] = "unknown_stalled"
                item["verify_detail"] = "连续 3 次状态未知，请人工查看详情页"
                updated_by_id[hid] = item
                _update_board_for_item(
                    run_dir,
                    item,
                    paper_state="failed",
                    note="科研通连续 3 次状态未知",
                    verdict="unknown_stalled",
                    event_title=f"科研通求助 {hid} 状态异常",
                    event_detail=item["verify_detail"],
                    artifacts=["00_literature/ablesci_pending.json"],
                )
                transitions.append(
                    {
                        "assist_id": hid,
                        "paper_id": item.get("paper_id", ""),
                        "title": item.get("title", ""),
                        "state": "unknown_stalled",
                        "detail": item["verify_detail"],
                    }
                )
            else:
                updated_by_id[hid] = item
            continue

        if remote_state in ("closed", "rejected"):
            item["state"] = remote_state
            item["verify_detail"] = f"科研通求助已结束（{remote_state}）"
            updated_by_id[hid] = item
            _update_board_for_item(
                run_dir,
                item,
                paper_state="failed",
                note=item["verify_detail"],
                verdict=remote_state,
                event_title=f"科研通求助 {hid} 状态：{remote_state}",
                event_detail=item.get("title", ""),
                artifacts=["00_literature/ablesci_pending.json"],
            )
            transitions.append(
                {
                    "assist_id": hid,
                    "paper_id": item.get("paper_id", ""),
                    "title": item.get("title", ""),
                    "state": remote_state,
                    "detail": item["verify_detail"],
                }
            )
            continue

        if remote_state == "confirm":
            dl = runner("assist_download", {"id": hid, "out_dir": str(raw_dir)})
            if not dl.get("ok"):
                msg = str(dl.get("msg") or "download failed")
                item["state"] = "download_failed"
                item["verify_detail"] = msg
                updated_by_id[hid] = item
                _update_board_for_item(
                    run_dir,
                    item,
                    paper_state="verify_failed",
                    note=f"应助下载失败（未驳回）：{msg}",
                    verdict="download_failed",
                    event_title=f"科研通 {hid} 下载失败（未驳回）",
                    event_detail=msg,
                    artifacts=["00_literature/ablesci_pending.json"],
                )
                transitions.append(
                    {
                        "assist_id": hid,
                        "paper_id": item.get("paper_id", ""),
                        "title": item.get("title", ""),
                        "state": "download_failed",
                        "detail": msg,
                    }
                )
                continue

            local_path = str(dl.get("path") or "")
            item["local_path"] = local_path
            rel_path = _rel_or_str(local_path, run_dir)
            verify_args: dict[str, Any] = {
                "id": hid,
                "path": local_path,
                "title": str(item.get("title") or ""),
                "doi": str(item.get("doi") or ""),
            }
            if dl.get("expected_size"):
                verify_args["expected_size"] = dl["expected_size"]
            ver = runner("assist_verify", verify_args)
            checks = ver.get("checks") if isinstance(ver.get("checks"), list) else []
            item["checks"] = checks
            item["confidence"] = str(ver.get("confidence") or "")
            item["sha256"] = str(ver.get("sha256") or dl.get("sha256") or "")
            item["verify_detail"] = str(ver.get("detail") or ver.get("msg") or "")

            if bool(ver.get("ok")):
                item["state"] = "verified_ok"
                updated_by_id[hid] = item
                _update_board_for_item(
                    run_dir,
                    item,
                    paper_state="verified_ok",
                    note=f"校验通过（{item['confidence'] or 'ok'}），待主控采纳与补读",
                    verdict="verified_ok",
                    event_title=f"科研通 {hid} 下载并校验通过",
                    event_detail=f"{item.get('title', '')} | {item['verify_detail']}",
                    artifacts=[a for a in (rel_path, "00_literature/ablesci_pending.json") if a],
                )
                transitions.append(
                    {
                        "assist_id": hid,
                        "paper_id": item.get("paper_id", ""),
                        "title": item.get("title", ""),
                        "state": "verified_ok",
                        "file_id": item["file_id"],
                        "sha256": item["sha256"],
                        "local_path": local_path,
                        "rel_path": rel_path,
                        "confidence": item["confidence"],
                        "detail": item["verify_detail"],
                    }
                )
            else:
                # Never auto-reject on verify failure; wrongful rejection incurs point penalties.
                item["state"] = "verify_failed"
                updated_by_id[hid] = item
                _update_board_for_item(
                    run_dir,
                    item,
                    paper_state="verify_failed",
                    note="校验未通过（未自动驳回，请人工核对文件）",
                    verdict="verify_failed",
                    event_title=f"科研通 {hid} 校验未通过（未自动驳回）",
                    event_detail=item["verify_detail"] or "文件内容未通过标题或完整性门槛",
                    artifacts=[a for a in (rel_path, "00_literature/ablesci_pending.json") if a],
                )
                transitions.append(
                    {
                        "assist_id": hid,
                        "paper_id": item.get("paper_id", ""),
                        "title": item.get("title", ""),
                        "state": "verify_failed",
                        "file_id": item["file_id"],
                        "sha256": item["sha256"],
                        "local_path": local_path,
                        "rel_path": rel_path,
                        "confidence": item["confidence"],
                        "checks": checks,
                        "detail": item["verify_detail"],
                        "auto_rejected": False,
                    }
                )

    all_items = _merge_save_pending(run_dir, updated_by_id)
    remaining_waiting = sum(
        1 for it in all_items if it.get("state") == "waiting" and str(it.get("assist_id") or "").strip()
    )
    return transitions, remaining_waiting


def watch(
    run_dir: Path,
    *,
    interval: float = DEFAULT_INTERVAL_SECONDS,
    once: bool = False,
    max_polls: int = 0,
    runner: CommandRunner = default_ablesci_runner,
    sleep_fn: SleepFn = time.sleep,
) -> dict[str, Any]:
    """Poll waiting AbleSci assists until >=1 transitions, then exit to trigger <exec_report>."""
    has_board = rb.board_path(run_dir).is_file()
    run_id = rb.load_board(run_dir).get("run_id", run_dir.name) if has_board else run_dir.name

    with rb.run_lock(run_dir):
        doc = rl.load_ablesci_pending(run_dir)
        initial_waiting = [
            it for it in (doc.get("items") or []) if it.get("state") == "waiting" and it.get("assist_id")
        ]

    if not initial_waiting:
        if has_board:
            board = rb.load_board(run_dir)
            if any(w.get("id") == "ablesci-watch" for w in board.get("active_workers") or []):
                rb.upsert_worker(
                    run_dir,
                    worker_id="ablesci-watch",
                    role="AbleSciWatcher",
                    stage=_current_short_stage(run_dir),
                    target="无在途科研通求助",
                    state="done",
                    detail="ablesci_pending.json 中已无 waiting 项",
                )
        return {
            "ok": True,
            "run_id": run_id,
            "reason": "no_waiting_items",
            "polls": 0,
            "transitions": [],
            "remaining_waiting": 0,
        }

    if has_board:
        ids_label = " / ".join(str(it["assist_id"]) for it in initial_waiting[:4])
        rb.upsert_worker(
            run_dir,
            worker_id="ablesci-watch",
            role="AbleSciWatcher",
            stage=_current_short_stage(run_dir),
            target=f"{len(initial_waiting)} 篇在途求助（{ids_label}）",
            state="background",
            detail=f"纯 Python 零 token 轮询（间隔 {int(interval)}s），命中后退出并唤醒会话",
            doc_ref="00_literature/ablesci_pending.json",
        )

    polls = 0
    while True:
        polls += 1
        transitions, remaining_waiting = poll_once(run_dir, runner=runner)
        if transitions:
            if has_board:
                next_state = "waiting" if remaining_waiting > 0 else "done"
                target_txt = (
                    f"已回流 {len(transitions)} 篇，剩余 {remaining_waiting} 篇待续听"
                    if remaining_waiting > 0
                    else f"全部 {len(transitions)} 篇应助已回流"
                )
                rb.upsert_worker(
                    run_dir,
                    worker_id="ablesci-watch",
                    role="AbleSciWatcher",
                    stage=_current_short_stage(run_dir),
                    target=target_txt,
                    state=next_state,
                    detail="已输出结构化摘要并退出，通过 <exec_report> 唤醒科研主控",
                    doc_ref="00_literature/ablesci_pending.json",
                    emit_event=False,
                )
            return {
                "ok": True,
                "run_id": run_id,
                "reason": "transition_detected",
                "polls": polls,
                "transitions": transitions,
                "remaining_waiting": remaining_waiting,
                "next_action": (
                    "handle_transitions_then_relaunch_watcher"
                    if remaining_waiting > 0
                    else "handle_transitions"
                ),
            }

        if remaining_waiting == 0:
            if has_board:
                rb.upsert_worker(
                    run_dir,
                    worker_id="ablesci-watch",
                    role="AbleSciWatcher",
                    stage=_current_short_stage(run_dir),
                    target="无在途科研通求助",
                    state="done",
                    doc_ref="00_literature/ablesci_pending.json",
                )
            return {
                "ok": True,
                "run_id": run_id,
                "reason": "no_waiting_items",
                "polls": polls,
                "transitions": [],
                "remaining_waiting": 0,
            }

        if once or (max_polls > 0 and polls >= max_polls):
            return {
                "ok": True,
                "run_id": run_id,
                "reason": "once_no_transition" if once else "max_polls_reached",
                "polls": polls,
                "transitions": [],
                "remaining_waiting": remaining_waiting,
            }

        sleep_fn(interval)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="WAI Research zero-token AbleSci background watcher")
    ap.add_argument("--run-dir", required=True, help="Research run directory")
    ap.add_argument(
        "--interval",
        type=float,
        default=DEFAULT_INTERVAL_SECONDS,
        help="Polling interval in seconds (default: 180)",
    )
    ap.add_argument("--once", action="store_true", help="Run a single poll pass and exit")
    ap.add_argument(
        "--max-polls",
        type=int,
        default=0,
        help="Optional max poll iterations before exiting (0 = unlimited)",
    )
    args = ap.parse_args(argv)
    try:
        rdir = Path(args.run_dir).expanduser().resolve()
        out = watch(rdir, interval=max(1.0, args.interval), once=args.once, max_polls=max(0, args.max_polls))
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False), file=sys.stderr)
        return 1

    print(json.dumps(out, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
