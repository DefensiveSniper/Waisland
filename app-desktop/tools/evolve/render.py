#!/usr/bin/env python3
"""render.py — 渲染注入用的 COOKBOOK.md:「关于你」画像快照 + 常用实体。

由 island 在 app-server 启动时拼到 model instructions 后面(AppServerBridge 侧负责合并)。
首行 `<!-- profile_seq: N -->` 是画像快照对应的历史序号,岛据此做之后的增量同步。

配方手册与「常见连招」两节随配方库一起删除(2026-10-28):做法沉淀只走技能车道,
技能由内核原生加载,不经 COOKBOOK。

用法:
  ./render.py            # 渲染 → ~/.wai/evolve/COOKBOOK.md
  ./render.py --dry      # 只打印,不落盘
"""
from __future__ import annotations

import argparse
import os
import re
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

EVOLVE = os.path.expanduser(os.environ.get("WAI_EVOLVE_ROOT", "~/.wai/evolve"))
OUT = os.path.join(EVOLVE, "COOKBOOK.md")


# ── 「关于你」静态核心块(注入混合策略的「常驻」一半;长尾走 recall 工具)──────────
# 只注入少而稳的高置信事实(身份/沟通/稳定偏好),细节按需 recall,避免上下文堆叠。
PROFILE_INJECT_CAP = 16       # 注入席位(上下文预算;分层实测 16 是丰富度与信噪比的平衡点)
PROFILE_PREF_RESERVE = 4      # 偏好/沟通保底席位:出镜率型置信会把行为偏好挤出榜,配额兜底
PROFILE_INTRA_DEDUP = 0.80    # 选中集内余弦去重线:近义条不重复占席
PROFILE_MIN_SCORE = 0.7       # 置信×新鲜 的门槛:需跨会话复现才达标 → 滤掉一次性噪声
# recall 工具已在 waisland MCP 注册(Phase B,EventKitHTTPServer)→ 注入块可引导模型按需召回。
# (Phase A 期间为 False,避免引用未注册工具;重打包后工具就位,置 True。)
RECALL_TOOL_READY = True
_CAT_LABEL = {"identity": "身份", "preference": "偏好", "communication": "沟通",
              "context": "在做", "tool": "常用", "decision": "决定", "person": "人物"}


def _profile_decay(last_confirmed: str) -> float:
    """新鲜度衰减:30 天内满权,之后线性降,150 天落到地板 0.4。陈旧事实自然跌出注入门槛
    (除非被再确认)——对应设计 §9「遗忘是 feature」。"""
    import datetime as _dt
    try:
        d = _dt.date.fromisoformat(last_confirmed)
    except Exception:
        return 1.0
    days = (_dt.date.today() - d).days
    return 1.0 if days <= 30 else max(0.4, 1.0 - (days - 30) / 120.0)


def _fact_vectors() -> dict:
    """index.sqlite 的 fact 向量(id → vec),供选中集内去重;缺库/空库回 {},选取退化为不去重。"""
    try:
        import profile_graph as pg
        return dict(pg.load_fact_vectors())
    except Exception:
        return {}


def _profile_block(profile: list[dict] | None) -> list[str]:
    """高置信×新鲜的事实 → 注入用的紧凑「关于你」块。空/全低分则返回 []。
    并列按 last_confirmed 新者先(防最老的恒占席);偏好/沟通保底占席;选中集内语义去重。"""
    import datetime as _dt
    scored = []
    for f in profile or []:
        eff = float(f.get("confidence", 0)) * _profile_decay(f.get("last_confirmed", ""))
        if eff >= PROFILE_MIN_SCORE:
            scored.append((eff, f))
    if not scored:
        return []

    def _day(f: dict) -> int:
        try:
            return _dt.date.fromisoformat(f.get("last_confirmed", "")).toordinal()
        except Exception:
            return 0

    scored.sort(key=lambda x: (-x[0], -_day(x[1]), -int(x[1].get("confirmations", 0))))
    vecs = _fact_vectors()

    picked: list[dict] = []

    def _dup(f: dict) -> bool:
        v = vecs.get(f.get("id"))
        if v is None:
            return False
        import profile_graph as pg
        return any(pv is not None and pg.cosine(v, pv) >= PROFILE_INTRA_DEDUP
                   for pv in (vecs.get(p.get("id")) for p in picked))

    for _, f in scored:   # 保底席:行为偏好置信天然偏低,不配额会被观察类事实全数挤出
        if len(picked) >= PROFILE_PREF_RESERVE:
            break
        if f.get("category") in ("preference", "communication") and not _dup(f):
            picked.append(f)
    for _, f in scored:
        if len(picked) >= PROFILE_INJECT_CAP:
            break
        if any(p is f for p in picked) or _dup(f):
            continue
        picked.append(f)
    order = {id(f): i for i, (_, f) in enumerate(scored)}
    picked.sort(key=lambda f: order[id(f)])   # 展示回到分值榜顺序

    # 头部带真实计数:模型被问「有多少条记忆」时可直接从注入块作答,不必(也不能)拿
    # recall 语义检索去数条数——实录 grok-4.5 曾拿元问题查询→空结果→对用户断言 0 条。
    L = [f"## 关于你(WAI 跨会话已了解 · 画像共 {len(profile or [])} 条,此处注入高置信 {len(picked)} 条,主动顺着用)"]
    for f in picked:
        L.append(f"- {_CAT_LABEL.get(f.get('category', ''), '其他')}:{redact(str(f.get('value', '')))}")
    if RECALL_TOOL_READY:
        L.append("更细的(「我的简历」「那个项目」「上次那个」等)随用随取——调用 `recall` "
                 "工具按需检索,不必硬记;指代不清时先 recall 再动手。")
    L.append("")
    return L


