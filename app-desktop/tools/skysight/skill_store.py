#!/usr/bin/env python3
"""skill_store.py — learned skill 的**标准化存储 + 信任阶梯状态机**(共享库)。

把 record_distill 蒸馏出的演示技能,落成**主流 Agent Skills 格式**(wai 内核 core-skills
loader 原生可加载),并维护一个「草稿→采纳→验证」的信任阶梯。record_distill.py(产出+置信
晋升)和 skill_score.py(执行成效校验)共用本库。

落盘布局(2026-10-28 起草稿也放在根目录,和已采纳的一样被内核加载;`.drafts/` 只当停用区,
岛启动时把残留在那里、没被停用的 WAI 草稿迁到根目录):
  ~/.wai/evolve/skills/<slug>/SKILL.md            wai loader 原生扫描加载(无论草稿还是已采纳)
  ~/.wai/evolve/skills/<slug>/meta.json           wai 状态机元数据(旁挂,不污染标准 SKILL.md)
  ~/.wai/evolve/skills/<slug>/.history/SKILL.vN.md  每次覆盖前的旧版(文件名不叫 SKILL.md,不会被加载)
  ~/.wai/evolve/skills/learned-skills.jsonl       审计索引(append-only,每次状态变更一行,UI 列表用)

状态(只写在 meta.json,不再靠目录区分;草稿照样被加载,靠用过之后的会话内修订快速迭代):
  draft     模型蒸馏或演示产出
  adopted   用户认可或成效达标
  verified  采纳后执行成效达标 — 最高信任

只有 WAI 自己产的技能(metadata.origin ∈ ORIGINS)能被覆盖或修订;第三方安装的一律只读。

SKILL.md 始终是**标准 frontmatter**(name/description/metadata.short-description),wai 自己的
状态机字段(status/confidence/version/exec 分数/source…)全部放旁挂的 meta.json —— 既让
SKILL.md 100% 合规可移植、又不把内部元数据塞进注入给模型的正文。
"""
from __future__ import annotations

import json
import os
import sys
import re
import shutil
import time
from datetime import datetime, timezone

sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "runtime"))
from learned_paths import learned_dir  # noqa: E402

SKILLS = learned_dir("skills", "WAI_SKILLS_ROOT")
# 停用区:"." 开头,loader 不扫。设置里「停用」一个技能就挪进来(meta.disabled=true);
# 2026-10-28 之前草稿也放这里,岛启动时把没被停用的 WAI 草稿迁回根目录。
DRAFTS = os.path.join(SKILLS, ".drafts")
INDEX = os.path.join(SKILLS, "learned-skills.jsonl")

# 置信晋升门槛:演示证据(事件数)下限。太稀疏的录制不自动晋升。
MIN_EVENTS_FOR_AUTO = 4

# `~/.wai/evolve/skills/` 下三类 skill 的来源标记(写进 SKILL.md frontmatter 的 metadata.origin)。
# **缺省不写 = 第三方安装的传统 skill**,不额外标注;wai 自己产的两类才标。
ORIGIN_PLAYBOOK = "wai-playbook"   # /teach 录制演示蒸馏(record_distill.py)
ORIGIN_EVOLVE = "wai-evolve"       # 历史会话自进化蒸馏(evolve/refine.py)
ORIGINS = {ORIGIN_PLAYBOOK, ORIGIN_EVOLVE}

# 破坏性/不可逆/外发/资金 模式 —— **与 wai 内核 sensitivity.rs 对齐**。命中即该 skill
# **永不自动晋升**(强制人工采纳),因为自动采纳=未经确认就把这套操作注入给模型当可信指引。
DESTRUCTIVE: list[tuple[str, str]] = [
    ("delete", "删除"), ("remove", "移除"), ("erase", "抹除"), ("empty trash", "清倒废纸篓"),
    ("move to trash", "移到废纸篓"), ("clear all", "清空"), ("uninstall", "卸载"),
    ("format", "格式化"), ("reset", "重置"), ("factory", "恢复出厂"), ("wipe", "抹掉"),
    ("删除", "删除"), ("移除", "移除"), ("清空", "清空"), ("抹掉", "抹除"), ("卸载", "卸载"),
    ("格式化", "格式化"), ("重置", "重置"), ("永久删除", "永久删除"), ("清倒", "清倒废纸篓"),
    ("log out", "退出登录"), ("sign out", "退出登录"), ("退出登录", "退出登录"), ("注销", "注销"),
    ("send", "发送"), ("publish", "发布"), ("发送", "发送"), ("发布", "发布"),
    ("pay", "支付"), ("purchase", "购买"), ("place order", "下单"), ("transfer", "转账"),
    ("authorize", "授权"), ("confirm payment", "确认支付"), ("支付", "支付"), ("付款", "付款"),
    ("转账", "转账"), ("汇款", "汇款"), ("下单", "下单"), ("购买", "购买"), ("授权", "授权"),
]


