#!/usr/bin/env python3
"""COOKBOOK 原子写与 render-only 路径回归测试。"""
from __future__ import annotations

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

import pipeline
import render


class RenderAtomicTests(unittest.TestCase):
    """确保删除后的重渲染不学习，写入失败也不破坏上一版文件。"""

    def test_atomic_replace_failure_preserves_previous_cookbook(self) -> None:
        """替换前被中断时，正式 COOKBOOK 必须仍是上一版。"""

        with tempfile.TemporaryDirectory() as directory:
            target = os.path.join(directory, "COOKBOOK.md")
            with open(target, "w", encoding="utf-8") as output:
                output.write("previous")
            with mock.patch.object(render.os, "replace", side_effect=OSError("stop")):
                with self.assertRaises(OSError):
                    render.write_atomic(target, "next")
            with open(target, encoding="utf-8") as source:
                self.assertEqual(source.read(), "previous")
            leftovers = [name for name in os.listdir(directory) if name != "COOKBOOK.md"]
            self.assertEqual(leftovers, [])

    def test_render_only_skips_learning_pipeline(self) -> None:
        """render-only 只能重建派生文件，不得捕获、蒸馏或调用模型。"""

        with tempfile.TemporaryDirectory() as directory, \
             mock.patch.object(pipeline, "EVOLVE", directory), \
             mock.patch.object(pipeline, "LOG", os.path.join(directory, "evolve.log")), \
             mock.patch.object(pipeline, "render_cookbook", return_value=3) as render_cookbook, \
             mock.patch.object(pipeline, "capture", side_effect=AssertionError("must not learn")), \
             mock.patch.object(sys, "argv", ["pipeline.py", "--render-only", "--quiet"]):
            pipeline.main()
        render_cookbook.assert_called_once_with()


class InjectionTests(unittest.TestCase):
    """注入面:意图可复用性、脱敏、COOKBOOK 只剩画像快照与常用实体。"""

    def test_paste_blobs_never_reach_injection(self) -> None:
        """粘贴块不是意图:多行/链接/绝对路径/IP/超长都不该进注入面(技能蒸馏准入也靠它)。"""

        self.assertTrue(render.intent_reusable("选择第二个profile"))
        self.assertFalse(render.intent_reusable(""))
        self.assertFalse(render.intent_reusable(r"密钥如下\n{\n  \"id\": 1"))
        self.assertFalse(render.intent_reusable("按照 https://example.com/x 的第 3 步做"))
        self.assertFalse(render.intent_reusable("/Users/someone/a.pdf 删除顶部"))
        self.assertFalse(render.intent_reusable("检查服务器 198.51.100.7 的磁盘"))
        self.assertFalse(render.intent_reusable("好" * (render.INTENT_MAX + 1)))

    def test_redaction_covers_injected_surfaces(self) -> None:
        """脱敏必须作用于真正被注入的文本,而不只是某一段。"""

        self.assertEqual(render.redact("/Users/alice/Desktop/a"), "~/Desktop/a")
        self.assertEqual(render.redact("连 198.51.100.7 看看"), "连 <ip> 看看")
        self.assertEqual(render.redact("密钥 id_198_51_100_7"), "密钥 id_<ip>")
        self.assertEqual(render.redact("学号 222508853010"), "学号 <id>")
        self.assertEqual(render.redact("发 a.b@c.dev"), "发 <email>")
        out = render.render(
            entities=[{"type": "path", "name": "/Users/alice/Project", "n": 3}],
            profile=[{"category": "context", "confidence": 0.99,
                      "last_confirmed": "2999-01-01", "value": "常连 198.51.100.7"}])
        self.assertNotIn("/Users/alice", out)
        self.assertNotIn("198.51.100.7", out)

    def test_entity_paths_are_normalized_not_masked(self) -> None:
        """实体路径要能解析:只做家目录归一,打码会渲染出一条解析不了的路径。"""

        self.assertEqual(render.normalize_home("/Users/bob/bin/x"), "~/bin/x")
        self.assertEqual(render.normalize_home("curl 10.0.0.8"), "curl 10.0.0.8")
        out = render.render(entities=[{"type": "path", "name": "/Users/bob/.ssh/id_10_0_0_8", "n": 3}])
        self.assertIn("~/.ssh/id_10_0_0_8", out)
        self.assertNotIn("<ip>", out)

    def test_snapshot_seq_is_the_first_line(self) -> None:
        """岛按首行 profile_seq 定增量同步的起点,它必须在最前面。"""

        out = render.render(profile=[], profile_seq=42)
        self.assertEqual(out.split("\n", 1)[0], "<!-- profile_seq: 42 -->")


if __name__ == "__main__":
    unittest.main()
