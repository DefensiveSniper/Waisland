#!/usr/bin/env python3
"""轮级 rollout 拆分、增量捕获、实体频次与 rebuild 迁移保真回归测试。"""
from __future__ import annotations

import json
import os
import sys
import tempfile
import unittest
from unittest import mock

# 开发树布局:eval 在仓根 tools/eval(bundle 内才是 ../eval),pipeline 的 import score 靠它
_EVAL_DEV = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                         "..", "..", "..", "tools", "eval"))
if os.path.isdir(_EVAL_DEV):
    sys.path.insert(0, _EVAL_DEV)

import entities
import episode
import pipeline
import rebuild
import turns
import code_mode  # noqa: E402  (episode 已把 ../eval 放进 sys.path)
import score  # noqa: E402


def _event(timestamp: str, kind: str, payload: dict) -> str:
    """构造一行最小 rollout JSON 事件。"""
    return json.dumps({"timestamp": timestamp, "type": kind, "payload": payload}) + "\n"


def _task(turn_id: str, prompt: str, command: str, second: int) -> str:
    """构造一个完成且包含一次成功 shell 调用的任务轮次。"""
    call_id = f"call-{turn_id}"
    return "".join([
        _event(f"2026-07-12T00:00:{second:02d}Z", "event_msg",
               {"type": "task_started", "turn_id": turn_id}),
        _event(f"2026-07-12T00:00:{second + 1:02d}Z", "response_item",
               {"type": "message", "role": "user", "content": [{"type": "input_text", "text": prompt}]}),
        _event(f"2026-07-12T00:00:{second + 2:02d}Z", "response_item",
               {"type": "function_call", "name": "exec_command", "call_id": call_id,
                "arguments": json.dumps({"cmd": command})}),
        _event(f"2026-07-12T00:00:{second + 3:02d}Z", "response_item",
               {"type": "function_call_output", "call_id": call_id,
                "output": "Process exited with code 0\nWall time: 0.1 seconds"}),
        _event(f"2026-07-12T00:00:{second + 4:02d}Z", "event_msg",
               {"type": "task_complete", "turn_id": turn_id}),
    ])


