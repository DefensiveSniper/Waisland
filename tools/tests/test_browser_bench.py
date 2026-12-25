import http.client
import io
import json
import os
import sys
import tempfile
import unittest
import urllib.request
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "browser-bench"))
from cases import CASES, GROUPS, check
from engine import EFFORT, MODEL, ROOT, TOOLS, execute, gateway, tool_outputs
from fixtures import PAGES, sites
from report import aggregate, evidence, feedback_usage, metrics, report


class BrowserBenchTests(unittest.TestCase):
    def test_gateway_marks_truncated_stream_despite_http_success(self):
        class TruncatedStream(io.BytesIO):
            status = 200
            headers = {"Content-Type": "text/event-stream"}

            def __iter__(self):
                raise http.client.IncompleteRead(b"")

        config = dict(base_url="https://gateway.invalid", WAI_LOCAL_API_KEY="test")
        requests = []
        body = json.dumps(dict(model=MODEL, reasoning=dict(effort=EFFORT), input=[]))
        with patch("engine.urllib.request.urlopen", return_value=TruncatedStream()):
            with gateway(config, requests, "") as (port, token):
                client = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                try:
                    client.request("POST", "/v1/responses", body, {"Authorization": "Bearer " + token})
                    response = client.getresponse()
                    self.assertEqual(response.status, 200)
                    response.read()
                finally:
                    client.close()
        self.assertEqual(requests[0]["error"], "IncompleteRead")
        self.assertNotIn("outputs", requests[0])

    def test_feedback_delivery_and_script_mentions_are_independent(self):
        row = dict(mode="code", requests=[dict(outputs=["exec"], fields=[]),
                                          dict(outputs=["message"], fields=[], feedback=True)],
                   calls=[dict(feedback=dict(highlights=["item"]))])
        self.assertEqual(feedback_usage([row]), dict(tasks=1, sent=1, mentioned=0, mentioned_highlights=0, highlights=1))
        row["requests"] = [dict(outputs=["exec"], fields=["structuredContent","highlights"]), dict(feedback=True)]
        self.assertEqual(feedback_usage([row]), dict(tasks=1, sent=0, mentioned=1, mentioned_highlights=1, highlights=1))
        self.assertFalse(feedback_usage([dict(row, mode="direct")]))

    def test_gateway_duration_excludes_blocked_requests_and_includes_retries(self):
        row = dict(calls=[], elapsed=3.2, failed=[], requests=[
            dict(status=0, seconds=0.32, error="URLError"),
            dict(status=200, seconds=2.42, outputs=["exec"],
                 usage=dict(output_tokens=180, output_tokens_details={"reasoning_tokens":120})),
            dict(status=0)])
        result = metrics(row)
        self.assertEqual((result["requests"], result["turns"], result["gateway_seconds"]), (2, 1, 2.74))
        self.assertEqual((result["output"], result["reasoning"]), (180, 120))
        del row["requests"][0]["seconds"]
        totals = aggregate([dict(metrics=result), dict(metrics=metrics(row))])
        self.assertIsNone(totals["gateway_seconds"])
        self.assertEqual(totals["seconds"], 6.4)

    def test_incomplete_turn_has_no_elapsed_time(self):
        row = dict(requests=[], calls=[], failed=["turn"])
        group = aggregate([{"metrics": metrics(row)}, {"metrics": metrics(dict(row, elapsed=3, failed=[]))}])
        self.assertEqual((group["n"], group["passed"]), (2, 1))
        for key in ("seconds", "p50", "p95"):
            self.assertIsNone(group[key])

    def test_rereads_follow_the_returned_tab_and_actual_snapshots(self):
        def read(tab, state=None, ok=True):
            return dict(name="browser_snapshot", args={"tab":tab}, ok=ok, ms=1,
                        snapshot=ok, feedback={"tab":tab, "snapshot":state})

        popup = dict(name="browser_click", args={"tab":"t1"}, ok=True, ms=1,
                     snapshot=True, head="已点击 e1\n标签:t2\n网址:about:blank")
        calls = [popup, read("t1"), read("t1", "changed"), read("t1", "unchanged"),
                 read("t1", "partial"), read("t1", ok=False), read("t1")]
        result = metrics(dict(calls=calls, requests=[], failed=[]))
        self.assertEqual(result["rereads"], 3)
        self.assertEqual(result["rereads_changed"], 1)
        self.assertEqual(result["rereads_unchanged"], 1)
        popup.update(feedback={"tab":"t2"})
        self.assertEqual(metrics(dict(calls=[popup, read("t2")], requests=[], failed=[]))["rereads"], 1)

    def test_evidence_counts_only_tool_outputs_and_completed_requests(self):
        marker = "DEMO-492"
        self.assertNotIn(marker, tool_outputs([dict(type="message", content=marker),
                                              dict(type="custom_tool_call", input=marker)]))
        for kind in ("function_call_output", "custom_tool_call_output"):
            self.assertIn(marker, tool_outputs([dict(type=kind, output=[dict(type="input_text", text=marker)])]))
        row = dict(requests=[dict(status=200, outputs=["exec"], received=False),
                             dict(status=502, received=True), dict(status=0, received=True)],
                   calls=[dict(request=1, evidence=True), dict(request=1, evidence=False)])
        self.assertEqual(evidence(row, marker), dict(first_call=1, first_request=None, after_call=1,
                                                     after_request=None, highlighted=None))
        row["requests"][2].update(status=200, outputs=["exec"])
        row["calls"].append(dict(request=3, evidence=False))
        row["calls"][0]["feedback"] = {"highlights":["- text: " + marker]}
        self.assertEqual(evidence(row, marker), dict(first_call=1, first_request=3, after_call=2,
                                                     after_request=1, highlighted=True))
        row["calls"][0]["feedback"] = {"snapshot":"partial"}
        self.assertFalse(evidence(row, marker)["highlighted"])

    def test_matrix(self):
        self.assertEqual(len(CASES), 3 * len(GROUPS))
        self.assertEqual(len({c.key for c in CASES}), 33)
        self.assertEqual(TOOLS, {"browser_" + t for c in CASES for t in c.required.split()})
        for case in CASES:
            if case.page and not case.page.startswith("https://"):
                self.assertIn(case.page, PAGES)
            self.assertTrue(check(case, dict(calls=[], status="completed", answer=case.answer)))

    def test_frames_use_distinct_origins(self):
        with sites() as origin:
            fetch = urllib.request.build_opener(urllib.request.ProxyHandler({})).open
            with fetch(origin + "/frame") as response:
                src = response.read().decode().split('src="')[1].split('"')[0]
            self.assertFalse(src.startswith(origin + "/"))
            with fetch(src) as response:
                self.assertIn("确认蓝票", response.read().decode())
            with self.assertRaises(http.client.RemoteDisconnected):
                fetch(origin + "/broken")

    def test_verified_result_and_exactly_once(self):
        case = next(c for c in CASES if c.key == "spa")
        row = dict(calls=[dict(name="browser_"+name, ok=True) for name in ("open","click")],
                   status="completed", answer=case.answer, tabs=[dict(state=case.state)])
        self.assertEqual(check(case, row), [])
        row["calls"].append(row["calls"][-1])
        self.assertIn("duplicate", check(case, row))
        row["tabs"] = [{}]
        self.assertIn("DOM", check(case, row))

    def test_recovery_requires_observed_failure(self):
        case = next(c for c in CASES if c.key == "failure")
        row = dict(calls=[dict(name="browser_"+n, ok=True, args={}) for n in ("open","navigate")],
                   status="completed", answer=case.answer, tabs=[dict(url="http://example.test/fallback")])
        self.assertIn("recovery", check(case, row))
        row["calls"].insert(1, dict(name="browser_navigate", ok=False, args={"url":"http://example.test/broken"}))
        self.assertEqual(check(case, row), [])


    def test_paired_sample_uses_whole_replacement_pair(self):
        with tempfile.TemporaryDirectory() as folder:
            out = Path(folder)
            repeat = out/"repeat"
            repeat.mkdir()
            for directory in (out, repeat):
                (directory/"manifest.json").write_text(json.dumps(dict(model="test",effort="high",jobs=1)))
                for arm in "AB":
                    passed = arm == "A" or directory == repeat
                    row = dict(case="open", arm=arm, group="导航", task="open", mode="code",
                               calls=[dict(name="browser_open", args={}, ok=True, ms=1, snapshot=True)],
                               elapsed=1 if directory == out else 3, answer="KITE-805", tabs=[{}],
                               status="completed" if passed else "failed", requests=[])
                    (directory/f"open-{arm}.json").write_text(json.dumps(row))
            for arm in "AB":
                scroll = dict(row, case="scroll", group="滚动", arm=arm, elapsed=7,
                              answer="BASE-746", tabs=[dict(state="BASE-746")],
                              calls=[*row["calls"], dict(name="browser_scroll", args={}, ok=True, ms=1, snapshot=True)])
                (out/f"scroll-{arm}.json").write_text(json.dumps(scroll))
            with redirect_stdout(io.StringIO()):
                report(out)
            stats = json.loads((out/"summary.json").read_text())["summary"]
            self.assertEqual(stats["all"]["B"]["passed"], 1)
            self.assertEqual(stats["paired"]["A"]["n"], 1)
            for arm in "AB":
                self.assertEqual(stats["recovered"][arm]["seconds"], 10)
                self.assertEqual(stats["non_scroll"][arm]["seconds"], 3)


