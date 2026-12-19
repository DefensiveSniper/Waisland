#!/usr/bin/env python3
"""内核契约测试：turn/start 的权限档覆盖必须就地改档、且不新开线程。

岛切权限档不再重置线程（AppServerBridge.setPermissionMode），改为在下一轮
turn/start 上带 approvalPolicy + permissions。这条契约一旦被内核改掉，切档
要么失效、要么退回丢上下文，所以钉在真二进制上跑。
"""
from __future__ import annotations

import glob
import json
import os
import subprocess
import tempfile
import threading
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
BINARY = os.path.join(REPO, "wai", "target", "release", "wai-app-server")

# 内核内建权限档（wai/protocol/src/models.rs），与岛的 Ask/自动/完全控制一一对应。
PROFILES = {"ask": ":read-only", "auto": ":workspace", "bypass": ":danger-full-access"}
# 与 AppServerBridge.policy(for:) 同源：auto 走 on-request（沙箱挡住时才问），
# 不是 never（never 会让越界写 / request_permissions 静默失败）。
POLICIES = {"ask": "untrusted", "auto": "on-request", "bypass": "never"}


class AppServer:
    """裸 stdio JSON-RPC 客户端，只够跑本测试；WAI_HOME 隔离，不碰用户真实会话。"""

    def __init__(self, home: str) -> None:
        self.home = home
        self._responses: dict[int, dict] = {}
        self._notes: list[dict] = []
        self._lock = threading.Lock()
        self._next_id = 0
        self._stderr = open(os.path.join(home, "stderr.log"), "w")
        self.proc = subprocess.Popen(
            [BINARY],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self._stderr,
            env=dict(os.environ, WAI_HOME=home),
            text=True,
            bufsize=1,
        )
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self) -> None:
        for line in self.proc.stdout:
            try:
                message = json.loads(line)
            except ValueError:
                continue
            with self._lock:
                if "id" in message and "method" not in message:
                    self._responses[message["id"]] = message
                else:
                    self._notes.append(message)

    def request(self, method: str, params: dict, timeout: float = 60.0) -> dict:
        with self._lock:
            self._next_id += 1
            request_id = self._next_id
        self._write({"method": method, "id": request_id, "params": params})
        deadline = time.time() + timeout
        while time.time() < deadline:
            with self._lock:
                if request_id in self._responses:
                    return self._responses.pop(request_id)
            time.sleep(0.05)
        raise TimeoutError(method)

    def notify(self, method: str, params: dict) -> None:
        self._write({"method": method, "params": params})

    def _write(self, payload: dict) -> None:
        self.proc.stdin.write(json.dumps(payload) + "\n")
        self.proc.stdin.flush()

    def mark(self) -> int:
        with self._lock:
            return len(self._notes)

    def settings_since(self, mark: int) -> list[dict]:
        with self._lock:
            return [
                note["params"]["threadSettings"]
                for note in self._notes[mark:]
                if note.get("method") == "thread/settings/updated"
            ]

    def close(self) -> None:
        self.proc.terminate()
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
        for handle in (self.proc.stdin, self.proc.stdout, self._stderr):
            if handle:
                handle.close()


@unittest.skipUnless(os.path.exists(BINARY), "release wai-app-server 未构建")
class TurnPermissionOverrideTests(unittest.TestCase):
    def setUp(self) -> None:
        home = tempfile.TemporaryDirectory(prefix="wai-turn-policy-")
        self.addCleanup(home.cleanup)
        self.home = home.name
        self.server = AppServer(self.home)
        self.addCleanup(self.server.close)
        self.server.request(
            "initialize",
            {
                "clientInfo": {"name": "wai-island", "version": "0.1"},
                "capabilities": {"experimentalApi": True},
            },
        )
        self.server.notify("initialized", {})
        started = self.server.request(
            "thread/start",
            {
                "model": "gpt-5.6-sol",
                "cwd": self.home,
                "approvalPolicy": "never",
                "sandbox": "workspace-write",
            },
        )
        self.thread_id = started["result"]["thread"]["id"]

    def turn(self, text: str, posture: str | None = None) -> list[dict]:
        """跑一轮；posture 非空则带岛的档位覆盖。返回本轮的 settings/updated。"""
        mark = self.server.mark()
        params = {"threadId": self.thread_id, "input": [{"type": "text", "text": text}]}
        if posture is not None:
            params["approvalPolicy"] = POLICIES[posture]
            params["permissions"] = PROFILES[posture]
        response = self.server.request("turn/start", params, timeout=30)
        self.assertIn("result", response, f"turn/start 被拒: {response.get('error')}")
        time.sleep(2.5)  # settings/updated 是通知，落后于 RPC 响应
        return self.server.settings_since(mark)

    def test_override_switches_profile_in_place(self) -> None:
        self.assertEqual(self.turn("auto-1"), [], "无覆盖的轮次不该改档")

        for posture in ("bypass", "ask", "auto"):
            with self.subTest(posture=posture):
                updates = self.turn(f"switch-{posture}", posture=posture)
                self.assertEqual(len(updates), 1, "换档该恰好下发一次 settings/updated")
                self.assertEqual(updates[0]["activePermissionProfile"]["id"], PROFILES[posture])
                self.assertEqual(updates[0]["approvalPolicy"], POLICIES[posture])
            # 覆盖对"本轮及后续"生效，不带覆盖的下一轮不该再动。
            self.assertEqual(self.turn(f"keep-{posture}"), [], "沿用的轮次不该重复下发")

    def test_switching_never_forks_the_thread(self) -> None:
        """换档全程只有一条 rollout —— 上下文不会被切档丢掉。"""
        self.turn("auto-1")
        self.turn("to-bypass", posture="bypass")
        self.turn("back-to-auto", posture="auto")
        rollouts = glob.glob(os.path.join(self.home, "sessions", "**", "*.jsonl"), recursive=True)
        self.assertEqual(len(rollouts), 1, f"换档新开了线程: {rollouts}")
        self.assertIn(self.thread_id, os.path.basename(rollouts[0]))


if __name__ == "__main__":
    unittest.main()
