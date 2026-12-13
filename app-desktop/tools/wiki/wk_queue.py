"""queue.py — 提案队列:发现、稳定性判定、搬运、回执、崩溃恢复。纯文件操作,不调模型。

两个入口:
  · inbox/proposals/  外部投稿(Drive 或本地),agent 名不许冒用内部保留名
  · state/internal/   wai 自己产生的提案(ingest / drive-edit / distill / lint),不出现在 Drive 上

状态机:
  proposals ─校验失败→ processed + 回执 rejected
            ─注入闸→   held + 回执 held ─批准→ proposals(approved) / 拒绝→ rejected
            ─通过→     processing ─成功→ processed + merged
                                  ─失败→ 回 proposals, attempts+1, ≥3 → rejected
"""
from __future__ import annotations

import fcntl
import os
import time
from contextlib import contextmanager

import wk_common as c
import wk_gate as gate

STABLE_SECS = float(os.environ.get("WAI_WIKI_STABLE_SECS", "30"))
MAX_ATTEMPTS = 3
RESERVED_AGENTS = {"wai-distill", "wai-lint", "wai-ingest", "drive-edit", "wai-overview"}
# 岛内会话经 wiki_submit 投稿走外部通道(照样过注入闸),是 wai- 前缀里唯一允许出现在 inbox 的名字
ISLAND_AGENT = "wai-island"
# 内部提案 id 的前缀;外部投稿不许用,免得与内部提案共用 queue.json 里的同一条记录
RESERVED_ID_PREFIXES = ("ext-", "raw-", "drive-edit-", "wai-distill-", "wai-lint-", "wai-ingest-",
                        "wai-overview-")
_TRANSIENT = (".tmp", ".part", ".crdownload", ".icloud", ".drivedownload", ".driveupload", ".download")
_CONFLICT_MARKS = (" (1)", " (2)", "(conflict", "conflicted copy", "冲突", "的副本")


def internal_dir() -> str:
    path = c.state_path("internal")
    os.makedirs(path, exist_ok=True)
    return path


def attachments_dir(pid: str) -> str:
    path = os.path.join(c.state_path("attachments"), pid)
    os.makedirs(path, exist_ok=True)
    return path


# ── 账本 ───────────────────────────────────────────────────────────────────
def load_state() -> dict:
    return c.load_json(c.state_path("queue.json"), {})


def save_state(s: dict) -> None:
    with _locked():
        c.save_json(c.state_path("queue.json"), s)


@contextmanager
def _locked():
    """queue.json 的读改写互斥:pipeline 消费与设置页的批准/拒绝是两个进程。"""
    os.makedirs(c.state_dir(), exist_ok=True)
    with open(c.state_path("queue.lock"), "w") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(f, fcntl.LOCK_UN)


def mutate_state(fn) -> dict:
    """加锁 load → fn(state) → save,返回改后的 state。"""
    with _locked():
        s = load_state()
        fn(s)
        c.save_json(c.state_path("queue.json"), s)
        return s


def commit(s: dict, pids) -> None:
    """只把本进程动过的几条记录合并回盘,不整表覆盖(否则会冲掉并发的批准)。"""
    pids = [pid for pid in pids if pid in s]
    if pids:
        mutate_state(lambda disk: disk.update({pid: s[pid] for pid in pids}))


def record(s: dict, pid: str, **kw) -> dict:
    row = s.setdefault(pid, {"attempts": 0})
    row.update(kw)
    row["ts"] = c.now_iso()
    return row


# ── 发现 ───────────────────────────────────────────────────────────────────
def ignorable(name: str) -> bool:
    low = name.lower()
    if name.startswith(".") or low.startswith("~$") or low.endswith(_TRANSIENT):
        return True
    return any(m in low for m in _CONFLICT_MARKS)