# ── 意图与脱敏 ────────────────────────────────────────────────────────────────
# 意图应是可复用的意图,不是请求转录;含多行/链接/绝对路径/IP 的是粘贴块,不会再次命中。
INTENT_MAX = 40
_INTENT_PASTE = re.compile(r"\\n|\n|https?://|/Users/|\d{1,3}(?:\.\d{1,3}){3}")
# 家目录归一对功能无损(shell 与路径解析都认 ~),两类文本都做。
_HOME_RULE = (re.compile(r"/Users/[^/\s\"'`]+"), "~")
# 打码只对自由文本做:脚本与实体路径要能跑能解析,打码会渲染出必错的命令。
# 界用数字前后界非 \b(长号常嵌在标识符里);四段才算 IP,版本号不会被误伤。
_PII_RULES = [
    (re.compile(r"(?<!\d)\d{1,3}(?:[._-]\d{1,3}){3}(?!\d)"), "<ip>"),
    (re.compile(r"\b[\w.+-]+@[\w-]+\.[\w.]{2,}\b"), "<email>"),
    (re.compile(r"(?<!\d)\d{9,}(?!\d)"), "<id>"),
]


def normalize_home(text: str) -> str:
    """功能性文本(实体路径)只做家目录归一,保持可解析。"""
    rx, sub = _HOME_RULE
    return rx.sub(sub, text)


def redact(text: str) -> str:
    """自由文本(意图/画像)脱敏:家目录归一 + IP/邮箱/长数字串打码。
    挡不住中文姓名——那类靠意图闸整条拦下。"""
    text = normalize_home(text)
    for rx, sub in _PII_RULES:
        text = rx.sub(sub, text)
    return text


def intent_reusable(intent: str) -> bool:
    """意图是否值得复用。粘贴块与超长转录不会再命中,只占上下文并带出个人信息。"""
    return bool(intent) and len(intent) <= INTENT_MAX and not _INTENT_PASTE.search(intent)


def render(entities: list[dict] | None = None, profile: list[dict] | None = None,
           profile_seq: int | None = None) -> str:
    """profile:「关于你」大脑事实——渲成置顶的静态核心块。
    profile_seq:读画像**之前**取的历史序号,写成首行注释;岛拼指令时读它当本进程的快照水位,
    之后的变化按 seq 增量同步给会话(先取序号再读画像:中间落进来的写入宁可重发一次,不会漏)。"""
    L = []
    if profile_seq is not None:
        L.append(f"<!-- profile_seq: {int(profile_seq)} -->")
    L += _profile_block(profile)   # 「关于你」置顶(唯一注入者:memories 读路径关闭)
    if entities:
        L.append("## 常用实体(解析「我的××」「那个××」时优先考虑)")
        # 按类型分窗:App 频次天然远高于具体路径(每轮都有焦点 App),纯频次取前 10 会把
        # 路径实体全部挤出;路径恰恰是「我的下载目录」「那个项目」的解析锚点,必须保底可见。
        top_paths = [e for e in entities if e.get("type") == "path"][:6]
        top_apps = [e for e in entities if e.get("type") != "path"][:4]
        for e in top_paths + top_apps:
            kind = "路径" if e.get("type") == "path" else "App"
            L.append(f"- {kind}:`{normalize_home(e['name'])}`(出现 {e['n']} 次)")
    return "\n".join(L)


def write_atomic(path: str, text: str) -> None:
    """同目录完整写临时文件后原子替换，进程中断时保留上一版正式文件。"""

    directory = os.path.dirname(path) or "."
    os.makedirs(directory, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=f".{os.path.basename(path)}.", dir=directory, text=True)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as output:
            output.write(text)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def main():
    ap = argparse.ArgumentParser(description="渲染「关于你」与常用实体 → COOKBOOK.md(注入用)")
    ap.add_argument("--dry", action="store_true")
    ap.add_argument("--out", help="输出路径(默认 ~/.wai/evolve/COOKBOOK.md)")
    args = ap.parse_args()

    # 与 pipeline 的渲染入口取同一组源:少传一个,写出的 COOKBOOK 就静默少一整块。
    import entities as en
    import profile as pfl
    seq = pfl.last_seq()
    profile = pfl.load()
    text = render(entities=en.load(), profile=profile, profile_seq=seq)
    if args.dry:
        print(text)
        return
    out = args.out or OUT
    write_atomic(out, text)
    print(f"渲染画像 {len(profile)} 条(快照序号 {seq})→ {out}")
    if not args.out:
        import memory_summary
        memory_summary.write()


if __name__ == "__main__":
    main()
