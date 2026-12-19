#!/usr/bin/env python3
"""O3 回归:skysight media/notables 流 → build_vector_index → vindex/recall。
确定性、不出网(embed 全桩)。直接运行: python3 test_vindex_streams.py
"""
import atexit
import importlib
import json
import os
import sys
import tempfile

_tmp = tempfile.TemporaryDirectory(prefix="vxtest-")
atexit.register(_tmp.cleanup)
TMP = _tmp.name
os.environ["WAI_EVOLVE_ROOT"] = os.path.join(TMP, "evolve")     # 必须在 import 前:模块级定根
os.environ["WAI_SKYSIGHT_ROOT"] = os.path.join(TMP, "sky")
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
# 开发树布局:eval 在仓根 tools/eval(bundle 内才是 ../eval),pipeline 的 import score 靠它
_EVAL_DEV = os.path.abspath(os.path.join(HERE, "..", "..", "..", "tools", "eval"))
if os.path.isdir(_EVAL_DEV):
    sys.path.insert(0, _EVAL_DEV)
os.makedirs(os.environ["WAI_SKYSIGHT_ROOT"], exist_ok=True)

embed = importlib.import_module("embed")
vindex = importlib.import_module("vindex")
pipeline = importlib.import_module("pipeline")
recall = importlib.import_module("recall")

checks = 0


def ok(cond, name):
    global checks
    assert cond, f"FAIL: {name}"
    checks += 1
    print(f"  ok {name}")


# embed 桩:同文本 → 同向量(检索命中确定性);sha256 前 8 字节做 8 维,不同文本
# 向量分散(低维模数构造实测会把不同文本撞成同向,排序并列破坏 top-1 断言)。
def fake_embed(texts, model=None):
    import hashlib
    out = []
    for t in texts:
        d = hashlib.sha256(t.encode("utf-8")).digest()
        out.append([b / 255.0 + 0.01 for b in d[:8]])
    return out


embed.available = lambda: True
embed.signature = lambda: "3|test|stub"
embed.embed = fake_embed

MEDIA = os.path.join(os.environ["WAI_SKYSIGHT_ROOT"], "media.jsonl")
NOTABLES = os.path.join(os.environ["WAI_SKYSIGHT_ROOT"], "notables.jsonl")
with open(MEDIA, "w", encoding="utf-8") as f:
    f.write(json.dumps({"ts": "2026-07-28T02:10:00Z",
                        "text": "《功夫女足》 — 论无厘头喜剧的情感层次"}, ensure_ascii=False) + "\n")
    f.write(json.dumps({"ts": "2026-07-28T02:20:00Z",
                        "text": "《功夫女足》 — 论无厘头喜剧的情感层次"}, ensure_ascii=False) + "\n")  # 同文重复
with open(NOTABLES, "w", encoding="utf-8") as f:
    f.write(json.dumps({"ts": "2026-07-28T06:10:00Z",
                        "text": "微信消息提到交付改到周四"}, ensure_ascii=False) + "\n")

res = pipeline.build_vector_index()
ok(res.get("embedded") == 2, "两流入库(同文重复按 text-hash 去重成一条)")
have = vindex.existing()
ok(any(i.startswith("md_") for i in have) and any(i.startswith("nb_") for i in have),
   "md_/nb_ 条目在库")

hits = vindex.search(fake_embed(["《功夫女足》 — 论无厘头喜剧的情感层次"])[0], top_k=1)
ok(hits and hits[0]["kind"] == "media" and hits[0]["updated_at"] > 0,
   "search 命中 media + 带 updated_at")

out = recall.recall("微信消息提到交付改到周四", k=2)
top = out[0] if out else {}
ok(top.get("kind") == "notable" and top.get("date") == "2026-07-28"
   and "周四" in top.get("text", ""), "recall 兜底分支回 notable + 日期")

res2 = pipeline.build_vector_index()
ok(res2.get("embedded") == 0 and res2.get("pruned") == 0, "幂等:无变化零重算零清理")

# 流轮转(90 天 prune 后行消失)→ want 不含 → prune_except 自动清理
open(MEDIA, "w").close()
res3 = pipeline.build_vector_index()
ok(res3.get("pruned") == 1 and not any(i.startswith("md_") for i in vindex.existing()),
   "流行消失 → 向量随 prune_except 自动清理(生命周期零额外代码)")

print(f"\nALL PASS ({checks} checks)")
