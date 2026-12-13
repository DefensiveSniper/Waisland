"""refine.py — 技能蒸馏的模型回合(经后台 app-server → 设置里的蒸馏模型)。

把挣扎后成功的 episode 交给对抗式 prompt(skill_extraction.md),产出一份按 skill-creator
规范的 SKILL.md 草稿,或判定 `SKILL: none`。质量闸:哨兵取全文、剥 frontmatter、代码围栏
成对、「步骤」「验证」两段齐全;不合格丢弃。每轮上限 MAX_PER_RUN 条(模型调用贵且慢)。
也提供后台模型回合的公共入口(run_turn / run_profile_turn),画像固结与知识库共用。
"""
from __future__ import annotations

import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
RUNTIME = os.path.abspath(os.path.join(HERE, "..", "runtime"))
SKYSIGHT = os.path.abspath(os.path.join(HERE, "..", "skysight"))
for path in (HERE, RUNTIME, SKYSIGHT):
    if path not in sys.path:
        sys.path.insert(0, path)
import distill as dz  # noqa: E402
import skill_store as sks  # noqa: E402  — 与 /teach 共用同一套 skill 存储与信任阶梯
from app_server_turn import (find_app_server,  # noqa: E402
                             run_turn as run_app_server_turn,
                             run_turn_result as run_app_server_turn_result)

EVOLVE = os.path.expanduser(os.environ.get("WAI_EVOLVE_ROOT", "~/.wai/evolve"))
MAX_PER_RUN = 2
# 实测(2026-08-24,claude-opus-thinking/effort=high/11.4k prompt):模型「拒蒸」耗时
# 46-78s,真正产出内容的 144s/149s。150s 会系统性掐掉有产出的那些,越值得沉淀越易被杀。
TURN_TIMEOUT_S = 300
REFINE_PROVIDER_PREFIX = "WAI_EVOLVE_REFINE"
PROFILE_PROVIDER_PREFIX = "WAI_SKYSIGHT"


def _provider_runtime(prefix: str, provider_id: str) -> tuple[list[str], str | None, str | None]:
    """从环境读取一组 Provider，返回 app-server overrides、provider id 与模型名。"""
    model = os.environ.get(f"{prefix}_MODEL", "").strip() or None
    # 推理强度是模型级设置,Provider 没配也照发(空 = 不覆盖,用模型自带默认)。
    effort = os.environ.get(f"{prefix}_EFFORT", "").strip()
    effort_ov = [f"model_reasoning_effort={json.dumps(effort)}"] if effort else []
    base = os.environ.get(f"{prefix}_BASE_URL", "").strip()
    if not base:
        return effort_ov, None, model
    wire = os.environ.get(f"{prefix}_WIRE_API", "responses").strip() or "responses"
    overrides = effort_ov + [
        f'model_provider={json.dumps(provider_id)}',
        f'model_providers.{provider_id}.name={json.dumps(provider_id)}',
        f'model_providers.{provider_id}.base_url={json.dumps(base)}',
        f'model_providers.{provider_id}.wire_api={json.dumps(wire)}',
        f"model_providers.{provider_id}.requires_openai_auth=false",
    ]
    if os.environ.get(f"{prefix}_API_KEY", "").strip():
        overrides.append(f'model_providers.{provider_id}.env_key={json.dumps(f"{prefix}_API_KEY")}')
    beta = os.environ.get(f"{prefix}_ANTHROPIC_BETA", "").strip()
    if beta:
        overrides.append(
            f'model_providers.{provider_id}.http_headers={{ "anthropic-beta" = {json.dumps(beta)} }}'
        )
    return overrides, provider_id, model


def _run_turn(prompt: str, app_server_bin: str, prefix: str, provider_id: str, *,
              system_prompt: str | None = None, cache_key: str | None = None) -> str | None:
    """通过指定角色的 Provider 运行一个隔离、只读的后台 turn。"""
    overrides, model_provider, model = _provider_runtime(prefix, provider_id)

    return run_app_server_turn(
        prompt,
        app_server_bin,
        cwd=os.path.expanduser("~"),
        model=model,
        model_provider=model_provider,
        sandbox="read-only",
        config_overrides=overrides,
        timeout=TURN_TIMEOUT_S,
        # 后台排气落到 evolve 自己的目录,不进 ~/.wai/sessions(那是 evolve 的语料扫描源)。
        rollout_dir=os.path.join(EVOLVE, "sessions"),
        # 材料全在 prompt 里,只出文本;输入含会话与屏幕观察内容,不给工具。
        text_only=True,
        system_prompt=system_prompt,
        cache_key=cache_key,
    )


def run_turn(prompt: str, app_server_bin: str, *, system_prompt: str | None = None,
             cache_key: str | None = None) -> str | None:
    """使用“对话模型”执行需要强推理的技能蒸馏。"""
    return _run_turn(prompt, app_server_bin, REFINE_PROVIDER_PREFIX, "evolve_refine",
                     system_prompt=system_prompt, cache_key=cache_key)


