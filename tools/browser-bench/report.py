"""Re-score immutable traces, including partial runs and paired successful trials."""
from collections import Counter
from html import escape
import json
import math
from pathlib import Path
import re
import statistics
import sys

from cases import CASES, check
from engine import TOOLS


def evidence(row, marker=""):
    requests, calls = row["requests"], row["calls"]
    if not any("received" in q for q in requests):
        return None
    emitted = next((i for i, c in enumerate(calls, 1) if c.get("evidence")), None)
    received = next((i for i, q in enumerate(requests, 1)
                     if q.get("received") and q["status"] == 200 and "outputs" in q), None)
    # 同一 exec 中，返回编号之后、发送下一次模型请求之前的调用仍属于脚本。
    after = sum(c["request"] >= received for c in calls) if received else None
    feedback = calls[emitted - 1].get("feedback") if emitted else None
    highlighted = None
    if marker and feedback:
        highlighted = any(marker in line for line in feedback.get("highlights", []))
    return dict(first_call=emitted, first_request=received,
                after_call=len(calls)-emitted if emitted else None, after_request=after, highlighted=highlighted)


def feedback_usage(rows):
    code = [r for r in rows if r["mode"] == "code" and any("fields" in q for q in r["requests"])]
    if not code:
        return {}
    return dict(tasks=len(code),
                sent=sum(any(q.get("feedback") and "outputs" in q for q in r["requests"]) for r in code),
                mentioned=sum(any("structuredContent" in q.get("fields", []) for q in r["requests"]) for r in code),
                mentioned_highlights=sum(any("highlights" in q.get("fields", []) for q in r["requests"]) for r in code),
                highlights=sum(any(c.get("feedback", {}).get("highlights") for c in r["calls"]) for r in code))


def snapshot_tab(call):
    # 点击可能返回弹窗的快照，按实际读取的标签配对。纯文本回执的标签位于宿主头部。
    tab = call.get("feedback", {}).get("tab")
    if tab:
        return tab
    label = re.search(r"^标签:(t\d+)$", call.get("head", ""), re.M)
    return label[1] if label else call["args"].get("tab")


def metrics(row):
    requests = row["requests"]
    sent = [q for q in requests if q["status"] != 0 or "error" in q]
    calls = row["calls"]
    names = Counter(n for req in requests for n in req.get("outputs", []))
    usage = [r.get("usage") or {} for r in requests]
    rereads = Counter(c.get("feedback", {}).get("snapshot") for a, c in zip(calls, calls[1:])
                      if c["name"] == "browser_snapshot" and a["snapshot"] and c["snapshot"]
                      and snapshot_tab(a) == c["args"].get("tab"))
    return dict(rereads=sum(rereads.values()), rereads_changed=rereads["changed"],
                rereads_unchanged=rereads["unchanged"], passed=int(not row["failed"]), seconds=row.get("elapsed"),
                requests=len(sent), turns=sum("outputs" in r for r in requests),
                gateway_seconds=round(sum(q["seconds"] for q in sent), 3) if all("seconds" in q for q in sent) else None,
                tokens=sum(u.get("total_tokens", 0) for u in usage),
                cached=sum(u.get("input_tokens_details", {}).get("cached_tokens", 0) for u in usage),
                output=sum(u.get("output_tokens", 0) for u in usage),
                reasoning=sum((u.get("output_tokens_details") or {}).get("reasoning_tokens", 0) for u in usage),
                calls=len(calls), tool_ms=round(sum(c["ms"] for c in calls), 2),
                opens=sum(c["name"] == "browser_open" for c in calls),
                open_ms=round(sum(c["ms"] for c in calls if c["name"] == "browser_open"), 2),
                screenshots=sum(c["name"] == "browser_screenshot" for c in calls),
                shots=sum(c["snapshot"] for c in calls),
                fill_shots=sum(c["snapshot"] for c in calls if c["name"] == "browser_fill"),
                execs=names["exec"], discovery=names["tool_search"],
                errors=sum(not c["ok"] for c in calls))


