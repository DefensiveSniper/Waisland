"""distill.py — 把一个挣扎→成功 episode 蒸成技能草稿的公共件。

准入判定(worth_distilling)与对抗式 prompt 组装(build_extraction_prompt)。
模型回合与落盘由 refine.py 驱动。
"""
from __future__ import annotations

import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
TEMPLATE = os.path.join(HERE, "skill_extraction.md")


# ── 蒸馏准入 ──────────────────────────────────────────────────────────────────
# 只判「值不值得花一次模型调用」。产不产技能由对抗式蒸馏的模型按标准判。
def worth_distilling(ep: dict) -> tuple[bool, str]:
    """值不值得花一次模型调用。这里只挡明显浪费:意图是原话转录/粘贴块的,喂进去也蒸不出可复用的东西。"""
    import render as rd

    intent = ep.get("intent_raw", "") or ""
    if not rd.intent_reusable(intent):
        return False, "意图是转录/粘贴块,不含可复用的意图"
    if not (ep.get("winning") or {}).get("command"):
        return False, "没有胜出命令"
    return True, ""


sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "runtime"))
from learned_paths import learned_dir  # noqa: E402

SKILL_CREATOR_MD = os.path.join(learned_dir("skills", "WAI_SKILLS_ROOT"), ".system/skill-creator/SKILL.md")


def _desc_spec(path: str = SKILL_CREATOR_MD) -> str:
    """从内核 skill-creator 摘 description 规范段(##### Frontmatter)拼进蒸馏 prompt。
    引用真源防双源漂移;文件缺失/标题改名返回空串,模板内联规则足以兜底。"""
    try:
        text = open(path, encoding="utf-8").read()
    except OSError:
        return ""
    m = re.search(r"^(#{2,6})\s*Frontmatter\s*$", text, re.M | re.I)
    if not m:
        return ""
    level = len(m.group(1))
    rest = text[m.end():]
    nxt = re.search(rf"^#{{1,{level}}}\s", rest, re.M)
    body = (rest[:nxt.start()] if nxt else rest).strip()
    if not body:
        return ""
    return f"内核 skill-creator 的 frontmatter 官方规范(动态摘录,写 DESCRIPTION 以此为准):\n\n{body[:2000]}"


# ── 对抗式蒸馏 prompt ─────────────────────────────────────────────────────────
def _skill_md_description(path: str) -> str:
    """从 SKILL.md frontmatter 摘 description。"""
    try:
        with open(path, encoding="utf-8") as handle:
            head = handle.read(2000)
    except OSError:
        return ""
    m = re.search(r'^description:[ \t]*"?(.*?)"?[ \t]*$', head, re.M)
    return m.group(1).strip() if m else ""


def existing_skill_index(limit: int = 60) -> str:
    """已有 skill 的 slug + description。模型看不到它就无法去重——实测 75 条日志里
    10 个 slug 重复。"""
    try:
        sys.path.insert(0, os.path.abspath(os.path.join(HERE, "..", "skysight")))
        import skill_store as sks
    except ImportError:
        return "(取不到已有 skill 列表)"
    rows = []
    d = sks.SKILLS
    try:
        names = sorted(os.listdir(d))
    except OSError:
        names = []
    for slug in names:
        if slug.startswith(".") or not os.path.isdir(os.path.join(d, slug)):
            continue
        meta_all = sks.read_meta(slug) or {}
        if meta_all.get("superseded_by"):
            continue   # 已被取代的旧产物,别再让模型去「改进」它
        tag = " [草稿]" if meta_all.get("status") == "draft" else ""
        # description 是 skill 的索引字段(何时使用);meta 里常缺,以 SKILL.md
        # frontmatter 为权威。不回退 goal——那是用户原话,不是「何时使用」。
        desc = meta_all.get("description") or _skill_md_description(os.path.join(d, slug, "SKILL.md"))
        rows.append(f"- {slug}{tag} — {str(desc)[:100]}")
    return "\n".join(rows[:limit]) or "(暂无)"


def build_system_prompt() -> str:
    """静态对抗式蒸馏 system prompt（skill_extraction.md + skill-creator frontmatter 规范）。"""
    try:
        base = open(TEMPLATE, encoding="utf-8").read().strip()
    except FileNotFoundError:
        base = "You are an adversarial skill distiller for WAI. Never call tools. Output SKILL.md or SKILL: none."
    spec = _desc_spec()
    return f"{base}\n\n{spec}" if spec else base


def build_extraction_prompt(ep: dict) -> str:
    failed = "\n".join(
        f"  - 试了 {b.get('klass','?')} → 失败({b.get('reason') or '?'}):{(b.get('error') or '')[:120]}"
        for b in ep.get("failed_branches", [])
    ) or "  (无)"
    win = ep.get("winning") or {}
    bundle = (
        f"意图(原话):{ep.get('intent_raw','')}\n"
        f"App:{ep.get('app','')}\n"
        f"挣扎:{ep['struggle']['errors']} 次失败 / {ep['struggle']['slow_roundtrips']} 次慢路往返 / "
        f"原因 {','.join(ep['struggle']['fail_reasons']) or '—'}\n"
        f"失败分支(负知识):\n{failed}\n"
        f"最终胜出({win.get('family','?')}/{win.get('klass','?')}):{win.get('command','')}\n"
    )
    return (f"<episode>\n{bundle}</episode>\n\n"
            f"<existing_skills>\n{existing_skill_index()}\n</existing_skills>")
