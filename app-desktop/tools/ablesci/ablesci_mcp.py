#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
科研通（AbleSci）MCP 工具后端。

岛内调用
    python3 ablesci_mcp.py <工具>      参数走 stdin JSON，结果走 stdout JSON
    工具 = MCP 工具名去掉 ablesci_ 前缀：status / signin / assist_publish /
           assist_status / assist_download / assist_verify / assist_accept
    失败时输出 {"ok": false, "error": <代码>, "msg": ...}，岛据 error 字段标 isError。
    assist_publish / assist_accept 收到 "_dry_run": true 时只做发布前检查，
    供岛在 Ask 档弹确认卡前确认这一步能成。

用户在终端执行（首次登录或密码改了）
    python3 ablesci_mcp.py login --email you@example.com --password '密码'
    登录成功才把账密写进钥匙串（service=wai.ablesci，account=邮箱）。

会话守卫
    每次先带 cookie 打首页：页面有签到计数即已登录；否则从钥匙串取密码重新登录一次。
    钥匙串条目由 /usr/bin/security 写入、也由它读取，不弹授权框，也不受岛重签名影响。

状态文件（ABLESCI_STATE，默认 ~/.wai/ablesci/state.json，权限 600）
    email、cookies、last（最近一次签到）、
    downloads（下载过的文件 → 求助 id、sha256、expected_size）、
    verified（求助 id → 最近一次通过校验的 sha256 等），采纳时据此核对。
    密码从不写进这里。
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ablesci_signin import HOME_URL, AbleSci, CookieStore  # noqa: E402
from ablesci_assist import Assist, AssistError  # noqa: E402

KEYCHAIN_SERVICE = "wai.ablesci"
SECURITY = "/usr/bin/security"
POINT = 10                      # 悬赏固定 10 积分
DEFAULT_OUT = "~/Downloads"
DEFAULT_NOTE = "感谢应助，文件校验无误"


class ToolError(Exception):
    def __init__(self, code: str, msg: str, **extra: Any) -> None:
        super().__init__(msg)
        self.code = code
        self.msg = msg
        self.extra = extra


def _now() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%S%z")


# ------------------------------------------------------------------ 钥匙串 --