def aggregate(rows):
    if not rows:
        return {}
    totals = {}
    for k in rows[0]["metrics"]:
        if k != "seconds":
            values = [r["metrics"][k] for r in rows]
            totals[k] = None if None in values else round(sum(values), 3)
    if any(r["metrics"]["seconds"] is None for r in rows):
        return dict(n=len(rows), **totals, seconds=None, p50=None, p95=None)
    times = sorted(r["metrics"]["seconds"] for r in rows)
    totals["seconds"] = round(sum(times), 3)
    return dict(n=len(rows), **totals, p50=round(statistics.median(times),3),
                p95=times[math.ceil(.95*len(times))-1])


def table(headers, body):
    return '<div><table>' + ''.join('<tr>' + ''.join('<td>'+escape(str(x))+'</td>' for x in row) +
                                   '</tr>' for row in [headers, *body]) + '</table></div>'


def score(path, case):
    row = json.loads(path.read_text())
    row["failed"] = check(case, row)
    row["metrics"] = metrics(row)
    if len(row["requests"]) > 15:
        row["error"] = "达到 15 次模型请求上限"
    if row["failed"]:
        if row.get("status") == "completed":
            row["failure_type"] = "任务断言"
        elif len(row["requests"]) > 15:
            row["failure_type"] = "请求上限"
        elif row.get("error") == "app-server turn timed out":
            row["failure_type"] = "回合超时"
        elif any(r.get("error") or r["status"] >= 400 or (r["status"] == 200 and "outputs" not in r)
                 for r in row["requests"]):
            row["failure_type"] = "网关或传输"
        else:
            row["failure_type"] = "回合异常"
    return row


