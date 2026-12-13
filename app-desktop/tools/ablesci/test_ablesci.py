#!/usr/bin/env python3
"""科研通 MCP 后端回归：会话守卫、下载记录、校验与采纳门槛、状态文件不留密码。网络与钥匙串一律假造。"""
from __future__ import annotations

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

TMP = tempfile.mkdtemp(prefix="wai-ablesci-test-")
os.environ["ABLESCI_STATE"] = os.path.join(TMP, "state.json")

import ablesci_assist as asst  # noqa: E402
import ablesci_mcp as m  # noqa: E402

LOGGED_IN = {"logged_in": True, "points": 100, "sign_days": 3}
LOGGED_OUT = {"logged_in": False, "points": None, "sign_days": None}


def write_state(data: dict) -> None:
    Path(os.environ["ABLESCI_STATE"]).write_text(json.dumps(data), encoding="utf-8")


def read_state() -> dict:
    return json.loads(Path(os.environ["ABLESCI_STATE"]).read_text(encoding="utf-8"))


class GuardTests(unittest.TestCase):
    def setUp(self) -> None:
        write_state({"email": "", "cookies": []})

    def test_need_credentials_carries_login_command(self) -> None:
        with mock.patch.object(m.Session, "probe", return_value=LOGGED_OUT), \
                mock.patch.object(m, "keychain_get", return_value=""):
            out = m.run_tool("status", {})
        self.assertEqual(out["error"], "need_credentials")
        self.assertIn(" login --email ", out["login_command"])
        self.assertIn("ablesci_mcp.py", out["login_command"])

    def test_relogin_uses_keychain_once(self) -> None:
        write_state({"email": "a@b.com", "cookies": []})
        probes = iter([LOGGED_OUT, LOGGED_IN])
        with mock.patch.object(m.Session, "probe", side_effect=lambda: next(probes)), \
                mock.patch.object(m, "keychain_get", return_value="pw") as kc, \
                mock.patch.object(m.AbleSci, "login", return_value=True) as login:
            out = m.run_tool("status", {})
        self.assertTrue(out["ok"])
        self.assertTrue(out["relogged"])
        kc.assert_called()
        login.assert_called_once()

    def test_rejected_password_is_login_failed(self) -> None:
        write_state({"email": "a@b.com", "cookies": []})
        with mock.patch.object(m.Session, "probe", return_value=LOGGED_OUT), \
                mock.patch.object(m, "keychain_get", return_value="wrong"), \
                mock.patch.object(m.AbleSci, "login", return_value=False):
            out = m.run_tool("signin", {})
        self.assertEqual(out["error"], "login_failed")
        self.assertIn("a@b.com", out["login_command"])

    def test_relogin_starts_from_empty_jar(self) -> None:
        # 旧 cookie 仍有效时站点会把登录 302 回首页，看起来像失败；重登前必须清空
        write_state({"email": "a@b.com", "cookies": [
            {"name": "_identity-frontend", "value": "v", "domain": ".ablesci.com",
             "path": "/", "expires": 4102444800, "secure": True}]})
        jar_sizes = []

        def fake_login(api):
            jar_sizes.append(len(list(api.store.jar)))
            return True

        probes = iter([LOGGED_OUT, LOGGED_IN])
        with mock.patch.object(m.Session, "probe", side_effect=lambda: next(probes)), \
                mock.patch.object(m, "keychain_get", return_value="pw"), \
                mock.patch.object(m.AbleSci, "login", fake_login):
            m.run_tool("status", {})
        self.assertEqual(jar_sizes, [0])

    def test_cli_login_ignores_live_cookies_and_saves_keychain(self) -> None:
        write_state({"email": "", "cookies": [
            {"name": "_identity-frontend", "value": "v", "domain": ".ablesci.com",
             "path": "/", "expires": 4102444800, "secure": True}]})
        jar_sizes = []

        def fake_login(api):
            jar_sizes.append(len(list(api.store.jar)))
            return True

        with mock.patch.object(m.AbleSci, "login", fake_login), \
                mock.patch.object(m.Session, "probe", return_value=LOGGED_IN), \
                mock.patch.object(m, "keychain_set", return_value=True) as kc, \
                mock.patch("sys.stdout"):
            rc = m.cli_login(["--email", "a@b.com", "--password", "pw"])
        self.assertEqual(rc, 0)
        self.assertEqual(jar_sizes, [0])
        kc.assert_called_once_with("a@b.com", "pw")
        st = read_state()
        self.assertEqual(st["email"], "a@b.com")
        self.assertNotIn("password", st)

    def test_cli_login_failure_leaves_keychain_alone(self) -> None:
        write_state({"email": "", "cookies": []})
        with mock.patch.object(m.AbleSci, "login", return_value=False), \
                mock.patch.object(m, "keychain_set") as kc, \
                mock.patch("sys.stderr"):
            rc = m.cli_login(["--email", "a@b.com", "--password", "pw"])
        self.assertEqual(rc, 1)
        kc.assert_not_called()

    def test_state_never_keeps_password(self) -> None:
        write_state({"email": "a@b.com", "password": "leak", "cookies": []})
        with mock.patch.object(m.Session, "probe", return_value=LOGGED_IN), \
                mock.patch.object(m, "keychain_get", return_value="pw"):
            m.run_tool("status", {})
        self.assertNotIn("password", read_state())


