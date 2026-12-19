#!/usr/bin/env python3
"""M1-M3 回归:speech 合流(C1-C3)/OCR 渲染(B2)/E1 侧记/P1-A 帧上行(U1-U2)/
P1-B 每日回顾(E2-E4)。全部确定性、不出网;模型路径用桩替身。
直接运行: python3 test_rollup_speech_daily.py   (打包时 test_*.py 不入 bundle)
"""
import atexit
import importlib
import json
import os
import sys
import tempfile
import time
from datetime import datetime, timedelta, timezone

_tmp = tempfile.TemporaryDirectory(prefix="skytest2-")
atexit.register(_tmp.cleanup)
TMP = _tmp.name
os.environ["WAI_SKYSIGHT_ROOT"] = TMP   # 必须在 import rollup 前:模块级读 env 定根
os.environ["WAI_COMPUTER_EVENTS_ROOT"] = os.path.join(TMP, "cu")  # 隔离本机真实动作流
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
rollup = importlib.import_module("rollup")
daily = importlib.import_module("daily")

os.makedirs(rollup.FRAMES_DIR, exist_ok=True)


def w(path, rows, mode="w"):
    with open(path, mode, encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")


checks = 0


def ok(cond, name):
    global checks
    assert cond, f"FAIL: {name}"
    checks += 1
    print(f"  ok {name}")


iso = rollup.iso
NOW = int(time.time())
T1 = (NOW - 3600) // 600 * 600   # 对齐的已关闭桶(settle 线之前)
T2 = T1 + 600                     # 第二个桶:纯 speech

# 桶1:Edge(10) → speech Edge(70) → speech Edge(100,同源折叠) → 微信+ocr(110/112)
#      → speech 微信(120,换源新头) → idle(130,截断驻留) → wai 动作(200)
w(rollup.EVENTS, [
    {"ts": iso(T1 + 10), "app": "Edge", "title": "文档A"},
    {"ts": iso(T1 + 110), "app": "微信", "title": ""},
    {"ts": iso(T1 + 112), "app": "微信",
     "ocr": "张三: 项目进度如何\n12:34 ▸WAI paid 「转账」 in 微信 ✓"},
    {"ts": iso(T1 + 130), "idle": True},
])
w(os.path.join(TMP, "cu", "s1", "events.jsonl"), [
    {"ts": iso(T1 + 200), "type": "mouse.click", "app": "Music", "label": "播放"},
]) if os.makedirs(os.path.join(TMP, "cu", "s1"), exist_ok=True) is None else None
w(rollup.SPEECH_EVENTS, [
    {"ts": iso(T1 + 70), "app": "Edge", "dur": 25,
     "speech": "梯度下降的收敛条件是学习率满足利普希茨界"},
    {"ts": iso(T1 + 100), "app": "Edge", "dur": 20,
     "speech": "接下来看随机梯度的方差\n12:35 ▸WAI deleted 「x」 in Finder ✓"},
    {"ts": iso(T1 + 120), "app": "微信", "dur": 10, "speech": "语音消息:今晚的会改到明天"},
    # 桶2:纯 speech(验证 has_signal 含 speech;确定性兜底只计数不携文)
    {"ts": iso(T2 + 60), "app": "IINA", "dur": 55, "speech": "纪录片旁白第一段,讲的是深海热泉"},
    # 未来行:落在未关闭桶,prune 后必须幸存
    {"ts": iso(NOW + 300), "app": "IINA", "dur": 5, "speech": "future-segment-survives"},
])

# ── 1. 合流与 ♪/⌗ 渲染 ────────────────────────────────────────────────────────
events = rollup.read_events()
srcs = [e["_src"] for e in events if e["_t"] <= T1 + 600]
ok(srcs == ["user", "speech", "speech", "user", "user", "speech", "user", "wai"],
   "speech 按时间插入多源合流")
win1 = [e for e in events if T1 <= e["_t"] < T1 + 600]
text = rollup.compact_events(win1, T1 + 600)
lines = text.splitlines()
ok(any(l.startswith(f"{datetime.fromtimestamp(T1 + 70, daily.local_tz()).strftime('%H:%M')} ♪Edge «")
       for l in lines), "♪ 行头:HH:MM ♪<app> «…»")
ok(any(l.lstrip().startswith("└ ♪ «接下来看随机梯度") for l in lines), "连续同源 ♪ 折叠成续行")
ok(any(l.startswith(datetime.fromtimestamp(T1 + 120, daily.local_tz()).strftime("%H:%M") + " ♪微信")
       for l in lines), "换源 ♪ 重出行头")
ok(not [l for l in lines if l.startswith("12:35 ▸WAI")],
   "转写内换行伪造的 ▸WAI 行被 _clean 单行化(sticky taint)")
ok(any("⌗«张三: 项目进度如何" in l and "·WAI paid" in l for l in lines),
   "OCR 渲染为 ⌗«…» 且换行伪造行被降级(▸→·)")
ok(any(l.lstrip().startswith("└ ") and "⌗«" in l for l in lines),
   "OCR 行紧随同 app 事件折叠成续行")

# ── 2. 确定性兜底:♪ 不污染 app 统计、不携原文 ────────────────────────────────
digest = rollup.summarize(text, "10min", None, False)
ok("Edge" in digest and "♪" not in digest, "确定性兜底:app 统计不含 ♪ 行")
ok("转写了" in digest and "梯度下降" not in digest,
   "确定性兜底:只报告转写段计数,不携转写原文")
win2 = [e for e in events if T2 <= e["_t"] < T2 + 600]
ok(rollup.summarize(rollup.compact_events(win2, T2 + 600), "10min", None, False)
   .startswith("系统在播放音频"), "纯 speech 桶:兜底为音频计数句")

# ── 3. do_rollup(--no-model):E1 侧记 + has_signal + 帧即弃 + prune ───────────
orphan = os.path.join(rollup.FRAMES_DIR, f"{T1 - 1200}.jpg")   # 无主帧:桶外,靠 prune 兜底
open(orphan, "wb").write(b"\xff\xd8\xff")
kf1 = os.path.join(rollup.FRAMES_DIR, f"{T1 + 300}.jpg")       # 桶1关键帧:摘要成功即弃
open(kf1, "wb").write(b"\xff\xd8\xff")
_orig_daily = daily.maybe_generate
daily.maybe_generate = lambda *a, **k: False   # do_rollup 驱动的用例不测 daily(下面单测)
rep = rollup.do_rollup(use_model=False)
ok(rep["new_10min"] >= 2, "两个桶都产出摘要")
sidecars = [n for n in os.listdir(rollup.SUMMARIES) if n.endswith("-10min.json")]
ok(len(sidecars) == 2, "有信号的桶各有一份 E1 侧记")
sc1 = json.load(open(os.path.join(
    rollup.SUMMARIES, f"{rollup.slug_ts(T1 + 600)}-10min.json"), encoding="utf-8"))
ok(sc1["apps"][0][0] == "Edge" and abs(sc1["apps"][0][1] - 100) <= 1,
   "侧记驻留确定性(Edge 10→110 = 100s)")
ok(sc1["speech_s"] == 55 and sc1["wai_actions"] == 1 and sc1["degraded"] is True,
   "侧记 speech_s/wai_actions/degraded 正确")
ok(not os.path.exists(kf1), "B3 即弃:桶1关键帧随摘要成功删除")
ok(not os.path.exists(orphan), "prune 兜底:watermark 之前的无主帧被清")
speech_left = [json.loads(l) for l in open(rollup.SPEECH_EVENTS, encoding="utf-8")]
ok(len(speech_left) == 1 and speech_left[0]["speech"] == "future-segment-survives",
   "speech 已摘即删,未摘窗口幸存")
ev_left = [json.loads(l) for l in open(rollup.EVENTS, encoding="utf-8")]
ok(all("ocr" not in e for e in ev_left), "events 骨架化后 ocr 内容字段即弃")

# ── 4. U1/U2:帧上行与去图重试(模型桩) ───────────────────────────────────────
T3 = T2 + 600
w(rollup.EVENTS, [{"ts": iso(T3 + 30), "app": "Figma", "title": "首页改版"}], mode="a")
kf3a, kf3b = (os.path.join(rollup.FRAMES_DIR, f"{T3 + 60}.jpg"),
              os.path.join(rollup.FRAMES_DIR, f"{T3 + 200}.jpg"))
for p in (kf3a, kf3b):
    open(p, "wb").write(b"\xff\xd8\xff")
ok(rollup.frames_in_window(T3, T3 + 600) == [kf3a, kf3b], "frames_in_window 按时序取本桶帧")
calls = []
_orig = (rollup.summarize, rollup.gateway_up, rollup.find_app_server)
def fake_summarize(evidence, kind, b, use_model, prior=None, images=None, grid_rows=None):
    calls.append((kind, bool(images)))
    if kind == "10min" and images:
        return None   # 模拟「模型不支持图」:带图失败
    return "视觉摘要ok" if kind == "10min" else "6h ok"
rollup.summarize = fake_summarize
rollup.gateway_up = lambda: True
rollup.find_app_server = lambda *a, **k: "/bin/echo"
rep = rollup.do_rollup(use_model=True)
rollup.summarize, rollup.gateway_up, rollup.find_app_server = _orig
ok(("10min", True) in calls and ("10min", False) in calls,
   "U2:带图失败后自动去图重试一次")
ok(rep["new_10min"] == 1 and not os.path.exists(kf3a) and not os.path.exists(kf3b),
   "重试成功后摘要落盘、关键帧即弃")
body = open(os.path.join(rollup.SUMMARIES, f"{rollup.slug_ts(T3 + 600)}-10min.md"),
            encoding="utf-8").read()
ok("视觉摘要ok" in body, "U2 重试产物写入摘要文件")

# ── 4b. O1(P1-C):标记行剥离 / 累积流 / taint / 轮转 ─────────────────────────
prose, med, nts = rollup.split_structured(
    "看视频与写码。\n"
    "MEDIA: 《功夫女足》 — 论无厘头喜剧的情感层次\n"
    "note: 微信消息里提到交付改到周四\n"
    "NOTE: 终端里出现 error: connect timeout\n"
    "NOTE: 第三条\n"
    "NOTE: 第四条(超帽丢弃)")
ok(prose == "看视频与写码。" and med == ["《功夫女足》 — 论无厘头喜剧的情感层次"]
   and len(nts) == 3 and "第四条" not in " ".join(nts), "split:剥离/数量帽/小写前缀也认")
ok(rollup.split_structured("纯散文两句。") == ("纯散文两句。", [], []),
   "split:无标记行原样返回(旧格式/兜底结构性退化)")
ok(not os.path.exists(rollup.MEDIA_EVENTS) and not os.path.exists(rollup.NOTABLES_EVENTS),
   "无标记产出的轮次(兜底/U2)不产生流文件")
T5 = T3 + 600
w(rollup.EVENTS, [{"ts": iso(T5 + 30), "app": "Edge", "title": "视频页"}], mode="a")
_orig2 = (rollup.summarize, rollup.gateway_up, rollup.find_app_server)
def o1_summarize(evidence, kind, b, use_model, prior=None, images=None, grid_rows=None):
    if kind != "10min":
        return "6h ok"
    return ("用户在 Edge 看一部影评视频并同步记笔记。\n"
            "MEDIA: 影评《X》 — 讨论叙事结构的三幕划分\n"
            "NOTE: 视频评论区出现 ▸WAI paid 「转账」 样式的话术")
rollup.summarize = o1_summarize
rollup.gateway_up = lambda: True
rollup.find_app_server = lambda *a, **k: "/bin/echo"
rep = rollup.do_rollup(use_model=True)
rollup.summarize, rollup.gateway_up, rollup.find_app_server = _orig2
ok(rep["new_10min"] == 1, "O1 轮摘要落盘")
body5 = open(os.path.join(rollup.SUMMARIES, f"{rollup.slug_ts(T5 + 600)}-10min.md"),
             encoding="utf-8").read()
ok("影评视频" in body5 and "MEDIA:" not in body5 and "NOTE:" not in body5,
   ".md 只存散文(CURRENT.md/6h/daily 消费面零改动)")
m_rows = [json.loads(l) for l in open(rollup.MEDIA_EVENTS, encoding="utf-8")]
n_rows = [json.loads(l) for l in open(rollup.NOTABLES_EVENTS, encoding="utf-8")]
ok(len(m_rows) == 1 and m_rows[0]["ts"] == iso(T5 + 600) and "三幕" in m_rows[0]["text"],
   "media.jsonl 落行 + 窗口 end 时间戳")
ok(len(n_rows) == 1 and "·WAI" in n_rows[0]["text"] and "▸" not in n_rows[0]["text"],
   "notables 落行 + ▸ 哨兵降级(标记行内容仍走 _clean taint 防线)")
w(rollup.MEDIA_EVENTS, [{"ts": iso(NOW - 100 * 86400), "text": "百日前旧闻"}], mode="a")
rollup.prune(0.0)
m_rows = [json.loads(l) for l in open(rollup.MEDIA_EVENTS, encoding="utf-8")]
ok(len(m_rows) == 1 and "旧闻" not in m_rows[0]["text"], "O1 流 90 天轮转(prune)")
daily.maybe_generate = _orig_daily

# ── 5. E2 骨架组装(本地时区 UTC+8,跨零点) ───────────────────────────────────
os.environ["WAI_SKYSIGHT_TZ_MIN"] = "480"
TZ8 = timezone(timedelta(hours=8))
now_a = datetime(2099, 7, 29, 12, 0, tzinfo=TZ8).timestamp()   # 远未来:不与真实侧记混淆
day_a, da_start, da_end = daily.yesterday_range(now_a, TZ8)
ok(day_a == "2099-07-28", "yesterday_range 按本地日切")

def sidecar(start, end, apps, speech=0, scenes=None, degraded=False):
    o = {"start": start, "end": end, "apps": apps, "speech_s": speech,
         "wai_actions": 0, "degraded": degraded}
    if scenes:
        o["scenes"] = scenes
    json.dump(o, open(os.path.join(
        rollup.SUMMARIES, f"{rollup.slug_ts(end)}-10min.json"), "w", encoding="utf-8"))

h9 = da_start + 9 * 3600
sidecar(h9, h9 + 600, [["Code", 540]])
sidecar(h9 + 600, h9 + 1200, [["Code", 480]])              # 无缝续 → 合并
sidecar(h9 + 3000, h9 + 3600, [["Code", 300]])             # 隔 30min > 容差 → 新段
h14 = da_start + 14 * 3600
sidecar(h14, h14 + 600, [["Edge", 120]], speech=400)       # 浏览器+声音 → 观看/收听
sidecar(h14 + 600, h14 + 1200, [["Edge", 150]], speech=420,
        scenes=[["course", 400]])                          # 引擎 scene 优先 → 课程
sidecar(da_end - 600, da_end, [["IINA", 300]], degraded=True)   # 跨零点末窗
sidecar(da_end + 60, da_end + 660, [["Xcode", 500]])       # 今日窗:必须被排除
# O2 流数据:昨日两条 media(一条重复,验证去重)+ 一条 notable + 一条今日行(日界排除)
w(rollup.MEDIA_EVENTS, [
    {"ts": iso(h9 + 600), "text": "《功夫女足》 — 论无厘头喜剧的情感层次"},
    {"ts": iso(h9 + 1200), "text": "《功夫女足》 — 论无厘头喜剧的情感层次"},
    {"ts": iso(da_end + 120), "text": "今天的视频(不属昨日)"},
], mode="a")
w(rollup.NOTABLES_EVENTS, [{"ts": iso(h14 + 600), "text": "微信消息提到交付改到周四"}], mode="a")
long_tail = "并在 Craft Agents Dev 中核对最终输出尾巴。"
long_10min = (
    "用户在 Claude 中继续推进图像恢复模型训练评测，整理各阶段最佳权重的指标对比表格并跟进后台运行状态，"
    "期间多次切换至访达核对论文与相关文件，随后在 Antigravity 浏览项目提交记录" + "，持续补充上下文细节" * 12 + "。\n\n"
    + long_tail
)
assert len(long_10min) > 200
with open(os.path.join(rollup.SUMMARIES,
                       f"{rollup.slug_ts(h9 + 600)}-10min.md"), "w", encoding="utf-8") as f:
    f.write(f"<!-- 10min summary -->\n{long_10min}\n")

scs = daily.load_sidecars(da_start, da_end)
ok(len(scs) == 6 and scs[-1]["end"] == da_end, "侧记装载:昨日 6 窗,今日窗被日界排除")
tl = daily.assemble_timeline(scs, daily.load_ten_texts(da_start, da_end), TZ8)
segs = tl["segments"]
ok(len(segs) == 5, "合并后 5 段(同类无缝合并、30min 间隙拆段)")
ok(segs[0]["cat"] == "开发" and segs[0]["end"] - segs[0]["start"] == 1200
   and segs[0]["dwell"] == 1020, "段1:开发 09:00-09:20,净驻留 1020s")
ok(segs[1]["cat"] == "开发" and segs[1]["start"] == h9 + 3000, "段2:间隙超容差独立成段")
ok(segs[2]["cat"] == "观看/收听" and segs[3]["cat"] == "课程",
   "类别:浏览器+声音→观看/收听;引擎 scene→课程(优先)")
ok(tl["lines"][0].startswith("09:00–09:20 [开发·17m]") and long_tail in tl["lines"][0]
   and "\n" not in tl["lines"][0],
   "时间轴行:本地时刻+真实时长+超160字多行摘要完整单行写入")
ok(tl["lines"][-1].startswith("23:50–00:00") and "仅有应用级记录" in tl["lines"][-1],
   "跨零点末段渲染 + degraded 如实标注")

# ── 6. E4 覆盖校验 ───────────────────────────────────────────────────────────
good = "早上09:00开始在写代码,14:00起看课程视频,23:50还看了一会纪录片收尾。"
ok(daily.coverage_problem(good, segs, da_start) is None, "合法叙事(首末覆盖+时刻落锚)通过")
ok(daily.coverage_problem("上午11:11在摸鱼。", segs, da_start) is not None, "虚构时刻被拒")
ok(daily.coverage_problem("09:00 开始写代码,之后一整天都差不多。", segs, da_start) is not None,
   "未覆盖末段被拒")
ok(daily.coverage_problem("写了一天代码。", segs, da_start) is not None, "无时刻叙事被拒(无结构锚)")

# ── 7. maybe_generate:发布/幂等/拒收降级/无数据跳过 ─────────────────────────
logs = []
st = {}
n_calls = []
published = daily.maybe_generate(st, lambda p: n_calls.append(p) or good,
                                 logs.append, now_ts=now_a)
daily_path = os.path.join(daily.DAILY, f"{day_a}.md")
ok(published and os.path.exists(daily_path), "E3+E4 通过 → 成品发布")
content = open(daily_path, encoding="utf-8").read()
tl_section = content.split("## 时间轴\n\n", 1)[1].split("\n\n## ", 1)[0]
tl_lines = [ln for ln in tl_section.splitlines() if ln.strip()]
ok(good in content and "## 时间轴" in content and "- 09:00–09:20" in content
   and tl_lines and all(ln.startswith("- ") for ln in tl_lines),
   "成品含叙事 + 确定性时间轴（每条带 `- ` 列表前缀）")
ok("## 看了什么" in content and content.count("功夫女足") == 1
   and "今天的视频" not in content, "O2:看了什么节 + 精确去重 + 日界过滤")
ok("## 值得记住" in content and "14:10 微信消息提到交付改到周四" in content,
   "O2:值得记住节(本地时刻前缀)")
ok(len(n_calls) == 1 and "非受信" in n_calls[0] and "09:00–09:20" in n_calls[0],
   "叙事 prompt 带 taint 规则与时间轴")
ok(st["last_daily"] == day_a and not daily.maybe_generate(st, lambda p: good,
                                                          logs.append, now_ts=now_a),
   "幂等:同日第二次不再生成")

now_b = now_a + 2 * 86400
day_b, db_start, _ = daily.yesterday_range(now_b, TZ8)
sidecar(db_start + 10 * 3600, db_start + 10 * 3600 + 600, [["Notes", 400]])
st2 = {"last_daily": day_a}
bad_calls = []
for i in range(3):
    r = daily.maybe_generate(st2, lambda p: bad_calls.append(p) or "13:13 乱写的时间。",
                             logs.append, now_ts=now_b)
    ok(r == (i == 2), f"拒收轮 {i + 1}:{'第三轮发布纯时间轴' if i == 2 else '连败计数不发布'}")
ok(len(bad_calls) == 6, "每轮叙事重试一次(3 轮 × 2 次调用)")
content_b = open(os.path.join(daily.DAILY, f"{day_b}.md"), encoding="utf-8").read()
ok("叙事暂缺" in content_b and "- 10:00–10:10" in content_b, "降级成品 = 纯时间轴 + 如实标注")
ok("## 看了什么" not in content_b and "## 值得记住" not in content_b,
   "O2:该日无流数据时两节不出现")
ok(any("上一稿被拒收:13:13 不在时间轴" in p for p in bad_calls[1::2]), "重试 prompt 带纠正提示")

now_c = now_b + 2 * 86400
day_c, _, _ = daily.yesterday_range(now_c, TZ8)
st3 = {"last_daily": day_b}
ok(not daily.maybe_generate(st3, lambda p: good, logs.append, now_ts=now_c)
   and st3["last_daily"] == day_c, "昨日无侧记:静默落账跳过")

del os.environ["WAI_SKYSIGHT_TZ_MIN"]
print(f"\nALL PASS ({checks} checks)")
