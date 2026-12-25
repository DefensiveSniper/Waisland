#!/usr/bin/env python3
"""Protocol regression tests for the one-turn app-server client."""
from __future__ import annotations

import json
import os
import stat
import sys
import tempfile
import textwrap
import time
import unittest
from unittest import mock

# 开发期测试住根 tools/tests/(不随包);被测模块在 app-desktop/tools/runtime 随包。
HERE = os.path.dirname(os.path.abspath(__file__))
_RUNTIME_DIR = os.path.abspath(os.path.join(HERE, "..", "..", "app-desktop", "tools", "runtime"))
if _RUNTIME_DIR not in sys.path:
    sys.path.insert(0, _RUNTIME_DIR)

import app_server_turn  # noqa: E402
from app_server_turn import run_turn, run_turn_result  # noqa: E402


def make_helper(tail: str) -> tuple[tempfile.TemporaryDirectory, str]:
    """创建一个只实现本测试所需协议的临时 app-server。"""

    source = """\
#!/usr/bin/env python3
import json
import sys

for line in sys.stdin:
    message = json.loads(line)
    method = message.get("method")
    if method == "initialize":
        print(json.dumps({"id": message["id"], "result": {}}), flush=True)
    elif method == "initialized":
        continue
    elif method == "thread/start":
        print(json.dumps({"id": message["id"], "result": {"thread": {"id": "thread-1"}}}), flush=True)
    elif method == "turn/start":
        print(json.dumps({"id": message["id"], "result": {"turn": {"id": "turn-1"}}}), flush=True)
TAIL
""".replace("TAIL", textwrap.indent(tail, "        "))
    directory = tempfile.TemporaryDirectory()
    helper = os.path.join(directory.name, "wai-app-server")
    with open(helper, "w", encoding="utf-8") as output:
        output.write(textwrap.dedent(source))
    os.chmod(helper, stat.S_IRUSR | stat.S_IWUSR | stat.S_IXUSR)
    return directory, helper


