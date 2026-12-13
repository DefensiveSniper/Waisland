"""common.py — 知识库(LLM Wiki)的路径、配置、frontmatter 与原子写盘。

真相源在 ~/.wai/evolve/wiki(WAI_WIKI_ROOT 可覆盖,测试用);wai 是唯一写者,外部一律经 inbox 投稿。
设计记录:.agents/notes/implemented/architecture/2026-10-14-llm-wiki-knowledge-pillar.md
"""
from __future__ import annotations

import datetime as _dt
import fcntl
import hashlib
import json
import os
import re
import shutil
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULTS = os.path.join(HERE, "defaults")

PAGE_KINDS = ("projects", "topics", "sources")
OPS = ("append", "revise", "new", "delete")
SUBMIT_OPS = ("append", "revise", "new")
INBOX_DIRS = ("raw", "proposals", "processing", "held", "processed", "receipts")
# 拒收的文本型 raw;PDF/图片走岛内 /wiki/extract
TEXT_EXT = {".md", ".markdown", ".txt", ".html", ".htm"}
PDF_EXT = {".pdf"}
IMAGE_EXT = {".png", ".jpg", ".jpeg", ".heic", ".webp", ".gif", ".tiff"}
MAX_PROPOSAL_BYTES = 64 * 1024
MAX_RAW_BYTES = 20 * 1024 * 1024
# 页面图片:示意图用 SVG,截图用 PNG/WebP
ASSET_EXT = {".svg", ".png", ".webp"}
MAX_ASSET_BYTES = 5 * 1024 * 1024
PROPOSAL_FILE = "proposal.md"
BACKLINK_MARK = "<!-- wai:backlinks -->"

sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "runtime"))
from learned_paths import learned_dir  # noqa: E402

def root() -> str:
    return learned_dir("wiki", "WAI_WIKI_ROOT")


def wiki_dir() -> str:
    return os.path.join(root(), "wiki")


def raw_dir() -> str:
    return os.path.join(root(), "raw")


def state_dir() -> str:
    return os.path.join(root(), "state")


def state_path(name: str) -> str:
    return os.path.join(state_dir(), name)


# ── 配置:设置页写,这里读 ─────────────────────────────────────────────────
def config_path() -> str:
    return os.path.join(root(), "config.json")


def load_config() -> dict:
    cfg = {"enabled": False, "drive_path": "", "push_raw": False}
    try:
        with open(config_path(), encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict):
            cfg.update(data)
    except (OSError, ValueError):
        pass
    return cfg


def save_config(cfg: dict) -> None:
    os.makedirs(root(), exist_ok=True)
    write_text(config_path(), json.dumps(cfg, ensure_ascii=False, indent=1) + "\n")


def drive_root(cfg: dict | None = None) -> str | None:
    """镜像根(Drive 里的 wai-wiki 文件夹);未配置或不可用返回 None。"""
    cfg = cfg or load_config()
    path = os.path.expanduser(str(cfg.get("drive_path") or "").strip())
    if not path or not os.path.isabs(path):
        return None   # 相对路径会随进程工作目录漂移,一律不认
    return path


def drive_usable(cfg: dict | None = None) -> bool:
    path = drive_root(cfg)
    if not path:
        return False
    # 不写探针文件:设置页每次出现都会查状态,探针的创建/删除会被 Drive 同步上云
    try:
        os.makedirs(path, exist_ok=True)
    except OSError:
        return False
    return os.path.isdir(path) and os.access(path, os.W_OK)


def inbox_root(cfg: dict | None = None) -> str:
    """Drive 可用时收件箱在 Drive 里,否则在本地;两处结构相同。"""
    cfg = cfg or load_config()
    if drive_usable(cfg):
        return os.path.join(drive_root(cfg), "inbox")
    return os.path.join(root(), "inbox")


def inbox(sub: str, cfg: dict | None = None) -> str:
    path = os.path.join(inbox_root(cfg), sub)
    os.makedirs(path, exist_ok=True)
    return path


# ── 时间 / 哈希 / 写盘 ─────────────────────────────────────────────────────
def now() -> _dt.datetime:
    fixed = os.environ.get("WAI_WIKI_NOW")
    if fixed:
        return _dt.datetime.fromisoformat(fixed)
    return _dt.datetime.now().astimezone()


def now_iso() -> str:
    return now().replace(microsecond=0).isoformat()


def parse_time(value) -> float | None:
    if not value:
        return None
    try:
        t = _dt.datetime.fromisoformat(str(value).strip().replace("Z", "+00:00"))
    except ValueError:
        return None
    if t.tzinfo is None:
        t = t.astimezone()
    return t.timestamp()


