"""profile.py — 「学到的关于你」的大脑(设计 §9 personal-semantic memory 的模型固结版)。

这是整套记忆架构里的「大脑」:memories 当传感器(逐会话用模型抽 raw_memory),
evolve 当大脑(跨会话固结成**唯一真相源** profile.jsonl + 治理 + 唯一注入者)。
本模块只管「固结 + 治理」,注入交给 render.py,检索交给 recall.py/vindex.py。

为什么不走确定性正则抽取:自由文本的用户事实(「偏好极简」「在准备简历」)
没有可靠正则可抽,只能交给模型。因此本模块是**模型驱动 + 增量固结**(贴 memories
Phase 2 consolidation 的思路),Provider 不可用则保留水位供下一轮重试。

三道硬约束(不靠模型每轮自觉,防上下文回声/漂移):
  1) 增量 watermark:state['profile_seen'] 记已喂过的 episode,只把**新**原话给模型,
     已固结的不重喂 → 同一观测不会被反复计数(回声放大的第一道闸)。
  2) 置信 = 不同来源会话数(封顶):confidence_for(n);单来源低置信、需跨会话复现才升,
     **封顶**使重复注入/复述无法自我坐实(回声放大的第二道闸)。
  3) 语义去重(embedding):新候选与库内余弦 >τ 视为同一条→并入,不新增近义条
     (措辞变体也并;回声放大的第三道闸)。embedding 离线则退化为 id/字符串去重。

删除(面板/CLI):profile.jsonl 删行 + vindex 抽向量。不留墓碑——再次被固结出来
就再次出现,由上面三道闸自行把关。

唯一写入口 commit():在 profile.lock 里「读当前画像 → 应用改动 → 写回 → 追加历史」。
历史 profile-history.jsonl 只记内容变化(新增 / key 或 value 改动 / 删除),每行带全局递增
seq、精确到秒的时间、来源(remember/distill/consolidate/panel)与来源会话;事实上的 rev 指向
自己最后一次内容事件,事件的 prev_seq 指向同一条的上一次事件。岛按 seq 给各会话做增量同步。

上游:episodes.jsonl(intent_raw 用户原话)· 后续 Phase C 接 memories stage1_outputs.raw_memory
下游:render.py(静态核心块)· vindex.py(产向量)· recall.py(召回)· LearnedSettingsTab(面板)
"""
from __future__ import annotations

import argparse
import contextlib
import fcntl
import hashlib
import inspect
import json
import os
import re
import sys
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import embed as eb        # noqa: E402  — embedding 客户端(语义去重)
import refine as rf       # noqa: E402  — 复用后台 app-server turn 与角色化 Provider 配置
import sensor as sn       # noqa: E402  — Codex memories 传感器产出(stage1 raw_memory)
import vindex as vx       # noqa: E402  — 删一条事实时抽向量

EVOLVE = os.path.expanduser(os.environ.get("WAI_EVOLVE_ROOT", "~/.wai/evolve"))
PROFILE = os.path.join(EVOLVE, "profile.jsonl")
HISTORY = os.path.join(EVOLVE, "profile-history.jsonl")
LOCK = os.path.join(EVOLVE, "profile.lock")
TEMPLATE = os.path.join(HERE, "profile_extraction.md")

MAX_EPISODES_PER_RUN = 50      # 单轮最多喂这么多条新原话(一次模型调用,控 prompt 体积)
DEDUP_THRESHOLD = 0.88         # 语义去重余弦阈值(此线以上自动并入)
DEDUP_GRAY = 0.75              # 灰区下限:近义变体余弦多落在 0.75-0.88 够不着自动线 → 交模型复核
CATEGORIES = {"identity", "preference", "communication", "context", "tool", "decision", "person"}
# remember 能写的类别:身份只认用户原话(见 remember docstring)
REMEMBER_CATEGORIES = CATEGORIES - {"identity"}
SOURCES = {"remember", "distill", "consolidate", "panel"}
# 会话线程 id(UUID 形)。固结证据里混着 episode id(ep-…)与 sky:…,只有这种才算来源会话。
_THREAD_ID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
# 敏感信息硬过滤(prompt 已要求不记,这里再兜一道:模型万一抽了也丢弃)
_SENSITIVE = re.compile(r"密码|密钥|口令|验证码|身份证|银行卡|信用卡|password|secret|token|api[_-]?key", re.I)


