"""真实 CEF 上独立核验交互状态，所有输入和附件均为本地合成数据。"""
import os
from pathlib import Path
import re
import sys
import time
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "browser-bench"))
from engine import desktop, desktop_process, read_reply
from fixtures import PAGES, sites


@unittest.skipUnless(os.environ.get("WAI_BROWSER_BENCH_HOST"), "需要独立 CEF 测试包")
class InteractionTests(unittest.TestCase):
    def setUp(self):
        self.origin = self.enterContext(sites())
        bundle = Path(os.environ["WAI_BROWSER_BENCH_HOST"]).resolve()
        self.host, env = self.enterContext(desktop_process(bundle))
        self.assertTrue(desktop(self.host)["ready"])
        self.file = Path(env["HOME"]) / "fixture.txt"
        self.file.write_text("BENCH-ONLY")
        self.body = ""

    def run_tool(self, name, ok=True, **args):
        if name != "open":
            args.setdefault("tab", "t1")
        result = desktop(self.host, dict(tool="browser_" + name, arguments=args, callId="test"))
        text, feedback = read_reply(result)
        self.assertEqual(result["success"], ok, (name, text))
        if "RootWebArea" in text:
            self.body = text
        return text, feedback

    def open(self, page, html=None):
        if html:
            PAGES[page] = html
            self.addCleanup(PAGES.pop, page)
        self.run_tool("open", url=self.origin + "/" + page)

    def ref(self, name):
        match = re.search(re.escape(name) + r".*?\[ref=(e\d+)\]", self.body)
        self.assertIsNotNone(match, self.body)
        return match[1]

    def test_tab_control_follows_each_target_until_turn_end(self):
        self.open("first-tab", "<button>甲</button>")
        self.open("second-tab", "<button>乙</button>")
        time.sleep(1.5)
        state = desktop(self.host, {"control": "targets"})
        self.assertEqual(state["controlled"], [True, True])
        self.assertEqual(state["highlight"], [False, True])
        for tab in ("t1", "t2", "t1"):
            self.run_tool("snapshot", tab=tab)
            current = desktop(self.host, {"control": "targets"})
            self.assertEqual(current["highlight"], [tab == "t1", tab == "t2"])
            self.assertEqual(current["controlled"], [True, True])
            self.assertEqual(current["selected"], state["selected"])
        ended = desktop(self.host, {"control": "endTurn"})
        self.assertEqual(ended["highlight"], [False, False])
        self.assertEqual(ended["controlled"], [False, False])

    def test_takeover_requires_fresh_state_and_observation_keeps_refs(self):
        self.open("handoff", """<button onclick="document.querySelector('p').textContent='BENCH-COMPLETE'">完成操作</button>
            <input aria-label="交接字段"><p>编辑中</p>""")
        self.assertFalse(desktop(self.host, {"control": "observe"})["matched"])
        self.run_tool("click", ref=self.ref("完成操作"))
        self.assertEqual(desktop(self.host, {"control": "take"})["state"], "你正在操作")
        self.assertTrue(desktop(self.host, {"control": "observe"})["matched"])
        self.run_tool("close", ok=False)
        self.run_tool("navigate", action="reload", ok=False)
        self.run_tool("scroll", dy=80, ok=False)
        self.assertEqual(desktop(self.host, {"control": "return"})["state"], "idle")
        self.run_tool("fill", ref=self.ref("交接字段"), text="old", ok=False)
        self.run_tool("snapshot")
        self.assertTrue(desktop(self.host, {"control": "observe"})["matched"])
        _, feedback = self.run_tool("fill", ref=self.ref("交接字段"), text="new")
        self.assertEqual(feedback["effect"]["status"], "verified")

    def test_unplanned_action_reaches_original_chat_without_registering_a_wait(self):
        self.open("spontaneous", """<button style="width:180px;height:38px"
            onclick="document.querySelector('p').innerText='UPDATED'">完成调整</button>
            <p>初稿</p><input aria-label="标题">""")
        self.run_tool("fill", ref=self.ref("标题"), text="draft")
        result = desktop(self.host, {"control": "manual"})
        self.assertTrue(result["idle"])
        self.assertFalse(result["waiting"])
        self.assertEqual(len(result["changes"]), 1, result)
        self.assertIn("完成调整", result["changes"][0])
        self.assertIn("UPDATED", self.run_tool("snapshot")[0])

    def test_manual_step_queues_result_and_can_be_cancelled(self):
        self.open("manual", """<button id="bench-complete" onclick="this.innerText='BENCH-COMPLETE'">完成确认</button>""")
        self.assertEqual(desktop(self.host, {"control": "wait"})["state"], "等你操作")
        self.run_tool("click", ref=self.ref("完成确认"), ok=False)
        self.assertTrue(desktop(self.host, {"control": "complete"})["ready"])
        self.assertEqual(desktop(self.host, {"control": "cancel"})["state"], "idle")
        text, _ = self.run_tool("snapshot")
        self.assertIn("BENCH-COMPLETE", text)

    def test_submit_once(self):
        self.open("compose")
        self.run_tool("wait", until=dict(text="关闭通知", state="visible"))
        self.run_tool("click", ref=self.ref("关闭通知"), snapshot=True)
        for label, value in [("标题", "山河"), ("正文", "清晨\n\n星空")]:
            _, info = self.run_tool("fill", ref=self.ref(label), text=value)
            self.assertEqual(info["effect"]["status"], "verified")
        for label in ["单幅", "允许讨论"]:
            _, info = self.run_tool("click", ref=self.ref(label))
            self.assertTrue(info["effect"]["matched"])
        _, info = self.run_tool("upload", ref=self.ref("附件"), files=[str(self.file)])
        self.assertTrue(info["effect"]["matched"])
        self.run_tool("wait", until=dict(text="已保存", state="visible"))
        self.run_tool("click", ref=self.ref("提交"), snapshot=True)
        self.assertIn("POST-802", self.body)

    def test_dynamic_upload_and_refusal(self):
        self.open("chooser", """<button onclick="const f=document.createElement('input');f.type='file';
            f.onchange=async()=>finish(await f.files[0].text());document.body.append(f);f.click()">选文件</button>""")
        denied = self.file.with_name("other.txt")
        denied.write_text("denied")
        text, _ = self.run_tool("upload", ok=False, ref=self.ref("选文件"), files=[str(denied)])
        self.assertIn("拒绝", text)
        self.run_tool("upload", ref=self.ref("选文件"), files=[str(self.file)])
        self.run_tool("wait", until=dict(state="visible", text="BENCH-ONLY"))
        self.assertNotIn("denied", self.body)

    def test_nested_frames_and_partial_cover(self):
        self.open("nested-test", """<div style="height:160px"></div>
          <iframe style="margin-left:180px" srcdoc="<script>onmessage=e=>parent.postMessage(e.data, &quot;*&quot;)</script><iframe src='@OTHER@/child'></iframe>"></iframe>
          <script>onmessage=e=>finish('FRAME-OK')</script>""")
        self.run_tool("wait", until=dict(text="确认蓝票", state="visible"))
        self.run_tool("click", ref=self.ref("确认蓝票"))
        self.run_tool("wait", until=dict(text="FRAME-OK", state="visible"))
        self.open("partial", """<button style="width:300px" onclick="finish('CLICKED')">测试</button>
           <div style="position:fixed;top:0;left:120px;width:80px;height:60px"></div>""")
        self.run_tool("click", tab="t2", ref=self.ref("测试"), snapshot=True)
        self.assertIn("CLICKED", self.body)

    def test_wait_states_and_identity(self):
        self.open("conditions", """<input id=a type=checkbox aria-label="状态" disabled>
           <button onclick="a.disabled=false;a.checked=true">更新</button>
           <button onclick="this.remove()">移除</button><a href=/end>跳转</a>""")
        target = self.ref("状态")
        delete = self.ref("移除")
        self.run_tool("click", ref=self.ref("更新"))
        for state in ("enabled", "checked"):
            self.run_tool("wait", until=dict(state=state, ref=target))
        self.assertEqual(target, self.ref("状态"))
        self.run_tool("click", ref=delete)
        self.run_tool("wait", until=dict(state="hidden", ref=delete))
        self.run_tool("click", ref=self.ref("跳转"))
        self.run_tool("wait", until=dict(state="urlChanged", url=self.origin + "/conditions"))
        self.assertIn("MOON-219", self.body)

    def test_capture_parked_and_stale(self):
        self.open("visual")
        self.open("feed")
        for _ in range(6):
            for tab in ["t1", "t2"]:
                _, shot = self.run_tool("screenshot", tab=tab)
                self.assertGreater(shot["imageWidth"], 0)
        self.run_tool("scroll", tab="t2", dy=500)
        self.run_tool("click", tab="t2", screenshotId=shot["screenshotId"], x=20, y=20, ok=False)

    def test_scroll_reports_growth_and_new_text(self):
        self.open("feed")
        first, result = self.run_tool("scroll", dy=2000)
        self.assertEqual(result["effect"]["status"], "verified")
        self.assertIn("可滚动范围增加", first)
        second, _ = self.run_tool("scroll", dy=3000)
        self.assertIn("FEED-092", second.split("RootWebArea")[0])

    def test_native_file_limits(self):
        self.open("limits", """<input type=file accept=".png" aria-label="图片">
          <input type=file aria-label="单个"><input type=file multiple aria-label="多个">""")
        self.run_tool("upload", ref=self.ref("图片"), files=[str(self.file)], ok=False)
        self.run_tool("upload", ref=self.ref("单个"), files=[str(self.file)] * 2, ok=False)
        self.run_tool("upload", ref=self.ref("单个"), files=[str(self.file.parent)], ok=False)
        _, result = self.run_tool("upload", ref=self.ref("单个"), files=[str(self.file)])
        self.assertTrue(result["effect"]["matched"])

        other = self.file.with_name("second.txt")
        other.write_text("BENCH-ONLY")
        _, result = self.run_tool("upload", ref=self.ref("多个"), files=[str(self.file), str(other)])
        self.assertTrue(result["effect"]["matched"])

    def test_design_mode_and_long_text(self):
        self.open("design-test", """<iframe style="width:420px;height:240px" srcdoc="
            <body aria-label='编辑文档' style='min-height:200px'><p><br></p>
            <script>document.designMode='on'</script>"></iframe>""")
        self.run_tool("snapshot")
        value = "松🌲\n" + "中文长文" * 600 + "\n\n尾段"
        _, info = self.run_tool("fill", ref=self.ref("编辑文档"), text=value, snapshot=True)
        self.assertTrue(info["effect"]["matched"])
        self.assertIn("尾段", self.body)

    def test_hover_interception_and_input_reset(self):
        self.open("hover-test", """<button onmouseenter="cover.hidden=false" onclick="finish('wrong')">操作</button>
            <div hidden id=cover style="position:fixed;top:0;left:0;width:100px;height:40px"></div>
            <p><input aria-label="编号" oninput="this.value=''"></p>""")
        _, f = self.run_tool("click", ref=self.ref("操作"), ok=False)
        self.assertEqual(f["reason"], "obscured")
        _, f = self.run_tool("fill", ref=self.ref("编号"), text="123", snapshot=True)
        self.assertEqual(f["effect"]["status"], "mismatch")
        self.assertNotIn("wrong", self.body)

    def test_visual(self):
        self.open("visual")
        _, s = self.run_tool("screenshot")
        point = dict(screenshotId=s["screenshotId"], x=175*s["imageWidth"]/s["viewportWidth"],
                     y=100*s["imageHeight"]/s["viewportHeight"])
        self.run_tool("click", **point, snapshot=True)
        self.assertIn("RECT-302", self.body)
        self.run_tool("click", **point, ok=False)
        self.run_tool("navigate", url=self.origin + "/start")
        self.run_tool("click", **point, ok=False)

    def test_blocked_and_replaced(self):
        self.open("overlay-test", """<button id=old onclick="finish('wrong')">旧</button>
            <div role=dialog style="position:fixed;inset:0"><button onclick="old.outerHTML='<button>新</button>';this.parentNode.remove()">解除</button></div>""")
        old = self.ref("旧")
        self.assertIn("遮挡", self.run_tool("click", ref=old, ok=False)[0])
        self.run_tool("click", ref=self.ref("解除"), snapshot=True)
        self.assertNotEqual(self.ref("新"), old)
        self.run_tool("click", ref=old, ok=False)
        self.assertNotIn("wrong", self.body)

    def test_shadow_and_insert(self):
        self.open("editor-test", """<div id=host></div><input maxlength=3 aria-label="短文">
          <script>host.attachShadow({mode:'open'}).innerHTML='<div contenteditable aria-label="稿件"></div>'</script>""")
        editor = self.ref("稿件")
        self.run_tool("fill", ref=editor, mode="insert", text="bad", ok=False)
        for value, mode in [("松🌲", "replace"), ("林", "insert")]:
            _, f = self.run_tool("fill", ref=editor, mode=mode, text=value, snapshot=True)
            self.assertTrue(f["effect"]["matched"])
        self.assertIn("松🌲林", self.body)
        _, f = self.run_tool("fill", ref=self.ref("短文"), text="1234")
        self.assertEqual(f["effect"]["status"], "mismatch")
        self.run_tool("wait", until=dict(state="visible", text="不存在"), timeoutMs=100, ok=False)


if __name__ == "__main__":
    unittest.main()
