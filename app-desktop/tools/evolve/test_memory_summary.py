#!/usr/bin/env python3
"""记忆摘要:按开关取内容、裁到预算内,裁的顺序是知识库、最近在做、常用实体,「关于你」不裁。"""
from __future__ import annotations

import json
import os
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import memory_summary as ms  # noqa: E402

COOKBOOK = "<!-- profile_seq: 7 -->\n## 关于你(测试)\n- 偏好:命令行\n## 常用实体(测试)\n- 路径:`~/a`\n- App:`Edge`"
CURRENT = "## Recent activity (passive context)\n_note_\n**Just now:**\n- 在改代码\n- 在看文档"
WIKI = ["## 知识库(共 2 页)", "- 页面甲", "- 页面乙"]


class ComposeTests(unittest.TestCase):
    def test_order_and_marker(self):
        text = ms.compose(COOKBOOK, CURRENT, WIKI)
        self.assertTrue(text.startswith("<!-- profile_seq: 7 -->\n## 关于你"))
        order = [text.index(k) for k in ("## 关于你", "## 常用实体", "## Recent", "## 知识库")]
        self.assertEqual(order, sorted(order))

    def test_trims_wiki_then_current_then_entities_never_profile(self):
        base = len(ms.compose(COOKBOOK, "", []).encode())
        text = ms.compose(COOKBOOK, CURRENT, WIKI, budget=base + len(CURRENT.encode()) + 2)
        self.assertNotIn("## 知识库", text)
        self.assertIn("## Recent", text)
        text = ms.compose(COOKBOOK, CURRENT, WIKI, budget=base)
        self.assertNotIn("## Recent", text)
        self.assertIn("## 常用实体", text)
        text = ms.compose(COOKBOOK, CURRENT, WIKI, budget=base - 20)
        self.assertNotIn("## 常用实体", text)
        self.assertIn("- 偏好:命令行", text)

    def test_sections_switch_what_goes_in(self):
        with tempfile.TemporaryDirectory() as root:
            sky = os.path.join(root, "sky")
            os.makedirs(sky)
            os.makedirs(os.path.join(root, "memory"))
            with open(os.path.join(root, "COOKBOOK.md"), "w", encoding="utf-8") as f:
                f.write(COOKBOOK)
            with open(os.path.join(sky, "CURRENT.md"), "w", encoding="utf-8") as f:
                f.write(CURRENT)
            old = os.environ.get("WAI_SKYSIGHT_ROOT")
            os.environ["WAI_SKYSIGHT_ROOT"] = sky
            wiki, ms.wiki_lines = ms.wiki_lines, lambda: WIKI
            try:
                def run(profile, skysight):
                    with open(os.path.join(root, "memory", "sections.json"), "w", encoding="utf-8") as f:
                        json.dump({"profile": profile, "skysight": skysight}, f)
                    ms.write(root)
                    with open(os.path.join(root, "memory", "memory_summary.md"), encoding="utf-8") as f:
                        return f.read()
                both = run(True, True)
                self.assertIn("## 关于你", both)
                self.assertIn("## Recent", both)
                only_sky = run(False, True)
                self.assertNotIn("profile_seq", only_sky)
                self.assertNotIn("## 知识库", only_sky)
                self.assertIn("## Recent", only_sky)
                self.assertNotIn("## Recent", run(True, False))
                self.assertEqual(run(False, False), "")
            finally:
                ms.wiki_lines = wiki
                if old is None:
                    os.environ.pop("WAI_SKYSIGHT_ROOT", None)
                else:
                    os.environ["WAI_SKYSIGHT_ROOT"] = old


if __name__ == "__main__":
    unittest.main()
