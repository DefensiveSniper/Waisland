#!/usr/bin/env python3
"""内核事实流(第四源)的消费回归测试。"""
from __future__ import annotations

import json
import os
import sys
import tempfile
import unittest
from unittest import mock

_EVAL = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                     "..", "..", "..", "tools", "eval"))
if os.path.isdir(_EVAL):
    sys.path.insert(0, _EVAL)

import pipeline
import struggle as sg


def _fact(turn: str, kind: str = "turn_summary", **data) -> str:
    return json.dumps({"v": 1, "ts": "2026-08-24T00:00:00Z", "kind": kind,
                       "thread_id": "th", "turn_id": turn, "data": data or {"steer_count": 1}},
                      ensure_ascii=False)


class IngestKernelFactsTests(unittest.TestCase):
    def _run(self, lines: list[str], episodes: list[dict], state: dict | None = None):
        state = state if state is not None else {}
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "kernel-facts.jsonl")
            with open(path, "w", encoding="utf-8") as h:
                h.write("".join(l + "\n" for l in lines))
            with mock.patch.object(pipeline, "KERNEL_FACTS", path):
                res = pipeline.ingest_kernel_facts(state, episodes)
        return res, state

    def test_facts_attach_to_their_turn(self) -> None:
        eps = [{"turn_id": "t1", "episode_id": "e1"}]
        res, _ = self._run([_fact("t1", steer_count=2)], eps)
        self.assertEqual((res["read"], res["attached"]), (1, 1))
        self.assertEqual(eps[0]["kernel_facts"]["turn_summary"]["steer_count"], 2)

    def test_fact_arriving_before_its_episode_is_claimed_later(self) -> None:
        """事实先于 episode 落盘是常态(episode 要等会话写完 rollout)。偏移已推进,
        不暂存就永远错过。"""
        state: dict = {}
        res, state = self._run([_fact("t1")], [], state=state)
        self.assertEqual((res["attached"], res["orphan"]), (0, 1))
        self.assertEqual(len(state["kf_pending"]), 1)

        eps = [{"turn_id": "t1", "episode_id": "e1"}]
        res2, state = self._run([], eps, state=state)   # 新文件无新行
        self.assertEqual(res2["attached"], 1)
        self.assertIn("kernel_facts", eps[0])
        self.assertEqual(state["kf_pending"], [])

    def test_rotation_resets_a_stale_offset(self) -> None:
        """轮转后文件变小,旧偏移会跳过全部新数据。"""
        state = {"kf_offset": 10_000_000}
        eps = [{"turn_id": "t1", "episode_id": "e1"}]
        res, _ = self._run([_fact("t1")], eps, state=state)
        self.assertEqual(res["attached"], 1)

    def test_pending_queue_is_bounded(self) -> None:
        """永不出现的 turn(会话被丢弃)不能让暂存无界增长。"""
        state: dict = {"kf_pending": [{"turn_id": f"gone{i}"} for i in range(2500)]}
        self._run([], [], state=state)
        self.assertLessEqual(len(state["kf_pending"]), 2000)

    def test_malformed_lines_do_not_abort_the_batch(self) -> None:
        eps = [{"turn_id": "t1", "episode_id": "e1"}]
        res, _ = self._run(["{ not json", _fact("t1")], eps)
        self.assertEqual(res["attached"], 1)


class KernelFactsLedgerTests(unittest.TestCase):
    """后台线程、纯聊天轮、逐次调用事实与跨轮挂回。"""

    def _run(self, lines: list[str], episodes: list[dict], state: dict):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "kernel-facts.jsonl")
            with open(path, "w", encoding="utf-8") as h:
                h.write("".join(l + "\n" for l in lines))
            with mock.patch.object(pipeline, "KERNEL_FACTS", path):
                return pipeline.ingest_kernel_facts(state, episodes)

    @staticmethod
    def _row(thread: str, turn: str, kind: str, data: dict) -> str:
        return json.dumps({"v": 1, "ts": "2026-09-14T00:00:00Z", "kind": kind,
                           "thread_id": thread, "turn_id": turn, "data": data})

    def test_background_thread_is_dropped_across_runs(self) -> None:
        """后台线程的首条生效配置带 Exec 来源;之后同线程的事实即使下一轮才读到也整条丢弃。"""
        state: dict = {}
        res = self._run([self._row("bg", "b1", "turn_resolved_config", {"session_source": "Exec"})], [], state)
        self.assertEqual((res["background"], res["orphan"]), (1, 0))
        res = self._run([self._row("bg", "b2", "turn_summary", {"steer_count": 0})], [], state)
        self.assertEqual((res["background"], res["orphan"]), (1, 0))
        self.assertEqual(state["kf_pending"], [])

    def test_captured_chat_turn_is_booked_without_episode(self) -> None:
        """纯聊天轮不产 episode,但已捕获:事实入账给任务层,不进暂存。"""
        state: dict = {"processed_turns": ["chat1"]}
        res = self._run([self._row("th", "chat1", "turn_summary", {"steer_count": 0})], [], state)
        self.assertEqual((res["attached"], res["orphan"]), (1, 0))
        self.assertIn("turn_summary", state["kernel_facts"]["chat1"])

    def test_facts_reattach_on_later_runs(self) -> None:
        """episode 行不带事实;下一轮重新读账本时必须从状态挂回。"""
        state: dict = {}
        self._run([_fact("t1", steer_count=2)], [{"turn_id": "t1", "episode_id": "e1"}], state)
        fresh = [{"turn_id": "t1", "episode_id": "e1"}]
        self._run([], fresh, state)
        self.assertEqual(sg.struggle_magnitude({**fresh[0], "struggle": {}}), 2.0)

    def test_tool_call_facts_accumulate_and_dedupe(self) -> None:
        """逐次调用事实按出现序累积;重读到同一 call_id 不重复。"""
        state: dict = {}
        eps = [{"turn_id": "t1", "episode_id": "e1"}]
        call = self._row("th", "t1", "tool_call", {"call_id": "c1", "status": "completed"})
        other = self._row("th", "t1", "tool_call", {"call_id": "c2", "status": "errored"})
        self._run([call, other, call], eps, state)
        self.assertEqual([c["call_id"] for c in eps[0]["kernel_facts"]["tool_call"]], ["c1", "c2"])

    def test_thread_scoped_fact_is_booked_by_thread(self) -> None:
        state: dict = {}
        res = self._run([self._row("th", "", "memory_extraction", {"status": "failed"})], [], state)
        self.assertEqual(res["orphan"], 0)
        self.assertEqual(state["thread_facts"]["th"]["memory_extraction"]["status"], "failed")


class StruggleUsesKernelFactsTests(unittest.TestCase):
    """挣扎度优先用内核第一手事实,拿不到才回退反推。"""

    def _ep(self, **kw) -> dict:
        base = {"struggle": {"errors": 2, "slow_roundtrips": 0, "fail_reasons": []}}
        base.update(kw)
        return base

    def test_falls_back_when_no_facts(self) -> None:
        self.assertEqual(sg.struggle_magnitude(self._ep()), 2.0)

    def test_steer_count_raises_the_score(self) -> None:
        """用户中途插话是不满意的直接证据,比从散文数错误可靠。"""
        ep = self._ep(kernel_facts={"turn_summary": {"steer_count": 3}})
        self.assertEqual(sg.struggle_magnitude(ep), 5.0)

    def test_zero_steer_changes_nothing(self) -> None:
        ep = self._ep(kernel_facts={"turn_summary": {"steer_count": 0}})
        self.assertEqual(sg.struggle_magnitude(ep), 2.0)


if __name__ == "__main__":
    unittest.main()