def report(out):
    data = json.loads((out/"manifest.json").read_text())
    # 测试页修正后必须同时换掉 A、B，保留旧记录供审计。
    corrected = {}
    if (out/"fixture/manifest.json").exists():
        patch = json.loads((out/"fixture/manifest.json").read_text())
        for key in ("model","effort","mode","jobs","binaries","host"):
            if patch[key] != data[key]:
                raise ValueError("incompatible fixture run")
        for case in CASES:
            if all((out/"fixture"/f"{case.key}-{a}.json").exists() for a in "AB"):
                corrected[case.key] = patch["sources"]["fixtures.py"]
    rows = []
    for case in CASES:
        for arm in "AB":
            path = (out/"fixture" if case.key in corrected else out)/f"{case.key}-{arm}.json"
            if not path.exists():
                continue
            row = score(path, case)
            rows.append(row)
    success = Counter(r["case"] for r in rows if not r["failed"])
    paired = [r for r in rows if success[r["case"]] == 2]
    groups = {"all":rows, "paired":paired, "code":[r for r in paired if r["mode"]=="code"],
              "direct":[r for r in paired if r["mode"]=="direct"]}
    retries = []
    for case in CASES:
        if case.key in corrected:
            continue
        paths = [out/"repeat"/f"{case.key}-{arm}.json" for arm in "AB"]
        if not all(p.exists() for p in paths):
            continue
        for path in paths:
            row = score(path, case)
            row["repeat"] = True
            retries.append(row)
    if retries:
        if json.loads((out/"repeat/manifest.json").read_text()) != data:
            raise ValueError("incompatible repeat")
        replaced = {r["case"] for r in retries}
        combined = [r for r in rows if r["case"] not in replaced] + retries
        both = Counter(r["case"] for r in combined if not r["failed"])
        groups["combined"] = combined
        groups["recovered"] = [r for r in combined if both[r["case"]] == 2]
        for mode in ("code", "direct"):
            groups["recovered_"+mode] = [r for r in groups["recovered"] if r["mode"] == mode]
    effective = groups.get("combined", rows)
    matched = groups.get("recovered", paired)
    groups["non_scroll"] = [r for r in matched if r["group"] != "滚动"]
    summary = {name:{arm:aggregate([r for r in subset if r["arm"]==arm]) for arm in "AB"}
               for name,subset in groups.items()}
    markers = {}
    targets = {c.key:c.state for c in CASES}
    for row in rows + retries:
        if (info := evidence(row, targets[row["case"]])) is not None:
            key = ("repeat/" if row.get("repeat") else "") + row["case"]
            markers.setdefault(key, {})[row["arm"]] = info
    changes = {}
    for name in ("paired", "recovered", "non_scroll"):
        if not groups.get(name):
            continue
        by_case = {}
        for row in groups[name]:
            by_case.setdefault(row["case"], {})[row["arm"]] = row["metrics"]
        delta = [pair["B"]["seconds"] - pair["A"]["seconds"] for pair in by_case.values()]
        changes[name] = dict(faster=sum(t < 0 for t in delta), slower=sum(t > 0 for t in delta),
                             median_delta=round(statistics.median(delta),3))
    feedback = {a:feedback_usage([r for r in effective if r["arm"] == a]) for a in "AB"}
    counts = {a:Counter(c["name"] for r in effective if r["arm"]==a for c in r["calls"]) for a in "AB"}
    (out/"traces.json").write_text(json.dumps(rows+retries, ensure_ascii=False, indent=2))
    (out/"summary.json").write_text(json.dumps(dict(summary=summary, counts=counts, manifest=data, corrected=corrected,
                                                   changes=changes, evidence=markers, feedback=feedback),
                                               ensure_ascii=False,indent=2))
    s = """<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>WAI 浏览器工具实测</title><style>body{margin:auto;max-width:1340px;padding:4%;font:16px/1.7 system-ui;color:#17283d}
div{overflow:auto}table{border-collapse:collapse;width:100%;font:14px/1.6 system-ui;font-variant-numeric:tabular-nums}
td{padding:7px;white-space:nowrap;text-align:right;border-bottom:1px solid #e0e6ed}td:first-child{text-align:left}
tr:first-child{background:#edf3f5;font-weight:bold}details{padding:10px 0;border-bottom:1px solid #e0e6ed}
summary{cursor:pointer}pre{white-space:pre-wrap;overflow-wrap:anywhere;padding:12px;background:#f2f6f8}</style>
<h1>WAI 内置浏览器 · 端到端对照</h1>"""
    s += f'<p>{escape(data["model"])} · {escape(data["effort"])} · {data["jobs"]} 个并发任务槽 · A 优化前　B 优化后</p>'
    s += '<p>按任务分别计时，从 turn/start 至 turn/completed。全部任务用于判断通过率，性能比较仅使用双方通过的配对。计时包含网关与工具，排除进程启动、预置标签及事后核验。通道异常可能缺少完整用量。Token 含缓存，每项任务每组仅一次，网络、缓存和推理波动会影响结果。</p>'
    if corrected:
        s += '<p>修正测试页后重新测量的任务为 ' + escape(", ".join(corrected)) + '。首跑统计使用修正后的一对结果，原始测试页记录仅供审计。</p>'
    if retries:
        s += '<p>首跑记录保持原样。传输中断按场景成对复测。补测口径同时替换该场景的两组结果，保留补测失败。补测明细列在末尾。</p>'
    labels = dict(all="首跑", paired="首跑双方通过", code="首跑配对编排", direct="首跑配对直调",
                  combined="含补测", recovered="含补测双方通过", recovered_code="含补测配对编排",
                  recovered_direct="含补测配对直调", non_scroll="非滚动双方通过")
    if len(groups["non_scroll"]) == len(matched):
        del labels["non_scroll"]
    for group, label in [("paired", "首跑"), ("recovered", "含补测"), ("non_scroll", "非滚动任务")]:
        if group not in labels or group not in changes:
            continue
        change = changes[group]
        a,b = summary[group]["A"],summary[group]["B"]
        if a["seconds"] and a["tokens"]:
            s += (f'<p><strong>{label}共 {a["n"]} 对双方通过。</strong> B 比 A 快 {change["faster"]} 项，慢 {change["slower"]} 项。'
                  f'逐项耗时差的中位数为 {change["median_delta"]:+.3f} 秒，累计耗时变化 {b["seconds"]/a["seconds"]-1:+.1%}，'
                  f'总 Token 变化 {b["tokens"]/a["tokens"]-1:+.1%}。</p>')
    keys = 'n passed seconds p50 p95 requests turns tokens cached output calls tool_ms shots screenshots fill_shots rereads execs discovery'.split()
    s += table('样本 组 数量 通过 累计秒 P50秒 P95秒 请求 完整响应 Token 缓存 输出 浏览器调用 工具ms 快照 截图 填写快照 连续重读 exec 搜索工具'.split(),
               [[label,a]+[v[k] if v[k] is not None else "—" for k in keys] for group,label in labels.items()
                for a,v in summary.get(group, {}).items() if v])
    s += '<p>快照按回执出现 RootWebArea 统计。工具时间包含桌面端通信。样本缺少完整计时时，该组耗时显示为 —。失败项的用量为实际收到的完整响应之和。预置标签调用不计数。</p>'
    if matched:
        samples = [g for g in ("recovered" if retries else "paired", "non_scroll") if g in labels]
        s += '<h2>模型请求</h2><p>网关计时从转发请求到收到响应结束。流式输出期间工具可以提前执行，网关耗时和工具耗时有重叠，不能相加。推理 Token 按返回用量中的明细统计。</p>'
        s += table(["样本", "组", "网关请求", "完整响应", "累计网关秒", "输出 Token", "其中推理 Token"],
                   [[labels[g], a, v["requests"], v["turns"], v["gateway_seconds"] if v["gateway_seconds"] is not None else "—",
                     v["output"], v["reasoning"]] for g in samples for a,v in summary[g].items() if v])
        s += '<h2>浏览器调用耗时</h2><p>每项任务用独立浏览器资料。首次打开包含浏览器初始化和页面加载。时间单位为毫秒。</p>'
        s += table(["样本", "组", "打开次数", "打开耗时", "其他调用次数", "其他调用耗时"],
                   [[labels[g], a, v["opens"], round(v["open_ms"], 2), v["calls"] - v["opens"],
                     round(v["tool_ms"] - v["open_ms"], 2)]
                    for g in samples for a,v in summary[g].items() if v])
        s += '<h2>连续重读</h2><p>相邻调用先返回快照，再单独读到同标签快照。按宿主对无障碍树文本的比较结果统计。文本相同仍可能有视觉变化。未比较包括缺少比较字段、首次读取与部分快照。非滚动统计排除整个滚动任务组。</p>'
        s += table(["样本", "组", "重读", "有变化", "相同", "未比较"],
                   [[labels[group], a, v["rereads"], v["rereads_changed"], v["rereads_unchanged"],
                     v["rereads"] - v["rereads_changed"] - v["rereads_unchanged"]]
                    for group in samples for a,v in summary[group].items() if v])
    s += '<h2>逐项比较</h2><p>逐项比较与工具覆盖采用各任务的完整配对，有补测时使用补测的一对结果。耗时差为 B 减 A，仅在双方通过时计算。负数表示 B 用时更短。</p>'
    pairs = []
    for case in CASES:
        trials = [r for r in effective if r["case"] == case.key]
        if len(trials) != 2:
            continue
        a, b = trials
        delta = round(b["metrics"]["seconds"] - a["metrics"]["seconds"], 2) if not a["failed"] and not b["failed"] else "—"
        label = ("补测 · " if a.get("repeat") else "") + a["group"] + " · " + case.key
        pairs.append([label, a["mode"], *[r.get("failure_type", "通过") for r in trials],
                      *[r["metrics"]["requests"] for r in trials], *[r["metrics"]["tokens"] for r in trials],
                      *[r.get("elapsed", "—") for r in trials], delta])
    s += table("任务 模式 A B A请求 B请求 A用量 B用量 A秒 B秒 差值".split(), pairs)
    if any(feedback.values()):
        s += '<h2>Code Mode 反馈</h2><p>按任务计数，包含失败任务。观察执行状态是否出现在已完成的模型请求的工具输出中、脚本是否直接提及 structuredContent、桌面端是否返回过变化摘录。字段名出现无法证明模型依据该字段做了决定。</p>'
        s += table(["组", "已记录脚本字段的任务", "执行状态进入请求", "提及 structuredContent", "提及 highlights", "返回过变化摘录"],
                   [[a, v["tasks"], v["sent"], v["mentioned"], v["mentioned_highlights"], v["highlights"]]
                    for a,v in feedback.items() if v])
    if markers:
        s += '<h2>目标编号的传递与后续操作</h2><p>只统计有独立终态编号的任务。首次返回按浏览器调用序号，首次收到按含编号且模型完成响应的请求序号。返回后调用含同一段脚本的后续动作。收到后调用仅计该请求及之后发起的浏览器操作。空缺表示未观察到。失败任务也列入。</p>'
        matched_keys = {("repeat/" if r.get("repeat") else "") + r["case"] for r in matched}
        comparable = [k for k, pair in markers.items() if k in matched_keys and
                      len(pair) == 2 and all(v["first_request"] is not None for v in pair.values())]
        if comparable:
            regular_cases = {r["case"] for r in groups["non_scroll"]}
            regular = [k for k in comparable if k.split("/")[-1] in regular_cases]
            subsets = [("全部", comparable)]
            if regular and regular != comparable:
                subsets.append(("非滚动", regular))
            s += table(["共同通过并收到编号", "任务对", "A 收到后调用", "B 收到后调用", "A 立即停止", "B 立即停止"],
                       [[name, len(keys), *[sum(markers[k][a]["after_request"] for k in keys) for a in "AB"],
                         *[sum(markers[k][a]["after_request"] == 0 for k in keys) for a in "AB"]]
                        for name, keys in subsets])
        s += '<p>摘录命中表示编号首次出现在浏览器正文时，该次变化摘录也包含编号。缺少结构化反馈或尚未返回编号时显示为 —。</p>'
        s += table("任务 组 首次返回 首次收到 返回后调用 收到后调用 摘录命中".split(),
                   [[key, arm] + [item[k] if item[k] is not None else "—"
                                  for k in ("first_call", "first_request", "after_call", "after_request")]
                    + [{True:"是", False:"否", None:"—"}[item["highlighted"]]]
                    for key, pair in markers.items() for arm, item in sorted(pair.items())])
    s += '<h2>工具覆盖</h2>'+table(["工具","A 次数","B 次数","A 成功","B 成功"],[[n,counts["A"][n],counts["B"][n]]+
        [sum(c["ok"] for r in effective if r["arm"]==a for c in r["calls"] if c["name"]==n) for a in "AB"] for n in sorted(TOOLS)])
    s += '<h2>任务明细</h2><p>每个任务按 A、B 列出。展开查看任务、独立断言、网关响应与页面证据。</p>'
    for r in rows + retries:
        m = r["metrics"]
        result = ", ".join(r["failed"]) or "通过"
        time_label = f'{m["seconds"]} s' if m["seconds"] is not None else "计时未完成"
        s += '<details><summary>'+('补测 · ' if r.get('repeat') else '')+escape(f'{r["group"]} · {r["case"]} · {r["mode"]} · {r["arm"]}　{result}　{time_label}　{m["requests"]} 次请求　{m["tokens"]:,} Token')+'</summary>'
        s += '<p>'+escape(r["task"])+'</p><pre>'+escape(r.get("error") or r["answer"])+'</pre>'
        s += table(["工具","参数","成功","毫秒","快照","宿主反馈"],[[c["name"],json.dumps(c["args"],ensure_ascii=False),c["ok"],c["ms"],c["snapshot"],json.dumps(c.get("feedback",{}),ensure_ascii=False)] for c in r["calls"]])
        s += table(["请求","状态","模型输出","秒","脚本提及字段"],[[i+1,q["status"],q.get("outputs",q.get("error","响应未完成")),q.get("seconds",""),", ".join(q.get("fields",[]))] for i,q in enumerate(r["requests"])])
        s += '<pre>'+escape(json.dumps(r.get("tabs",[]),ensure_ascii=False,indent=2))+'</pre></details>'
    (out/"index.html").write_text(s+"</html>")
    print("paired",summary["paired"])


if __name__ == "__main__":
    report(Path(sys.argv[1]))
