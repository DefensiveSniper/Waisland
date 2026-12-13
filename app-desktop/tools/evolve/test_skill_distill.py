#!/usr/bin/env python3
"""技能蒸馏的准入、阶段计数与 prompt 组装回归测试。"""
from __future__ import annotations

import os
import sys
import tempfile
import unittest
from unittest import mock

_EVAL_DEV = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                         "..", "..", "..", "tools", "eval"))
if os.path.isdir(_EVAL_DEV):
    sys.path.insert(0, _EVAL_DEV)

import distill as dz
import pipeline


def _ep(**kw) -> dict:
    base = {
        "episode_id": "ep_1",
        "intent_raw": "把亮度调到一半",
        "intent_norm": "system-settings.brightness",
        "app": "System Settings",
        "winning": {"family": "fast", "klass": "defaults",
                    "command": "defaults write com.x brightness 0.5"},
        "failed_branches": [],
        "struggle": {"errors": 2, "slow_roundtrips": 1, "fail_reasons": []},
    }
    base.update(kw)
    return base


class WorthDistillingTests(unittest.TestCase):
    """准入只判「值不值得花一次模型调用」——产不产技能由对抗式蒸馏的模型决定。"""

    def test_a_real_intent_is_worth_a_model_call(self) -> None:
        self.assertEqual(dz.worth_distilling(_ep()), (True, ""))

    def test_transcript_intent_is_not(self) -> None:
        """原话转录/粘贴块蒸不出可复用的东西,喂进去是纯浪费。"""
        ok, why = dz.worth_distilling(_ep(intent_raw="这是我新开的 vps 密钥" + "详情" * 30))
        self.assertFalse(ok)
        self.assertIn("转录", why)

    def test_missing_winner_is_not(self) -> None:
        ok, why = dz.worth_distilling(_ep(winning={}))
        self.assertFalse(ok)
        self.assertIn("胜出命令", why)

    def test_shape_is_not_prejudged(self) -> None:
        """无具名 App / 多步脏命令都不该在这里被拦——那是模型该判的。"""
        for kw in ({"app": "(frontmost)"},
                   {"winning": {"family": "fast", "command": "a || b || true"}},
                   {"winning": {"family": "slow", "command": "computer.click()"}},
                   {"intent_raw": "部署 caddy 到远端"}):
            with self.subTest(**kw):
                self.assertTrue(dz.worth_distilling(_ep(**kw))[0])


class DistillStageTests(unittest.TestCase):
    """蒸馏阶段:按结果计数、基础设施失败可重试、终态即落盘。"""

    def setUp(self) -> None:
        self.saved: list = []

    def _run(self, outcomes, queue=None, state=None):
        state = state if state is not None else {}
        seq = list(outcomes)
        queue = queue if queue is not None else [_ep(episode_id=f"ep_{i}") for i in range(3)]
        with mock.patch.object(pipeline.rf, "find_app_server", return_value="/bin/echo"), \
             mock.patch.object(pipeline.rf, "distill_from_episode",
                               side_effect=lambda *a, **k: seq.pop(0)), \
             mock.patch.object(pipeline, "save_state",
                               side_effect=lambda s: self.saved.append(dict(s))):
            res = pipeline.distill_episodes(state, queue)
        return res, state

    def test_outcomes_are_counted(self) -> None:
        res, _ = self._run(["skill", "parse-fail"])   # 每轮最多交模型 MAX_PER_RUN(2)条
        self.assertEqual((res["skill"], res["parse-fail"]), (1, 1))

    def test_terminal_outcome_marks_episode_done(self) -> None:
        res, state = self._run(["skill", "none"])
        self.assertEqual(set(state["skill_distilled"]), {"ep_0", "ep_1"})

    def test_timeout_stays_retriable(self) -> None:
        """超时是基础设施失败,与模型判断无关——标成已处理等于把知识永久丢掉。"""
        res, state = self._run(["timeout", "skill"])
        self.assertEqual(res["timeout"], 1)
        self.assertNotIn("ep_0", state["skill_distilled"])

    def test_retries_are_capped(self) -> None:
        state = {"skill_distill_tries": {"ep_0": pipeline.DISTILL_MAX_ATTEMPTS}}
        res, _ = self._run(["skill", "none"], state=state)
        self.assertEqual(res["queued"], 2)

    def test_state_is_saved_after_every_call(self) -> None:
        """模型调用要几分钟;攒到 run() 末尾才存盘,中途死掉就重烧。"""
        self._run(["skill", "none"])
        self.assertEqual(len(self.saved), 2)

    def test_queued_counts_pending_not_the_whole_queue(self) -> None:
        res, _ = self._run(["skill"], state={"skill_distilled": ["ep_0", "ep_1"]})
        self.assertEqual(res["queued"], 1)

    def test_empty_answer_is_not_confused_with_refusal(self) -> None:
        """「模型返回空」是上游异常,「拒蒸」是模型判断——混计就查不出问题。"""
        res, _ = self._run(["empty", "none"])
        self.assertEqual((res["empty"], res["none"]), (1, 1))


class PromptTests(unittest.TestCase):
    def test_prompt_carries_no_unfilled_placeholder(self) -> None:
        """漏填的占位符会原样进模型上下文,变成一句看不懂的指令。"""
        prompt = dz.build_extraction_prompt(_ep())
        for ph in ("{BUNDLE}", "{EXISTING_SKILLS}", "{DESC_SPEC}"):
            self.assertNotIn(ph, prompt)


if __name__ == "__main__":
    unittest.main()
