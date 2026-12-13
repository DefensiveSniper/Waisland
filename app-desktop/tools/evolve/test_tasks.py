#!/usr/bin/env python3
"""任务层切分、结局判定与回合层账本的回归测试。"""
from __future__ import annotations

import json
import os
import sys
import tempfile
import unittest
from unittest import mock

_EVAL_DEV = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                         "..", "..", "..", "tools", "eval"))
if os.path.isdir(_EVAL_DEV):
    sys.path.insert(0, _EVAL_DEV)

import pipeline
import tasks


def _turn(turn_id: str, prompt: str, minute: int, n_calls: int = 1, thread: str = "th",
          reply: str = "", abandoned: bool = False) -> dict:
    return {"turn_id": turn_id, "thread_id": thread, "session_path": "/tmp/r.jsonl",
            "index": minute, "started_at": f"2026-09-14T10:{minute:02d}:00Z",
            "ended_at": f"2026-09-14T10:{minute:02d}:30Z", "completed": not abandoned,
            "abandoned": abandoned, "prompt": prompt, "reply": reply, "n_calls": n_calls,
            "plan": [], "episode_id": f"ep_{turn_id}" if n_calls else None}


def _episode(turn_id: str, outcome: str = "clean_success", command: str = "brew install ripgrep") -> dict:
    return {"episode_id": f"ep_{turn_id}", "turn_id": turn_id, "outcome": outcome,
            "struggle": {"errors": 2 if "struggle" in outcome else 0},
            "winning": {"command": command} if outcome != "struggle_fail" else None,
            "failed_branches": []}


class ReactionTests(unittest.TestCase):
    def test_reactions(self) -> None:
        cases = {
            "不对，你画的是什么？": "correction",
            "还是报错": "correction",
            "继续": "continuation",
            "好的": "continuation",
            "这个也删掉": "anaphora",
            "刚才那个文件放哪了": "anaphora",
            "帮我查一下明天北京的天气": "new",
            "为什么WindowServer会出现高负载": "followup",
            "我指的是vps的5260端口": "correction",
        }
        for prompt, expected in cases.items():
            self.assertEqual(tasks.classify_reaction(prompt), expected, prompt)