@unittest.skipUnless(os.getenv("WAI_BROWSER_BENCH_HOST"), "requires a desktop test bundle")
class BrowserContractTests(unittest.TestCase):
    def replay(self, origin, mode, commands):
        # 仅替换模型响应。工具发现、脚本运行、内核分发与 CEF 使用实际进程。
        class Stream(io.BytesIO):
            status = 200
            headers = {"Content-Type": "text/event-stream"}

        inputs = []
        descriptions = []

        def respond(request, **kwargs):
            body = json.loads(request.data)
            inputs.append(body["input"])
            if mode == "code":
                descriptions.extend(t["description"] for t in body["tools"] if t.get("name") == "exec")
            index = len(inputs) - 1
            if index < len(commands):
                item = dict(commands[index], call_id=f"call-{index}")
            else:
                item = dict(type="message", id="m", role="assistant", content=[dict(type="output_text", text="done")])
            events = [dict(type="response.created", response=dict(id="r")),
                      dict(type="response.output_item.done", item=item),
                      dict(type="response.completed", response=dict(id="r", output=[item]))]
            return Stream("".join(f"data: {json.dumps(e)}\n\n" for e in events).encode())

        config = dict(base_url="https://gateway.invalid", WAI_LOCAL_API_KEY="test")
        with patch("engine.urllib.request.urlopen", side_effect=respond):
            run = execute(ROOT/"wai/target/release-fast/wai-app-server", Path(os.environ["WAI_BROWSER_BENCH_HOST"]).resolve(),
                          config, mode, "验证浏览器操作回执", [], [origin])
        self.assertEqual(run["status"], "completed", run.get("error"))
        self.assertEqual(len(inputs), len(commands) + 1)
        if mode == "code":
            self.assertEqual(descriptions[0].count("type BrowserResult = "), 1)
            self.assertEqual(descriptions[0].count("Promise<BrowserResult>"), len(TOOLS))
        return tool_outputs(inputs[-1]), run

    def test_action_verification_and_blocker(self):
        page = """<input aria-label="字段" maxlength=2><button>确认</button>
            <div role=dialog style="position:fixed;inset:0"><button onclick="this.parentNode.remove()">关闭</button></div>"""
        program = r"""
        const opened = await tools.browser_open({url: URL});
        const tab = opened.structuredContent.tab;
        const body = opened.content[0].text;
        const ref = label => body.split('\n').find(l=>l.includes(label)).match(/ref=(e\d+)/)[1];
        const blocked = await tools.browser_click({tab,ref:ref('确认')});
        text([blocked.isError,blocked.structuredContent?.reason,blocked.structuredContent?.ref]);
        await tools.browser_click({tab,ref:ref('关闭')});
        const filled = await tools.browser_fill({tab,ref:ref('字段'),text:'abc'});
        text(filled.structuredContent.effect);
        const ready = await tools.browser_wait({tab,until:{ref:ref('字段'),state:'enabled'}});
        text(ready.content[0].text);
        """
        with patch.dict(PAGES, {"blocked": page}), sites() as origin:
            code = program.replace("URL", json.dumps(origin + "/blocked"))
            output, run = self.replay(origin, "code", [dict(type="custom_tool_call", name="exec", input=code)])
        self.assertIn('[true,"obscured","e', output)
        self.assertIn('"status":"mismatch"', output)
        self.assertIn('value="ab"', output)
        self.assertEqual(len(run["calls"]), 5)

    def test_visible_overlay_controls_survive_ax_exclusion(self):
        page = """<button onclick="panel.hidden=false">编辑</button>
            <aside role="dialog"><button>问卷</button></aside>
            <section id="panel" hidden aria-hidden="true" style="position:fixed;inset:20%;background:white">
              编辑用户名<input aria-label="用户名" id="username">
              <button onclick="panel.hidden=true;finish('saved-'+username.value)">保存</button>
              <button disabled>取消</button>
              <button style="opacity:0">透明</button><button hidden>隐藏</button>
              <input type="password" value="private-marker">
            </section>"""
        program = r"""
        const open = await tools.browser_open({url: URL});
        const tab = open.structuredContent.tab;
        const action = await tools.browser_click({tab, ref:'e1', snapshot:true});
        const read = await tools.browser_snapshot({tab});
        const body = read.content[0].text;
        text([open, action, read].map(r => r.structuredContent.snapshot));
        text(body);
        const field = body.match(/textbox "用户名" \[ref=(e\d+)\]/)[1];
        const save = body.match(/button "保存" \[ref=(e\d+)\]/)[1];
        const fill = await tools.browser_fill({tab, ref:field, text:'sample'});
        if (!fill.isError) {
            const result = await tools.browser_click({tab, ref:save, snapshot:true});
            text(result.content[0].text.match(/saved-\w+/)?.[0]);
        }
        """
        with patch.dict(PAGES, {"overlay":page}), sites() as origin:
            code = program.replace("URL", json.dumps(origin + "/overlay"))
            output, run = self.replay(origin, "code", [dict(type="custom_tool_call", name="exec", input=code)])
        self.assertIn('["initial","changed","unchanged"]', output)
        self.assertEqual(output.count('button "问卷"'), 1)
        self.assertIn('button "取消" [disabled]', output)
        for hidden in ("透明", "隐藏", "private-marker"):
            self.assertNotIn(hidden, output)
        self.assertEqual(len(run["calls"]), 5)
        self.assertIn("saved-sample", output)

    def test_code_mode_consumes_highlights_and_keeps_original_snapshot(self):
        program = r"""
        const page = await tools.browser_open({url: URL});
        const tab = page.structuredContent.tab;
        const ref = page.content[0].text.match(/ref=(e\d+)/)[1];
        const click = await tools.browser_click({tab, ref});
        await tools.browser_press({tab, key: 'ArrowDown'});
        await tools.browser_press({tab, key: 'ArrowDown'});
        const result = await tools.browser_press({tab, key: 'Enter', snapshot: true});
        const same = await tools.browser_snapshot({tab});
        const short = await tools.browser_snapshot({tab, max_chars: 1});
        const error = await tools.browser_click({tab, ref: 'e999'});
        text({states: [page, click, result, same, short].map(r => r.structuredContent.snapshot),
              ready: result.structuredContent.documentReady, input: click.structuredContent.execution,
              execution: result.structuredContent.execution,
              highlighted: result.structuredContent.highlights.at(-1),
              full: result.content[0].text.includes('蓝线'), error: error.isError && !error.structuredContent});
        """
        with sites() as origin:
            output, run = self.replay(origin, "code", [dict(type="custom_tool_call", name="exec",
                                                          input=program.replace("URL", json.dumps(origin + "/arrow")))])
        self.assertEqual(len(run["calls"]), 8)
        self.assertIn('["initial","omitted","changed","unchanged","partial"]', output)
        self.assertIn('"input":"dispatched"', output)
        self.assertIn('"execution":"dispatchedAndRead"', output)
        self.assertIn("BLUE-542", output)
        for flag in ("ready", "full", "error"):
            self.assertIn(f'"{flag}":true', output)

    def test_code_mode_can_finish_from_distinct_changes(self):
        page = """<button onclick="document.querySelector('section').hidden=false">查看结果</button>
            <section hidden><p>到达</p><p>到达</p><p>到达</p><p>RIVER-492</p></section>"""
        program = r"""
        const opened = await tools.browser_open({url: URL});
        const result = await tools.browser_click({tab:opened.structuredContent.tab, ref:"e1", snapshot:true});
        if (!result.isError && result.structuredContent.execution === "dispatchedAndRead") {
            text(result.structuredContent.highlights);
        }
        """
        with patch.dict(PAGES, {"distinct":page}), sites() as origin:
            code = program.replace("URL", json.dumps(origin + "/distinct"))
            output, run = self.replay(origin, "code", [dict(type="custom_tool_call", name="exec", input=code)])
        self.assertEqual([c["name"] for c in run["calls"]], ["browser_open", "browser_click"])
        self.assertEqual(output.count("到达"), 1)
        self.assertIn("RIVER-492", output)

    def test_code_mode_distinguishes_source_popup_and_new_document(self):
        program = r"""
        const page = await tools.browser_open({url: origin + "/newtab"});
        const tab = page.structuredContent.tab;
        const popup = (await tools.browser_click({tab, ref: "e1", snapshot: true})).structuredContent;
        const closed = (await tools.browser_close({tab: popup.tab})).structuredContent;
        const nav = await tools.browser_navigate({tab, url: origin + "/replace"});
        const ref = nav.content[0].text.match(/ref=(e\d+)/)[1];
        const next = (await tools.browser_click({tab, ref, snapshot: true})).structuredContent;
        text({popup: popup.tab !== tab && popup.openedTabs.includes(popup.tab),
              closed: closed.execution === "closed" && closed.tab === popup.tab,
              fresh: next.tab === tab && next.documentChanged === true && next.snapshot === "initial"});
        """
        with sites() as origin:
            code = f"const origin = {json.dumps(origin)};\n" + program
            output, run = self.replay(origin, "code", [dict(type="custom_tool_call", name="exec", input=code)])
        self.assertEqual(len(run["calls"]), 5)
        self.assertEqual([t["url"] for t in run["tabs"]], [origin + "/replacement"])
        for flag in ("popup", "closed", "fresh"):
            self.assertIn(f'"{flag}":true', output, (output, run["calls"][-1]))

    def test_code_mode_scroll_feedback_is_opt_in_with_the_snapshot(self):
        program = r"""
        const page = await tools.browser_open({url: URL});
        const tab = page.structuredContent.tab;
        const receipt = (await tools.browser_scroll({tab, dy: 30, snapshot: false})).structuredContent;
        const read = (await tools.browser_scroll({tab, dy: 50})).structuredContent;
        text({receipt: receipt.snapshot === "omitted" && !receipt.scroll,
              viewport: read.execution === "dispatchedAndRead" && read.scroll.y >= 0 &&
                        read.scroll.remaining > 0 && !read.scroll.atBottom});
        """
        with sites() as origin:
            code = program.replace("URL", json.dumps(origin + "/scroll"))
            output, run = self.replay(origin, "code", [dict(type="custom_tool_call", name="exec", input=code)])
        self.assertEqual(len(run["calls"]), 3)
        self.assertIn('"receipt":true', output)
        self.assertIn('"viewport":true', output)

    def test_direct_read_preserves_page_and_refs(self):
        with sites() as origin:
            output, run = self.replay(origin, "direct", [
                dict(type="tool_search_call", execution="client", arguments={"query":"browser"}),
                dict(type="function_call", name="browser_open", arguments=json.dumps(dict(url=origin + "/arrow"))),
                dict(type="function_call", name="browser_press",
                     arguments=json.dumps(dict(tab="t1", key="ArrowDown", snapshot=True)))])
        self.assertEqual(len(run["calls"]), 2)
        self.assertIn("绿线", output)
        self.assertIn("ref=e1", output)
        self.assertNotIn("structuredContent", output)
        self.assertNotIn('"feedback"', output)


if __name__ == "__main__":
    unittest.main()