def is_destructive(text: str) -> str | None:
    """命中破坏性模式则返回中文原因,否则 None。对 goal+正文整体小写子串匹配。"""
    hay = (text or "").lower()
    for needle, reason in DESTRUCTIVE:
        if needle in hay:
            return reason
    return None


def now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def slugify(goal: str, fallback: str) -> str:
    """goal → kebab-case ascii slug(≤48);挤不出有意义 ascii(如纯中文 goal)时用 fallback。"""
    s = re.sub(r"[^a-z0-9]+", "-", (goal or "").lower()).strip("-")[:48]
    return s if len(s) >= 3 else fallback


# ── SKILL.md 渲染(标准 Agent Skills frontmatter) ───────────────────────────────
def _yaml_dq(s: str) -> str:
    """YAML 双引号标量:转义反斜杠与双引号,使含 : # 等特殊字符的值合法。"""
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def render_skill_md(name: str, description: str, body: str,
                    *, origin: str | None = None, short: str | None = None) -> str:
    """标准 Agent Skills frontmatter + 正文,wai loader 与任何兼容工具都能解析。

    origin 标出这条 skill 的来源(见 ORIGINS);**缺省不写 = 第三方安装的传统 skill**。
    short 是人读的短标签;不传就不写——截断 description 会从词中间断开,不如没有。"""
    meta = []
    if origin:
        meta.append(f"  origin: {origin}")
    if short:
        meta.append(f"  short-description: {_yaml_dq(short.replace(chr(10), ' ')[:80])}")
    fm = ["---", f"name: {name}", f"description: {_yaml_dq(description[:1024])}"]
    if meta:
        fm.append("metadata:")
        fm += meta
    fm.append("---")
    return "\n".join(fm) + "\n\n" + body.strip() + "\n"


# ── 校验(复刻 .system/skill-creator/scripts/quick_validate.py,不引 pyyaml)────────
_FM_ALLOWED = {"name", "description", "license", "allowed-tools", "metadata"}


def validate_skill_md(text: str) -> tuple[bool, str]:
    """按 Agent Skills 规范校验 SKILL.md 文本。落盘前门控,不合规不写。

    规则与 skill-creator 的 quick_validate.py 一致(顶层键白名单 / name kebab-case ≤64 /
    description 无尖括号且 ≤1024),额外校验 origin 取值。上游脚本依赖 pyyaml,本机无该
    依赖,故用同一套判据的正则实现,不为一次校验引入第三方包。"""
    if not text.startswith("---"):
        return False, "缺少 YAML frontmatter"
    m = re.match(r"^---\n(.*?)\n---", text, re.S)
    if not m:
        return False, "frontmatter 未闭合"
    fm = m.group(1)
    top = set(re.findall(r"^([A-Za-z][A-Za-z0-9_-]*):", fm, re.M))
    extra = top - _FM_ALLOWED
    if extra:
        return False, f"frontmatter 含非法顶层键:{', '.join(sorted(extra))}"
    nm = re.search(r"^name:\s*(.+)$", fm, re.M)
    if not nm:
        return False, "缺少 name"
    name = nm.group(1).strip()
    if not re.match(r"^[a-z0-9-]+$", name):
        return False, f"name 非 kebab-case:{name}"
    if name.startswith("-") or name.endswith("-") or "--" in name:
        return False, f"name 首尾连字符或连续连字符:{name}"
    if len(name) > 64:
        return False, f"name 过长({len(name)} > 64)"
    dm = re.search(r'^description:\s*"(.*)"\s*$|^description:\s*(.+)$', fm, re.M)
    if not dm:
        return False, "缺少 description"
    desc = dm.group(1) if dm.group(1) is not None else dm.group(2)
    if "<" in desc or ">" in desc:
        return False, "description 含尖括号"
    if len(desc) > 1024:
        return False, f"description 过长({len(desc)} > 1024)"
    om = re.search(r"^\s+origin:\s*(\S+)", fm, re.M)
    if om and om.group(1) not in ORIGINS:
        return False, f"origin 取值非法:{om.group(1)}"
    if not text[m.end():].strip():
        return False, "正文为空"
    return True, "ok"


