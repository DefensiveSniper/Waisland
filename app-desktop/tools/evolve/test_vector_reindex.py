#!/usr/bin/env python3
"""换 embedding 模型后的向量库重建:逐批写入、断点续、独立锁、recall 注明搜不到的旧条目。
确定性、不出网(embed 全桩)。直接运行: python3 test_vector_reindex.py
"""
import atexit
import contextlib
import fcntl
import importlib
import io
import json
import os
import sys
import tempfile

_tmp = tempfile.TemporaryDirectory(prefix="reindex-test-")
atexit.register(_tmp.cleanup)
TMP = _tmp.name
os.environ["WAI_EVOLVE_ROOT"] = os.path.join(TMP, "evolve")     # 必须在 import 前:模块级定根
os.environ["WAI_SKYSIGHT_ROOT"] = os.path.join(TMP, "sky")
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
_EVAL_DEV = os.path.abspath(os.path.join(HERE, "..", "..", "..", "tools", "eval"))
if os.path.isdir(_EVAL_DEV):
    sys.path.insert(0, _EVAL_DEV)
os.makedirs(os.environ["WAI_EVOLVE_ROOT"], exist_ok=True)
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


# ── 真实 embed() 按 BATCH 切批 ───────────────────────────────────────────────
sizes = []
real_once = embed._embed_once
embed._embed_once = lambda texts, model: (sizes.append(len(texts)) or [[1.0]] * len(texts))
embed._enabled = lambda: True
out = embed.embed([f"t{i}" for i in range(70)])
ok(sizes == [32, 32, 6] and len(out) == 70, "embed 按 32 条一批逐批请求")
embed._embed_once = lambda texts, model: None
ok(embed.embed(["a", "b"]) is None, "任一批失败整体返回 None")
embed._embed_once = real_once


# ── 桩:两个「模型」,维度不同 ─────────────────────────────────────────────────
def vec(text, dim):
    import hashlib
    d = hashlib.sha256(text.encode("utf-8")).digest()
    return [b / 255.0 + 0.01 for b in d[:dim]]


state = {"dim": 8, "sig": "8|old|model-a", "fail_after": None, "calls": 0}


def fake_embed(texts, model=None):
    state["calls"] += 1
    if state["fail_after"] is not None and state["calls"] > state["fail_after"]:
        return None
    return [vec(t, state["dim"]) for t in texts]


embed.available = lambda: True
embed.signature = lambda: state["sig"]
embed.embed = fake_embed
embed.BATCH = 2

EVOLVE = os.environ["WAI_EVOLVE_ROOT"]
with open(os.path.join(EVOLVE, "profile.jsonl"), "w", encoding="utf-8") as f:
    for i in range(3):
        f.write(json.dumps({"id": f"pf_{i}", "category": "preference", "key": f"偏好{i}",
                            "value": f"第 {i} 条偏好", "confidence": 0.8}, ensure_ascii=False) + "\n")
with open(os.path.join(EVOLVE, "entities.jsonl"), "w", encoding="utf-8") as f:
    for name in ("Xcode", "Safari"):
        f.write(json.dumps({"name": name, "type": "app", "n": 3}) + "\n")
with open(os.path.join(os.environ["WAI_SKYSIGHT_ROOT"], "media.jsonl"), "w", encoding="utf-8") as f:
    f.write(json.dumps({"ts": "2026-10-20T02:10:00Z", "text": "一段讲向量检索的视频"},
                       ensure_ascii=False) + "\n")

res = pipeline.build_vector_index()
ok(res["embedded"] == 6 and vindex.get_meta("embed_sig") == "8|old|model-a", "首次建库,记下指纹")

# ── 换成 4 维的新模型:recall 先看到 6 条搜不到 ─────────────────────────────
state.update(dim=4, sig="4|new|model-b", calls=0)
rows, stale = recall.search("第 1 条偏好", k=3)
ok(stale == 6 and rows == [], "recall 数出换模型前算的条目")

kicked = []
recall._kick_reindex = lambda: kicked.append(1)
sys.argv = ["recall.py", "--query", "第 1 条偏好"]
buf = io.StringIO()
with contextlib.redirect_stdout(buf):
    recall._main()
printed = json.loads(buf.getvalue())
ok(kicked == [1] and "6 条" in printed["note"] and printed["hits"] == [],
   "recall 注明搜不到的条数并在后台触发重建")

# ── 重建写了一批就断:进度留下,指纹不换 ─────────────────────────────────────
state.update(fail_after=1, calls=0)
res = pipeline.build_vector_index()
pending = json.loads(vindex.get_meta("embed_sig_pending"))
ok(res.get("partial") and res["embedded"] == 2, "写完第一批后断开,标记 partial")
ok(pending["sig"] == "4|new|model-b" and pending["ids"] == ["pf_0", "pf_1"], "画像先写,进度按新指纹记下")
ok(vindex.get_meta("embed_sig") == "8|old|model-a", "没写完不换指纹")

# ── 续跑:只补剩下的 4 条,写完换指纹、清进度 ──────────────────────────────
state.update(fail_after=None, calls=0)
res = pipeline.build_vector_index()
ok(res["embedded"] == 4 and not res.get("partial"), "续跑只补没写的条目")
ok(vindex.get_meta("embed_sig") == "4|new|model-b" and vindex.get_meta("embed_sig_pending") is None,
   "全部写完换上新指纹,清掉进度")
rows, stale = recall.search("偏好1:第 1 条偏好", k=1)   # 桩向量只认同文
ok(stale == 0 and rows and rows[0].get("key") == "偏好1", "重建后 recall 命中")

res = pipeline.build_vector_index()
ok(res["embedded"] == 0 and not res.get("rebuilt"), "指纹一致时不重算")

# ── 另一个进程正在重建时直接跳过 ─────────────────────────────────────────────
with open(pipeline.INDEX_LOCK, "w") as lk:
    fcntl.flock(lk, fcntl.LOCK_EX | fcntl.LOCK_NB)
    res = pipeline.build_vector_index()
ok(res.get("skipped") == "另一个进程正在重建向量库", "向量库锁被占时跳过")

print(f"\n{checks} checks passed")