def keychain_get(email: str) -> str:
    if not email:
        return ""
    try:
        r = subprocess.run([SECURITY, "find-generic-password", "-s", KEYCHAIN_SERVICE,
                            "-a", email, "-w"], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return ""
    return r.stdout.rstrip("\n") if r.returncode == 0 else ""


def keychain_set(email: str, password: str) -> bool:
    try:
        r = subprocess.run([SECURITY, "add-generic-password", "-U", "-s", KEYCHAIN_SERVICE,
                            "-a", email, "-l", "科研通（WAI）", "-w", password],
                           capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return r.returncode == 0


def login_command(email: str = "") -> str:
    script = shlex.quote(str(Path(__file__).resolve()))
    who = shlex.quote(email) if email else "<邮箱>"
    return "python3 %s login --email %s --password '<密码>'" % (script, who)


# -------------------------------------------------------------------- 状态 --


class State:
    def __init__(self, path: Path) -> None:
        self.path = path
        self.data: dict[str, Any] = {}
        try:
            self.data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            self.data = {}
        self.data.pop("password", None)   # 旧版脚本可能写过，这里一律不留

    @property
    def email(self) -> str:
        return str(self.data.get("email") or "")

    def table(self, key: str) -> dict[str, Any]:
        t = self.data.get(key)
        if not isinstance(t, dict):
            t = {}
            self.data[key] = t
        return t

    def save(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.data["version"] = 2
        tmp = self.path.with_suffix(self.path.suffix + ".tmp")
        tmp.write_text(json.dumps(self.data, ensure_ascii=False, indent=2), encoding="utf-8")
        os.chmod(tmp, 0o600)
        tmp.replace(self.path)


def state_path() -> Path:
    return Path(os.environ.get("ABLESCI_STATE") or "~/.wai/ablesci/state.json").expanduser()


# ---------------------------------------------------------------- 会话守卫 --


class Session:
    def __init__(self, state: State) -> None:
        self.state = state
        self.store = CookieStore.load(state.data.get("cookies", []))
        self.api = AbleSci(email=state.email, store=self.store, verbose=False)
        self.relogged = False

    def probe(self) -> dict[str, Any]:
        """打首页：有签到计数即已登录，顺带读积分与连续签到天数。"""
        status, html = self.api._req(HOME_URL)
        if status >= 500:
            raise ToolError("network", "站点返回 HTTP %s" % status)
        info: dict[str, Any] = {"logged_in": False, "points": None, "sign_days": None}
        m = re.search(r'id="user-point-now">\s*(-?\d+)', html)
        if m:
            info["points"] = int(m.group(1))
        m = re.search(r'id="sign-count">\s*(\d+)', html)
        if m:
            info["sign_days"] = int(m.group(1))
            info["logged_in"] = True
        return info

    def relogin(self) -> None:
        email = self.state.email
        password = keychain_get(email)
        if not (email and password):
            raise ToolError("need_credentials", "科研通会话已失效，钥匙串里没有账号",
                            login_command=login_command(email))
        self.api.email, self.api.password = email, password
        # 带着旧 cookie 去登录，站点若仍认这份会话会把登录请求 302 回首页（空响应），
        # 被误判成登录失败；所以重登前一律清空 jar，从干净状态登录。
        self.store.jar.clear()
        if not self.api.login():
            raise ToolError("login_failed", "钥匙串里的账号密码被站点拒绝",
                            login_command=login_command(email))
        self.relogged = True

    def ensure(self) -> dict[str, Any]:
        info = self.probe()
        if info["logged_in"]:
            return info
        self.relogin()
        info = self.probe()
        if not info["logged_in"]:
            raise ToolError("login_failed", "重新登录后站点仍显示未登录",
                            login_command=login_command(self.state.email))
        return info

    def identity_expiry(self) -> str:
        for c in self.store.jar:
            if c.name == "_identity-frontend" and c.expires:
                return time.strftime("%Y-%m-%d", time.localtime(c.expires))
        return ""

    def save(self) -> None:
        self.state.data["cookies"] = self.store.dump()
        self.state.save()


class Ctx:
    """一次调用的上下文：状态文件 + 按需建立的会话。"""

    def __init__(self) -> None:
        self.state = State(state_path())
        self.session: Session | None = None

    def online(self) -> Session:
        if self.session is None:
            self.session = Session(self.state)
        self.session.ensure()
        self.session.save()   # 先落盘：Assist.save() 读改写同一个文件
        return self.session

    def assist(self, sess: Session | None = None) -> Assist:
        store = sess.store if sess else CookieStore()
        return Assist(state=self.state.path, verbose=False, store=store)


def _req_str(args: dict, key: str) -> str:
    v = str(args.get(key) or "").strip()
    if not v:
        raise ToolError("bad_args", "缺少参数 %s" % key)
    return v


def _rows(items: list) -> list[dict]:
    return [{"name": n, "ok": bool(ok), "detail": d} for n, ok, d in items]


# -------------------------------------------------------------------- 工具 --


def t_status(ctx: Ctx, args: dict) -> dict:
    if ctx.session is None:
        ctx.session = Session(ctx.state)
    info = ctx.session.ensure()
    ctx.session.save()
    email = ctx.state.email
    return {
        "ok": True,
        "logged_in": True,
        "email": email,
        "credentials_saved": bool(keychain_get(email)),
        "points": info["points"],
        "sign_days": info["sign_days"],
        "identity_expires_at": ctx.session.identity_expiry(),
        "relogged": ctx.session.relogged,
        "last_sign": ctx.state.data.get("last") or None,
    }


def t_signin(ctx: Ctx, args: dict) -> dict:
    sess = ctx.online()
    r = sess.api.sign()
    if r.status == "relogin":           # 守卫刚确认过仍被要求登录：再登一次
        sess.relogin()
        r = sess.api.sign()
    if r.points is None or r.sign_days is None:
        info = sess.probe()
        r.points = r.points if r.points is not None else info["points"]
        r.sign_days = r.sign_days if r.sign_days is not None else info["sign_days"]
    ctx.state.data["last"] = {"status": r.status, "msg": r.msg, "at": _now()}
    if not r.ok:
        raise ToolError("sign_failed", r.msg or "签到失败", status="error")
    return {"ok": True, "status": r.status, "msg": r.msg, "points": r.points,
            "sign_days": r.sign_days, "relogged": sess.relogged}


def t_assist_publish(ctx: Ctx, args: dict) -> dict:
    title = _req_str(args, "title")
    doi = str(args.get("doi") or "").strip()
    url = str(args.get("url") or "").strip()
    note = str(args.get("note") or "").strip()
    sess = ctx.online()
    a = ctx.assist(sess)
    if args.get("_dry_run"):
        pre = a.precheck(title, doi, POINT, url)
        return {"ok": True, "dry_run": True, "point": POINT,
                "close_at": pre["close_at"], "precheck": pre["msg"]}
    res = a.publish(title, doi, POINT, note, "", url)
    ctx.state.table("assists")[res["id"]] = {"title": title, "doi": doi, "at": _now()}
    return dict({"ok": True}, **res)


def t_assist_status(ctx: Ctx, args: dict) -> dict:
    hid = _req_str(args, "id")
    s = ctx.assist(ctx.online()).status(hid)
    return {"ok": True, "id": hid, "state": s["state"],
            "file_id": s["file_id"] or s["dl_id"], "download_id": s["dl_id"],
            "file_name": s["name"]}


def t_assist_download(ctx: Ctx, args: dict) -> dict:
    hid = _req_str(args, "id")
    out = Path(os.path.expanduser(str(args.get("out_dir") or DEFAULT_OUT)))
    a = ctx.assist(ctx.online())
    s = a.status(hid)
    if not s["dl_id"]:
        raise ToolError("no_file", "求助详情页上还没有可下载的文件（状态：%s）" % s["state"])
    try:
        meta = a.download(s["dl_id"], out, hid=hid)
    except OSError as e:
        raise ToolError("io", "写入 %s 失败：%s" % (out, e.strerror or e))
    real = os.path.realpath(meta["path"])
    ctx.state.table("downloads")[real] = {
        "id": hid, "sha256": meta["sha256"], "expected_size": meta["expected_size"],
        "file_name": s["name"] or meta.get("output_filename") or "", "at": _now()}
    return dict({"ok": True}, **meta)


def t_assist_verify(ctx: Ctx, args: dict) -> dict:
    hid = _req_str(args, "id")
    real = os.path.realpath(os.path.expanduser(_req_str(args, "path")))
    rec = ctx.state.table("downloads").get(real)
    if not rec or rec.get("id") != hid or not os.path.isfile(real):
        raise ToolError("not_downloaded", "只校验 ablesci_assist_download 为这条求助下载的文件")
    expect = args.get("expected_size") or rec.get("expected_size")
    try:
        expect = int(expect) if expect else None
    except (TypeError, ValueError):
        expect = None
    kws = [str(k) for k in (args.get("keywords") or []) if str(k).strip()]
    try:
        threshold = float(args.get("threshold") or 0.6)
    except (TypeError, ValueError):
        threshold = 0.6
    # 标题是唯一的内容硬门槛：模型没传就用发布时记下的，不能让门槛因漏传而失效
    pub = ctx.state.table("assists").get(hid) or {}
    title = str(args.get("title") or pub.get("title") or "").strip()
    doi = str(args.get("doi") or pub.get("doi") or "").strip()
    res = ctx.assist().verify(Path(real), expect, kws, title=title, doi=doi, threshold=threshold)
    checks = _rows(res["checks"])
    same = res["sha256"] == rec.get("sha256")
    checks.append({"name": "与下载时一致", "ok": same,
                   "detail": "sha256 未变" if same else "文件在下载后被改动"})
    ok = bool(res["ok"]) and same
    if ok:
        ctx.state.table("verified")[hid] = {
            "sha256": res["sha256"], "confidence": res["confidence"], "path": real,
            "file_name": rec.get("file_name", ""), "title": title, "at": _now()}
    return {"ok": ok, "confidence": res["confidence"], "checks": checks,
            "content_checks": _rows(res["content_checks"]), "detail": res["detail"],
            "info": res["info"], "sha256": res["sha256"], "words": res["words"]}


def t_assist_accept(ctx: Ctx, args: dict) -> dict:
    hid = _req_str(args, "id")
    file_id = _req_str(args, "file_id")
    sha = _req_str(args, "sha256").lower()
    rec = ctx.state.table("verified").get(hid)
    if not rec or rec.get("sha256") != sha:
        raise ToolError("not_verified", "这条求助没有对应 sha256 的通过校验记录，先跑 ablesci_assist_verify")
    if args.get("_dry_run"):
        return {"ok": True, "dry_run": True, "id": hid, "file_name": rec.get("file_name", ""),
                "title": rec.get("title", ""), "confidence": rec.get("confidence", "")}
    note = str(args.get("note") or "").strip() or DEFAULT_NOTE
    res = ctx.assist(ctx.online()).accept(hid, file_id, note)
    ctx.state.table("assists").setdefault(hid, {})["accepted_at"] = _now()
    msg = re.sub(r"<[^>]+>", "", str(res.get("msg") or "")).strip()
    return {"ok": True, "id": hid, "msg": msg or "采纳成功"}


TOOLS = {
    "status": t_status,
    "signin": t_signin,
    "assist_publish": t_assist_publish,
    "assist_status": t_assist_status,
    "assist_download": t_assist_download,
    "assist_verify": t_assist_verify,
    "assist_accept": t_assist_accept,
}


def run_tool(name: str, args: dict) -> dict:
    ctx = Ctx()
    try:
        fn = TOOLS.get(name)
        if fn is None:
            raise ToolError("bad_args", "未知工具：%s" % name)
        return fn(ctx, args)
    except ToolError as e:
        return dict({"ok": False, "error": e.code, "msg": e.msg}, **e.extra)
    except AssistError as e:
        return {"ok": False, "error": e.code, "msg": str(e)}
    except RuntimeError as e:          # AbleSci._req 把网络错误包成 RuntimeError
        return {"ok": False, "error": "network", "msg": str(e)}
    except Exception as e:             # noqa: BLE001 - 一律折成 JSON，绝不让岛拿到空输出
        return {"ok": False, "error": "error", "msg": "%s: %s" % (type(e).__name__, e)}
    finally:
        try:
            if ctx.session is not None:
                ctx.session.save()
            else:
                ctx.state.save()
        except OSError:
            pass


# ------------------------------------------------------------------ 终端登录 --


def cli_login(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(prog="ablesci_mcp.py login",
                                 description="登录科研通，并把账号密码存进钥匙串")
    ap.add_argument("--email", required=True)
    ap.add_argument("--password", required=True)
    a = ap.parse_args(argv)
    email = a.email.strip()
    state = State(state_path())
    # 一律从空 cookie 登录：旧会话还有效时，站点会把登录请求 302 回首页，看起来像登录失败。
    state.data["cookies"] = []
    sess = Session(state)
    sess.api.email, sess.api.password = email, a.password
    sess.api.verbose = True            # 失败时把站点给的原因打到终端
    try:
        ok = sess.api.login()
        logged = ok and sess.probe()["logged_in"]
    except (RuntimeError, ToolError) as e:
        print("登录失败：%s" % e, file=sys.stderr)
        return 1
    if not ok:
        print("登录失败，钥匙串没有改动。站点给的原因见上一行。", file=sys.stderr)
        return 1
    if not logged:
        print("站点回了登录成功，但首页仍显示未登录；钥匙串没有改动。", file=sys.stderr)
        return 1
    if not keychain_set(email, a.password):
        print("登录成功，但写入钥匙串失败；请确认登录钥匙串已解锁后重试。", file=sys.stderr)
        return 1
    state.data["email"] = email
    sess.save()
    info = sess.probe()
    print("已登录科研通（%s），账号已存进钥匙串。积分 %s，连续签到 %s 天。"
          % (email, info["points"], info["sign_days"]))
    return 0


def main(argv: list[str]) -> int:
    if not argv:
        print(__doc__, file=sys.stderr)
        return 2
    if argv[0] == "login":
        return cli_login(argv[1:])
    raw = "" if sys.stdin.isatty() else sys.stdin.read()
    try:
        args = json.loads(raw) if raw.strip() else {}
    except json.JSONDecodeError:
        args = None
    if not isinstance(args, dict):
        out = {"ok": False, "error": "bad_args", "msg": "stdin 不是 JSON 对象"}
    else:
        out = run_tool(argv[0], args)
    print(json.dumps(out, ensure_ascii=False))
    return 0 if "error" not in out else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