def run_turn_detailed(prompt: str, app_server_bin: str, *, system_prompt: str | None = None,
                      cache_key: str | None = None) -> tuple[str | None, str]:
    """同 run_turn,但回传失败细分。压成一个 None 会让「超时」与「模型返回空」不可区分,
    而这两者的处置完全不同:前者该加时重试,后者是上游异常。"""
    overrides, model_provider, model = _provider_runtime(REFINE_PROVIDER_PREFIX, "evolve_refine")
    result = run_app_server_turn_result(
        prompt, app_server_bin, cwd=os.path.expanduser("~"), model=model,
        model_provider=model_provider, sandbox="read-only",
        config_overrides=overrides, timeout=TURN_TIMEOUT_S,
        rollout_dir=os.path.join(EVOLVE, "sessions"), text_only=True,
        system_prompt=system_prompt, cache_key=cache_key)
    if result is None:
        return None, "turn-fail"
    if result.error and "timed out" in result.error.lower():
        return None, "timeout"
    if not (result.text or "").strip():
        # 终态可能仍是 completed —— 别拿上游自述终态当判据,以是否真有正文为准。
        return None, "empty"
    return result.text, "ok"


def run_profile_turn(prompt: str, app_server_bin: str, *, system_prompt: str | None = None,
                     cache_key: str | None = None) -> str | None:
    """使用“后台摘要模型”执行结构化画像事实提取。"""
    return _run_turn(prompt, app_server_bin, PROFILE_PROVIDER_PREFIX, "evolve_profile",
                     system_prompt=system_prompt, cache_key=cache_key)


_NAME_RE = re.compile(r"^\s*NAME:\s*(.+)$", re.M)
_DESC_RE = re.compile(r"^\s*DESCRIPTION:\s*(.+)$", re.M)
_SENTINEL_RE = re.compile(r"^<<<SKILL\.md[ \t]*\n(.*?)^SKILL\.md>>>", re.M | re.S)
_FM_RE = re.compile(r"^---[ \t]*\n(.*?)\n---[ \t]*\n?", re.S)


def _extract_skill_md(answer: str) -> str | None:
    """取模型输出的 SKILL.md 全文。首选哨兵行;模型不守约时退回 ```markdown 块并
    **贪婪**吃到最后一个 ```——正文内嵌代码围栏会让非贪婪匹配提前收口,落成半份正文。"""
    m = _SENTINEL_RE.search(answer)
    if m:
        return m.group(1).strip()
    m = re.search(r"```(?:markdown|md)[ \t]*\n(.*)\n[ \t]*```", answer, re.S)
    return m.group(1).strip() if m else None


def _split_frontmatter(md: str) -> tuple[str, str]:
    """剥掉正文自带的 frontmatter(落盘时 render_skill_md 统一重渲染,不剥会落成双份)。"""
    m = _FM_RE.match(md)
    return (m.group(1), md[m.end():].strip()) if m else ("", md.strip())


def _fm_scalar(fm: str, key: str) -> str:
    m = re.search(rf'^{key}:[ \t]*"(.*)"[ \t]*$', fm, re.M) or re.search(rf"^{key}:[ \t]*(.+)$", fm, re.M)
    return (m.group(1) if m else "").strip().strip("'\"")


def _body_complete(body: str) -> bool:
    """模型自由输出的正文完整性闸:代码围栏成对(奇数=被截断)+ 步骤/验证两段齐全。
    半份正文落成草稿比没有更糟——看着像知识,用起来是坑。"""
    if len(re.findall(r"^\s*```", body, re.M)) % 2:
        return False
    return bool(re.search(r"^##\s*步骤", body, re.M) and re.search(r"^##\s*验证", body, re.M))


def _parse_skill_block(answer: str) -> dict | None:
    """按 skill-creator 规范收一份完整 SKILL.md:哨兵取全文→剥 frontmatter→完整性闸。
    截断或缺段的正文弃用(半份正文落成草稿比没有更糟)。"""
    md = _extract_skill_md(answer)
    fm, body = _split_frontmatter(md) if md else ("", "")
    if body and not _body_complete(body):
        body = ""
    n = _NAME_RE.search(answer)
    name = _fm_scalar(fm, "name") or (n.group(1) if n else "")
    name = re.sub(r"[^a-z0-9-]+", "-", name.strip().strip("`\"'").lower()).strip("-")[:64]
    d = _DESC_RE.search(answer)
    desc = _fm_scalar(fm, "description") or (d.group(1) if d else "")
    desc = desc.strip().replace("<", "(").replace(">", ")")[:1024]   # quick_validate 禁尖括号
    if not name or not desc or not body:
        return None
    return {"name": name, "description": desc, "body": body}


