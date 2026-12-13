#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
ablesci-signin - 科研通(AbleSci) 非交互式自动签到

签到接口（已实测）
    GET  https://www.ablesci.com/user/sign
    -> {"code":0,"msg":"签到成功...","data":{"points":..,"sign_days":..}}
    -> {"code":1,"msg":"签到失败，您今天已于 [13:37:48] 签到。"}         (今日已签)
    -> {"code":1,"msg":"<div class=\"need-login-tips\">...登录..."}     (会话失效)

登录
    GET  /site/login   -> meta[name=csrf-token]
    POST /site/login   (_csrf, email, password, remember=1)
    Set-Cookie:
      _identity-frontend  30 天  <- remember=1 的持久身份票据（用于复活会话）
      advanced-frontend    1 小时 PHP 会话
      _csrf               会话期 CSRF

凭证持久性与复活
    _identity-frontend 有效期 30 天，站点用它自动重建 PHP 会话；
    会话守卫与钥匙串取密码见 ablesci_mcp.py。

本文件是 ~/Project/ablesci/ablesci_signin.py 的库部分（登录、签到、cookie 序列化），
命令行入口与「密码写进状态文件」的逻辑已去掉：岛内只经 ablesci_mcp.py 调用。
"""

from __future__ import annotations

import dataclasses
import http.cookiejar
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

BASE = "https://www.ablesci.com"
LOGIN_URL = BASE + "/site/login"
SIGN_URL = BASE + "/user/sign"
HOME_URL = BASE + "/"
CONFIRM_URL = BASE + "/site/confirm-login"

UA = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
)


@dataclasses.dataclass
class Result:
    ok: bool
    status: str  # success | already | relogin | need_password | error
    msg: str = ""
    points: int | None = None
    sign_days: int | None = None

    def to_json(self) -> dict[str, Any]:
        return {
            "ok": self.ok,
            "status": self.status,
            "msg": self.msg,
            "points": self.points,
            "sign_days": self.sign_days,
        }


class CookieStore:
    """可序列化的 cookie jar（只保留站内域名，丢弃已过期票据）。"""

    def __init__(self, jar: http.cookiejar.CookieJar | None = None) -> None:
        self.jar = jar or http.cookiejar.CookieJar()

    def dump(self) -> list[dict[str, Any]]:
        return [
            {
                "name": c.name,
                "value": c.value,
                "domain": c.domain,
                "path": c.path,
                "expires": c.expires,
                "secure": c.secure,
            }
            for c in self.jar
        ]

    @classmethod
    def load(cls, rows: list[dict[str, Any]]) -> "CookieStore":
        jar = http.cookiejar.CookieJar()
        now = time.time()
        for r in rows:
            domain = r.get("domain") or ".ablesci.com"
            if "ablesci.com" not in domain:
                continue
            expires = r.get("expires")
            if not expires or expires == -1 or expires < now:
                continue
            jar.set_cookie(
                http.cookiejar.Cookie(
                    version=0,
                    name=r["name"],
                    value=r["value"],
                    port=None,
                    port_specified=False,
                    domain=domain,
                    domain_specified=domain.startswith("."),
                    domain_initial_dot=domain.startswith("."),
                    path=r.get("path", "/"),
                    path_specified=True,
                    secure=bool(r.get("secure")),
                    expires=int(expires),
                    discard=False,
                    comment=None,
                    comment_url=None,
                    rest={},
                )
            )
        return cls(jar)

    def has_identity(self) -> bool:
        return any(c.name == "_identity-frontend" for c in self.jar)

    def summary(self) -> list[str]:
        out = []
        for c in self.jar:
            if "ablesci" in c.domain:
                tag = " (30d)" if c.name == "_identity-frontend" else ""
                out.append(c.name + tag)
        return out


class AbleSci:
    def __init__(self, email: str = "", password: str = "",
                 store: CookieStore | None = None, timeout: float = 25.0,
                 verbose: bool = True) -> None:
        self.email = (email or "").strip()
        self.password = password or ""
        self.store = store or CookieStore()
        self.timeout = timeout
        self.verbose = verbose
        self.opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(self.store.jar)
        )

    def _req(self, url: str, data: dict[str, str] | None = None,
             headers: dict[str, str] | None = None, xhr: bool = False) -> tuple[int, str]:
        hdrs = {
            "User-Agent": UA,
            "Accept": "application/json, text/javascript, */*; q=0.01",
            "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
            "Origin": BASE,
            "Referer": HOME_URL,
        }
        if xhr:
            hdrs["X-Requested-With"] = "XMLHttpRequest"
        if headers:
            hdrs.update(headers)

        body = None
        if data is not None:
            body = urllib.parse.urlencode(data).encode()
            hdrs.setdefault("Content-Type",
                            "application/x-www-form-urlencoded; charset=UTF-8")

        req = urllib.request.Request(url, data=body, headers=hdrs,
                                     method="POST" if body is not None else "GET")
        try:
            with self.opener.open(req, timeout=self.timeout) as resp:
                raw = resp.read()
                charset = resp.headers.get_content_charset() or "utf-8"
                return resp.status, raw.decode(charset, errors="replace")
        except urllib.error.HTTPError as e:
            raw = e.read() if hasattr(e, "read") else b""
            return e.code, raw.decode("utf-8", errors="replace")
        except urllib.error.URLError as e:
            raise RuntimeError("网络错误: %s" % (e.reason,)) from e

    def _log(self, msg: str) -> None:
        if self.verbose:
            print(msg, file=sys.stderr)

    def fetch_csrf(self) -> str:
        _, html = self._req(LOGIN_URL)
        m = re.search(r'<meta\s+name="csrf-token"\s+content="([^"]+)"', html)
        if m:
            return m.group(1)
        m = re.search(r'name="_csrf"\s+value="([^"]+)"', html)
        return m.group(1) if m else ""

    def login(self) -> bool:
        if not self.email or not self.password:
            self._log("缺少邮箱或密码，无法登录")
            return False
        token = self.fetch_csrf()
        if not token:
            self._log("未能取得 CSRF token（页面结构可能变更）")
            return False
        payload = {
            "_csrf": token,
            "email": self.email,
            "password": self.password,
            "remember": "1",  # 关键：30 天自动登录 -> 下发 _identity-frontend
        }
        status, text = self._req(
            LOGIN_URL, payload,
            headers={"Referer": LOGIN_URL},
            xhr=True,
        )
        ok = False
        try:
            data = json.loads(text)
            if data.get("code") == 0:
                ok = True
                self._log("登录成功: %s" % (data.get("msg", ""),))
                self._maybe_confirm(data.get("data") or {})
            else:
                self._log("登录失败: %s" % (data.get("msg", text[:120]),))
        except json.JSONDecodeError:
            ok = '"code":0' in text or "need-login" not in text and "退出" in text
            self._log("登录响应非 JSON，" + ("按内容判定成功" if ok else "判定失败"))
        if ok:
            self._log("cookie: " + ", ".join(self.store.summary()))
        return ok

    def _maybe_confirm(self, data: dict[str, Any]) -> None:
        """2026 改版新增的二次确认；签到不依赖它，失败可忽略。"""
        token = data.get("confirm_token")
        if not token:
            return
        try:
            self._req(
                CONFIRM_URL,
                {"confirm_token": token, "_csrf": data.get("confirm_csrf", "")},
                headers={"Referer": LOGIN_URL},
                xhr=True,
            )
        except Exception:
            self._log("确认登录步骤被忽略（不影响签到）")

    def sign(self) -> Result:
        status, text = self._req(SIGN_URL, xhr=True)
        if status != 200:
            return Result(False, "error", "签到请求 HTTP %s" % status)
        try:
            data = json.loads(text)
        except json.JSONDecodeError:
            return Result(False, "error", "签到响应非 JSON: %s" % text[:150])
        msg = str(data.get("msg", ""))
        plain = re.sub(r"<[^>]+>", "", msg)
        if "need-login" in msg or "需要登录" in plain or "登录才可以" in plain:
            return Result(False, "relogin", plain.strip() or "会话失效")
        payload = data.get("data") or {}
        points = _int(payload.get("points"))
        days = _int(payload.get("sign_days"))
        if data.get("code") == 0:
            return Result(True, "success", msg, points, days)
        if "签到" in msg and ("已" in msg or "今天" in msg):
            return Result(True, "already", msg, points, days)
        return Result(False, "error", plain.strip() or "签到失败")

    def profile(self) -> dict[str, Any]:
        try:
            status, html = self._req(HOME_URL)
        except Exception:
            return {}
        info: dict[str, Any] = {"logged_in": False}
        m = re.search(r'id="user-point-now">\s*(-?\d+)', html)
        if m:
            info["points"] = int(m.group(1))
        m = re.search(r'id="sign-count">\s*(\d+)', html)
        if m:
            info["sign_days"] = int(m.group(1))
            info["logged_in"] = True
        return info


def _int(v: Any) -> "int | None":
    try:
        return int(v)
    except (TypeError, ValueError):
        return None