# ── 数据流按信任层隔离(安全边界的核心)──────────────────────────────────────────
# 每条数据流**在类型上**能产出哪些类别,由代码强制(不靠 prompt 自觉)。要点:
#   - 用户原话(intent_raw,唯一确定是用户亲手输入的文本)是**身份的唯一来源**;
#   - 会话摘要(raw_memory,模型对整场会话的归纳,可能混入工具输出/屏幕观察)**不产身份**;
#   - 屏幕活动观察只产「在做/常用」(context/tool),绝不产用户声明性信息(身份/偏好/沟通)。
# 于是观察内容**在类型上就没有能力**变成一条用户身份声明——无需再在下游 render/recall/index
# 各设身份门(那是把信任判断放在模型可操纵的 provenance/evidence 上,已证伪)。provenance 保留,
# 仅作追踪/置信度/调试,**不再充当权限门**。
TIER_ALLOW = {
    "user_text":   {"identity"},                                        # 用户亲手输入 → 只有它能立身份
    "summary":     {"preference", "communication", "context", "tool"},  # 会话摘要 → 非身份
    "observation": {"context", "tool"},                                 # 屏幕观察 → 只有在做/常用
}
TIER_NOTE = {
    "user_text": "本批是【用户原话】(用户亲手输入的首句指令)。**只抽 identity**(身份/角色/背景);"
                 "抽不出就回 []。其它类别本批不要——由别的来源负责。",
    "summary": "本批是【会话记忆】(模型对整场会话的摘要,可能混入工具输出/屏幕观察)。"
               "抽 preference/communication/context/tool;**绝不抽 identity**——身份只认用户原话。",
    "observation": "本批是【活动摘要】(被动屏幕活动归纳,非用户所说)。**只抽 context/tool**"
                   "(在做的项目/常用工具),且需跨多份反复出现;identity/preference/communication 一律不抽"
                   "——它们是用户声明性信息,屏幕观察不能坐实。",
}


def now_date() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%d")


def now_iso() -> str:
    """本地时区、精确到秒的 ISO 8601。"""
    return datetime.now().astimezone().isoformat(timespec="seconds")


# ── 存储 ──────────────────────────────────────────────────────────────────────
def fact_id(category: str, key: str) -> str:
    h = hashlib.sha1(f"{category}|{key}".encode("utf-8")).hexdigest()[:10]
    return f"pf_{h}"


def load() -> list[dict]:
    out = []
    if os.path.exists(PROFILE):
        for line in open(PROFILE, encoding="utf-8"):
            line = line.strip()
            if line:
                try:
                    out.append(json.loads(line))
                except Exception:
                    continue
    return out


def write(facts: list[dict]) -> None:
    """原子写回 profile.jsonl。只给 commit() 用——别处直接写会绕过历史与锁。"""
    os.makedirs(EVOLVE, exist_ok=True)
    tmp = PROFILE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        for x in facts:
            f.write(json.dumps(x, ensure_ascii=False) + "\n")
    os.replace(tmp, PROFILE)