class SegmentationTests(unittest.TestCase):
    def test_short_instruction_after_chat_keeps_the_chat_as_context(self) -> None:
        """「rg是什么」→「给本机装一下」:并成一个任务,目标带上前面的聊天铺垫。"""
        rows = [_turn("t1", "rg是什么", 1, n_calls=0, reply="ripgrep 是一个搜索工具"),
                _turn("t2", "给本机装一下", 2)]
        [task] = tasks.derive(rows, [_episode("t2")], {})
        self.assertEqual(task["turn_ids"], ["t1", "t2"])
        self.assertEqual((task["goal_raw"], task["context"]), ("给本机装一下", ["rg是什么"]))
        self.assertEqual(task["turns"][0]["reply"], "ripgrep 是一个搜索工具")
        self.assertEqual(task["outcome"], "success")

    def test_correction_turns_prior_success_into_rejected_path(self) -> None:
        """被一句「不对」否掉的做法进 rejected_paths,最终做成的才是 final。"""
        rows = [_turn("t1", "用 svg 画一个鹈鹕骑自行车", 1),
                _turn("t2", "不是，你画的是什么？重画", 2),
                _turn("t3", "对了，保存到桌面", 3)]
        eps = [_episode("t1", command="write pelican.svg"), _episode("t2", command="write pelican2.svg"),
               _episode("t3", command="cp pelican2.svg ~/Desktop")]
        [task] = tasks.derive(rows, eps, {})
        self.assertEqual(task["outcome"], "success_after_correction")
        self.assertEqual(task["rejected_paths"][0]["command"], "write pelican.svg")
        self.assertEqual(task["corrections"], ["不是，你画的是什么？重画"])
        self.assertEqual(task["final"], "cp pelican2.svg ~/Desktop")

    def test_correction_without_follow_up_action_is_rejected(self) -> None:
        rows = [_turn("t1", "用 svg 画一个鹈鹕骑自行车", 1), _turn("t2", "不是，这画的什么", 2, n_calls=0)]
        [task] = tasks.derive(rows, [_episode("t1")], {})
        self.assertEqual((task["outcome"], task["final"]), ("rejected", None))

    def test_retry_after_failure_merges_and_counts_as_recovery(self) -> None:
        rows = [_turn("t1", "把 Music 的音量调到一半", 1), _turn("t2", "再试一次", 2)]
        [task] = tasks.derive(rows, [_episode("t1", "struggle_fail"), _episode("t2")], {})
        self.assertEqual(task["outcome"], "success_after_correction")
        self.assertIn("earlier_turn_failed", task["evidence"])

    def test_new_request_and_long_gap_split_tasks(self) -> None:
        rows = [_turn("t1", "打开音乐", 1),
                _turn("t2", "帮我查一下明天北京的天气预报，顺便看看后天会不会下雨", 2),
                {**_turn("t3", "打开备忘录新建一条", 3), "started_at": "2026-09-14T18:00:00Z"}]
        found = tasks.derive(rows, [_episode("t1"), _episode("t2"), _episode("t3")], {})
        self.assertEqual([t["turn_ids"] for t in found], [["t1"], ["t2"], ["t3"]])
        self.assertTrue(found[1]["boundary_uncertain"])   # 紧跟上一轮的完整新句,留给后续语义判定

    def test_marked_turn_after_long_gap_still_joins(self) -> None:
        """隔了很久回来说「继续」仍接上一轮,边界标为存疑。"""
        rows = [_turn("t1", "打开音乐", 1), {**_turn("t2", "继续", 2), "started_at": "2026-09-14T18:00:00Z"}]
        [task] = tasks.derive(rows, [_episode("t1"), _episode("t2")], {})
        self.assertEqual(task["turn_ids"], ["t1", "t2"])
        self.assertEqual(task["turns"][1]["join"], "continuation")

    def test_quick_short_follow_up_joins(self) -> None:
        rows = [_turn("t1", "我感觉电脑现在非常卡，画面不流畅", 1), _turn("t2", "为什么WindowServer负载高", 2)]
        [task] = tasks.derive(rows, [_episode("t1"), _episode("t2")], {})
        self.assertEqual(task["turns"][1]["join"], "followup")

    def test_threads_never_merge(self) -> None:
        rows = [_turn("t1", "打开音乐", 1, thread="a"), _turn("t2", "继续", 2, thread="b")]
        self.assertEqual(len(tasks.derive(rows, [_episode("t1"), _episode("t2")], {})), 2)

    def test_kernel_facts_and_exact_feedback_become_evidence(self) -> None:
        rows = [_turn("t1", "打开音乐", 1)]
        state = {"kernel_facts": {"t1": {
                     "turn_summary": {"steer_count": 1},
                     "tool_call": [{"call_id": "c1", "status": "completed", "exit_code": 1},
                                   {"call_id": "c2", "status": "errored"}]}},
                 "turn_feedback": {"t1": -1}}
        [task] = tasks.derive(rows, [_episode("t1")], state,
                              [{"turn_id": "t1", "decision": "cancel"}])
        self.assertEqual((task["kernel"]["tool_calls"], task["kernel"]["tool_failures"],
                          task["kernel"]["nonzero_exits"]), (2, 1, 1))
        self.assertEqual(set(task["evidence"]),
                         {"steer:1", "thumb_down@t1", "approval_cancel@t1"})


def _event(timestamp: str, kind: str, payload: dict) -> str:
    return json.dumps({"timestamp": timestamp, "type": kind, "payload": payload}) + "\n"