# ── 路径 ────────────────────────────────────────────────────────────────────────
def skill_dir(slug: str, adopted: bool | None = None) -> str:
    """技能目录。草稿与已采纳同在根目录;`adopted` 参数只为老调用方兼容,不再影响位置。"""
    return os.path.join(SKILLS, slug)


def _read_json(path: str) -> dict | None:
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return None


def read_meta(slug: str) -> dict | None:
    """读某 skill 的 meta.json;没有(第三方安装的技能)返回 None。"""
    return _read_json(os.path.join(skill_dir(slug), "meta.json"))


def origin_of(slug: str) -> str | None:
    """技能来源:meta.json 的 origin,缺了再看 SKILL.md frontmatter 的 metadata.origin。"""
    m = read_meta(slug) or {}
    return m.get("origin") or _current_frontmatter(os.path.join(skill_dir(slug), "SKILL.md")).get("origin")


def save_history(d: str, version: int) -> str | None:
    """覆盖前把当前 SKILL.md 存进 .history/SKILL.v<version>.md(文件名不叫 SKILL.md,不会被加载)。"""
    src = os.path.join(d, "SKILL.md")
    if not os.path.isfile(src):
        return None
    hist = os.path.join(d, ".history")
    os.makedirs(hist, exist_ok=True)
    dst = os.path.join(hist, f"SKILL.v{version}.md")
    shutil.copy2(src, dst)
    return dst