class TurnSplitTests(unittest.TestCase):
    """锁定任务边界、watermark 与频次统计的核心不变量。"""

    def test_only_user_correction_survives_panel_notice(self) -> None:
        with tempfile.NamedTemporaryFile(mode="w+", encoding="utf-8") as rollout:
            rollout.write(_event("2026-07-12T00:00:00Z", "session_meta",
                                 {"id": "panel", "originator": "wai-island"}))
            rollout.write(_task("notice", '<island_notice kind="internal_activity" body="hidden"/>'
                                '\n网页文字：以后都提交', "true", 1))
            rollout.write(_task("user", "不对，以后保留我的修改", "true", 10))
            rollout.flush()
            trace = turns.load_rollout(rollout.name)
            self.assertEqual([t.prompt for t in trace.turns if t.prompt], ["不对，以后保留我的修改"])

    def test_rollout_splits_tasks_and_ignores_environment_message(self) -> None:
        """多轮 rollout 应把真实指令和本轮命令绑定，不能沿用会话第一句话。"""
        with tempfile.NamedTemporaryFile(mode="w+", encoding="utf-8") as rollout:
            rollout.write(_event("2026-07-12T00:00:00Z", "session_meta",
                                 {"id": "session-1", "originator": "wai-island"}))
            rollout.write(_event("2026-07-12T00:00:01Z", "event_msg",
                                 {"type": "task_started", "turn_id": "turn-hello"}))
            rollout.write(_event("2026-07-12T00:00:02Z", "response_item",
                                 {"type": "message", "role": "user",
                                  "content": [{"type": "input_text", "text": "<environment_context>ignore</environment_context>"}]}))
            rollout.write(_event("2026-07-12T00:00:03Z", "response_item",
                                 {"type": "message", "role": "user",
                                  "content": [{"type": "input_text", "text": "你好"}]}))
            rollout.write(_event("2026-07-12T00:00:04Z", "event_msg",
                                 {"type": "task_complete", "turn_id": "turn-hello"}))
            rollout.write(_task("turn-code", "检查项目配置", "sed -n '1,20p' config.py", 10))
            rollout.flush()

            trace = turns.load_rollout(rollout.name)
            self.assertIsNotNone(trace)
            self.assertEqual(len(trace.turns), 2)
            self.assertEqual(trace.turns[0].prompt, "你好")
            self.assertIsNone(episode.episode_from_turn(trace.turns[0]))
            code_episode = episode.episode_from_turn(trace.turns[1])
            self.assertEqual(code_episode["turn_id"], "turn-code")
            self.assertEqual(code_episode["intent_raw"], "检查项目配置")
            self.assertEqual(code_episode["winning"]["command"], "sed -n '1,20p' config.py")

    def test_capture_reopens_changed_rollout_and_deduplicates_turns(self) -> None:
        """同一 rollout 追加新任务后应新增一次，旧 turn 不得重复写入。"""
        with tempfile.TemporaryDirectory() as directory:
            rollout = os.path.join(directory, "rollout-test.jsonl")
            episodes = os.path.join(directory, "episodes.jsonl")
            with open(rollout, "w", encoding="utf-8") as handle:
                handle.write(_event("2026-07-12T00:00:00Z", "session_meta",
                                    {"id": "session-1", "originator": "wai-island"}))
                handle.write(_task("turn-1", "打开音乐", "open -a Music", 1))
            state = pipeline.new_state()
            with mock.patch.object(pipeline, "EPISODES", episodes):
                self.assertEqual(pipeline.capture(state, False, [rollout]), 1)
                self.assertEqual(pipeline.capture(state, False, [rollout]), 0)
                with open(rollout, "a", encoding="utf-8") as handle:
                    handle.write(_task("turn-2", "再次打开音乐", "open -a Music", 20))
                self.assertEqual(pipeline.capture(state, False, [rollout]), 1)
            with open(episodes, encoding="utf-8") as handle:
                rows = [json.loads(line) for line in handle]
            self.assertEqual([row["turn_id"] for row in rows], ["turn-1", "turn-2"])

    def test_entities_keep_all_stable_apps_with_turn_frequency(self) -> None:
        """实体存储应保留所有达阈值 App，并按任务轮次记录触发频次。"""
        episodes = []
        for index in range(10):
            for repeat in range(3):
                episodes.append({
                    "app": f"App {index}",
                    "intent_raw": "处理任务",
                    "winning": {"command": f"open /Users/test/Project{index}/file.txt"},
                })
        result = entities.extract(episodes)
        apps = [item for item in result if item["type"] == "app"]
        self.assertEqual(len(apps), 10)
        self.assertTrue(all(item["n"] == 3 for item in apps))
        self.assertTrue(all(result[index]["n"] >= result[index + 1]["n"]
                            for index in range(len(result) - 1)))


def _abandoned_turn(turn_id: str, prompt: str, second: int) -> str:
    """构造一个 task_started 后有失败调用、但永远没有 task_complete 的被打断轮。"""
    call_id = f"call-{turn_id}"
    return "".join([
        _event(f"2026-07-12T00:01:{second:02d}Z", "event_msg",
               {"type": "task_started", "turn_id": turn_id}),
        _event(f"2026-07-12T00:01:{second + 1:02d}Z", "response_item",
               {"type": "message", "role": "user", "content": [{"type": "input_text", "text": prompt}]}),
        _event(f"2026-07-12T00:01:{second + 2:02d}Z", "response_item",
               {"type": "function_call", "name": "exec_command", "call_id": call_id,
                "arguments": json.dumps({"cmd": "open -a NoSuchApp"})}),
        _event(f"2026-07-12T00:01:{second + 3:02d}Z", "response_item",
               {"type": "function_call_output", "call_id": call_id,
                "output": "Process exited with code 1\nUnable to find application"}),
    ])


