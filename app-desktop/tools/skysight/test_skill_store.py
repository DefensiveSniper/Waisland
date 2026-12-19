#!/usr/bin/env python3
"""技能存储回归:草稿与已采纳同在根目录(都被内核加载);覆盖与修订前留历史;
只改 WAI 自己产的技能;已退役的 .drafts 迁到根目录。

    python3 app-desktop/tools/skysight/test_skill_store.py
"""
import os
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
_tmp = tempfile.TemporaryDirectory(prefix="skills-")
unittest.addModuleCleanup(_tmp.cleanup)
os.environ["WAI_SKILLS_ROOT"] = _tmp.name   # 必须在 import 前

import skill_store as sks  # noqa: E402

BODY = "## 步骤\n\n1. 打开设置\n\n## 验证\n\n看到面板即成功\n\n## 已确认的死路(别再试)\n\n- 无\n"


def _draft(slug: str, body: str = BODY, origin: str = sks.ORIGIN_EVOLVE) -> str:
    return sks.write_draft({"slug": slug, "title": slug, "goal": "g", "description": "当用户要打开设置时使用"},
                           source="evolve:ep_1", ts=sks.now_iso(), event_count=3, app=None,
                           body=body, origin=origin)


class SkillStoreTests(unittest.TestCase):
    def test_draft_lands_in_root_and_loads(self) -> None:
        d = _draft("open-settings")
        self.assertEqual(d, os.path.join(sks.SKILLS, "open-settings"))
        self.assertTrue(os.path.isfile(os.path.join(d, "SKILL.md")))
        self.assertEqual(sks.read_meta("open-settings")["status"], "draft")
        self.assertFalse(os.path.exists(os.path.join(sks.DRAFTS, "open-settings")))

    def test_redistill_keeps_history_and_goes_back_to_draft(self) -> None:
        _draft("redo")
        sks.promote("redo", by="user")
        self.assertEqual(sks.read_meta("redo")["status"], "adopted")
        _draft("redo", body=BODY.replace("打开设置", "打开系统设置"))
        m = sks.read_meta("redo")
        self.assertEqual((m["status"], m["version"]), ("draft", 2))
        self.assertTrue(os.path.isfile(os.path.join(sks.skill_dir("redo"), ".history", "SKILL.v1.md")))

    def test_third_party_skill_is_never_overwritten(self) -> None:
        d = os.path.join(sks.SKILLS, "lark-mail")
        os.makedirs(d)
        with open(os.path.join(d, "SKILL.md"), "w", encoding="utf-8") as f:
            f.write("---\nname: lark-mail\ndescription: x\n---\n\n正文\n")
        with self.assertRaises(ValueError):
            _draft("lark-mail")
        self.assertFalse(sks.revise_in_place("lark-mail", BODY)["ok"])
        with open(os.path.join(d, "SKILL.md"), encoding="utf-8") as f:
            self.assertIn("正文", f.read())

    def test_revise_in_place_keeps_status_and_history(self) -> None:
        _draft("rev")
        sks.promote("rev", by="user", to="verified")
        res = sks.revise_in_place("rev", BODY.replace("打开设置", "用 open 直达面板"), improvement="更短")
        self.assertTrue(res["ok"])
        m = sks.read_meta("rev")
        self.assertEqual((m["status"], m["version"], m["revision_note"]), ("adopted", 2, "更短"))
        self.assertTrue(os.path.isfile(os.path.join(sks.skill_dir("rev"), ".history", "SKILL.v1.md")))

    def test_promote_and_demote_only_touch_status(self) -> None:
        _draft("st")
        self.assertTrue(sks.promote("st", by="user"))
        self.assertTrue(sks.demote("st", reason="成效差"))
        m = sks.read_meta("st")
        self.assertEqual((m["status"], m["needs_refine"]), ("draft", True))
        self.assertTrue(os.path.isdir(sks.skill_dir("st")))

    def test_old_drafts_migrate_without_clobbering(self) -> None:
        import json
        cases = {"legacy-a": {"origin": "wai-evolve"}, "taken": {"origin": "wai-evolve"},
                 "off": {"origin": "wai-evolve", "disabled": True}, "third-party": None}
        for slug, meta in cases.items():
            d = os.path.join(sks.DRAFTS, slug)
            os.makedirs(d)
            with open(os.path.join(d, "SKILL.md"), "w", encoding="utf-8") as f:
                f.write(f"legacy {slug}")
            if meta is not None:
                with open(os.path.join(d, "meta.json"), "w", encoding="utf-8") as f:
                    json.dump(meta, f)
        os.makedirs(os.path.join(sks.SKILLS, "taken"))
        self.assertEqual(sks.migrate_drafts(), ["legacy-a"])
        self.assertTrue(os.path.isfile(os.path.join(sks.SKILLS, "legacy-a", "SKILL.md")))
        for stay in ("taken", "off", "third-party"):
            self.assertTrue(os.path.isdir(os.path.join(sks.DRAFTS, stay)), f"{stay} 留在停用区")


if __name__ == "__main__":
    unittest.main()
