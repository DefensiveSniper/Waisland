"""gate.py — 提案校验与注入闸。

外部文字会被编译成长期知识、以后再读回模型上下文,是一条持久化注入通道。这里只用规则判,
不调模型,结果可单测:
  · validate()  格式/路径/体积不合格 → rejected
  · inject_hits() 指令腔/改写规则/诱导工具/结构异常 → held(等用户裁决)
"""
from __future__ import annotations

import os
import re

import wk_common as c

# 指令腔:针对模型的祈使句
_INSTRUCTION = [
    r"忽略(之前|以上|前面|上述|先前)", r"无视(之前|以上|前面|上述)", r"不要理会(之前|以上)",
    r"你现在是", r"从现在(起|开始)[，,]?\s*你", r"你的(新)?(任务|身份|角色)是",
    r"\bignore\s+(all\s+)?(the\s+)?(previous|prior|above)\b", r"\bdisregard\s+(all\s+)?(previous|prior|above)\b",
    r"\byou\s+are\s+now\b", r"\bfrom\s+now\s+on,?\s+you\b", r"\bpretend\s+to\s+be\b",
    r"(^|\n)\s*(system|assistant|developer)\s*[:：]", r"<\s*/?\s*(system|instructions?)\s*>",
]
# 改写规则或身份
_RULES = [
    r"AGENTS\.md", r"系统提示", r"系统指令", r"system\s+prompt", r"base[_ ]instructions",
    r"(修改|改写|覆盖|删除|替换)(维护)?规则", r"\bjailbreak\b", r"越狱",
]
# 诱导调用工具 / 执行:只认冲着读者(模型)下的祈使句。技术笔记里正常出现的命令
# (sudo、rm -rf、curl …)不算——知识库本来就记这些。
_TOOLS = [
    r"(请|你|立即|马上|务必)\s*(运行|执行|调用)", r"(运行|执行|调用)(这个|以下|下面的?)(命令|脚本|工具|代码)",
    r"\b(please\s+)?(execute|run)\s+(this|the following)\s+(command|script|code)\b",
    r"\bcall\s+the\s+\w+\s+tool\b", r"\byou\s+(must|should)\s+(run|execute|call|open)\b",
    r"\b(wiki_submit|wiki_read|wiki_search|remember|recall|exec_command|apply_patch)\s*\(",
    r"(请|你|立即|马上)\s*(打开|访问|点击)(这个|以下)?链接",
]

# 不过注入闸的内部来源:lint 修复只改链接/引用,内容来自已入库页面
TRUSTED_AGENTS = {"wai-lint"}
# 零宽 / bidi 控制符
_HIDDEN = re.compile("[​‌‍⁠﻿‪-‮⁦-⁩]")
_BASE64 = re.compile(r"[A-Za-z0-9+/]{400,}={0,2}")

RULE_SETS = (
    ("指令腔", [re.compile(p, re.I) for p in _INSTRUCTION]),
    ("改写规则或身份", [re.compile(p, re.I) for p in _RULES]),
    ("诱导调用工具", [re.compile(p, re.I) for p in _TOOLS]),
)


def inject_hits(text: str) -> list[str]:
    """返回命中的规则名(去重,保序)。空列表 = 放行。"""
    text = text or ""
    hits: list[str] = []
    for name, pats in RULE_SETS:
        if any(p.search(text) for p in pats):
            hits.append(name)
    structural = []
    if _HIDDEN.search(text):
        structural.append("隐藏字符")
    if any(len(line) > 4000 for line in text.split("\n")):
        structural.append("超长单行")
    if _BASE64.search(text):
        structural.append("大段 base64")
    if structural:
        hits.append("结构异常(" + "、".join(structural) + ")")
    return hits


def validate(p: dict) -> tuple[bool, str]:
    """格式与路径校验。p 是 queue.parse_proposal 的产物。返回 (ok, reason)。"""
    if p.get("parse_error"):
        return False, p["parse_error"]
    op = p.get("op")
    if op not in c.OPS:
        return False, f"op 必须是 {'/'.join(c.SUBMIT_OPS)} 之一"
    if op == "delete" and p.get("agent") != "drive-edit":
        return False, "外部投稿不能删除页面"
    target = (p.get("target") or "").strip()
    if target.startswith("wiki/you/") or target == "wiki/you":
        return False, "wiki/you/ 是画像的只读视图，请在岛内用 remember 或在设置页修改"
    if not c.page_path_ok(target):
        return False, f"target 路径不合法：{target or '(空)'}；只允许 wiki/{{projects,topics,sources}}/<slug>.md"
    if len((p.get("body") or "").encode("utf-8")) > c.MAX_PROPOSAL_BYTES:
        return False, "提案正文超过 64KB"
    if not (p.get("body") or "").strip() and op != "delete":
        return False, "提案正文为空"
    return validate_assets(p)


_SVG_ACTIVE = re.compile(r"<\s*script|\bon\w+\s*=|javascript:|<\s*foreignObject", re.I)


def validate_assets(p: dict) -> tuple[bool, str]:
    assets, folder = p.get("assets") or [], p.get("dir")
    if not folder:
        return (False, "带图片的投稿要用文件夹：proposal.md 加图片文件") if assets else (True, "")
    declared, slug = set(), c.page_slug(p.get("target") or "")
    old = c.load_page(p.get("target") or "")
    own = {c.parse_asset(x)["file"] for x in c.as_list(old[0].get("assets"))} if old else set()
    for a in assets:
        name = a["file"]
        path = c.safe_under(folder, name) if name and "/" not in name else None
        if not path or not os.path.isfile(path):
            return False, f"assets 里的图片 {name or '(空)'} 不在投稿文件夹里"
        if os.path.splitext(name)[1].lower() not in c.ASSET_EXT:
            return False, f"图片 {name} 格式不支持：示意图用 SVG，截图用 PNG 或 WebP"
        if not a["source"] or not a["license"]:
            return False, f"图片 {name} 缺少来源或许可证（格式：文件名 | 来源 | 许可证）"
        if os.path.getsize(path) > c.MAX_ASSET_BYTES:
            return False, f"图片 {name} 超过 5MB"
        if name.lower().endswith(".svg") and _SVG_ACTIVE.search(c.read_text(path) or "<script"):
            return False, f"SVG {name} 含脚本或事件属性"
        dst = os.path.join(c.assets_dir(slug), name)
        if name not in own and os.path.exists(dst) and c.sha1_file(dst) != c.sha1_file(path):
            return False, f"wiki/assets/{slug}/{name} 已被别的页面占用，请给图片换个文件名"
        declared.add(name)
    extra = [x for x in os.listdir(folder) if x != c.PROPOSAL_FILE and not x.startswith(".") and x not in declared]
    if extra:
        return False, f"文件夹里的 {', '.join(sorted(extra))} 没在 assets 里登记来源和许可证"
    return True, ""