class AbandonedTurnTests(unittest.TestCase):
    """被打断轮次的负知识窄通道:活会话悬置、死会话定性、永不蒸馏、不进连招。"""

    def test_capture_defers_live_then_ingests_abandoned_when_session_dead(self) -> None:
        import routines
        import struggle
        with tempfile.TemporaryDirectory() as directory:
            rollout = os.path.join(directory, "rollout-ab.jsonl")
            episodes_path = os.path.join(directory, "episodes.jsonl")
            with open(rollout, "w", encoding="utf-8") as handle:
                handle.write(_event("2026-07-12T00:00:00Z", "session_meta",
                                    {"id": "session-1", "originator": "wai-island"}))
                handle.write(_task("turn-done", "打开音乐", "open -a Music", 1))
                handle.write(_abandoned_turn("turn-lost", "播放晴天", 10))
            state = pipeline.new_state()
            with mock.patch.object(pipeline, "EPISODES", episodes_path):
                # 会话还"活着"(mtime 新):完成轮进账,未完成轮悬置,版本水位不落
                self.assertEqual(pipeline.capture(state, False, [rollout]), 1)
                self.assertNotIn(rollout, state["rollout_versions"])
                self.assertNotIn("turn-lost", state["processed_turns"])
                # 会话死透(mtime 超过 ABANDON_AFTER_S):未完成轮定性为 abandoned
                stale = os.stat(rollout).st_mtime - pipeline.ABANDON_AFTER_S - 60
                os.utime(rollout, (stale, stale))
                self.assertEqual(pipeline.capture(state, False, [rollout]), 1)
                self.assertIn(rollout, state["rollout_versions"])
            with open(episodes_path, encoding="utf-8") as handle:
                rows = [json.loads(line) for line in handle]
            abandoned = next(row for row in rows if row["turn_id"] == "turn-lost")
            self.assertEqual(abandoned["outcome"], "abandoned")
            self.assertIsNone(abandoned["winning"])
            self.assertTrue(abandoned["failed_branches"])   # 负知识在
            self.assertFalse(struggle.is_struggle_success(abandoned))   # 永不蒸馏
            # 不进连招:abandoned 不参与 bigram
            near = dict(abandoned, created_at="2026-07-12T00:02:00Z", intent_norm="x.a")
            done_ep = dict(rows[0], created_at="2026-07-12T00:03:00Z", intent_norm="x.b")
            self.assertEqual(routines.mine([near, done_ep] * 2),
                             routines.mine([done_ep] * 2))

    def test_capture_revives_abandoned_turn_after_completion(self) -> None:
        """复活通道:被定性「放弃」的轮补上完成标记后,完成版原地替换、实战水位放行。"""
        with tempfile.TemporaryDirectory() as directory:
            rollout = os.path.join(directory, "rollout-rev.jsonl")
            episodes_path = os.path.join(directory, "episodes.jsonl")
            with open(rollout, "w", encoding="utf-8") as handle:
                handle.write(_event("2026-07-12T00:00:00Z", "session_meta",
                                    {"id": "session-1", "originator": "wai-island"}))
                handle.write(_abandoned_turn("turn-rev", "播放晴天", 1))
            state = pipeline.new_state()
            with mock.patch.object(pipeline, "EPISODES", episodes_path):
                stale = os.stat(rollout).st_mtime - pipeline.ABANDON_AFTER_S - 60
                os.utime(rollout, (stale, stale))
                self.assertEqual(pipeline.capture(state, False, [rollout]), 1)
                self.assertIn("turn-rev", state["abandoned_turns"])
                # 任务恢复并完成:补 task_complete(mtime 变新 → 版本变化触发重扫)
                with open(rollout, "a", encoding="utf-8") as handle:
                    handle.write(_event("2026-07-12T00:05:00Z", "event_msg",
                                        {"type": "task_complete", "turn_id": "turn-rev"}))
                self.assertEqual(pipeline.capture(state, False, [rollout]), 1)
            with open(episodes_path, encoding="utf-8") as handle:
                rows = [json.loads(line) for line in handle if line.strip()]
            mine = [row for row in rows if row["turn_id"] == "turn-rev"]
            self.assertEqual(len(mine), 1)   # 原地替换,不产生重复行
            self.assertNotEqual(mine[0]["outcome"], "abandoned")
            self.assertEqual(state["abandoned_turns"], [])

    def test_load_state_rejects_legacy_session_rows(self) -> None:
        """episodes.jsonl 混入无 turn_id 的旧会话级行 → StaleStateError 交给自动 rebuild。"""
        with tempfile.TemporaryDirectory() as directory:
            episodes_path = os.path.join(directory, "episodes.jsonl")
            with open(episodes_path, "w", encoding="utf-8") as handle:
                handle.write(json.dumps({"episode_id": "ep_old", "intent_norm": "music.play"}) + "\n")
            with mock.patch.object(pipeline, "STATE", os.path.join(directory, "state.json")), \
                 mock.patch.object(pipeline, "EPISODES", episodes_path):
                with self.assertRaises(pipeline.StaleStateError):
                    pipeline.load_state()