def sha1_bytes(data: bytes) -> str:
    return hashlib.sha1(data).hexdigest()


def sha1_text(text: str) -> str:
    return sha1_bytes(text.encode("utf-8"))


def sha1_file(path: str) -> str | None:
    try:
        with open(path, "rb") as f:
            return sha1_bytes(f.read())
    except OSError:
        return None


def read_text(path: str, default: str | None = None) -> str | None:
    try:
        with open(path, encoding="utf-8") as f:
            return f.read()
    except (OSError, UnicodeDecodeError):
        return default


def write_text(path: str, text: str) -> None:
    """临时文件 + os.replace:读者永远看不到半截文件。"""
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".tmp-", dir=os.path.dirname(path) or ".")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.remove(tmp)
        except OSError:
            pass
        raise


def load_json(path: str, default):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def save_json(path: str, data) -> None:
    write_text(path, json.dumps(data, ensure_ascii=False, indent=1, sort_keys=True) + "\n")


def append_line(path: str, line: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "a", encoding="utf-8") as f:
        f.write(line.rstrip("\n") + "\n")


def move(src: str, dst_dir: str, name: str | None = None) -> str:
    """搬到目录;同名加序号,不覆盖。"""
    os.makedirs(dst_dir, exist_ok=True)
    base = name or os.path.basename(src)
    stem, ext = os.path.splitext(base)
    dst = os.path.join(dst_dir, base)
    n = 1
    while os.path.exists(dst):
        dst = os.path.join(dst_dir, f"{stem}-{n}{ext}")
        n += 1
    shutil.move(src, dst)
    return dst


# ── slug / 路径 ───────────────────────────────────────────────────────────
_SLUG_BAD = re.compile(r"[^0-9a-z一-鿿-]+")


def slugify(text: str, limit: int = 48) -> str:
    s = (text or "").strip().lower()
    s = re.sub(r"\s+", "-", s)
    s = _SLUG_BAD.sub("-", s)
    s = re.sub(r"-{2,}", "-", s).strip("-")
    return s[:limit].strip("-") or "untitled"


_PAGE_RE = re.compile(r"^wiki/(projects|topics|sources)/(_overview|[0-9a-z一-鿿][0-9a-z一-鿿-]*)\.md$")


def page_path_ok(rel: str, allow_overview: bool = False) -> bool:
    """允许的页面路径:wiki/{projects,topics,sources}/<slug>.md;拒 ..、绝对路径、you/。"""
    rel = (rel or "").strip()
    if not rel or rel.startswith("/") or ".." in rel.split("/") or "\\" in rel:
        return False
    m = _PAGE_RE.match(rel)
    if not m:
        return False
    if m.group(2) == "_overview" and not allow_overview:
        return False
    return True


def abs_page(rel: str) -> str:
    return os.path.join(root(), rel)


def safe_under(base: str, rel: str) -> str | None:
    """rel 解析后仍在 base 内(含符号链接)才返回绝对路径。"""
    if not rel or rel.startswith("/") or "\\" in rel:
        return None
    path = os.path.realpath(os.path.join(base, rel))
    base_real = os.path.realpath(base)
    if path != base_real and not path.startswith(base_real + os.sep):
        return None
    return path


# ── frontmatter(YAML 子集:标量与 [a, b] 行内列表) ─────────────────────────
def _parse_scalar(v: str):
    v = v.strip()
    if v.startswith("[") and v.endswith("]"):
        inner = v[1:-1].strip()
        if not inner:
            return []
        return [x.strip().strip("'\"") for x in _split_list(inner) if x.strip()]
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"":
        return v[1:-1]
    if v.lower() in ("true", "false"):
        return v.lower() == "true"
    return v


def _split_list(inner: str) -> list[str]:
    out, cur, quote = [], "", ""
    for ch in inner:
        if quote:
            cur += ch
            if ch == quote:
                quote = ""
        elif ch in "'\"":
            quote = ch
            cur += ch
        elif ch in ",，":
            out.append(cur)
            cur = ""
        else:
            cur += ch
    out.append(cur)
    return out


def parse_doc(text: str) -> tuple[dict, str]:
    """拆 frontmatter;没有或格式不对返回 ({}, 原文)。支持 `key:` 后接 `- item` 块列表。"""
    text = text or ""
    if not text.startswith("---"):
        return {}, text
    lines = text.split("\n")
    if lines[0].strip() != "---":
        return {}, text
    meta: dict = {}
    last_key = None
    for i in range(1, len(lines)):
        line = lines[i]
        if line.strip() == "---":
            body = "\n".join(lines[i + 1:])
            return meta, body.lstrip("\n")
        stripped = line.strip()
        if stripped.startswith("- ") and last_key is not None:
            cur = meta.get(last_key)
            if not isinstance(cur, list):
                cur = []
            cur.append(_parse_scalar(stripped[2:]))
            meta[last_key] = cur
            continue
        if ":" in line and not line.startswith(" "):
            k, v = line.split(":", 1)
            k = k.strip()
            if not k:
                continue
            meta[k] = _parse_scalar(v) if v.strip() else []
            last_key = k
    return {}, text