def parse_skill(answer: str | None) -> dict | None:
    """模型回答 → {"skill": …|None}。`SKILL: none` 声明返回 {"skill": None};
    既解析不出技能也没有 none 声明才返回 None(记 parse-fail)。"""
    if answer is None:
        return None
    skill = _parse_skill_block(answer)
    if skill:
        return {"skill": skill}
    # 模型常把 none 写成行内代码/加粗,容忍两侧包裹符。
    if re.search(r"^[\s`*_]*SKILL:\s*none", answer, re.M | re.I):
        return {"skill": None}
    return None


ATTEMPT_LOG = os.path.join(EVOLVE, "distill-attempts.jsonl")


def record_attempt(ep: dict, outcome: str, secs: float, slug: str = "") -> None:
    """一次蒸馏调用的去向落账。这是「更新提案有效率」的唯一数据源——不落账就只能
    回头翻 rollout 反推。O_APPEND 行原子追加(可能有并发写者)。"""
    row = {"ts": sks.now_iso(), "episode_id": ep.get("episode_id", ""),
           "intent": (ep.get("intent_raw") or "")[:60], "app": ep.get("app", ""),
           "outcome": outcome, "secs": secs}
    if slug:
        row["slug"] = slug
    try:
        with open(ATTEMPT_LOG, "a", encoding="utf-8") as handle:
            handle.write(json.dumps(row, ensure_ascii=False) + "\n")
    except OSError:
        pass


def distill_from_episode(ep: dict, app_server_bin: str) -> str:
    """把一条轨迹交给对抗式蒸馏。返回 skill/none 或失败标签(timeout/empty/turn-fail/parse-fail)。"""
    import time
    prompt = dz.build_extraction_prompt(ep)
    started = time.time()
    answer, how = run_turn_detailed(
        prompt,
        app_server_bin,
        system_prompt=dz.build_system_prompt(),
        cache_key="bg-evolve-skill-distill",
    )

    def _done(outcome: str, slug: str = "") -> str:
        record_attempt(ep, outcome, round(time.time() - started, 1), slug)
        return outcome

    if answer is None:
        return _done(how)          # timeout / empty / turn-fail
    parsed = parse_skill(answer)
    if parsed is None:
        return _done("parse-fail")
    skill = parsed.get("skill")
    if not skill:
        return _done("none")
    _append_skill(ep, skill)
    return _done("skill", skill.get("name", ""))


_DEAD_ENDS_RE = re.compile(r"^##+\s*已确认的死路.*$", re.M)
_DEAD_ENDS_REF = "references/dead-ends.md"


def _split_dead_ends(body: str) -> tuple[str, dict]:
    """渐进式披露:死路清单往往比正文还长,拆进 references/,SKILL.md 只留一行索引。"""
    m = _DEAD_ENDS_RE.search(body)
    if not m:
        return body, {}
    head, tail = body[:m.start()].rstrip(), body[m.start():].strip()
    head += (f"\n\n## 已确认的死路\n这台机器上已实测失败的路径见 `{_DEAD_ENDS_REF}`,"
             f"动手前先读,能省掉整轮往返。\n")
    return head, {_DEAD_ENDS_REF: tail}


def _evidence_count(ep: dict) -> int:
    """挣扎证据强度:失败分支数 + 胜出步。喂给 skill_store 的 event_count 门槛,
    语义与录制演示的「事件数」一致——证据越多,这条知识越值得注入。"""
    n = len(ep.get("failed_branches", []))
    return n + (1 if (ep.get("winning") or {}).get("command") else 0)


def _append_skill(ep: dict, skill: dict) -> None:
    """按 Agent Skills 规范落草稿 ~/.wai/evolve/skills/<slug>/(status=draft)。

    草稿直接被内核加载;用过之后由岛在同一会话里发起修订轮迭代它。slug 撞上第三方
    已装 skill 时 write_draft 会拒绝(不覆盖别人的东西),这里记一条日志跳过。"""
    body, files = _split_dead_ends(skill["body"])
    evidence = _evidence_count(ep)
    rec = {
        "slug": skill["name"],
        "title": skill["name"],
        "goal": ep.get("intent_raw", "")[:200],
        "intent": ep.get("intent_norm", ""),
        "description": skill["description"],
        "status": "draft",
        "confidence": "high" if evidence >= 6 else "medium" if evidence >= 3 else "low",
    }
    try:
        sks.write_draft(rec, source=f"evolve:{ep.get('episode_id', '')}",
                        ts=sks.now_iso(), event_count=evidence, app=ep.get("app") or None,
                        body=body, origin=sks.ORIGIN_EVOLVE, files=files)
    except ValueError as e:
        print(f"[refine] 跳过 {skill['name']}: {e}", file=sys.stderr)