def stable_files(directory: str, seen_key: str, now: float | None = None) -> list[str]:
    """修改时间静置 ≥ STABLE_SECS,且大小与上一轮扫描一致(或静置 ≥ 4×STABLE_SECS)才算写稳。"""
    if not os.path.isdir(directory):
        return []
    now = now if now is not None else time.time()
    seen_path = c.state_path("scan.json")
    seen = c.load_json(seen_path, {})
    prev = seen.get(seen_key, {})
    cur: dict = {}
    ready = []
    for name in sorted(os.listdir(directory)):
        path = os.path.join(directory, name)
        if ignorable(name) or not os.path.isfile(path):
            continue
        try:
            st = os.stat(path)
        except OSError:
            continue
        cur[name] = st.st_size
        age = now - st.st_mtime
        if age < STABLE_SECS:
            continue
        if prev.get(name) == st.st_size or age >= 4 * STABLE_SECS or STABLE_SECS == 0:
            ready.append(path)
    seen[seen_key] = cur
    c.save_json(seen_path, seen)
    return ready


def stable_dirs(directory: str, now: float | None = None) -> list[str]:
    """文件夹投稿:有 proposal.md 且里面每个文件都写稳才算就绪(Drive 逐个文件同步)。"""
    if not os.path.isdir(directory):
        return []
    ready, names = [], set()
    for name in sorted(os.listdir(directory)):
        path = os.path.join(directory, name)
        if ignorable(name) or not os.path.isdir(path):
            continue
        names.add(name)
        listing = os.listdir(path)
        if any(x.lower().endswith(_TRANSIENT) for x in listing):
            continue   # Drive 还在下载其中的文件
        files = [x for x in listing if not ignorable(x) and os.path.isfile(os.path.join(path, x))]
        if c.PROPOSAL_FILE in files and len(stable_files(path, "proposals/" + name, now)) == len(files):
            ready.append(path)
    seen = c.load_json(c.state_path("scan.json"), {})
    gone = [k for k in seen if k.startswith("proposals/") and k[len("proposals/"):] not in names]
    if gone:
        c.save_json(c.state_path("scan.json"), {k: v for k, v in seen.items() if k not in gone})
    return ready


def _entry(path: str) -> bool:
    return os.path.isfile(path) or os.path.isdir(path)


def parse_proposal(path: str, source: str) -> dict:
    """读提案文件或文件夹(proposal.md + 图片) → dict;解析失败也返回(带 parse_error),好写回执。"""
    name = os.path.basename(path)
    folder = os.path.isdir(path)
    raw = c.read_text(os.path.join(path, c.PROPOSAL_FILE) if folder else path)
    p: dict = {"file": path, "source": source, "name": name}
    if folder:
        p["dir"] = path
    if raw is None:
        p.update(id=_fallback_id(name, b""),
                 parse_error=f"文件夹里没有可读的 {c.PROPOSAL_FILE}" if folder else "文件无法按 UTF-8 读取")
        return p
    meta, body = c.parse_doc(raw)
    pid = str(meta.get("id") or "").strip()
    if not pid or len(pid) > 80 or "/" in pid or pid.startswith("."):
        pid = _fallback_id(name, raw.encode("utf-8"))
    p.update(meta)
    p["id"] = pid
    p["body"] = body
    p["agent"] = str(meta.get("agent") or "unknown").strip()[:40] or "unknown"
    p["op"] = str(meta.get("op") or "").strip()
    p["target"] = str(meta.get("target") or "").strip()
    p["assets"] = [c.parse_asset(x) for x in c.as_list(meta.get("assets"))]
    if not meta:
        p["parse_error"] = "缺少 frontmatter(需要 id/agent/target/op)"
    elif source == "inbox" and p["agent"] != ISLAND_AGENT and (
            p["agent"] in RESERVED_AGENTS or p["agent"].startswith("wai-")):
        p["parse_error"] = f"agent 名「{p['agent']}」是 wai 内部保留名，请换一个"
    elif source == "inbox" and pid.startswith(RESERVED_ID_PREFIXES):
        p["parse_error"] = f"id「{pid}」使用了 wai 内部保留前缀，请换一个"
    try:
        p["mtime"] = os.path.getmtime(path)
    except OSError:
        p["mtime"] = time.time()
    return p


def _fallback_id(name: str, data: bytes) -> str:
    return c.sha1_bytes(name.encode("utf-8") + b"\0" + data)[:12]


def sort_key(p: dict) -> tuple:
    t = c.parse_time(p.get("based_on")) or p.get("mtime") or 0
    return (t, p.get("id", ""))


