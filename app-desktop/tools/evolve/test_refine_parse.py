#!/usr/bin/env python3
"""锁定 skill 蒸馏解析:哨兵取全文、嵌套围栏不截断、残正文不落盘、frontmatter 不落双份。"""
from __future__ import annotations

import os
import sys
import re
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import refine  # noqa: E402

FULL_MD = """---
name: ssh-frp-diagnose
description: "当用户连不上 FRP 暴露的远程服务器时使用;不负责部署与防火墙。"
---

# FRP 隧道诊断

## 步骤

1. 确认真实入口是 FRP 转发端口,不是标准 22:
```bash
ssh -p 6002 user@host
```
2. 读 frpc.toml 核对端口映射。

## 验证

跑通上面的 ssh 即 PASS。

## 已确认的死路(别再试)

- 直连内网 IP → 超时
"""


def wrap(md: str) -> str:
    return f"分析完毕。\n<<<SKILL.md\n{md}\nSKILL.md>>>\n"


class ParseSkillTests(unittest.TestCase):
    def test_sentinel_keeps_nested_fences(self):
        sk = refine._parse_skill_block(wrap(FULL_MD))
        self.assertIsNotNone(sk)
        self.assertEqual(sk["name"], "ssh-frp-diagnose")
        self.assertIn("不负责部署", sk["description"])
        # 嵌套 bash 围栏后面的步骤/验证/死路全部存活
        self.assertIn("frpc.toml", sk["body"])
        self.assertIn("## 验证", sk["body"])
        self.assertIn("已确认的死路", sk["body"])

    def test_body_frontmatter_stripped(self):
        sk = refine._parse_skill_block(wrap(FULL_MD))
        self.assertNotIn("---", sk["body"].split("\n", 1)[0])
        self.assertNotIn("name: ssh-frp-diagnose", sk["body"])

    def test_truncated_body_rejected(self):
        cut = FULL_MD.split("```bash")[0]   # 断在第一个嵌套围栏前(非贪婪匹配的断口)
        self.assertIsNone(refine._parse_skill_block(wrap(cut)))

    def test_odd_fence_rejected(self):
        bad = FULL_MD + "\n```bash\n未闭合"
        self.assertIsNone(refine._parse_skill_block(wrap(bad)))

    def test_missing_verify_section_rejected(self):
        bad = FULL_MD.replace("## 验证", "## 备注")
        self.assertIsNone(refine._parse_skill_block(wrap(bad)))

    def test_legacy_markdown_block_greedy(self):
        # 模型不守哨兵约定退回 ```markdown 包裹:贪婪吃到最后一个 ```,嵌套围栏不截断
        legacy = f"NAME: legacy-skill\nDESCRIPTION: 兜底路径测试用\n```markdown\n{FULL_MD}\n```\n"
        sk = refine._parse_skill_block(legacy)
        self.assertIsNotNone(sk)
        self.assertIn("## 验证", sk["body"])

    def test_nothing_parseable(self):
        self.assertIsNone(refine._parse_skill_block("SKILL: none"))

    def test_none_wrapped_in_inline_code(self):
        # 模型合法拒蒸时常写成 `SKILL: none` / **SKILL: none**,不能记成 parse-fail
        for wrapped in ("`SKILL: none`", "**SKILL: none**", "SKILL: none"):
            out = refine.parse_skill(f"自检:胜出步骤未达成意图。\n\n{wrapped}")
            self.assertEqual(out, {"skill": None}, wrapped)

    def test_parse_skill_returns_the_skill(self):
        out = refine.parse_skill(wrap(FULL_MD))
        self.assertEqual(out["skill"]["name"], "ssh-frp-diagnose")


class NoneTokenTests(unittest.TestCase):
    """拒蒸必须认;产出为空表示为 skill=None,而不是解析失败。"""

    def test_none_tokens_are_accepted(self) -> None:
        for answer in ("SKILL: none", "分析若干\n\nSKILL: none", "**SKILL: none**", "`skill: NONE`"):
            with self.subTest(answer=answer):
                self.assertEqual(refine.parse_skill(answer), {"skill": None})

    def test_prose_without_a_verdict_is_still_a_parse_failure(self) -> None:
        """没给结论的长篇分析不能当成拒蒸——那会把模型跑飞记成正常。"""

        self.assertIsNone(refine.parse_skill("我觉得这条不太行,理由如下……"))


if __name__ == "__main__":
    unittest.main()