class GateTests(unittest.TestCase):
    def setUp(self) -> None:
        self.pdf = Path(TMP) / "paper.pdf"
        self.pdf.write_bytes(b"not a pdf")
        write_state({"email": "a@b.com", "cookies": [],
                     "downloads": {os.path.realpath(self.pdf): {"id": "H1", "sha256": "x"}}})

    def test_verify_rejects_unknown_file(self) -> None:
        out = m.run_tool("assist_verify", {"id": "H1", "path": "/etc/hosts"})
        self.assertEqual(out["error"], "not_downloaded")

    def test_verify_rejects_file_of_other_assist(self) -> None:
        out = m.run_tool("assist_verify", {"id": "OTHER", "path": str(self.pdf)})
        self.assertEqual(out["error"], "not_downloaded")

    def test_failed_verify_records_nothing(self) -> None:
        out = m.run_tool("assist_verify", {"id": "H1", "path": str(self.pdf), "title": "T"})
        self.assertFalse(out["ok"])
        self.assertNotIn("error", out)               # 校验没过是正常结果，不是工具故障
        self.assertTrue(all(isinstance(c, dict) for c in out["checks"]))
        self.assertEqual(read_state().get("verified", {}), {})

    def test_verify_falls_back_to_published_title(self) -> None:
        st = read_state()
        st["assists"] = {"H1": {"title": "Deep Residual Learning", "doi": "10.1109/CVPR.2016.90"}}
        write_state(st)
        out = m.run_tool("assist_verify", {"id": "H1", "path": str(self.pdf)})
        names = [c["name"] for c in out["content_checks"]]
        self.assertTrue(any(n.startswith("标题匹配") for n in names), names)
        self.assertTrue(any(n.startswith("DOI") for n in names), names)

    def test_accept_requires_matching_verification(self) -> None:
        out = m.run_tool("assist_accept", {"id": "H1", "file_id": "F", "sha256": "abc"})
        self.assertEqual(out["error"], "not_verified")

    def test_accept_dry_run_needs_no_network(self) -> None:
        st = read_state()
        st["verified"] = {"H1": {"sha256": "abc", "confidence": "high", "file_name": "p.pdf"}}
        write_state(st)
        with mock.patch.object(m.Session, "probe", side_effect=AssertionError("不该联网")):
            out = m.run_tool("assist_accept", {"id": "H1", "file_id": "F", "sha256": "ABC",
                                               "_dry_run": True})
        self.assertTrue(out["ok"])
        self.assertEqual(out["confidence"], "high")


class HelperTests(unittest.TestCase):
    def test_unique_path_never_overwrites(self) -> None:
        p = Path(TMP) / "dup.pdf"
        p.write_bytes(b"1")
        q = asst._unique_path(p)
        self.assertEqual(q.name, "dup (2).pdf")
        q.write_bytes(b"2")
        self.assertEqual(asst._unique_path(p).name, "dup (3).pdf")

    def test_publish_point_is_fixed(self) -> None:
        seen = {}

        def fake_publish(self, title, doi, point=10, *a, **k):
            seen["point"] = point
            return {"id": "H9", "url": "u", "point": point, "close_at": "", "precheck": "ok"}

        write_state({"email": "a@b.com", "cookies": []})
        with mock.patch.object(m.Session, "probe", return_value=LOGGED_IN), \
                mock.patch.object(asst.Assist, "publish", fake_publish):
            out = m.run_tool("assist_publish", {"title": "T", "point": 999})
        self.assertEqual(seen["point"], 10)
        self.assertEqual(out["id"], "H9")
        self.assertIn("H9", read_state()["assists"])

    def test_unknown_tool_and_bad_args(self) -> None:
        self.assertEqual(m.run_tool("nope", {})["error"], "bad_args")
        self.assertEqual(m.run_tool("assist_status", {})["error"], "bad_args")


if __name__ == "__main__":
    unittest.main()