def pending(cfg: dict | None = None) -> list[dict]:
    """本轮可消费的提案:外部(写稳的)+ 内部(全部),按 based_on/mtime 升序。

    外部提案第一次被判写稳且解析成功时发 `enqueued` 事件(按 id 去重)。
    """
    out = []
    box = c.inbox("proposals", cfg)
    for path in stable_files(box, "proposals") + stable_dirs(box):
        if os.path.isfile(path) and os.path.splitext(path)[1].lower() not in (".md", ".markdown", ".txt"):
            continue
        p = parse_proposal(path, "inbox")
        out.append(p)
        if not p.get("parse_error"):
            emit_once("enqueued", p)
    d = internal_dir()
    for name in sorted(os.listdir(d)):
        path = os.path.join(d, name)
        if name.endswith(".md") and os.path.isfile(path):
            out.append(parse_proposal(path, "internal"))
    out.sort(key=sort_key)
    return out


# ── 内部提案 ───────────────────────────────────────────────────────────────
def submit_internal(meta: dict, body: str) -> str:
    """写一条内部提案(state/internal/),返回 id。"""
    meta = dict(meta)
    pid = str(meta.get("id") or "").strip() or (
        meta.get("agent", "wai") + "-" + c.sha1_text(c.now_iso() + body + str(meta))[:10])
    meta["id"] = pid
    meta.setdefault("based_on", c.now_iso())
    c.write_text(os.path.join(internal_dir(), f"{pid}.md"), c.dump_doc(meta, body))
    return pid


