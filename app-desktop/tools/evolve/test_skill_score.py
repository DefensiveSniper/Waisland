#!/usr/bin/env python3
"""锁定 evolve skill 成效判据:同意图不再挣扎才升 verified,还挣扎/被 👎 就标 needs_refine。"""
from __future__ import annotations

import json
import os
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import pipeline  # noqa: E402
import skill_store as sks  # noqa: E402

ADOPTED_AT = "2026-08-01T00:00:00Z"


def _ep(eid: str, intent: str, outcome: str, day: int) -> dict:
    return {"episode_id": eid, "intent_norm": intent, "outcome": outcome,
            "created_at": f"2026-08-{day:02d}T00:00:00Z"}


class SkillScoreTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        root = self.tmp.name
        self._saved = (sks.SKILLS, sks.DRAFTS, sks.INDEX)
        sks.SKILLS = root
        sks.DRAFTS = os.path.join(root, ".drafts")
        sks.INDEX = os.path.join(root, "learned-skills.jsonl")
        d = os.path.join(root, "demo-skill")
        os.makedirs(d)
        with open(os.path.join(d, "meta.json"), "w", encoding="utf-8") as f:
            json.dump({"slug": "demo-skill", "status": "adopted",
                       "origin": sks.ORIGIN_EVOLVE, "intent": "music.play",
                       "promoted_at": ADOPTED_AT}, f)

    def tearDown(self) -> None:
        sks.SKILLS, sks.DRAFTS, sks.INDEX = self._saved
        self.tmp.cleanup()

    def _meta(self) -> dict:
        return sks.read_meta("demo-skill") or {}

    def test_no_struggle_after_adoption_promotes_verified(self) -> None:
        eps = [_ep("e1", "music.play", "clean_success", 3),
               _ep("e2", "music.play", "minor", 4)]
        res = pipeline.score_evolve_skills({}, eps)
        self.assertEqual(res["verified"], 1)
        self.assertEqual(self._meta().get("status"), "verified")

    def test_still_struggling_marks_needs_refine(self) -> None:
        eps = [_ep("e1", "music.play", "clean_success", 3),
               _ep("e2", "music.play", "struggle_success", 4)]
        res = pipeline.score_evolve_skills({}, eps)
        self.assertEqual(res["needs_refine"], 1)
        self.assertTrue(self._meta().get("needs_refine"))
        self.assertEqual(self._meta().get("status"), "adopted")   # 不降级,只标记

    def test_thumbs_down_vetoes_even_when_smooth(self) -> None:
        """用户 👎 比机器判定的「顺利」更可信,一票否决。"""
        eps = [_ep("e1", "music.play", "clean_success", 3),
               _ep("e2", "music.play", "clean_success", 4)]
        res = pipeline.score_evolve_skills({"suspect_episodes": ["e2"]}, eps)
        self.assertEqual(res["needs_refine"], 1)

    def test_episodes_before_adoption_are_ignored(self) -> None:
        """因果不能倒置:采纳前的挣扎不算这条 skill 的账,且样本不足不下结论。"""
        eps = [_ep("e0", "music.play", "struggle_fail", 1),   # 采纳前
               _ep("e1", "music.play", "clean_success", 3)]   # 采纳后仅 1 条
        res = pipeline.score_evolve_skills({}, eps)
        self.assertEqual((res["verified"], res["needs_refine"], res["scored"]), (0, 0, 0))

    def test_other_intent_does_not_count(self) -> None:
        eps = [_ep("e1", "other.thing", "struggle_fail", 3),
               _ep("e2", "other.thing", "struggle_fail", 4)]
        res = pipeline.score_evolve_skills({}, eps)
        self.assertEqual(res["scored"], 0)

    def test_intent_falls_back_to_source_episode(self) -> None:
        """origin 键之前落盘的 skill:meta 无 intent,按 source 回查 episode。"""
        m = self._meta()
        del m["intent"]
        m["source"] = "evolve:ep-src"
        sks.save_meta("demo-skill", m)
        eps = [{"episode_id": "ep-src", "intent_norm": "music.play",
                "outcome": "struggle_success", "created_at": "2026-07-01T00:00:00Z"},
               _ep("e1", "music.play", "clean_success", 3),
               _ep("e2", "music.play", "clean_success", 4)]
        res = pipeline.score_evolve_skills({}, eps)
        self.assertEqual(res["verified"], 1)

    def test_playbook_origin_is_not_scored_here(self) -> None:
        """录制线的 skill 走 skill_score.py 的执行成效,不由 evolve 的挣扎信号判。"""
        m = self._meta()
        m["origin"] = sks.ORIGIN_PLAYBOOK
        sks.save_meta("demo-skill", m)
        eps = [_ep("e1", "music.play", "clean_success", 3),
               _ep("e2", "music.play", "clean_success", 4)]
        self.assertEqual(pipeline.score_evolve_skills({}, eps)["scored"], 0)

    def test_merged_skill_samples_every_intent(self) -> None:
        """合并过的 skill 覆盖多个 intent_norm:只看其一会误判成「全顺」。"""
        m = self._meta()
        m["intent"] = ["frontmost.ppt", "frontmost.skill"]
        sks.save_meta("demo-skill", m)
        eps = [_ep("e1", "frontmost.ppt", "clean_success", 3),
               _ep("e2", "frontmost.skill", "struggle_success", 4)]
        res = pipeline.score_evolve_skills({}, eps)
        self.assertEqual((res["needs_refine"], res["verified"]), (1, 0))


if __name__ == "__main__":
    unittest.main()