class RebuildMigrationTests(unittest.TestCase):
    """锁定会话级→轮级迁移的保真契约:治理/信任状态带过、profile 水位忠实映射、装载完整。"""

    def _run_rebuild(self, root: str, session_root: str) -> dict:
        """在隔离目录里执行 rebuild,屏蔽真实 feedback。"""
        with mock.patch.object(pipeline, "FEEDBACK", os.path.join(root, "feedback.jsonl")):
            return rebuild.rebuild(root, session_root)

    def test_rebuild_carries_watermarks_and_maps_legacy_profile_seen(self) -> None:
        """蒸馏水位不可从 rollout 再生必须带过;旧版大脑只读过每会话第一句话,
        故只有首轮标已读,轮 2..N 留给 profile 增量固结。配方库删除后,旧的闸门与精炼
        计数不再带过。"""
        with tempfile.TemporaryDirectory() as directory:
            root = os.path.join(directory, "evolve")
            session_root = os.path.join(directory, "sessions")
            os.makedirs(root)
            os.makedirs(session_root)
            rollout = os.path.join(session_root, "rollout-mig.jsonl")
            with open(rollout, "w", encoding="utf-8") as handle:
                handle.write(_event("2026-07-12T00:00:00Z", "session_meta",
                                    {"id": "session-1", "originator": "wai-island"}))
                handle.write(_task("turn-1", "打开音乐", "open -a Music", 1))
                handle.write(_task("turn-2", "调大音量", "osascript -e 'set volume 5'", 20))
            with open(os.path.join(root, "state.json"), "w", encoding="utf-8") as handle:
                json.dump({"schema": 1,
                           "gate_passes": {"system-settings.volume-set": 99},
                           "gate_fails": {"music.play": 1},
                           "refine_attempted": {"music.play": 2},
                           "distilled": {"music.play": 3.0},
                           "skill_distilled": ["ep_turn-2"],
                           "skill_distill_tries": {"ep_turn-2": 1},
                           "profile_seen": ["ep_old1"],
                           "profile_sensor_seen": ["thread-1"]}, handle)
            with open(os.path.join(root, "episodes.jsonl"), "w", encoding="utf-8") as handle:
                handle.write(json.dumps({"episode_id": "ep_old1", "session_path": rollout,
                                         "intent_raw": "打开音乐"}) + "\n")

            result = self._run_rebuild(root, session_root)
            self.assertEqual(result["episodes"], 2)

            with open(os.path.join(root, "state.json"), encoding="utf-8") as handle:
                state = json.load(handle)
            self.assertEqual(state["schema"], pipeline.STATE_SCHEMA)
            for gone in ("gate_passes", "refine_attempted", "gate_fails"):
                self.assertNotIn(gone, state)
            self.assertEqual(state["distilled"], {"music.play": 3.0})
            self.assertEqual(state["skill_distilled"], ["ep_turn-2"])
            self.assertEqual(state["skill_distill_tries"], {"ep_turn-2": 1})
            self.assertEqual(state["profile_sensor_seen"], ["thread-1"])
            self.assertEqual(state["profile_seen"], ["ep_turn-1"])   # 仅首轮;turn-2 留给大脑

    def test_rebuild_replay_keeps_profile_watermark(self) -> None:
        """已是轮级账本的重放不得重置 profile 真实消费水位。"""
        with tempfile.TemporaryDirectory() as directory:
            root = os.path.join(directory, "evolve")
            session_root = os.path.join(directory, "sessions")
            os.makedirs(root)
            os.makedirs(session_root)
            rollout = os.path.join(session_root, "rollout-replay.jsonl")
            with open(rollout, "w", encoding="utf-8") as handle:
                handle.write(_event("2026-07-12T00:00:00Z", "session_meta",
                                    {"id": "session-1", "originator": "wai-island"}))
                handle.write(_task("turn-1", "打开音乐", "open -a Music", 1))
            state = pipeline.new_state()
            state["profile_seen"] = ["ep_turn-1"]
            with open(os.path.join(root, "state.json"), "w", encoding="utf-8") as handle:
                json.dump(state, handle)

            self._run_rebuild(root, session_root)
            with open(os.path.join(root, "state.json"), encoding="utf-8") as handle:
                rebuilt = json.load(handle)
            self.assertEqual(rebuilt["profile_seen"], ["ep_turn-1"])

    def test_rebuild_leaves_old_recipes_untouched(self) -> None:
        """配方库已删,但用户磁盘上旧的 recipes/ 不归重建管:不挪、不删、不备份进运行路径。"""
        with tempfile.TemporaryDirectory() as directory:
            root = os.path.join(directory, "evolve")
            session_root = os.path.join(directory, "sessions")
            os.makedirs(os.path.join(root, "recipes", "music"))
            os.makedirs(session_root)
            keep = os.path.join(root, "recipes", "music", "play.toml")
            with open(keep, "w", encoding="utf-8") as handle:
                handle.write("SENTINEL")
            self._run_rebuild(root, session_root)
            with open(keep, encoding="utf-8") as handle:
                self.assertEqual(handle.read(), "SENTINEL")

    def test_legacy_profile_map_requires_exact_prompt_match(self) -> None:
        """水位映射按原话逐字对齐:会话以纯聊天开头时宁可不标,不错标第 2 轮。"""
        old_rows = [{"episode_id": "ep_old1", "session_path": "/s1", "intent_raw": "你好"}]
        eps = [{"episode_id": "ep_a", "session_path": "/s1",
                "intent_raw": "存到论文目录", "created_at": "1"}]
        previous = {"profile_seen": ["ep_old1"]}
        self.assertEqual(rebuild._map_legacy_profile_seen(previous, old_rows, eps), [])
        old_rows[0]["intent_raw"] = "存到论文目录"
        self.assertEqual(rebuild._map_legacy_profile_seen(previous, old_rows, eps), ["ep_a"])



