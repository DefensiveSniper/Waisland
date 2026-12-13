"""recall.py — 「关于你」的按需召回(embedding 消费端,设计 §7 检索注入)。

注入策略是**混合**,本模块是其中「动态长尾」那一半:
  · 静态核心:render.py 把高置信身份/沟通类事实(少而稳)渲进合并指令,常驻、零检索。
  · 动态长尾:细节(「我的简历」「那个项目」「上次那个」)**平时不进上下文**,模型需要时
    调 recall 工具按 query 取 top-K —— 就是本模块。这样长尾零标准上下文开销,且兑现实体消歧。

之前 embedding「悬空」就缺这一端(没人查向量库)。本模块即缺失的 CONSUMER:
  embed 当轮 query → vindex.search 余弦 top-K → 关联 profile/entities 取回结构化结果。

两种用法:
  · CLI(手测/Swift 工具后端):python3 recall.py --query "我的简历" --k 5  → 打印 JSON
  · import:recall(query, k, kinds) -> list[dict];search() 另回搜不到的旧条目数

换过 embedding 模型而向量库还没重建完时,CLI 在结果里注明有多少条搜不到,并在后台起
pipeline.py --reindex 补齐(它有自己的锁,重复触发无害)。

上游:embed.py(embed query)· vindex.py(检索)· profile.jsonl / entities.jsonl(取回内容)
下游:Phase B 的 waisland MCP `recall` 工具(Process 调本脚本,与 note_skill_run 同范式)
"""
from __future__ import annotations

import argparse
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import embed as eb       # noqa: E402
import profile as pfl    # noqa: E402
import vindex as vx      # noqa: E402

EVOLVE = os.path.expanduser(os.environ.get("WAI_EVOLVE_ROOT", "~/.wai/evolve"))


def _entities_by_id() -> dict:
    """entities.jsonl → {en_<id>: rec};id 规则与 pipeline.build_vector_index 一致。"""
    import hashlib
    out = {}
    p = os.path.join(EVOLVE, "entities.jsonl")
    if os.path.exists(p):
        for line in open(p, encoding="utf-8"):
            line = line.strip()
            if not line:
                continue
            try:
                e = json.loads(line)
            except Exception:
                continue
            eid = "en_" + hashlib.sha1(e["name"].encode("utf-8")).hexdigest()[:10]
            out[eid] = e
    return out


def recall(query: str, k: int = 5, kinds: list[str] | None = None,
           min_score: float = 0.30) -> list[dict]:
    """embed query → 向量库 top-K → 关联内容。embedding 离线/空库 → 返回 [](调用方自然降级)。"""
    return search(query, k, kinds, min_score)[0]


def search(query: str, k: int = 5, kinds: list[str] | None = None,
           min_score: float = 0.30) -> tuple[list[dict], int]:
    """同 recall,另回「搜不到的旧条目数」:维度和这次查询向量不同的条目(换模型前算的)。"""
    query = (query or "").strip()
    if not query:
        return [], 0
    vecs = eb.embed([query])
    if not vecs or not vecs[0]:
        return [], 0
    # 知识库页面块(kind="wiki")归 wiki_search,不混进「关于你」
    exclude = None if kinds else ["wiki"]
    stale = vx.mismatched(len(vecs[0]), kinds=kinds, exclude_kinds=exclude)
    hits = vx.search(vecs[0], top_k=k, kinds=kinds, min_score=min_score, exclude_kinds=exclude)
    if not hits:
        return [], stale
    facts = {f["id"]: f for f in pfl.load()}
    ents = _entities_by_id()
    out = []
    for h in hits:
        if h["kind"] == "fact" and h["id"] in facts:
            f = facts[h["id"]]
            out.append({"kind": "fact", "score": h["score"], "category": f["category"],
                        "key": f["key"], "value": f["value"], "confidence": f.get("confidence")})
        elif h["kind"] == "entity" and h["id"] in ents:
            e = ents[h["id"]]
            out.append({"kind": "entity", "score": h["score"],
                        "name": e["name"], "type": e.get("type", "")})
        else:
            # media/notable(skysight O3 流)与其他自述条目:直接回 text;流条目带原始
            # 日期(「上周看的那个视频」这类查询,日期就是答案的一半)。
            row = {"kind": h["kind"], "score": h["score"], "text": h["text"]}
            if h.get("updated_at"):
                from datetime import datetime, timezone
                row["date"] = datetime.fromtimestamp(
                    h["updated_at"], timezone.utc).astimezone().strftime("%Y-%m-%d")
            out.append(row)
    return out, stale


def _kick_reindex() -> None:
    """后台起一次 pipeline.py --reindex。它有自己的锁,已经在重建时会立刻退出;输出全丢,
    不占住本次调用(岛等的是本进程的 stdout)。"""
    import subprocess
    try:
        subprocess.Popen([sys.executable, os.path.join(HERE, "pipeline.py"), "--reindex", "--quiet"],
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, start_new_session=True)
    except Exception:
        pass


def _main():
    ap = argparse.ArgumentParser(description="按 query 召回「关于你」(embedding 检索)")
    ap.add_argument("--query", required=True)
    ap.add_argument("--k", type=int, default=5)
    ap.add_argument("--kinds", help="逗号分隔:fact,entity,media,notable(默认全部)")
    args = ap.parse_args()
    kinds = [s.strip() for s in args.kinds.split(",")] if args.kinds else None
    res, stale = search(args.query, k=args.k, kinds=kinds)
    if stale:
        # 换过 embedding 模型、向量库还没重建完:这些条目这次搜不到,别让模型当成「没有」
        _kick_reindex()
        note = (f"向量库里有 {stale} 条还是换模型前算的,这次搜不到;已在后台按当前 embedding "
                "模型重建,过几分钟再查。没命中不代表没有这条记忆。")
        print(json.dumps({"hits": res, "note": note}, ensure_ascii=False, indent=1))
        return
    if res:
        print(json.dumps(res, ensure_ascii=False, indent=1))
        return
    # 空结果绝不回裸 []:它曾被模型误读成「记忆为空」并如此告知用户(实录:grok-4.5 拿
    # 元问题 "long term memory facts count" 查询→语义脱靶→断言 0 条,而画像有 42 条)。
    # 空结果自带真实计数与纠偏指引,并区分「语义未命中」与「embedding 离线」两种成因。
    n = len(pfl.load())
    if eb.available():
        note = (f"语义未命中,不等于记忆为空:画像现有 {n} 条,高置信部分已注入系统指令的"
                "「关于你」块(全量在 设置 ▸ 学到的关于我)。本工具是内容语义检索,"
                "回答不了「有多少条/有没有记忆」这类元问题;请换具体内容词重查"
                "(如「简历」「Grok 项目」「上周看的视频」)。")
    else:
        note = f"embedding 服务离线,本次无法语义检索;画像现有 {n} 条,并未丢失。"
    print(json.dumps({"hits": [], "note": note}, ensure_ascii=False))


if __name__ == "__main__":
    _main()
