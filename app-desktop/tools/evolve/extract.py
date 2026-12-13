"""记忆 Phase 1 抽取:在隔离的后台 app-server(session-source exec)里跑,不进岛的任何会话。

Phase 1 由内核的记忆启动任务执行(随一轮 turn 起):挑闲置满 6 小时、10 天内动过、上次抽取之后
又有新内容的线程,整条读进来,用模型抽成 raw_memory 落 memories_1.sqlite::stage1_outputs。
岛的内核不领这些作业(下发 features.memories=false,不起记忆启动任务;generate_memories=true 照样
把新线程标成可抽取),全部在这里做,所以:
  - 抽取不会因为侧聊休眠、任务结束、工单收尾掐掉内核进程而半途作废;
  - 模型、提供商、推理强度固定是「蒸馏模型」(岛经 WAI_EVOLVE_REFINE_* 下发)。
这里只负责三件事:
  1. 只读查一遍线程表与作业表,没有该抽的线程就不起进程(学习管线末尾一次,岛另外每小时一次,
     同一时刻只跑一个);
  2. 起后台内核,发一轮极短的 turn 触发启动任务;
  3. 守着进程直到本次认领的抽取作业都结束再关。
Phase 2(全局固结)不跑:学到的「事」由知识库的会话整理固结,「人」由画像固结。
"""
from __future__ import annotations

import fcntl
import json
import os
import sqlite3
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
_RUNTIME = os.path.abspath(os.path.join(HERE, "..", "runtime"))
if _RUNTIME not in sys.path:
    sys.path.insert(0, _RUNTIME)

from app_server_turn import find_app_server, run_turn_result  # noqa: E402

MEMORIES_DB = os.path.expanduser(os.environ.get("WAI_MEMORIES_DB", "~/.wai/memories_1.sqlite"))
STATE_DB = os.path.expanduser(os.environ.get("WAI_STATE_DB", "~/.wai/state_5.sqlite"))
SESSIONS_DIR = os.path.expanduser("~/.wai/evolve/sessions")
LOCK_PATH = os.path.expanduser("~/.wai/evolve/extract.lock")
JOB_KIND = "memory_stage1"
IDLE_HOURS = 6                 # 与主会话静置轮换的门槛一致;换下来的线程在收尾轮之后再闲置 6 小时被抽
MAX_AGE_DAYS = 10              # 与内核 DEFAULT_MEMORIES_MAX_ROLLOUT_AGE_DAYS 一致
PER_RUN = 4                    # 每轮最多抽几条线程(内核按最近更新先挑)
SOURCES = ("cli", "vscode", "atlas", "chatgpt")   # 内核 INTERACTIVE_SESSION_SOURCES
CLAIM_WAIT_S = 90              # 触发轮结束后这么久仍没认领到作业 = 本轮无事可做
RUN_WAIT_S = 45 * 60           # 抽取最长守候
POLL_S = 5
PROVIDER_PREFIX = "WAI_EVOLVE_REFINE"
PROVIDER_ID = "distill"
WAKE_SYSTEM_PROMPT = "You are a minimal background trigger responder. Never call tools. Reply with OK only."
TRIGGER_PROMPT = "OK"
CACHE_KEY = "bg-evolve-extract-wake"


def _connect():
    con = sqlite3.connect(f"file:{STATE_DB}?mode=ro", uri=True, timeout=5)
    con.execute(f"ATTACH DATABASE 'file:{MEMORIES_DB}?mode=ro' AS mem")
    return con


def pending_threads(now: float | None = None) -> list[str]:
    """内核这一轮会认领的线程(条件照抄 claim_stage1_jobs_for_startup 与 try_claim_stage1_job)。"""
    now = now or time.time()
    newest = int((now - IDLE_HOURS * 3600) * 1000)
    oldest = int((now - MAX_AGE_DAYS * 86400) * 1000)
    marks = ",".join("?" for _ in SOURCES)
    try:
        con = _connect()
    except sqlite3.Error:
        return []
    try:
        rows = con.execute(
            f"""
            SELECT t.id, t.updated_at_ms / 1000 AS updated,
                   o.source_updated_at, j.status, j.lease_until, j.retry_at, j.retry_remaining,
                   j.input_watermark, j.last_success_watermark
            FROM threads t
            LEFT JOIN mem.stage1_outputs o ON o.thread_id = t.id
            LEFT JOIN mem.jobs j ON j.kind = ? AND j.job_key = t.id
            WHERE t.memory_mode = 'enabled' AND t.source IN ({marks})
              AND t.updated_at_ms >= ? AND t.updated_at_ms <= ?
            ORDER BY t.updated_at_ms DESC
            """, (JOB_KIND, *SOURCES, oldest, newest)).fetchall()
    except sqlite3.Error:
        return []
    finally:
        con.close()
    out = []
    for tid, updated, extracted, status, lease, retry_at, retries, input_mark, success_mark in rows:
        if extracted is not None and extracted >= updated:
            continue
        if success_mark is not None and success_mark >= updated:
            continue
        if status == "running" and lease and lease > now:
            continue
        newer = input_mark is None or updated > input_mark
        if retry_at and retry_at > now and not newer:
            continue
        if retries is not None and retries <= 0 and not newer:
            continue
        out.append(tid)
    return out