class AppServerTurnTests(unittest.TestCase):
    """Verify the headless client handshake and terminal event collection."""

    def setUp(self) -> None:
        # run_turn_result 会清理/搬移真实 ~/.wai/sessions;测试必须指到临时目录,不碰用户数据。
        sessions = tempfile.TemporaryDirectory()
        self.addCleanup(sessions.cleanup)
        self.sessions_dir = sessions.name
        patcher = mock.patch.object(app_server_turn, "SESSIONS_DIR", sessions.name)
        self.addCleanup(patcher.stop)
        patcher.start()

    def test_run_turn_collects_completed_agent_message(self) -> None:
        """A normal initialize/thread/turn exchange should return final text and ids."""

        directory, helper = make_helper(
            'print(json.dumps({"method": "item/completed", "params": {"item": '
            '{"type": "agentMessage", "text": "done"}}}), flush=True)\n'
            'print(json.dumps({"method": "turn/completed", "params": {"turn": '
            '{"id": "turn-1", "status": "completed"}}}), flush=True)'
        )
        try:
            result = run_turn_result("hello", helper, timeout=5)
        finally:
            directory.cleanup()

        self.assertIsNotNone(result)
        assert result is not None
        self.assertEqual(result.text, "done")
        self.assertEqual(result.thread_id, "thread-1")
        self.assertEqual(result.turn_id, "turn-1")

    def test_failed_turn_keeps_completed_agent_message(self) -> None:
        """终态失败不能丢弃此前已经完成的 agentMessage。"""

        directory, helper = make_helper(
            'print(json.dumps({"method": "item/completed", "params": {"item": '
            '{"type": "agentMessage", "text": "usable"}}}), flush=True)\n'
            'print(json.dumps({"method": "turn/failed", "params": {"turn": '
            '{"id": "turn-1", "error": {"message": "late failure"}}}}), flush=True)'
        )
        try:
            result = run_turn_result("hello", helper, timeout=5)
        finally:
            directory.cleanup()

        self.assertIsNotNone(result)
        assert result is not None
        self.assertEqual(result.text, "usable")
        self.assertEqual(result.status, "failed")
        self.assertFalse(result.succeeded)

    def test_run_turn_returns_completed_text_from_failed_turn(self) -> None:
        """六个后台调用方使用的文本入口必须保留失败 Turn 中的完整回答。"""

        directory, helper = make_helper(
            'print(json.dumps({"method": "item/completed", "params": {"item": '
            '{"type": "agentMessage", "text": "usable"}}}), flush=True)\n'
            'print(json.dumps({"method": "turn/failed", "params": {"turn": '
            '{"id": "turn-1", "error": {"message": "late failure"}}}}), flush=True)'
        )
        diagnostics: list[str] = []
        try:
            text = run_turn("hello", helper, timeout=5, diagnostic_sink=diagnostics.append)
        finally:
            directory.cleanup()

        self.assertEqual(text, "usable")
        self.assertTrue(diagnostics)
        self.assertIn("late failure", diagnostics[0])

    def test_stderr_is_exposed_on_failed_turn(self) -> None:
        """后台进程 stderr 必须进入诊断，不能因 stdout 协议成功解析而丢失。"""

        directory, helper = make_helper(
            'print("server detail", file=sys.stderr, flush=True)\n'
            'print(json.dumps({"method": "turn/failed", "params": {"turn": '
            '{"id": "turn-1", "error": {"message": "failed"}}}}), flush=True)'
        )
        try:
            result = run_turn_result("hello", helper, timeout=5)
        finally:
            directory.cleanup()

        self.assertIsNotNone(result)
        assert result is not None
        self.assertIn("server detail", result.stderr)

    def test_non_json_stdout_is_skipped_and_retained_for_diagnostics(self) -> None:
        """非协议 stdout 应跳过，不得让后续合法完成事件整轮失败。"""

        directory, helper = make_helper(
            'print("diagnostic banner", flush=True)\n'
            'print(json.dumps({"method": "item/completed", "params": {"item": '
            '{"type": "agentMessage", "text": "done"}}}), flush=True)\n'
            'print(json.dumps({"method": "turn/completed", "params": {"turn": '
            '{"id": "turn-1", "status": "completed"}}}), flush=True)'
        )
        try:
            result = run_turn_result("hello", helper, timeout=5)
        finally:
            directory.cleanup()

        self.assertIsNotNone(result)
        assert result is not None
        self.assertEqual(result.text, "done")
        self.assertIn("diagnostic banner", result.stderr)

    def test_spawn_error_is_returned_instead_of_raised(self) -> None:
        """exec format 等 spawn 异常必须收敛为失败结果。"""

        with tempfile.TemporaryDirectory() as directory:
            helper = os.path.join(directory, "wai-app-server")
            with open(helper, "w", encoding="utf-8") as output:
                output.write("not an executable format")
            os.chmod(helper, stat.S_IRUSR | stat.S_IWUSR | stat.S_IXUSR)
            result = run_turn_result("hello", helper, timeout=1)

        self.assertIsNotNone(result)
        assert result is not None
        self.assertEqual(result.status, "error")
        self.assertTrue(result.error)

    def test_close_timeout_is_diagnostic_not_exception(self) -> None:
        """多次 wait 超时也不能穿透后台工具的 None/结果降级边界。"""

        class FakeProcess:
            stdin = None
            stdout = None
            stderr = None

            def poll(self):
                return None

            def wait(self, timeout=None):
                raise app_server_turn.subprocess.TimeoutExpired("fake", timeout)

            def terminate(self):
                return None

            def kill(self):
                return None

        session = object.__new__(app_server_turn._JsonRpcSession)
        session.process = FakeProcess()
        error = session.close()
        self.assertIsNotNone(error)
        self.assertIn("timed out", error.lower())

    def test_invalid_bytes_on_stdout_do_not_kill_the_turn(self) -> None:
        """坏字节只能退化为被跳过的非 JSON 行,不能让整轮空等到超时。"""

        directory, helper = make_helper(
            'sys.stdout.buffer.write(b"\\xff\\xfe not-json\\n")\n'
            'sys.stdout.buffer.flush()\n'
            'print(json.dumps({"method": "item/completed", "params": {"item": '
            '{"type": "agentMessage", "text": "done"}}}), flush=True)\n'
            'print(json.dumps({"method": "turn/completed", "params": {"turn": '
            '{"id": "turn-1", "status": "completed"}}}), flush=True)'
        )
        try:
            result = run_turn_result("hello", helper, timeout=5)
        finally:
            directory.cleanup()

        self.assertIsNotNone(result)
        assert result is not None
        self.assertEqual(result.text, "done")
        self.assertEqual(result.status, "completed")

    def test_reader_enqueues_sentinel_even_when_stream_raises(self) -> None:
        """读线程异常死亡也必须放入 None 哨兵,让消费端快速失败而非等满 deadline。"""

        class ExplodingStdout:
            def __iter__(self):
                return self

            def __next__(self):
                raise UnicodeDecodeError("utf-8", b"\xff", 0, 1, "invalid start byte")

        class FakeProcess:
            stdout = ExplodingStdout()

        session = object.__new__(app_server_turn._JsonRpcSession)
        session.process = FakeProcess()
        session._stdout_queue = app_server_turn.queue.Queue()
        session._read_stdout()
        self.assertIsNone(session._stdout_queue.get_nowait())

    def test_rollout_is_relocated_to_module_dir(self) -> None:
        """传 rollout_dir 时,本轮落档应搬出 ~/.wai/sessions 进入模块目录。"""

        day_dir = os.path.join(self.sessions_dir, "2026", "07", "14")
        os.makedirs(day_dir)
        original = os.path.join(day_dir, "rollout-2026-07-14T00-00-00-thread-1.jsonl")
        os.mkdir(os.path.splitext(original)[0] + ".computer")
        with open(original, "w", encoding="utf-8") as output:
            output.write(json.dumps({"payload": {"source": "exec"}}) + "\n")

        directory, helper = make_helper(
            'print(json.dumps({"method": "turn/completed", "params": {"turn": '
            '{"id": "turn-1", "status": "completed"}}}), flush=True)'
        )
        with tempfile.TemporaryDirectory() as module_dir:
            target_dir = os.path.join(module_dir, "sessions")
            try:
                result = run_turn_result("hello", helper, timeout=5, rollout_dir=target_dir)
            finally:
                directory.cleanup()

            self.assertIsNotNone(result)
            assert result is not None
            moved = os.path.join(target_dir, os.path.basename(original))
            self.assertFalse(os.path.exists(original))
            self.assertEqual(result.rollout_path, moved)
            self.assertTrue(os.path.exists(moved))
            self.assertTrue(os.path.isdir(os.path.splitext(moved)[0] + ".computer"))
            self.assertFalse(os.path.exists(os.path.splitext(original)[0] + ".computer"))

    def test_prune_only_removes_stale_exec_sessions(self) -> None:
        """保留期清理只删超期的 source=exec 落档;前台会话与新鲜文件不动。"""

        def write(base: str, name: str, source: str) -> str:
            path = os.path.join(base, name)
            with open(path, "w", encoding="utf-8") as output:
                output.write(json.dumps({"payload": {"source": source}}) + "\n")
            return path

        with tempfile.TemporaryDirectory() as base:
            stale = time.time() - 8 * 86400
            stale_exec = write(base, "stale-exec.jsonl", "exec")
            os.utime(stale_exec, (stale, stale))
            stale_island = write(base, "stale-island.jsonl", "vscode")
            os.utime(stale_island, (stale, stale))
            fresh_exec = write(base, "fresh-exec.jsonl", "exec")

            for path in [stale_exec, stale_island, fresh_exec]:
                os.mkdir(os.path.splitext(path)[0] + ".computer")
            removed = app_server_turn.prune_exec_sessions(base_dir=base, retention_days=7)

            self.assertEqual(removed, 1)
            self.assertFalse(os.path.exists(os.path.splitext(stale_exec)[0] + ".computer"))
            self.assertTrue(os.path.isdir(os.path.splitext(stale_island)[0] + ".computer"))
            self.assertTrue(os.path.isdir(os.path.splitext(fresh_exec)[0] + ".computer"))
            self.assertFalse(os.path.exists(stale_exec))
            self.assertTrue(os.path.exists(stale_island))
            self.assertTrue(os.path.exists(fresh_exec))


if __name__ == "__main__":
    unittest.main()