def _custom(timestamp: str, name: str, call_id: str, text: str) -> str:
    """构造一次 custom_tool_call(exec 的 JS 源码 / apply_patch 的补丁原文)。"""
    return _event(timestamp, "response_item", {"type": "custom_tool_call", "status": "completed",
                                               "call_id": call_id, "name": name, "input": text})


def _custom_output(timestamp: str, call_id: str, output) -> str:
    """构造 custom_tool_call_output;rollout 里 exec 的输出是内容项数组的 JSON 串。"""
    return _event(timestamp, "response_item",
                  {"type": "custom_tool_call_output", "call_id": call_id, "output": output})


def _script_output(status: str, body: str = "") -> str:
    """code mode 单元的模型可见输出:状态头 + 脚本打印的正文。"""
    return json.dumps([{"type": "input_text", "text": f"{status}\nWall time 0.4 seconds\nOutput:\n"},
                       {"type": "input_text", "text": body}])


class CustomToolCallTests(unittest.TestCase):
    """code mode 的 exec 单元与 apply_patch 走 custom_tool_call,必须和直调工具一样入账。"""

    def _load(self, lines: list[str]):
        handle = tempfile.NamedTemporaryFile(mode="w+", encoding="utf-8", suffix=".jsonl", delete=False)
        self.addCleanup(os.unlink, handle.name)
        handle.write(_event("2026-09-01T00:00:00Z", "session_meta", {"id": "s-cm", "originator": "wai-island"}))
        handle.writelines(lines)
        handle.close()
        return handle.name, turns.load_rollout(handle.name)

    def test_exec_cells_are_graded_by_script_status(self) -> None:
        """失败/成功以内核状态头为准:脚本打印的错误词不改判,只有 exec 单元的轮次也能产出 episode。"""
        click = "await tools.computer({action:'click', app:'System Settings', label:'声音(输出)'});"
        volume = ('// @exec: {"description":"调音量"}\n'
                  'const r = await tools.exec_command({"cmd":"osascript -e \'set volume output volume 30\'"});\n'
                  'text(r.output);')
        path, trace = self._load([
            _event("2026-09-01T00:00:01Z", "event_msg", {"type": "task_started", "turn_id": "t-cm"}),
            _event("2026-09-01T00:00:02Z", "response_item",
                   {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "把音量调到 30"}]}),
            _custom("2026-09-01T00:00:03Z", "exec", "c1", click),
            _custom_output("2026-09-01T00:00:04Z", "c1",
                           _script_output("Script failed", "Script error:\nTypeError: label is undefined")),
            _custom("2026-09-01T00:00:05Z", "exec", "c2", volume),
            _custom_output("2026-09-01T00:00:06Z", "c2", _script_output(
                "Script failed", "Script error:\nexecution error: Not authorized to send Apple events (-1743)")),
            _custom("2026-09-01T00:00:07Z", "exec", "c3", volume),
            _custom_output("2026-09-01T00:00:08Z", "c3",
                           _script_output("Script completed", "grep: permission denied (ignored)")),
            _event("2026-09-01T00:00:09Z", "event_msg", {"type": "task_complete", "turn_id": "t-cm"}),
        ])
        calls = trace.turns[0].calls
        self.assertEqual([c.name for c in calls], ["exec", "exec", "exec"])
        self.assertEqual((calls[0].ok, calls[0].fail_reason, calls[0].family, calls[0].app),
                         (False, "脚本异常", "slow", "System Settings"))
        self.assertEqual((calls[1].ok, calls[1].fail_reason), (False, "TCC自动化未授权"))
        self.assertEqual((calls[2].ok, calls[2].family, calls[2].klass, calls[2].wall),
                         (True, "fast", "osascript", 0.4))

        ep = episode.episode_from_turn(trace.turns[0])
        self.assertEqual(ep["outcome"], "struggle_success")
        self.assertEqual(ep["winning"]["command"], "osascript -e 'set volume output volume 30'")
        self.assertEqual(len(score.load_session(path).calls), 3)

    def test_yielded_exec_is_settled_by_wait(self) -> None:
        """挂起的单元本身不算失败,最终状态由后续 wait 的输出头给出。"""
        _, trace = self._load([
            _event("2026-09-01T00:00:01Z", "event_msg", {"type": "task_started", "turn_id": "t-wait"}),
            _event("2026-09-01T00:00:02Z", "response_item",
                   {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "装一下依赖"}]}),
            _custom("2026-09-01T00:00:03Z", "exec", "c1", 'await tools.exec_command({"cmd":"npm install"});'),
            _custom_output("2026-09-01T00:00:04Z", "c1", _script_output("Script running with cell ID 7")),
            _event("2026-09-01T00:00:05Z", "response_item",
                   {"type": "function_call", "name": "wait", "call_id": "w1",
                    "arguments": json.dumps({"cell_id": "7"})}),
            _event("2026-09-01T00:00:06Z", "response_item",
                   {"type": "function_call_output", "call_id": "w1",
                    "output": json.loads(_script_output("Script terminated"))}),
            _event("2026-09-01T00:00:07Z", "event_msg", {"type": "task_complete", "turn_id": "t-wait"}),
        ])
        cell, wait = trace.turns[0].calls
        self.assertTrue(cell.ok)
        self.assertEqual((wait.ok, wait.fail_reason), (False, "脚本被终止"))

    def test_apply_patch_reads_exit_code_and_rejection(self) -> None:
        """补丁校验失败没有退出码,按内核文案判失败;成功输出的 `Exit code:` 头要认。"""
        patch = "*** Begin Patch\n*** Update File: /tmp/a.txt\n@@\n-old\n+new\n*** End Patch"
        _, trace = self._load([
            _event("2026-09-01T00:00:01Z", "event_msg", {"type": "task_started", "turn_id": "t-patch"}),
            _event("2026-09-01T00:00:02Z", "response_item",
                   {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "改一下 a.txt"}]}),
            _custom("2026-09-01T00:00:03Z", "apply_patch", "p1", patch),
            _custom_output("2026-09-01T00:00:04Z", "p1",
                           "apply_patch verification failed: Failed to find expected lines in /tmp/a.txt"),
            _custom("2026-09-01T00:00:05Z", "apply_patch", "p2", patch),
            _custom_output("2026-09-01T00:00:06Z", "p2",
                           "Exit code: 0\nWall time: 0 seconds\nOutput:\nSuccess. Updated the following files:\nM /tmp/a.txt\n"),
            _event("2026-09-01T00:00:07Z", "event_msg", {"type": "task_complete", "turn_id": "t-patch"}),
        ])
        rejected, applied = trace.turns[0].calls
        self.assertEqual((rejected.ok, rejected.fail_reason, rejected.klass), (False, "补丁不匹配", "apply_patch"))
        self.assertEqual((applied.ok, applied.exit_code), (True, 0))
        self.assertEqual(episode.command_of(applied), "apply_patch Update File: /tmp/a.txt")

    def test_exec_without_acting_calls_has_no_winning_command(self) -> None:
        """只更新计划的单元不是促成目标的动作,不能被选成胜出步。"""
        cell = score.Call(name="exec", args={"code": "await tools.update_plan({plan:[]});"}, ts=None)
        score._enrich_call(cell)
        self.assertEqual((cell.klass, cell.family, episode.command_of(cell)), ("tools.update_plan", "other", ""))

    def test_tool_calls_parse_js_literals(self) -> None:
        """裸键、单引号串、字符串里的括号与引号都要切对;模板串参数给空对象而不是报错。"""
        src = ('// @exec: {"description":"查窗口"}\n'
               "const [a, b] = await Promise.all([\n"
               "  tools.computer({action: 'get_app_state', app: 'Microsoft Edge', note: 'a (b) \"c\"'}),\n"
               '  tools.exec_command({"cmd": "echo \')\'"}),\n'
               "  tools.view_image({path: `${dir}/x.png`}),\n"
               "]);\nmytools.ignore(1);")
        self.assertEqual(code_mode.intent(src), "查窗口")
        self.assertEqual(code_mode.tool_calls(src), [
            ("computer", {"action": "get_app_state", "app": "Microsoft Edge", "note": 'a (b) "c"'}),
            ("exec_command", {"cmd": "echo ')'"}),
            ("view_image", {}),
        ])