def submit_external(target: str, op: str, body: str, agent: str, inbox_root: str | None = None,
                    based_on: str = "") -> str:
    """wiki_submit 工具与同机 agent 的入口:只往 inbox/proposals 写文件(.tmp → rename)。"""
    prefix = c.slugify(agent, 16)
    if prefix.startswith(RESERVED_ID_PREFIXES):
        prefix = "island" if agent == ISLAND_AGENT else "p-" + prefix
    pid = f"{prefix}-{c.sha1_text(c.now_iso() + target + body)[:10]}"
    meta = {"id": pid, "agent": agent, "target": target, "op": op}
    if based_on:
        meta["based_on"] = based_on
    directory = os.path.join(inbox_root, "proposals") if inbox_root else c.inbox("proposals")
    os.makedirs(directory, exist_ok=True)
    tmp = os.path.join(directory, f"{pid}.md.tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(c.dump_doc(meta, body))
    os.replace(tmp, os.path.join(directory, f"{pid}.md"))
    return pid


# ── 事件 ───────────────────────────────────────────────────────────────────
SEEN_KEEP = 2000


def event_source(p: dict | None) -> str:
    """外部 = 收件箱来的(proposals 与 raw);raw 资料变成内部 ingest 提案后靠 meta.origin 沿用。"""
    if not p:
        return "internal"
    return "inbox" if p.get("source") == "inbox" or p.get("origin") == "inbox" else "internal"


def event_title(p: dict) -> str:
    """给人看的名字:目标页 title → 提案 title → target 文件名;raw 资料取原文件名。"""
    if p.get("origin") == "inbox" and p.get("op") == "ingest":
        return str(p.get("raw_name") or p.get("title") or "")
    target = str(p.get("target") or "")
    if target and c.page_path_ok(target, allow_overview=True):
        page = c.load_page(target)
        if page and str(page[0].get("title") or "").strip():
            return str(page[0]["title"]).strip()
    if str(p.get("title") or "").strip():
        return str(p["title"]).strip()
    return os.path.splitext(os.path.basename(target))[0] if target else ""


def event_fields(p: dict) -> dict:
    raw = p.get("origin") == "inbox" and p.get("op") == "ingest"
    return {"id": p.get("id", ""), "source": event_source(p),
            "agent": "inbox-raw" if raw else str(p.get("agent") or ""),
            "op": str(p.get("op") or ""), "target": "" if raw else str(p.get("target") or ""),
            "title": event_title(p)}


def emit(kind: str, p: dict, **extra) -> int:
    return c.emit_event(kind=kind, **event_fields(p), **extra)


def emit_once(kind: str, p: dict, **extra) -> bool:
    """同一 id 的同一 kind 只发一次(用于 enqueued);去重集合只记最近 SEEN_KEEP 个 id。"""
    path = c.state_path("events_seen.json")
    seen = c.load_json(path, {})
    ids = seen.get(kind) or []
    if p.get("id") in ids:
        return False
    emit(kind, p, **extra)
    ids.append(p.get("id"))
    seen[kind] = ids[-SEEN_KEEP:]
    c.save_json(path, seen)
    return True


def clean_summary(text: str) -> str:
    """处理结果摘要:剥不可见字符、折成单行、截 300 字;命中注入闸就整段丢弃。"""
    out = c.one_line(text or "", 300)
    if out and gate.inject_hits(out):
        return ""
    return out


# ── 搬运与回执 ─────────────────────────────────────────────────────────────
def write_receipt(pid: str, status: str, pages: list[str] | None = None, reason: str = "",
                  note: str = "", agent: str = "", cfg: dict | None = None, *,
                  source: str = "internal", proposal: dict | None = None, summary: str = "",
                  attempt: int = 0, emit_event: bool = True) -> str:
    """写回执;held/merged/rejected/failed 同时发事件(`.dup` 回执不发)。

    事件字段优先取 `proposal`(带 title、origin);没有就用 pid/agent/source 兜成最小事件。
    """
    if emit_event and status in ("held", "merged", "rejected", "failed") and not pid.endswith(".dup"):
        fields = event_fields(proposal) if proposal else {"id": pid, "agent": agent, "source": source}
        c.emit_event(kind=status, pages=pages or [], reason=reason,
                     summary=summary if status == "merged" else "", attempt=attempt, **fields)
    meta = {"id": pid, "status": status}
    if agent:
        meta["agent"] = agent
    meta["pages"] = pages or []
    meta["reason"] = reason
    meta["processed_at"] = c.now_iso()
    path = os.path.join(c.inbox("receipts", cfg), f"{pid}.md")
    c.write_text(path, c.dump_doc(meta, note))
    return path


def has_final_receipt(pid: str, cfg: dict | None = None) -> bool:
    text = c.read_text(os.path.join(c.inbox("receipts", cfg), f"{pid}.md"))
    if not text:
        return False
    meta, _ = c.parse_doc(text)
    return meta.get("status") in ("merged", "rejected")


def to_processing(p: dict, cfg: dict | None = None) -> None:
    if p["source"] == "internal":
        return
    p["file"] = c.move(p["file"], c.inbox("processing", cfg))


def finish(p: dict, cfg: dict | None = None) -> None:
    """终态(merged/rejected):外部提案搬 processed/,内部提案归档到 state/processed/。"""
    if not os.path.exists(p["file"]):
        return
    if p["source"] == "internal":
        c.move(p["file"], c.state_path("processed"))
    else:
        c.move(p["file"], c.inbox("processed", cfg))


def hold(p: dict, cfg: dict | None = None) -> None:
    if os.path.exists(p["file"]):
        p["file"] = c.move(p["file"], c.state_path("held") if p["source"] == "internal" else c.inbox("held", cfg))


def requeue(p: dict, cfg: dict | None = None) -> None:
    if p["source"] == "internal" or not os.path.exists(p["file"]):
        return
    p["file"] = c.move(p["file"], c.inbox("proposals", cfg))


def migrate_inbox(cfg: dict | None = None) -> int:
    """开启 Drive 后,本地收件箱里剩下的待处理文件搬到 Drive 收件箱,只认一个 inbox 根。"""
    cfg = cfg or c.load_config()
    local = os.path.join(c.root(), "inbox")
    if c.inbox_root(cfg) == local or not os.path.isdir(local):
        return 0
    n = 0
    for sub in ("raw", "proposals", "processing", "held"):
        d = os.path.join(local, sub)
        if not os.path.isdir(d):
            continue
        for name in os.listdir(d):
            path = os.path.join(d, name)
            if _entry(path):
                c.move(path, c.inbox(sub, cfg))
                n += 1
    return n


def recover(cfg: dict | None = None) -> int:
    """崩溃恢复:processing/ 残留搬回 proposals/。"""
    d = c.inbox("processing", cfg)
    n = 0
    for name in os.listdir(d):
        path = os.path.join(d, name)
        if _entry(path):
            c.move(path, c.inbox("proposals", cfg))
            n += 1
    return n


# ── held 的人工裁决 ────────────────────────────────────────────────────────
def later_merges(target: str | None, after: str, exclude: str, events: list[dict] | None = None) -> list[dict]:
    """暂扣之后,同一页又被别的投稿改过并已纳入的那几条(事件流里的 merged 事件,按先后)。"""
    if not target or not after:
        return []
    evs = events if events is not None else c.read_events(0, 1_000_000)["events"]
    return [e for e in evs if e.get("kind") == "merged" and e.get("id") != exclude
            and e.get("target") == target and str(e.get("ts", "")) > after]


def held_items(cfg: dict | None = None) -> list[dict]:
    s = load_state()
    out = []
    events = None
    for source, d in (("inbox", c.inbox("held", cfg)), ("internal", c.state_path("held"))):
        if not os.path.isdir(d):
            continue
        for name in sorted(os.listdir(d)):
            path = os.path.join(d, name)
            if not _entry(path):
                continue
            p = parse_proposal(path, source)
            row = s.get(p["id"], {})
            if events is None:
                events = c.read_events(0, 1_000_000)["events"]
            later = later_merges(p.get("target"), row.get("ts", ""), p["id"], events)
            out.append({"id": p["id"], "agent": p.get("agent"), "target": p.get("target"),
                        "op": p.get("op"), "reason": row.get("reason", ""),
                        "preview": (p.get("body") or "")[:600], "source": source,
                        "conflict": bool(row.get("conflict")), "ts": row.get("ts", ""),
                        # 暂扣之后又改过这页、已纳入的投稿方:首页那条据此说明这页后来已被改过
                        "later": [e.get("agent") or "" for e in later]})
    return out


def _find_held(pid: str, cfg: dict | None = None) -> tuple[str, str] | None:
    for source, d in (("inbox", c.inbox("held", cfg)), ("internal", c.state_path("held"))):
        if not os.path.isdir(d):
            continue
        for name in os.listdir(d):
            path = os.path.join(d, name)
            if _entry(path) and parse_proposal(path, source)["id"] == pid:
                return source, path
    return None


def held_detail(pid: str, cfg: dict | None = None) -> dict | None:
    """设置页「查看」:一条待确认投稿的全文与存放位置(列表里只带 600 字预览)。"""
    found = _find_held(pid, cfg)
    if not found:
        return None
    source, path = found
    p = parse_proposal(path, source)
    row = load_state().get(pid, {})
    return {"id": pid, "agent": p.get("agent"), "target": p.get("target"), "op": p.get("op"),
            "reason": row.get("reason", ""), "body": p.get("body") or "", "path": path}


def approve(pid: str, cfg: dict | None = None) -> bool:
    found = _find_held(pid, cfg)
    if not found:
        return False
    source, path = found
    p = parse_proposal(path, source)
    mutate_state(lambda s: record(s, pid, status="approved", approved=True))
    c.move(path, internal_dir() if source == "internal" else c.inbox("proposals", cfg))
    emit("approved", p)
    return True


def reject(pid: str, reason: str = "用户拒绝", cfg: dict | None = None) -> bool:
    found = _find_held(pid, cfg)
    if not found:
        return False
    source, path = found
    p = parse_proposal(path, source)
    mutate_state(lambda s: (record(s, pid, status="rejected", reason=reason), s[pid].pop("approved", None)))
    write_receipt(pid, "rejected", reason=reason, agent=p.get("agent", ""), cfg=cfg, emit_event=False)
    emit("user_rejected", p, reason=reason)
    c.move(path, c.state_path("processed") if source == "internal" else c.inbox("processed", cfg))
    return True


def precheck(p: dict, s: dict) -> tuple[str, str] | None:
    """校验 + 注入闸。返回 (status, reason) 表示已在此判定;None 表示放行去合并。"""
    ok, reason = gate.validate(p)
    if not ok:
        return "rejected", reason
    row = s.get(p["id"], {})
    if row.get("approved") or p.get("agent") in gate.TRUSTED_AGENTS:
        return None
    hits = gate.inject_hits((p.get("body") or "") + "\n" + str(p.get("target") or ""))
    if hits:
        return "held", "命中注入闸：" + "、".join(hits)
    return None