def _jobs_since(started: float) -> list[dict]:
    try:
        con = sqlite3.connect(f"file:{MEMORIES_DB}?mode=ro", uri=True, timeout=5)
    except sqlite3.Error:
        return []
    try:
        con.row_factory = sqlite3.Row
        return [dict(r) for r in con.execute(
            "select job_key, status, lease_until, last_error from jobs "
            "where kind = ? and started_at >= ?", (JOB_KIND, int(started)))]
    except sqlite3.Error:
        return []
    finally:
        con.close()


def _overrides() -> tuple[list[str], str | None, str | None]:
    """后台内核的 -c 列表、模型、提供商。提供商由 WAI_EVOLVE_REFINE_* 拼出;未设地址时走默认提供商。"""
    ov = [
        "features.memories=true",
        "memories.use_memories=false",         # 不注入、不挂记忆工具
        "memories.generate_memories=false",    # 触发用的这条线程本身不进记忆
        "memories.consolidate_memories=false",
        f"memories.max_rollouts_per_startup={PER_RUN}",
        f"memories.min_rollout_idle_hours={IDLE_HOURS}",
        f"memories.max_rollout_age_days={MAX_AGE_DAYS}",
    ]
    model = os.environ.get(f"{PROVIDER_PREFIX}_MODEL", "").strip() or None
    provider = None
    base = os.environ.get(f"{PROVIDER_PREFIX}_BASE_URL", "").strip()
    if base:
        pid = PROVIDER_ID
        provider = pid
        wire = os.environ.get(f"{PROVIDER_PREFIX}_WIRE_API", "responses").strip() or "responses"
        ov += [f"model_provider={json.dumps(pid)}",
               f'model_providers.{pid}.name="Distill"',
               f"model_providers.{pid}.base_url={json.dumps(base)}",
               f"model_providers.{pid}.wire_api={json.dumps(wire)}",
               f"model_providers.{pid}.requires_openai_auth=false",
               f"model_providers.{pid}.supports_websockets=false",
               f"memories.model_provider={json.dumps(pid)}"]
        if os.environ.get(f"{PROVIDER_PREFIX}_API_KEY", "").strip():
            ov.append(f'model_providers.{pid}.env_key="{PROVIDER_PREFIX}_API_KEY"')
        beta = os.environ.get(f"{PROVIDER_PREFIX}_ANTHROPIC_BETA", "").strip()
        if beta and wire == "anthropic":
            ov.append(f'model_providers.{pid}.http_headers={{ "anthropic-beta" = {json.dumps(beta)} }}')
    if model:
        ov.append(f"memories.extract_model={json.dumps(model)}")
    effort = os.environ.get(f"{PROVIDER_PREFIX}_EFFORT", "").strip()
    if effort:
        ov.append(f"memories.reasoning_effort={json.dumps(effort)}")
    return ov, model, provider


def _wait_for_jobs(started: float, log) -> None:
    """守到本进程认领的抽取作业都结束;一直没认领到就按时放手。"""
    claim_deadline = time.time() + CLAIM_WAIT_S
    run_deadline = time.time() + RUN_WAIT_S
    while time.time() < run_deadline:
        jobs = _jobs_since(started)
        now = time.time()
        live = [j for j in jobs if j["status"] == "running" and (j["lease_until"] or 0) > now]
        if jobs and not live:
            failed = [j for j in jobs if j["status"] == "error"]
            log(f"memories extract finished jobs={len(jobs)} failed={len(failed)}")
            return
        if not jobs and now > claim_deadline:
            log("memories extract not claimed; nothing to extract")
            return
        time.sleep(POLL_S)
    log("memories extract still running at wait limit; closing background kernel")


def run(log) -> dict:
    """学习管线末尾与岛的每小时一次都调它;同一时刻只跑一个(锁拿不到就跳过)。"""
    os.makedirs(os.path.dirname(LOCK_PATH), exist_ok=True)
    with open(LOCK_PATH, "w") as lockf:
        try:
            fcntl.flock(lockf, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return {"skipped": "另一次抽取正在跑"}
        return _run_locked(log)


def _run_locked(log) -> dict:
    pending = pending_threads()
    if not pending:
        return {"skipped": "没有该抽的线程"}
    binary = find_app_server(HERE)
    if not binary:
        return {"skipped": "wai-app-server 不可用"}
    overrides, model, provider = _overrides()
    started = time.time()
    result = run_turn_result(
        TRIGGER_PROMPT,
        binary,
        cwd=os.path.expanduser("~"),
        model=model,
        model_provider=provider,
        sandbox="read-only",
        config_overrides=overrides,
        timeout=300,
        rollout_dir=SESSIONS_DIR,
        # 触发轮只负责拉起内核记忆启动任务，关工具和前台注入；overrides 在后，features.memories=true 仍生效。
        text_only=True,
        system_prompt=WAKE_SYSTEM_PROMPT,
        cache_key=CACHE_KEY,
        hold=lambda: _wait_for_jobs(started, log),
        on_side_event=lambda _message: None,   # 守候期间照样读走内核的输出,管道不会写满
    )
    jobs = _jobs_since(started)
    return {
        "turn": "ok" if result and result.succeeded else "failed",
        "pending": len(pending),
        "claimed": len(jobs),
        "done": sum(1 for j in jobs if j["status"] == "done"),
        "failed": sum(1 for j in jobs if j["status"] == "error"),
        "secs": round(time.time() - started, 1),
    }