class TurnLedgerTests(unittest.TestCase):
    def test_capture_books_chat_turns_with_reply_and_plan(self) -> None:
        """纯聊天轮不产 episode 但进回合层账本;计划步骤与助手正文随轮记录。"""
        with tempfile.TemporaryDirectory() as directory:
            rollout = os.path.join(directory, "rollout-chat.jsonl")
            episodes = os.path.join(directory, "episodes.jsonl")
            plan = json.dumps({"plan": [{"step": "装 ripgrep", "status": "in_progress"}]})
            with open(rollout, "w", encoding="utf-8") as handle:
                handle.write(_event("2026-09-14T10:00:00Z", "session_meta",
                                    {"id": "thread-1", "originator": "wai-island"}))
                handle.write(_event("2026-09-14T10:00:01Z", "event_msg", {"type": "task_started", "turn_id": "t1"}))
                handle.write(_event("2026-09-14T10:00:02Z", "response_item",
                                    {"type": "message", "role": "user",
                                     "content": [{"type": "input_text", "text": "rg是什么"}]}))
                handle.write(_event("2026-09-14T10:00:03Z", "response_item",
                                    {"type": "message", "role": "assistant",
                                     "content": [{"type": "output_text", "text": "ripgrep 是搜索工具"}]}))
                handle.write(_event("2026-09-14T10:00:04Z", "event_msg", {"type": "task_complete", "turn_id": "t1"}))
                handle.write(_event("2026-09-14T10:01:01Z", "event_msg", {"type": "task_started", "turn_id": "t2"}))
                handle.write(_event("2026-09-14T10:01:02Z", "response_item",
                                    {"type": "message", "role": "user",
                                     "content": [{"type": "input_text", "text": "给本机装一下"}]}))
                handle.write(_event("2026-09-14T10:01:03Z", "response_item",
                                    {"type": "function_call", "name": "update_plan", "call_id": "p1",
                                     "arguments": plan}))
                handle.write(_event("2026-09-14T10:01:04Z", "response_item",
                                    {"type": "function_call_output", "call_id": "p1", "output": "Plan updated"}))
                handle.write(_event("2026-09-14T10:01:05Z", "response_item",
                                    {"type": "function_call", "name": "exec_command", "call_id": "c1",
                                     "arguments": json.dumps({"cmd": "brew install ripgrep"})}))
                handle.write(_event("2026-09-14T10:01:06Z", "response_item",
                                    {"type": "function_call_output", "call_id": "c1",
                                     "output": "Process exited with code 0\nWall time: 3 seconds"}))
                handle.write(_event("2026-09-14T10:01:07Z", "event_msg", {"type": "task_complete", "turn_id": "t2"}))
            state = pipeline.new_state()
            with mock.patch.object(pipeline, "EPISODES", episodes):
                pipeline.capture(state, False, [rollout])
            with open(os.path.join(directory, "turns.jsonl"), encoding="utf-8") as handle:
                rows = [json.loads(line) for line in handle]
            self.assertEqual([(r["turn_id"], r["episode_id"], r["prev_turn_id"]) for r in rows],
                             [("t1", None, None), ("t2", "ep_t2", "t1")])
            self.assertEqual((rows[0]["thread_id"], rows[0]["reply"]), ("thread-1", "ripgrep 是搜索工具"))
            self.assertEqual(rows[1]["plan"], [{"step": "装 ripgrep", "status": "in_progress"}])
            with open(episodes, encoding="utf-8") as handle:
                eps = [json.loads(line) for line in handle]
            [task] = tasks.derive(rows, eps, state)
            self.assertEqual(task["context"], ["rg是什么"])

    def test_exact_feedback_attributes_by_turn_id(self) -> None:
        """岛写入带 turn_id 的反馈:直接挂到该轮,撤回以最后一次为准;纯聊天轮只记回合反馈。"""
        with tempfile.TemporaryDirectory() as directory:
            feedback = os.path.join(directory, "feedback.jsonl")
            with open(feedback, "w", encoding="utf-8") as handle:
                for row in ({"thumb": -1, "intent": "x", "turn_id": "t1"},
                            {"thumb": 1, "intent": "x", "turn_id": "t1"},
                            {"thumb": -1, "intent": "y", "turn_id": "chat"}):
                    handle.write(json.dumps(row) + "\n")
            state: dict = {}
            with mock.patch.object(pipeline, "FEEDBACK", feedback):
                pipeline.ingest_feedback(state, [_episode("t1")])
            self.assertEqual(state["suspect_episodes"], [])
            self.assertEqual(state["thumb_boost"], {"ep_t1": 1})
            self.assertEqual(state["turn_feedback"], {"t1": 1, "chat": -1})


if __name__ == "__main__":
    unittest.main()