# ── 墓碑 ────────────────────────────────────────────────────────────────────────
# ── 写草稿 ──────────────────────────────────────────────────────────────────────
def write_draft(skill: dict, *, source: str, ts: str, event_count: int,
                app: str | None, body: str, origin: str | None = None,
                files: dict[str, str] | None = None) -> str:
    """把蒸馏结果写成草稿 ~/.wai/evolve/skills/<slug>/(status=draft,内核直接加载)。
    同 slug 已存在且是自己产的 → 旧版存进 .history,**version+1 并回到草稿**(重蒸馏的内容要重新
    挣认可,不沿用旧的 adopted 状态)。同名但来源不同(第三方安装或另一类 WAI 产物)→ 拒绝。
    返回写入目录。

    `files` 是随附资源(如 `references/dead-ends.md`),按 Agent Skills 的渐进式披露:
    SKILL.md 只留索引,细节按需加载。**校验不过直接抛 ValueError,不落半成品。**"""
    slug = skill["slug"]
    description = skill.get("description") or skill.get("title") or skill["goal"]
    md = render_skill_md(slug, description, body,
                         origin=origin, short=skill.get("short"))
    ok, why = validate_skill_md(md)
    if not ok:
        raise ValueError(f"SKILL.md 不合规({slug}):{why}")

    prev = read_meta(slug)
    version = (prev.get("version", 0) + 1) if prev else 1
    d = skill_dir(slug)
    # 只能覆盖**自己产的**:蒸馏出的 slug 撞上用户装的第三方 skill 时直接覆盖,等于把人家的
    # skill 毁了。来源不一致 → 拒绝写入,由调用方改名。
    if os.path.isdir(d):
        existing = origin_of(slug)
        if existing != origin:
            raise ValueError(
                f"slug 冲突({slug}):已存在来源为 {existing or '第三方安装'} 的同名 skill,拒绝覆盖")
        save_history(d, (prev or {}).get("version", version - 1))
        for name in os.listdir(d):   # 旧正文与随附资源整份换掉,历史版本与 meta 另行处理
            if name in (".history", "meta.json"):
                continue
            p = os.path.join(d, name)
            shutil.rmtree(p, ignore_errors=True) if os.path.isdir(p) else os.remove(p)
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, "SKILL.md"), "w", encoding="utf-8") as f:
        f.write(md)
    for rel, content in (files or {}).items():
        p = os.path.join(d, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w", encoding="utf-8") as f:
            f.write(content.strip() + "\n")
    meta = {
        "slug": slug,
        "title": skill.get("title", ""),
        "goal": skill.get("goal", ""),
        "status": skill.get("status", "draft"),   # skeleton | draft
        "confidence": skill.get("confidence", "low"),
        "version": version,
        "origin": origin,                          # 与 SKILL.md frontmatter 同源,UI 分类用
        "intent": skill.get("intent", ""),         # 这条 skill 治的意图,成效判据据此取样
        "source": source,
        "ts": ts,
        "event_count": event_count,
        "app": app,
        "promoted_by": None,                       # auto | user | score
        "exec": {"sessions": 0, "ok": 0, "total": 0, "rate": None},
        "needs_refine": False,
    }
    _write_meta(d, meta)
    _append_index(meta)
    return d


def _write_meta(d: str, meta: dict) -> None:
    with open(os.path.join(d, "meta.json"), "w", encoding="utf-8") as f:
        json.dump(meta, f, ensure_ascii=False, indent=2)


def _append_index(meta: dict, adopted: bool | None = None) -> None:
    """追加一行审计索引(SkillStore/UI 读它列表)。path 指向当前 SKILL.md。"""
    os.makedirs(SKILLS, exist_ok=True)
    # 全用 .get:meta 可能来自旧版本或人工编辑,缺一个展示字段不该让整轮 pipeline 崩。
    row = {
        "slug": meta["slug"], "title": meta.get("title", ""), "goal": meta.get("goal", ""),
        "source": meta.get("source", ""), "ts": meta.get("ts", ""),
        "status": meta.get("status", "draft"), "confidence": meta.get("confidence", "low"),
        "version": meta.get("version", 1), "origin": meta.get("origin"),
        "path": os.path.join(skill_dir(meta["slug"]), "SKILL.md"),
    }
    with open(INDEX, "a", encoding="utf-8") as f:
        f.write(json.dumps(row, ensure_ascii=False) + "\n")


# ── 信任阶梯:晋升 / 降级 ─────────────────────────────────────────────────────────
def auto_adopt_ok(meta: dict, body: str) -> str | None:
    """置信晋升(第一层)判据。返回拒绝原因(None=可自动晋升)。
    条件全 AND:status=draft(在线精炼,非离线 skeleton)+ confidence=high + 演示证据足 +
    非破坏性。任一不满足都留待人工采纳或成效校验。"""
    if meta.get("status") != "draft":
        return f"status={meta.get('status')}(仅在线精炼的 draft 可自动晋升)"
    if meta.get("confidence") != "high":
        return f"confidence={meta.get('confidence')}(需 high)"
    if meta.get("event_count", 0) < MIN_EVENTS_FOR_AUTO:
        return f"演示仅 {meta.get('event_count', 0)} 步(需 ≥{MIN_EVENTS_FOR_AUTO})"
    dz = is_destructive((meta.get("goal", "") or "") + " " + (body or ""))
    if dz:
        return f"含破坏性语义({dz})— 强制人工采纳"
    return None


def promote(slug: str, by: str, *, to: str = "adopted") -> bool:
    """晋升:只改 meta 的 status(草稿本来就被加载,不再挪目录)。`by` ∈ auto|user|score|feedback。"""
    d = skill_dir(slug)
    if not os.path.isdir(d):
        return False
    meta = _read_json(os.path.join(d, "meta.json")) or {"slug": slug}
    meta["status"] = to
    meta["promoted_by"] = by
    meta["promoted_at"] = now_iso()
    meta["needs_refine"] = False
    _write_meta(d, meta)
    _append_index(meta)
    return True


def demote(slug: str, reason: str) -> bool:
    """降级:status→draft 并标 needs_refine。技能仍被加载,下次用过之后的会话内修订会改它。"""
    d = skill_dir(slug)
    if not os.path.isdir(d):
        return False
    meta = _read_json(os.path.join(d, "meta.json")) or {"slug": slug}
    meta["status"] = "draft"
    meta["needs_refine"] = True
    meta["demote_reason"] = reason
    meta["demoted_at"] = now_iso()
    _write_meta(d, meta)
    _append_index(meta)
    return True


def _current_frontmatter(path: str) -> dict:
    """读现有 SKILL.md 的 description 与 metadata.origin(不引 pyyaml,只认本库渲染的形状)。"""
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except OSError:
        return {}
    m = re.match(r"^---\n(.*?)\n---", text, re.S)
    if not m:
        return {}
    out = {}
    d = re.search(r'^description:[ \t]*"((?:[^"\\]|\\.)*)"[ \t]*$', m.group(1), re.M) \
        or re.search(r"^description:[ \t]*(.+)$", m.group(1), re.M)
    if d:
        out["description"] = d.group(1).replace('\\"', '"').replace("\\\\", "\\").strip()
    o = re.search(r"^[ \t]+origin:[ \t]*(\S+)", m.group(1), re.M)
    if o:
        out["origin"] = o.group(1).strip("'\"")
    return out


def revise_in_place(slug: str, body: str, *, improvement: str = "", ts: str | None = None) -> dict:
    """**原地修订**一条 WAI 自己产的 skill —— 用过之后在同一会话里发现更好的路径时调用
    (岛内 skill_revise 工具)。区别于 `write_draft` 的重蒸馏:**不降级**,只 version+1、旧版存进
    .history、重置成效分(内容变了要重验),verified 回落 adopted 以重新挣回。
    返回 {ok, status, version, adopted, dir};不存在或不是 WAI 产的 → ok=False。"""
    ts = ts or now_iso()
    d = skill_dir(slug)
    if not os.path.isfile(os.path.join(d, "SKILL.md")):
        return {"ok": False, "reason": "技能不存在"}
    if origin_of(slug) not in ORIGINS:
        return {"ok": False, "reason": "不是 WAI 自己沉淀的技能(第三方安装或系统技能),不能修订"}
    meta = _read_json(os.path.join(d, "meta.json")) or {"slug": slug, "title": slug, "goal": ""}
    status = "adopted" if meta.get("status") == "verified" else meta.get("status", "draft")
    # 沿用现有 frontmatter 的 description/origin:拿 title 顶替 description 会冲掉人工改过的
    # 触发描述,漏传 origin 会让 skill 在 UI 里变成「第三方安装」。
    fm = _current_frontmatter(os.path.join(d, "SKILL.md"))
    description = fm.get("description") or meta.get("title") or meta.get("goal") or slug
    origin = fm.get("origin") or meta.get("origin")
    md = render_skill_md(slug, description, body, origin=origin if origin in ORIGINS else None)
    ok, why = validate_skill_md(md)
    if not ok:
        return {"ok": False, "reason": f"SKILL.md 不合规:{why}"}
    save_history(d, meta.get("version", 1))
    with open(os.path.join(d, "SKILL.md"), "w", encoding="utf-8") as f:
        f.write(md)
    meta.update({
        "slug": slug,
        "status": status,
        "version": meta.get("version", 1) + 1,
        "ts": ts,
        "needs_refine": False,
        "exec": {"sessions": 0, "ok": 0, "total": 0, "rate": None},   # 内容变了 → 成效清零重验
        "revised_at": ts,
        "revision_note": (improvement or "")[:300],
    })
    _write_meta(d, meta)
    _append_index(meta)
    return {"ok": True, "status": status, "version": meta["version"],
            "adopted": status in ("adopted", "verified"), "dir": d}


def migrate_drafts() -> list[str]:
    """把留在 `.drafts/` 的 WAI 草稿挪到根目录(status 保持 draft,从此被加载)。
    只挪 WAI 自己产的、没被用户停用的;第三方技能在那里就是被停用的,不动。
    根目录已有同名的跳过、原地留着,不覆盖也不删。返回挪过去的 slug。岛启动时做同样的事。"""
    moved = []
    try:
        names = sorted(os.listdir(DRAFTS))
    except FileNotFoundError:
        return moved
    for name in names:
        src = os.path.join(DRAFTS, name)
        if name.startswith(".") or not os.path.isdir(src) or os.path.exists(skill_dir(name)):
            continue
        meta = _read_json(os.path.join(src, "meta.json")) or {}
        origin = meta.get("origin") or _current_frontmatter(os.path.join(src, "SKILL.md")).get("origin")
        if origin not in ORIGINS or meta.get("disabled"):
            continue
        shutil.move(src, skill_dir(name))
        moved.append(name)
    return moved


def list_adopted() -> list[dict]:
    """所有已采纳(adopted/verified)skill 的 meta —— skill_score 成效校验的输入。"""
    out = []
    try:
        for name in os.listdir(SKILLS):
            if name.startswith("."):
                continue
            m = _read_json(os.path.join(SKILLS, name, "meta.json"))
            if m and m.get("status") in ("adopted", "verified"):
                out.append(m)
    except FileNotFoundError:
        pass
    return out


def save_meta(slug: str, meta: dict) -> None:
    """回写 meta(成效分数更新等)。"""
    d = skill_dir(slug)
    if os.path.isdir(d):
        _write_meta(d, meta)


if __name__ == "__main__":
    # 简单自检(不写真实库):破坏性词表 + slug + frontmatter 渲染。
    assert is_destructive("点击 删除 按钮")
    assert is_destructive("click the Send button")
    assert not is_destructive("点击 播放")
    assert slugify("在 Music 播放周杰伦", "fb") == "music"
    assert slugify("纯中文目标", "rec-1") == "rec-1"
    md = render_skill_md("music", "在 Music: 搜索并播放", "## 标题\n步骤")
    assert md.startswith("---\nname: music\n")
    _t = time.gmtime  # 占位,避免 time 未使用
    print("skill_store self-check OK")