def _dump_value(v) -> str:
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (list, tuple)):
        return "[" + ", ".join(_dump_item(x) for x in v) + "]"
    s = str(v)
    return s.replace("\n", " ")


def _dump_item(x) -> str:
    s = str(x).replace("\n", " ")
    if any(c in s for c in ",[]，") or s != s.strip():
        return json.dumps(s, ensure_ascii=False)
    return s


def dump_doc(meta: dict, body: str) -> str:
    lines = ["---"]
    for k, v in meta.items():
        lines.append(f"{k}: {_dump_value(v)}")
    lines.append("---")
    return "\n".join(lines) + "\n" + (body or "").strip("\n") + "\n"


def as_list(v) -> list[str]:
    if v is None or v == "":
        return []
    if isinstance(v, list):
        return [str(x) for x in v if str(x).strip()]
    return [str(v)]


# ── 页面枚举 ───────────────────────────────────────────────────────────────
def list_pages(include_overview: bool = True) -> list[str]:
    """返回所有页面相对路径(wiki/<kind>/<slug>.md),不含 you/ 与 .trash/。"""
    out = []
    for kind in PAGE_KINDS:
        d = os.path.join(wiki_dir(), kind)
        if not os.path.isdir(d):
            continue
        for name in sorted(os.listdir(d)):
            if not name.endswith(".md") or name.startswith("."):
                continue
            if name == "_overview.md" and not include_overview:
                continue
            out.append(f"wiki/{kind}/{name}")
    return out


def load_page(rel: str) -> tuple[dict, str] | None:
    text = read_text(abs_page(rel))
    if text is None:
        return None
    return parse_doc(strip_backlinks(text))


def strip_backlinks(text: str) -> str:
    """镜像端页末附的反链小节不属于页面内容,比对/合并前剥掉。"""
    if BACKLINK_MARK in text:
        text = text.split(BACKLINK_MARK, 1)[0].rstrip() + "\n"
    return text


LINK_RE = re.compile(r"\[\[([^\]\|#]+)(?:#[^\]\|]*)?(?:\|[^\]]*)?\]\]")


def links_of(body: str) -> list[str]:
    """正文里的 [[kind/slug]] → wiki/kind/slug.md。"""
    out = []
    for m in LINK_RE.finditer(body or ""):
        target = m.group(1).strip().strip("/")
        if target.startswith("wiki/"):
            target = target[5:]
        if not target.endswith(".md"):
            target += ".md"
        out.append("wiki/" + target)
    return out


# ── 页面图片:wiki/assets/<slug>/,frontmatter 一条一行「文件名 | 来源 | 许可证」 ─────────
IMAGE_REF_RE = re.compile(r"(!\[[^\]]*\]\()\s*<?([^)\s>]+)>?((?:\s+\"[^\"]*\")?\s*\))")


def page_slug(rel: str) -> str:
    return os.path.basename(rel)[:-3]


def assets_dir(slug: str) -> str:
    return os.path.join(wiki_dir(), "assets", slug)


def asset_ref(slug: str, name: str) -> str:
    """页面都在 wiki/<kind>/ 这一层,同一个相对路径从任何页面都能解析。"""
    return f"../assets/{slug}/{name}"


def parse_asset(item) -> dict:
    parts = [x.strip() for x in str(item).split("|")]
    parts += [""] * (3 - len(parts))
    return {"file": parts[0], "source": parts[1], "license": parts[2]}


def format_asset(a: dict) -> str:
    return f"{a['file']} | {a.get('source', '')} | {a.get('license', '')}"


def image_refs(body: str) -> list[str]:
    return [m.group(2) for m in IMAGE_REF_RE.finditer(body or "")]


def rewrite_image_refs(text: str, names: set[str], slug: str) -> str:
    """投稿里按文件名引用的本地图片 → 页面用的相对路径。"""
    def sub(m):
        path = m.group(2)
        name = path[2:] if path.startswith("./") else path
        return m.group(1) + asset_ref(slug, name) + m.group(3) if name in names else m.group(0)
    return IMAGE_REF_RE.sub(sub, text or "")