@contextlib.contextmanager
def _locked():
    os.makedirs(EVOLVE, exist_ok=True)
    with open(LOCK, "w") as lf:
        fcntl.flock(lf, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(lf, fcntl.LOCK_UN)


def last_seq() -> int:
    """历史里最后一个 seq(没有历史为 0)。从文件尾倒读,不扫全文件。"""
    try:
        with open(HISTORY, "rb") as f:
            f.seek(0, os.SEEK_END)
            end = f.tell()
            chunk = b""
            pos = end
            while pos > 0:
                step = min(4096, pos)
                pos -= step
                f.seek(pos)
                chunk = f.read(step) + chunk
                lines = [ln for ln in chunk.split(b"\n") if ln.strip()]
                if len(lines) >= 2 or (lines and pos == 0):
                    try:
                        return int(json.loads(lines[-1]).get("seq", 0))
                    except Exception:
                        return 0
    except OSError:
        pass
    return 0


def _content(f: dict) -> tuple:
    return (f.get("category"), f.get("key"), f.get("value"))


def _diff_events(before: list[dict], after: list[dict], merged_into: dict[str, str]) -> list[dict]:
    """两版画像之间的内容事件(新增 / 改动 / 删除),按 id 排序保证稳定。"""
    old = {f["id"]: f for f in before}
    new = {f["id"]: f for f in after}
    events = []
    for fid in sorted(set(old) | set(new)):
        a, b = old.get(fid), new.get(fid)
        if a is None:
            events.append({"op": "add", "id": fid, "category": b.get("category"), "key": b.get("key"),
                           "value": b.get("value"), "prev": None, "prev_seq": None})
        elif b is None:
            e = {"op": "delete", "id": fid, "category": a.get("category"), "key": a.get("key"),
                 "value": a.get("value"), "prev": None, "prev_seq": a.get("rev")}
            if fid in merged_into:
                e["merged_into"] = merged_into[fid]
            events.append(e)
        elif _content(a) != _content(b):
            events.append({"op": "update", "id": fid, "category": b.get("category"), "key": b.get("key"),
                           "value": b.get("value"),
                           "prev": {"key": a.get("key"), "value": a.get("value")},
                           "prev_seq": a.get("rev")})
    return events


def commit(mutate, *, source: str, thread: str | None = None, lane: str | None = None,
           title: str | None = None, merged_into: dict[str, str] | None = None,
           thread_of: dict[str, str] | None = None) -> list[dict]:
    """画像唯一写入口。在锁内读当前画像,交给 mutate(拷贝)改,写回并追加内容事件。
    mutate 拿到的是**此刻**的画像,锁外跑完的模型结果要在 mutate 里重新应用,不能整份覆盖。
    thread_of:按事实 id 给事件补来源会话(后台固结用,来源不是调用方)。返回写入的事件。"""
    with _locked():
        before = load()
        after = mutate([dict(f) for f in before])
        events = _diff_events(before, after, merged_into or {})
        if events:
            seq = last_seq()
            ts = now_iso()
            by_id = {f["id"]: f for f in after}
            for e in events:
                seq += 1
                e.update(seq=seq, ts=ts, source=source,
                         thread=(thread_of or {}).get(e["id"], thread), lane=lane, title=title)
                f = by_id.get(e["id"])
                if f is not None:
                    f["rev"] = seq
                    f["updated_at"] = ts
        if events or after != before:
            write(after)
        if events:
            with open(HISTORY, "a", encoding="utf-8") as h:
                for e in events:
                    h.write(json.dumps(e, ensure_ascii=False) + "\n")
    return events


def history(query: str) -> list[dict]:
    """一条记忆的全部内容事件(按 seq 升序)。query 是事实 id 或 key(精确;没有精确命中再按包含)。"""
    rows = []
    try:
        with open(HISTORY, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line:
                    try:
                        rows.append(json.loads(line))
                    except ValueError:
                        continue
    except OSError:
        return []
    q = (query or "").strip()
    hit = [r for r in rows if r.get("id") == q or r.get("key") == q]
    if not hit and q:
        hit = [r for r in rows if q in (r.get("key") or "")]
    return sorted(hit, key=lambda r: r.get("seq", 0))


def forget(fid: str, source: str = "panel") -> None:
    """删一条事实(面板/CLI):删行 + 记一条 delete 事件 + 抽向量。不留墓碑,再被固结出来会重新出现。"""
    commit(lambda fs: [x for x in fs if x.get("id") != fid], source=source)
    try:
        vx.delete([fid])
    except Exception:
        pass


def _index_one(fid: str, key: str, value: str) -> None:
    """把一条事实立刻 embed 进向量库,使其**本会话内**即可被 recall(不必等下轮 pipeline)。"""
    try:
        vecs = eb.embed([f"{key}:{value}"])
        if vecs and vecs[0]:
            vx.upsert([{"id": fid, "kind": "fact", "text": f"{key}:{value}", "vec": vecs[0]}])
    except Exception:
        pass


def remember(category: str, key: str, value: str, thread: str | None = None,
             lane: str | None = None, title: str | None = None) -> str | None:
    """显式记一条事实(`remember` 工具后端,**模型可自主调用**)。校验 + 敏感过滤;
    已存在则更新刷新,新建 0.8 起评,立刻入向量库。返回 fact_id;非法/敏感/身份则 None。
    thread/lane/title 是调用方会话(岛按 MCP 地址认出来的),进 provenance 与历史事件。

    **身份边界**:`identity` 类**一律拒绝**——remember 是模型可自主调用的工具,「调工具」≠「用户
    确认」(被动上下文可诱导模型 remember(identity) 洗白伪造身份;CLI 参数同样不是用户凭证)。身份
    只由**真实用户原话**经 distill 的 user_text 流坐实。将来若接**真正由 Swift 用户操作触发**的确认
    入口,再单开一条可信写路(而非靠工具调用/CLI 参数自我声明身份)。"""
    category, key, value = (category or "").strip(), (key or "").strip(), (value or "").strip()
    if category not in REMEMBER_CATEGORIES or not key or not value:
        return None
    if sn.is_thread_memory_disabled(thread):
        return None
    if _SENSITIVE.search(key) or _SENSITIVE.search(value):
        return None
    fid = fact_id(category, key)
    today = now_date()
    origin = (thread or "").strip() or "remember"

    def _apply(facts: list[dict]) -> list[dict]:
        existing = next((f for f in facts if f.get("id") == fid), None)
        if existing:
            prov = sorted(set(existing.get("provenance", [])) | {origin})
            existing.update(value=value, last_confirmed=today, source="remember",
                            confidence=max(float(existing.get("confidence", 0)), 0.8),
                            provenance=prov, confirmations=len(prov))
        else:
            facts.append({"id": fid, "category": category, "key": key, "value": value,
                          "confidence": 0.8, "confirmations": 1, "source": "remember",
                          "first_seen": today, "last_confirmed": today, "provenance": [origin]})
        return facts

    commit(_apply, source="remember", thread=thread or None, lane=lane or None, title=title or None)
    _index_one(fid, key, value)
    return fid


# ── 置信度:不同来源会话数的函数,封顶(回声防线之二)────────────────────────
def confidence_for(n_sources: int) -> float:
    return round(min(0.55 + 0.12 * max(0, n_sources - 1), 0.96), 3)


# ── 模型固结 ──────────────────────────────────────────────────────────────────
def _gather(state: dict, episodes: list[dict]) -> tuple[dict, list[str], list[str], list[str]]:
    """按信任层把三条数据流**分离**成 tiers(安全边界:观察内容在类型上产不出身份)。返回
    (tiers, new_ep_ids, new_thread_ids, new_sky_files),tiers={tier: [item]};
    item={id,text},id 作 provenance(thread_id / episode_id / sky:文件名)。"""
    state["profile_sensor_seen"] = sorted(sn.upgrade_seen(set(state.get("profile_sensor_seen", []))))
    new_sensor = sn.load_new(set(state["profile_sensor_seen"]))
    summary_items = [{"id": r["thread_id"], "text": "【会话记忆】" + (r["raw_memory"] or "").strip()[:1500]}
                     for r in new_sensor]

    disabled_ids, disabled_paths = sn.disabled_memory_threads()
    ep_seen = set(state.get("profile_seen", []))
    new_eps = [e for e in episodes if e.get("episode_id") and e["episode_id"] not in ep_seen
               and (e.get("intent_raw") or "").strip()
               and (e.get("thread_id") or "") not in disabled_ids
               and not sn.is_path_disabled(e.get("session_path"), disabled_paths)][-MAX_EPISODES_PER_RUN:]
    # intent_raw = 唯一「确定是用户亲手输入」的文本 → 身份只从这条流抽,且**不再按 sensor 覆盖跳过**
    # (它现在是身份的唯一来源,不是 summary 的兜底)。覆盖率有限(仅首句指令),宁可漏也不从摘要/
    # 观察伪造身份;日后可扩为读全部真实 user message(见方案 constraint 3)。
    user_text_items = [{"id": e["episode_id"],
                        "text": "【用户原话】[" + (e.get("app") or "?") + "] " + (e["intent_raw"] or "").strip()[:200]}
                       for e in new_eps]

    sky_items, sky_files = _gather_skysight(state)
    tiers = {"user_text": user_text_items, "summary": summary_items, "observation": sky_items}
    return tiers, [e["episode_id"] for e in new_eps], [r["key"] for r in new_sensor], sky_files


sys.path.append(os.path.join(HERE, "..", "runtime"))
from learned_paths import learned_dir  # noqa: E402

SKY_SUMMARIES = os.path.join(learned_dir("skysight", "WAI_SKYSIGHT_ROOT"), "summaries")
MAX_SKY_PER_RUN = 8


def _gather_skysight(state: dict) -> tuple[list[dict], list[str]]:
    """第三类观测:skysight 6h 活动摘要(被动活动记忆的长弧线)。对齐 codex
    SkysightMemoryInstructions:活动摘要只是**观察性证据**——只有跨多份摘要反复出现的
    稳定模式才配入档,单次出现不提档(该规则写在 profile_extraction.md,与语义去重的
    provenance 计数天然配合:重复出现 → confirmations 增长 → confidence 上升)。
    watermark 按文件名(state.profile_skysight_seen),不重复消费;skysight 关闭/目录
    缺失 → 空手而归,整条链路无感。"""
    seen = set(state.get("profile_skysight_seen", []))
    try:
        files = sorted(f for f in os.listdir(SKY_SUMMARIES) if f.endswith("-6h.md"))
    except FileNotFoundError:
        return [], []
    fresh = [f for f in files if f not in seen][-MAX_SKY_PER_RUN:]
    items, consumed = [], []
    for f in fresh:
        consumed.append(f)   # 空/坏文件也记已读,不反复重试
        try:
            body = open(os.path.join(SKY_SUMMARIES, f), encoding="utf-8").read()
        except OSError:
            continue
        body = re.sub(r"^<!--.*?-->\n", "", body, flags=re.S).strip()
        if body and body != "(idle)":
            items.append({"id": "sky:" + f, "text": "【活动摘要】" + body[:800]})
    return items, consumed


def _profile_system_prompt() -> str:
    try:
        with open(TEMPLATE, encoding="utf-8") as template_file:
            return template_file.read().strip()
    except FileNotFoundError:
        return ("You are WAI's user profile consolidator. Never call tools. "
                "Output ONLY a JSON array of durable user facts in Simplified Chinese, or [].")


def _call_profile_turn(prompt: str, app_server_bin: str, *,
                       system_prompt: str, cache_key: str) -> str | None:
    # 兼容测试里只接 (prompt, app_server_bin) 两个位置参数的桩函数。
    fn = rf.run_profile_turn
    params = inspect.signature(fn).parameters
    accepts_kw = (
        "system_prompt" in params
        or any(p.kind == inspect.Parameter.VAR_KEYWORD for p in params.values())
    )
    if accepts_kw:
        return fn(prompt, app_server_bin, system_prompt=system_prompt, cache_key=cache_key)
    return fn(prompt, app_server_bin)


def _build_prompt(items: list[dict], tier: str) -> str:
    """构建单一数据流的动态输入 prompt（静态规则位于 system prompt）。

    不携带全局 KNOWN：历史 observation/summary 事实若进入 user_text prompt，会绕过本轮
    items 的数据流隔离。已有事实的去重与置信合并统一留给下方确定性代码处理。
    """
    obs_txt = "\n".join(f"{i + 1}. {it['text']}" for i, it in enumerate(items))
    # 逐数据流的允许类别在此声明(仅为提示模型省力);**真正的强制在 _parse 的 allow 参数**(代码级)。
    allow = "/".join(sorted(TIER_ALLOW.get(tier, CATEGORIES)))
    return (f"# 本批数据流限制（严格；解析层另有代码级强制丢弃）\n"
            f"{TIER_NOTE.get(tier, '')}\n"
            f"只抽这些类别:{allow}\n\n"
            f"# 本批观测（编号供 evidence 引用）\n{obs_txt}")


def _parse(answer: str | None, allow: set) -> list[dict] | None:
    """从模型回答里抠出 JSON 数组(容忍代码围栏/前后解释)。`allow`=本数据流允许的类别集合——
    **代码级 allowlist(安全边界的真正强制点)**:类别不在 allow 内一律丢弃,不靠模型自觉;
    于是观察流即便被诱导输出 identity,也进不了合并逻辑。返回 None 表示调用或结构失败，
    调用方不得推进该数据流的 watermark；合法空数组返回 []。"""
    if not answer:
        return None
    m = re.search(r"\[.*\]", answer, re.S)
    if not m:
        return None
    try:
        arr = json.loads(m.group(0))
    except Exception:
        return None
    if not isinstance(arr, list):
        return None
    out = []
    for x in arr:
        if not isinstance(x, dict):
            continue
        cat, key, val = x.get("category", ""), (x.get("key") or "").strip(), (x.get("value") or "").strip()
        if cat not in allow or not key or not val:
            continue   # allow ⊆ CATEGORIES:非法类别 / 本流不许的类别 一并丢弃
        if _SENSITIVE.search(key) or _SENSITIVE.search(val):
            continue   # 敏感信息硬过滤
        ev = x.get("evidence") or []
        ev = [int(i) for i in ev if isinstance(i, (int, float, str)) and str(i).isdigit()]
        out.append({"category": cat, "key": key[:24], "value": val[:160], "evidence": ev})
    return out


def _embed_map(texts: list[str]) -> dict[str, list[float]]:
    """批量 embed,返回 {text: vec};离线返回空 dict(调用方退化为 id 去重)。"""
    uniq = sorted(set(t for t in texts if t))
    if not uniq:
        return {}
    vecs = eb.embed(uniq)
    if not vecs or len(vecs) != len(uniq):
        return {}
    return dict(zip(uniq, vecs))


def _cos(a: list[float], b: list[float]) -> float:
    import math
    if not a or not b or len(a) != len(b):
        return -1.0
    dot = sa = sb = 0.0
    for x, y in zip(a, b):
        dot += x * y; sa += x * x; sb += y * y
    return dot / math.sqrt(sa * sb) if sa and sb else -1.0


# ── 灰区复核:近义对交模型判「同一事实」(embedding 阈值判不动的带)──────────────
DEDUP_SYSTEM_PROMPT = """You adjudicate semantic duplicates for WAI's user profile store. Never call tools.

Each numbered pair A/B contains two facts about the user whose embedding similarity fell in the grey zone. Decide whether they are wording variants of the SAME fact:
- `same` (safe to merge without losing information): different phrasing or detail level of the same fact; duplicate records of the same project, tool, or habit.
- `diff` (must keep both): distinct tools, projects, or habits (even in the same domain); one names a single tool while the other lists multiple tools (merging loses info); one states what tool is used while the other states a usage rule. When uncertain, choose `diff`.

Output ONLY a valid JSON array with no explanation or markdown fences, e.g.:
[{"i":1,"v":"same"},{"i":2,"v":"diff"}]"""
_DEDUP_BATCH = 25


def _adjudicate_same(pairs: list[tuple[dict, dict]], app_server_bin: str) -> list[bool]:
    """灰区对批量裁决;调用失败或裁决缺失一律按 diff(保守保留,绝不错并)。"""
    out = [False] * len(pairs)
    for b0 in range(0, len(pairs), _DEDUP_BATCH):
        chunk = pairs[b0:b0 + _DEDUP_BATCH]
        lines = [f"{n}. A({a['category']}/{a['key']}): {a['value']}\n"
                 f"   B({b['category']}/{b['key']}): {b['value']}"
                 for n, (a, b) in enumerate(chunk, 1)]
        ans = _call_profile_turn(
            "\n".join(lines),
            app_server_bin,
            system_prompt=DEDUP_SYSTEM_PROMPT,
            cache_key="bg-evolve-profile-dedup",
        )
        m = re.search(r"\[.*\]", ans or "", re.S)
        try:
            arr = json.loads(m.group(0)) if m else []
        except Exception:
            arr = []
        for x in arr if isinstance(arr, list) else []:
            if isinstance(x, dict) and x.get("v") == "same":
                i = x.get("i")
                if isinstance(i, int) and 1 <= i <= len(chunk):
                    out[b0 + i - 1] = True
    return out


def distill(state: dict, episodes: list[dict], app_server_bin: str) -> dict:
    """一轮增量固结:新原话 → 模型抽事实 → 语义去重并入 → 写 profile.jsonl。
    返回摄取/失败/新增/合并统计。纯增量,幂等；失败的数据流不推进 watermark。"""
    res = {"fed": 0, "consumed": 0, "failed": 0, "added": 0, "merged": 0,
           "facts": 0, "sensor": 0}
    tiers, new_ep_ids, new_thread_ids, new_sky = _gather(state, episodes)
    res["sensor"] = len(new_thread_ids)
    if not any(tiers.values()):
        res["facts"] = len(load())
        return res
    res["fed"] = sum(len(v) for v in tiers.values())

    facts = load()
    by_id = {f["id"]: f for f in facts}

    # 逐数据流独立提取:每流单独一次模型调用 + 代码级 allowlist(_parse 的 allow)。
    # 安全边界的核心:evidence 只能索引**本流**的 item —— 观察流即便被诱导输出 identity 也被
    # allowlist 丢弃,且它伪造的 evidence 编号也只指向观察项、无从蹭到会话/命令项。
    collected: list[tuple[dict, list[str]]] = []   # [(cand, ev_ids)]
    successful_tiers: set[str] = set()
    profile_system = _profile_system_prompt()
    for tier, items in tiers.items():
        if not items:
            continue
        parsed = _parse(
            _call_profile_turn(
                _build_prompt(items, tier),
                app_server_bin,
                system_prompt=profile_system,
                cache_key="bg-evolve-profile",
            ),
            TIER_ALLOW[tier],
        )
        if parsed is None:
            res["failed"] += 1
            continue
        successful_tiers.add(tier)
        res["consumed"] += len(items)
        for c in parsed:
            ev_ids = [items[i - 1]["id"] for i in c["evidence"] if 1 <= i <= len(items)]
            if not ev_ids:
                ev_ids = [items[-1]["id"]]   # 模型没引用就归到本流最近一条(仍在本流内)
            collected.append((c, ev_ids))

    # 语义去重的向量:库内现有事实 value + 本轮候选 value 一起 embed(离线则空)
    emap = _embed_map([f["value"] for f in facts] + [c["value"] for c, _ in collected])

    today = now_date()
    # 本轮决定的改动按顺序记成操作;模型调用期间别的会话可能写过画像,落盘时在锁内重放到最新画像上。
    ops: list[tuple[str, object, list[str]]] = []

    def _apply(c: dict, ev_ids: list[str], target: dict | None) -> None:
        if target is not None:
            prov = sorted(set(target.get("provenance", [])) | set(ev_ids))
            target["provenance"] = prov
            target["confirmations"] = len(prov)
            target["confidence"] = confidence_for(len(prov))
            target["last_confirmed"] = today
            ops.append(("merge", target["id"], list(ev_ids)))
            res["merged"] += 1
        else:
            fid = fact_id(c["category"], c["key"])
            prov = sorted(set(ev_ids))
            f = {"id": fid, "category": c["category"], "key": c["key"], "value": c["value"],
                 "confidence": confidence_for(len(prov)), "confirmations": len(prov),
                 "source": "distill", "first_seen": today, "last_confirmed": today,
                 "provenance": prov}
            facts.append(f); by_id[fid] = f
            ops.append(("add", dict(f), prov))
            res["added"] += 1

    # 语义去重:精确 id 没命中,再看是否与某条现有事实语义重复。>=阈值直接并;
    # 灰区攒成一批交模型复核(pending),裁 same 才并——阈值判不动的近义变体在这层收口。
    pending: list[tuple[dict, list[str], dict]] = []
    for c, ev_ids in collected:
        target = by_id.get(fact_id(c["category"], c["key"]))
        gray = None
        if target is None and emap:
            cv = emap.get(c["value"])
            best, best_s = None, DEDUP_GRAY
            for f in facts:
                if f.get("category") != c["category"]:
                    continue   # 类型边界:context/tool 等观察事实绝不能合并、强化 identity
                s = _cos(cv, emap.get(f["value"], []))
                if s > best_s:
                    best, best_s = f, s
            if best is not None and best_s >= DEDUP_THRESHOLD:
                target = best
            else:
                gray = best
        if target is None and gray is not None:
            pending.append((c, ev_ids, gray))
            continue
        _apply(c, ev_ids, target)

    if pending:
        same = _adjudicate_same([(c, g) for c, _, g in pending], app_server_bin)
        for (c, ev_ids, g), ok in zip(pending, same):
            _apply(c, ev_ids, g if ok else None)

    def _replay(fresh: list[dict]) -> list[dict]:
        by = {f["id"]: f for f in fresh}
        for kind, payload, ev_ids in ops:
            if kind == "merge":
                t = by.get(payload)
                if t is None:
                    continue   # 期间被删了:不替它复活
                prov = sorted(set(t.get("provenance", [])) | set(ev_ids))
                t.update(provenance=prov, confirmations=len(prov),
                         confidence=confidence_for(len(prov)), last_confirmed=today)
                continue
            f = dict(payload)
            t = by.get(f["id"])
            if t is not None:   # 期间同 key 被 remember 写过:只并证据,不覆盖它的正文
                prov = sorted(set(t.get("provenance", [])) | set(f["provenance"]))
                t.update(provenance=prov, confirmations=len(prov), last_confirmed=today)
            else:
                fresh.append(f)
                by[f["id"]] = f
        return fresh

    added_from = {}
    for kind, payload, prov in ops:
        if kind == "add":
            added_from[payload["id"]] = next((p for p in prov if _THREAD_ID.match(p)), None)
    if ops:
        commit(_replay, source="distill", lane="background", thread_of=added_from)
    # 三 watermark:episode 按 episode_id、传感器按「线程号@抽取时的更新时间」、skysight 按文件名 ——
    # 各自不重复消费(回声防线之一)
    consumed_ep_ids = new_ep_ids if "user_text" in successful_tiers else []
    consumed_thread_ids = new_thread_ids if "summary" in successful_tiers else []
    consumed_sky = new_sky if "observation" in successful_tiers else []
    state["profile_seen"] = sorted(set(state.get("profile_seen", [])) | set(consumed_ep_ids))
    state["profile_sensor_seen"] = sorted(
        set(state.get("profile_sensor_seen", [])) | set(consumed_thread_ids))
    state["profile_skysight_seen"] = sorted(
        set(state.get("profile_skysight_seen", [])) | set(consumed_sky))
    res["facts"] = len(facts)
    return res


# ── 存量合并(维护命令)────────────────────────────────────────────────────────
def consolidate(app_server_bin: str) -> dict:
    """把库里已堆积的近义条清一遍:同类别余弦达自动线直接并,灰区交模型复核,聚簇并入幸存者。
    裁决耗时长,采用「快照上裁决 → 重载后应用」压并发写覆盖窗;被并 id 同步抽出向量库。"""
    snapshot = load()
    emap = _embed_map([f["value"] for f in snapshot])
    if not emap:
        return {"error": "embedding 离线,无法语义合并"}
    autos: list[tuple[str, str]] = []
    gray_pairs: list[tuple[dict, dict]] = []
    for i in range(len(snapshot)):
        for j in range(i + 1, len(snapshot)):
            a, b = snapshot[i], snapshot[j]
            if a["category"] != b["category"]:
                continue   # 类型边界与增量去重同一条铁律
            s = _cos(emap.get(a["value"], []), emap.get(b["value"], []))
            if s >= DEDUP_THRESHOLD:
                autos.append((a["id"], b["id"]))
            elif s >= DEDUP_GRAY:
                gray_pairs.append((a, b))
    same = _adjudicate_same(gray_pairs, app_server_bin) if gray_pairs else []
    edges = autos + [(a["id"], b["id"]) for (a, b), ok in zip(gray_pairs, same) if ok]

    removed: list[str] = []
    merges: list[tuple[dict, list[dict]]] = []
    merged_into: dict[str, str] = {}
    counts = {"before": 0}

    def _merge(facts: list[dict]) -> list[dict]:
        # 在锁内对**最新**画像聚簇:模型裁决期间落进来的并发写(remember/distill)保留在场
        counts["before"] = len(facts)
        parent = {f["id"]: f["id"] for f in facts}

        def _find(x: str) -> str:
            while parent[x] != x:
                parent[x] = parent[parent[x]]; x = parent[x]
            return x

        for a, b in edges:
            if a in parent and b in parent:
                ra, rb = _find(a), _find(b)
                if ra != rb:
                    parent[ra] = rb
        clusters: dict[str, list[dict]] = {}
        for f in facts:
            clusters.setdefault(_find(f["id"]), []).append(f)
        for members in clusters.values():
            if len(members) == 1:
                continue
            # 幸存者:remember 优先 > 确认多 > 确认新 > 正文长(信息量);证据全并给它
            surv = max(members, key=lambda f: (f.get("source") == "remember",
                                               f.get("confirmations", 0),
                                               f.get("last_confirmed", ""),
                                               len(f.get("value", ""))))
            prov = sorted({p for f in members for p in f.get("provenance", [])})
            conf = max([confidence_for(len(prov))] + [float(f.get("confidence", 0)) for f in members])
            surv.update(provenance=prov, confirmations=len(prov),
                        confidence=round(min(conf, 0.96), 3),
                        first_seen=min(f.get("first_seen", "") or surv.get("first_seen", "") for f in members),
                        last_confirmed=max(f.get("last_confirmed", "") for f in members))
            if any(f.get("source") == "remember" for f in members):
                surv["source"] = "remember"
            merges.append((surv, [f for f in members if f is not surv]))
            for f in members:
                if f is not surv:
                    removed.append(f["id"])
                    merged_into[f["id"]] = surv["id"]
        gone = set(removed)
        return [f for f in facts if f["id"] not in gone]

    commit(_merge, source="consolidate", lane="background", merged_into=merged_into)
    if removed:
        try:
            vx.delete(removed)
        except Exception:
            pass
    return {"before": counts["before"], "after": counts["before"] - len(removed),
            "gray": len(gray_pairs), "auto": len(autos),
            "report": [(s["key"], [m["key"] for m in ms]) for s, ms in merges]}


# ── CLI(手测)────────────────────────────────────────────────────────────────
def _main():
    ap = argparse.ArgumentParser(description="profile 大脑:固结/查看/删除/记忆「关于你」")
    ap.add_argument("cmd", nargs="?", choices=["remember"],
                    help="remember:从 stdin 读 JSON({category,key,value,thread?,lane?,title?})记一条"
                         "(identity 类会被拒)")
    ap.add_argument("--show", action="store_true", help="打印当前 profile.jsonl")
    ap.add_argument("--forget", metavar="ID", help="删一条事实(不留墓碑,再被固结出来会重新出现)")
    ap.add_argument("--source", default="panel", choices=sorted(SOURCES),
                    help="--forget 的来源(默认 panel = 用户在设置里删)")
    ap.add_argument("--history", metavar="ID_OR_KEY", help="打印一条记忆的全部改动(JSON 数组,按 seq 升序)")
    ap.add_argument("--seq", action="store_true", help="打印历史里最后一个 seq")
    ap.add_argument("--consolidate", action="store_true",
                    help="存量语义合并(清一遍近义堆积;需 embedding 与模型在线)")
    args = ap.parse_args()

    if args.consolidate:
        app_server_bin = rf.find_app_server(HERE)
        if not app_server_bin:
            print("wai-app-server 不可用,跳过。")
            return
        lockf = open(os.path.join(EVOLVE, ".lock"), "w")
        try:
            fcntl.flock(lockf, fcntl.LOCK_EX | fcntl.LOCK_NB)   # 与 pipeline 同一把锁,避免互踩
        except OSError:
            print("evolve pipeline 正在跑,稍后再试。")
            lockf.close()
            return
        try:
            r = consolidate(app_server_bin)
        finally:
            lockf.close()
        if r.get("error"):
            print(r["error"])
            return
        print(f"存量合并:{r['before']} -> {r['after']} 条(自动 {r['auto']} 对 · 灰区 {r['gray']} 对)")
        for surv_key, member_keys in r["report"]:
            print(f"  存「{surv_key}」 ← {' | '.join(member_keys)}")
        return

    if args.cmd == "remember":
        try:
            payload = json.load(sys.stdin)
        except Exception:
            payload = {}
        fid = remember(payload.get("category", ""), payload.get("key", ""), payload.get("value", ""),
                       thread=payload.get("thread"), lane=payload.get("lane"), title=payload.get("title"))
        print(fid or "")   # 空 = 失败或身份被拒(Swift 侧据此报错)
        return
    if args.forget:
        forget(args.forget, source=args.source)
        print(f"已遗忘 {args.forget}")
        return
    if args.history:
        print(json.dumps(history(args.history), ensure_ascii=False))
        return
    if args.seq:
        print(last_seq())
        return
    if args.show:
        for f in sorted(load(), key=lambda x: (-x.get("confidence", 0))):
            print(f"  [{f['category']:<13}] {f['key']}: {f['value']}  "
                  f"(置信 {f['confidence']} · {f['confirmations']} 来源 · {f['id']})")
        return

    # 默认:跑一轮固结
    app_server_bin = rf.find_app_server(HERE)
    if not app_server_bin:
        print("wai-app-server 不可用,跳过。")
        return
    state_path = os.path.join(EVOLVE, "state.json")
    state = json.load(open(state_path, encoding="utf-8")) if os.path.exists(state_path) else {}
    eps = [json.loads(l) for l in open(os.path.join(EVOLVE, "episodes.jsonl"), encoding="utf-8")
           if l.strip()] if os.path.exists(os.path.join(EVOLVE, "episodes.jsonl")) else []
    r = distill(state, eps, app_server_bin)
    json.dump(state, open(state_path, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
    print(f"固结完成:喂 {r['fed']} 条原话 · 新增 {r['added']} · 并入 {r['merged']} · 共 {r['facts']} 条事实")


if __name__ == "__main__":
    _main()