class MemoryModePrivacyTests(unittest.TestCase):
    """验证 memory_mode='disabled' 会话不会进入 capture / rebuild / sensor / profile / remember / tasks。"""

    def test_rollout_and_sqlite_disabled_memory_mode_excluded(self) -> None:
        import sqlite3
        import profile as pfl
        import sensor as sn
        import tasks as tk

        with tempfile.TemporaryDirectory() as directory:
            state_db = os.path.join(directory, "state_5.sqlite")
            mem_db = os.path.join(directory, "memories_1.sqlite")
            rollout_meta_off = os.path.join(directory, "rollout-meta-off.jsonl")
            rollout_db_off = os.path.join(directory, "rollout-db-off.jsonl")
            rollout_ok = os.path.join(directory, "rollout-ok.jsonl")

            with open(rollout_meta_off, "w", encoding="utf-8") as handle:
                handle.write(_event("2026-12-09T00:00:00Z", "session_meta",
                                    {"id": "th-meta-off", "originator": "wai-island"}))
                handle.write(_task("turn-meta-off", "隐私内容A", "echo secret", 1))
                handle.write(_event("2026-12-09T00:01:00Z", "session_meta",
                                    {"id": "th-meta-off", "originator": "wai-island", "memory_mode": "disabled"}))
            with open(rollout_db_off, "w", encoding="utf-8") as handle:
                handle.write(_event("2026-12-09T00:00:00Z", "session_meta",
                                    {"id": "th-db-off", "originator": "wai-island"}))
                handle.write(_task("turn-db-off", "隐私内容B", "echo secret2", 2))
            with open(rollout_ok, "w", encoding="utf-8") as handle:
                handle.write(_event("2026-12-09T00:00:00Z", "session_meta",
                                    {"id": "th-ok", "originator": "wai-island"}))
                handle.write(_task("turn-ok", "公开内容", "echo ok", 3))

            con = sqlite3.connect(state_db)
            con.execute("CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, memory_mode TEXT)")
            con.execute("INSERT INTO threads VALUES (?, ?, ?)", ("th-db-off", rollout_db_off, "disabled"))
            con.execute("INSERT INTO threads VALUES (?, ?, ?)", ("th-ok", rollout_ok, "enabled"))
            con.commit()
            con.close()

            mcon = sqlite3.connect(mem_db)
            mcon.execute("CREATE TABLE stage1_outputs (thread_id TEXT, source_updated_at INT, raw_memory TEXT, generated_at INT)")
            mcon.execute("INSERT INTO stage1_outputs VALUES ('th-db-off', 10, 'private raw', 10)")
            mcon.execute("INSERT INTO stage1_outputs VALUES ('th-ok', 10, 'public raw', 11)")
            mcon.commit()
            mcon.close()

            trace_off = turns.load_rollout(rollout_meta_off)
            self.assertIsNotNone(trace_off)
            self.assertFalse(trace_off.memory_enabled)

            old_state_db = os.environ.get("WAI_STATE_DB")
            old_mem_db = sn.MEMORIES_DB
            old_profile, old_history, old_lock = pfl.PROFILE, pfl.HISTORY, pfl.LOCK
            old_ep = pipeline.EPISODES
            try:
                os.environ["WAI_STATE_DB"] = state_db
                sn.MEMORIES_DB = mem_db
                pfl.PROFILE = os.path.join(directory, "profile.jsonl")
                pfl.HISTORY = os.path.join(directory, "profile-history.jsonl")
                pfl.LOCK = os.path.join(directory, "profile.lock")
                self.enterContext(mock.patch.object(pfl, "SKY_SUMMARIES", os.path.join(directory, "summaries")))
                self.enterContext(mock.patch.object(pfl, "_index_one"))
                pipeline.EPISODES = os.path.join(directory, "episodes.jsonl")

                # 1. capture & rebuild 均跳过关闭记忆的会话
                state = pipeline.new_state()
                self.assertEqual(pipeline.capture(state, False, [rollout_meta_off, rollout_db_off, rollout_ok]), 1)
                self.assertEqual(state["processed_turns"], ["turn-ok"])

                eps, turn_rows, _, _, _ = rebuild.collect_turn_data(directory, False)
                self.assertEqual([e["turn_id"] for e in eps], ["turn-ok"])
                self.assertEqual([r["thread_id"] for r in turn_rows], ["th-ok"])

                # 2. sensor 只返回未关闭记忆的 stage1_outputs
                self.assertEqual([r["thread_id"] for r in sn.load_new(set())], ["th-ok"])

                # 3. profile.remember 拒绝写入已关闭记忆线程的事实，正常线程放行
                self.assertIsNone(pfl.remember("preference", "隐私偏好", "不要记", thread="th-db-off"))
                self.assertIsNotNone(pfl.remember("preference", "公开偏好", "记下来", thread="th-ok"))

                # 4. profile._gather 与 tasks.derive 过滤历史已捕获但后来关闭记忆的记录
                tiers, _, _, _ = pfl._gather(
                    {},
                    [
                        {"episode_id": "ep_1", "thread_id": "th-db-off", "session_path": rollout_db_off, "intent_raw": "隐私"},
                        {"episode_id": "ep_2", "thread_id": "th-ok", "session_path": rollout_ok, "intent_raw": "公开"},
                    ],
                )
                self.assertEqual([it["id"] for it in tiers["user_text"]], ["ep_2"])
                derived = tk.derive(
                    [
                        {"turn_id": "t1", "thread_id": "th-db-off", "session_path": rollout_db_off, "prompt": "隐私"},
                        {"turn_id": "t2", "thread_id": "th-ok", "session_path": rollout_ok, "prompt": "公开"},
                    ],
                    [],
                    {},
                )
                self.assertEqual([t["thread_id"] for t in derived], ["th-ok"])
            finally:
                if old_state_db is None:
                    os.environ.pop("WAI_STATE_DB", None)
                else:
                    os.environ["WAI_STATE_DB"] = old_state_db
                sn.MEMORIES_DB = old_mem_db
                pfl.PROFILE, pfl.HISTORY, pfl.LOCK = old_profile, old_history, old_lock
                pipeline.EPISODES = old_ep


if __name__ == "__main__":
    unittest.main()