def log_event(pid: str, agent: str, op: str, pages: list[str] | str, note: str = "") -> None:
    pages_s = ", ".join(pages) if isinstance(pages, list) else str(pages)
    line = f"- {now_iso()} | {pid} | {agent} | {op} | {pages_s}"
    if note:
        line += f" | {note}"
    append_line(os.path.join(wiki_dir(), "log.md"), line)


# ── 事件流(state/events.jsonl):只驱动岛上的提醒,回执才是真相源 ───────────────
EVENT_KINDS = ("enqueued", "held", "merged", "rejected", "failed", "approved", "user_rejected", "reverted")
EVENTS_KEEP = 2000
_EVENT_DEFAULTS = {"seq": 0, "ts": "", "kind": "", "id": "", "source": "internal", "agent": "", "op": "",
                   "target": "", "title": "", "pages": [], "reason": "", "summary": "", "attempt": 0}
_INVISIBLE = re.compile("[\u0000-\u0008\u000b-\u001f\u007f\u200b-\u200f\u202a-\u202e\u2060-\u2069\ufeff]")


def strip_invisible(text: str) -> str:
    """剥控制符、零宽与 bidi 控制符(换行与制表符保留,由调用方决定怎么折)。"""
    return _INVISIBLE.sub("", text or "")


def one_line(text: str, limit: int) -> str:
    """剥不可见字符、多行折成「;」连接的单行、截到 limit 字。"""
    lines = [ln.strip() for ln in strip_invisible(text).replace("\t", " ").splitlines() if ln.strip()]
    out = ";".join(re.sub(r"\s+", " ", ln) for ln in lines)
    return out[:limit]


def events_path() -> str:
    return state_path("events.jsonl")


def emit_event(**fields) -> int:
    """追加一个事件,返回 seq;任何异常只写 stderr 不抛(提醒不能拖垮处理)。

    取号与追加在 queue.lock 内完成;**调用方不得已持有 queue.lock**(flock 同进程不可重入)。
    """
    try:
        ev = dict(_EVENT_DEFAULTS)
        ev.update({k: v for k, v in fields.items() if k in _EVENT_DEFAULTS and v is not None})
        ev["kind"] = str(ev["kind"])
        for key in ("id", "source", "agent", "op", "target", "title"):
            ev[key] = one_line(str(ev[key]), 200)
        ev["title"] = ev["title"][:80]
        ev["reason"] = one_line(str(ev["reason"]), 120)
        ev["summary"] = one_line(str(ev["summary"]), 300)
        ev["pages"] = [one_line(str(x), 200) for x in as_list(ev["pages"])]
        ev["attempt"] = int(ev["attempt"] or 0)
        ev["ts"] = ev["ts"] or now_iso()
        os.makedirs(state_dir(), exist_ok=True)
        with open(state_path("queue.lock"), "w") as lk:
            fcntl.flock(lk, fcntl.LOCK_EX)
            try:
                seq_path = state_path("events.seq")
                try:
                    with open(seq_path, encoding="utf-8") as f:
                        last = int((f.read() or "0").strip() or 0)
                except (OSError, ValueError):
                    last = 0
                ev["seq"] = last + 1
                path = events_path()
                fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
                try:
                    os.write(fd, (json.dumps(ev, ensure_ascii=False) + "\n").encode("utf-8"))
                finally:
                    os.close(fd)
                write_text(seq_path, f"{ev['seq']}\n")
                _trim_events(path)
            finally:
                fcntl.flock(lk, fcntl.LOCK_UN)
        return ev["seq"]
    except Exception as e:  # noqa: BLE001
        print(f"wiki: emit_event 失败: {e!r}", file=sys.stderr)
        return 0


def _trim_events(path: str) -> None:
    with open(path, encoding="utf-8") as f:
        lines = f.readlines()
    if len(lines) > EVENTS_KEEP:
        write_text(path, "".join(lines[len(lines) - EVENTS_KEEP // 2:]))


def read_events(after: int = 0, limit: int = 500) -> dict:
    """seq > after 的事件(升序,最多 limit 条)+ 当前最大 seq。"""
    out: list[dict] = []
    max_seq = 0
    text = read_text(events_path()) or ""
    for line in text.splitlines():
        try:
            ev = json.loads(line)
        except ValueError:
            continue
        seq = int(ev.get("seq") or 0)
        max_seq = max(max_seq, seq)
        if seq > after:
            out.append(ev)
    out.sort(key=lambda e: e.get("seq", 0))
    try:
        with open(state_path("events.seq"), encoding="utf-8") as f:
            max_seq = max(max_seq, int((f.read() or "0").strip() or 0))
    except (OSError, ValueError):
        pass
    return {"events": out[:max(0, limit)], "max_seq": max_seq}
