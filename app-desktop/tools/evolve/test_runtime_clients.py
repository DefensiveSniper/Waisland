#!/usr/bin/env python3
"""evolve 运行时客户端的打包路径与远程请求头回归测试。"""
from __future__ import annotations

import os
import sqlite3
import stat
import tempfile
import unittest
from unittest import mock

import extract
import profile as profile_store
import refine
import sensor


class RuntimeClientTests(unittest.TestCase):
    """锁定打包 helper 解析与远程 embedding 请求契约。"""

    def test_find_app_server_prefers_executable_from_environment(self) -> None:
        """打包应用传入 WAI_APP_SERVER 时应直接使用该可执行文件。"""
        with tempfile.NamedTemporaryFile() as helper:
            os.chmod(helper.name, stat.S_IRUSR | stat.S_IWUSR | stat.S_IXUSR)
            with mock.patch.dict(os.environ, {"WAI_APP_SERVER": helper.name}):
                self.assertEqual(refine.find_app_server(), helper.name)

    def test_find_app_server_rejects_non_executable_environment_path(self) -> None:
        """WAI_APP_SERVER 指向普通文件时不能把它当成模型执行器。"""
        with tempfile.NamedTemporaryFile() as helper:
            os.chmod(helper.name, stat.S_IRUSR | stat.S_IWUSR)
            with mock.patch.dict(os.environ, {"WAI_APP_SERVER": helper.name}):
                self.assertNotEqual(refine.find_app_server(), helper.name)

    def test_profile_provider_uses_background_summary_environment(self) -> None:
        """画像固结必须完整采用后台摘要 Provider，而不是固定本地网关。"""
        values = {
            "WAI_SKYSIGHT_MODEL": "summary-model",
            "WAI_SKYSIGHT_BASE_URL": "https://summary.example/v1",
            "WAI_SKYSIGHT_WIRE_API": "anthropic",
            "WAI_SKYSIGHT_API_KEY": "secret",
        }
        with mock.patch.dict(os.environ, values, clear=True):
            overrides, provider, model = refine._provider_runtime(
                refine.PROFILE_PROVIDER_PREFIX, "evolve_profile")
        self.assertEqual(provider, "evolve_profile")
        self.assertEqual(model, "summary-model")
        self.assertIn('model_providers.evolve_profile.base_url="https://summary.example/v1"',
                      overrides)
        self.assertIn('model_providers.evolve_profile.wire_api="anthropic"', overrides)
        self.assertIn('model_providers.evolve_profile.env_key="WAI_SKYSIGHT_API_KEY"', overrides)

    def test_extract_overrides_use_distill_provider_not_summary(self) -> None:
        """记忆抽取必须走蒸馏模型，与后台摘要模型配置隔离。"""
        values = {
            "WAI_SKYSIGHT_MODEL": "light-summary",
            "WAI_SKYSIGHT_BASE_URL": "http://127.0.0.1:8000/v1",
            "WAI_SKYSIGHT_WIRE_API": "chat",
            "WAI_SKYSIGHT_API_KEY": "sky-secret",
            "WAI_SKYSIGHT_EFFORT": "low",
            "WAI_EVOLVE_REFINE_MODEL": "strong-distill",
            "WAI_EVOLVE_REFINE_BASE_URL": "https://distill.example/v1",
            "WAI_EVOLVE_REFINE_WIRE_API": "anthropic",
            "WAI_EVOLVE_REFINE_API_KEY": "distill-secret",
            "WAI_EVOLVE_REFINE_ANTHROPIC_BETA": "context-1m",
            "WAI_EVOLVE_REFINE_EFFORT": "high",
        }
        with mock.patch.dict(os.environ, values, clear=True):
            overrides, model, provider = extract._overrides()
        self.assertEqual(provider, "distill")
        self.assertEqual(model, "strong-distill")
        self.assertIn('model_provider="distill"', overrides)
        self.assertIn('memories.model_provider="distill"', overrides)
        self.assertIn('memories.extract_model="strong-distill"', overrides)
        self.assertIn('memories.reasoning_effort="high"', overrides)
        self.assertIn('model_providers.distill.base_url="https://distill.example/v1"', overrides)
        self.assertIn('model_providers.distill.wire_api="anthropic"', overrides)
        self.assertIn('model_providers.distill.env_key="WAI_EVOLVE_REFINE_API_KEY"', overrides)
        self.assertIn(
            'model_providers.distill.http_headers={ "anthropic-beta" = "context-1m" }',
            overrides,
        )
        joined = "\n".join(overrides)
        self.assertNotIn("WAI_SKYSIGHT", joined)
        self.assertNotIn("light-summary", joined)
        self.assertNotIn("127.0.0.1:8000", joined)

    def test_extract_overrides_ignore_summary_when_distill_unconfigured(self) -> None:
        """未设蒸馏 Provider 时，记忆抽取也不应回读后台摘要模型变量。"""
        values = {
            "WAI_SKYSIGHT_MODEL": "light-summary",
            "WAI_SKYSIGHT_BASE_URL": "http://127.0.0.1:8000/v1",
            "WAI_SKYSIGHT_WIRE_API": "chat",
            "WAI_SKYSIGHT_API_KEY": "sky-secret",
            "WAI_SKYSIGHT_EFFORT": "low",
            "WAI_EVOLVE_REFINE_EFFORT": "medium",
        }
        with mock.patch.dict(os.environ, values, clear=True):
            overrides, model, provider = extract._overrides()
        self.assertIsNone(provider)
        self.assertIsNone(model)
        self.assertIn('memories.reasoning_effort="medium"', overrides)
        self.assertNotIn("WAI_SKYSIGHT", "\n".join(overrides))

    def test_profile_failure_does_not_advance_watermark(self) -> None:
        """画像模型失败时必须保留输入水位，供下一轮完整重试。"""
        tiers = {"user_text": [{"id": "ep-1", "text": "用户原话"}],
                 "summary": [], "observation": []}
        state: dict = {}
        with mock.patch.object(profile_store, "_gather",
                               return_value=(tiers, ["ep-1"], [], [])), \
             mock.patch.object(profile_store.rf, "run_profile_turn", return_value=None), \
             mock.patch.object(profile_store, "load", return_value=[]), \
             mock.patch.object(profile_store, "write"):
            result = profile_store.distill(state, [], "/fake/wai-app-server")

        self.assertEqual(result["failed"], 1)
        self.assertEqual(result["consumed"], 0)
        self.assertEqual(state.get("profile_seen", []), [])

    def test_valid_empty_profile_result_advances_watermark(self) -> None:
        """合法空数组表示本批没有稳定事实，输入仍应被标记为已消费。"""
        tiers = {"user_text": [{"id": "ep-1", "text": "一次性任务"}],
                 "summary": [], "observation": []}
        state: dict = {}
        with mock.patch.object(profile_store, "_gather",
                               return_value=(tiers, ["ep-1"], [], [])), \
             mock.patch.object(profile_store.rf, "run_profile_turn", return_value="[]"), \
             mock.patch.object(profile_store, "load", return_value=[]), \
             mock.patch.object(profile_store, "write"):
            result = profile_store.distill(state, [], "/fake/wai-app-server")

        self.assertEqual(result["failed"], 0)
        self.assertEqual(result["consumed"], 1)
        self.assertEqual(state["profile_seen"], ["ep-1"])

    def test_sensor_connection_reads_but_rejects_writes(self) -> None:
        """memories 连接应能读取真实 SQLite，同时由 query_only 硬性拒绝写操作。"""
        with tempfile.NamedTemporaryFile() as database:
            con = sqlite3.connect(database.name)
            con.execute("CREATE TABLE stage1_outputs(thread_id TEXT, source_updated_at INT, raw_memory TEXT, "
                        "generated_at INT)")
            con.execute("INSERT INTO stage1_outputs VALUES ('thread-1', 1, 'memory', 1)")
            con.commit()
            con.close()
            with mock.patch.object(sensor, "MEMORIES_DB", database.name):
                self.assertEqual(len(sensor.load_new(set())), 1)
                readonly = sensor._connect_readonly()
                with self.assertRaises(sqlite3.OperationalError):
                    readonly.execute("DELETE FROM stage1_outputs")
                readonly.close()

    def test_gateway_uses_desktop_environment(self) -> None:
        import app_server_turn

        with mock.patch.dict(os.environ, {}, clear=True), mock.patch("builtins.open", side_effect=AssertionError):
            self.assertEqual(app_server_turn.gateway_base(), "")
            os.environ["WAI_SKYSIGHT_BASE_URL"] = " https://example.org/v1/ "
            self.assertEqual(app_server_turn.gateway_base(), "https://example.org/v1")
            app_server_turn.text_only_overrides()

    def test_text_only_overrides_strip_foreground_context(self) -> None:
        """纯文本后台模式必须关掉前台默认上下文与工具，并允许调用方覆盖 memories 开关。"""
        import app_server_turn as ast_mod

        overrides = ast_mod.text_only_overrides()
        for expected in (
            'island_lane="text_only"',
            "features.code_mode_only=false",
            "features.personality=false",
            "features.memories=false",
            "memories.use_memories=false",
            "include_permissions_instructions=false",
            "include_apps_instructions=false",
            "include_collaboration_mode_instructions=false",
            "include_environment_context=false",
            "skills.include_instructions=false",
            "project_doc_max_bytes=0",
        ):
            self.assertIn(expected, overrides)

    def test_run_turn_result_passes_base_instructions_and_cache_key(self) -> None:
        """system_prompt 应映射为 thread/start.baseInstructions，cache_key 应写入子进程环境。"""
        import app_server_turn as ast_mod

        captured_env: dict[str, str] = {}
        captured_requests: list[tuple[str, dict]] = []

        class FakeSession:
            def __init__(self, _process) -> None:
                self.messages: list[dict] = []

            def request(self, method, params, _deadline, _handler):
                captured_requests.append((method, params))
                if method == "thread/start":
                    return {"thread": {"id": "th-1"}}
                if method == "turn/start":
                    return {"turn": {"id": "tu-1"}}
                return {}

            def notify(self, _method, _params) -> None:
                return None

            def next_message(self, _deadline):
                return {"method": "turn/completed", "params": {"turn": {"status": "completed"}}}

            def respond_to_server_request(self, _message) -> None:
                return None

            def close(self) -> None:
                return None

            def diagnostic_text(self) -> str:
                return ""

        def fake_popen(_args, **kwargs):
            captured_env.update(kwargs["env"])
            return mock.MagicMock()

        with tempfile.NamedTemporaryFile() as helper:
            os.chmod(helper.name, stat.S_IRUSR | stat.S_IWUSR | stat.S_IXUSR)
            with mock.patch.dict(os.environ, {"WAI_PROMPT_CACHE_KEY": "stale-key"}), \
                 mock.patch.object(ast_mod.subprocess, "Popen", side_effect=fake_popen), \
                 mock.patch.object(ast_mod, "_JsonRpcSession", FakeSession), \
                 mock.patch.object(ast_mod, "locate_rollout", return_value=None), \
                 mock.patch.object(ast_mod, "prune_exec_sessions", return_value=0):
                result = ast_mod.run_turn_result(
                    "user payload",
                    helper.name,
                    text_only=True,
                    system_prompt="You are a role-specific worker.",
                    cache_key="bg-test-role",
                )
        self.assertIsNotNone(result)
        self.assertEqual(captured_env.get("WAI_PROMPT_CACHE_KEY"), "bg-test-role")
        thread_params = dict(captured_requests)["thread/start"]
        self.assertEqual(thread_params.get("baseInstructions"), "You are a role-specific worker.")
        turn_params = dict(captured_requests)["turn/start"]
        self.assertEqual(turn_params.get("environments"), [])

    def test_extract_wake_turn_uses_bare_mode_and_preserves_memories_override(self) -> None:
        """记忆 Phase 1 唤醒轮走纯文本极简 prompt，同时保留 features.memories=true 启动管道。"""
        captured: dict = {}

        def fake_turn(prompt, binary, **kwargs):
            captured["prompt"] = prompt
            captured["binary"] = binary
            captured["kwargs"] = kwargs
            return mock.MagicMock(succeeded=True)

        with mock.patch.object(extract, "pending_threads", return_value=["th-1"]), \
             mock.patch.object(extract, "find_app_server", return_value="/fake/wai-app-server"), \
             mock.patch.object(extract, "run_turn_result", side_effect=fake_turn), \
             mock.patch.object(extract, "_jobs_since", return_value=[]):
            extract._run_locked(lambda _msg: None)

        self.assertTrue(captured["kwargs"]["text_only"])
        self.assertEqual(captured["kwargs"]["system_prompt"], extract.WAKE_SYSTEM_PROMPT)
        self.assertEqual(captured["kwargs"]["cache_key"], extract.CACHE_KEY)
        self.assertIn("features.memories=true", captured["kwargs"]["config_overrides"])


if __name__ == "__main__":
    unittest.main()
