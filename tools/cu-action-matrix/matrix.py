#!/usr/bin/env python3
"""CU 动作矩阵:逐个动作验证「模型发起调用 → 内核执行 → 靶子 app 真实收到」。

假网关按轮回放工具调用(零真实 token),靶子 app 把自己收到的输入落盘作为地面真值。
两个调用面各跑一遍:
  direct  每个动作一次直调 function_call(关闭 code-first 导流);
  exec    同一批动作写进一个 exec 程序,核对结构化返回契约(ok/effect/changes/path)。
每个用例给出三列结论:模型可调用(工具未报错)、app 收到(地面真值)、工具自述的 effect/path。

靶子以后台方式启动,全程不激活任何 app、不移动真实光标。运行期间不要亲手操作靶子窗口
(会触发 user_yield 让位)。需要 Accessibility 授权的终端。
"""
import argparse
import base64
import json
import os
import plistlib
import re
import struct
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(ROOT, "..", ".."))
sys.path.insert(0, os.path.join(REPO, "app-desktop", "tools"))
from runtime.app_server_turn import run_turn_result  # noqa: E402

PORT = 8413
APP = "WaiMatrixTarget"
BUNDLE_ID = "com.wai.matrixtarget"


# ---------- 用例表 ----------
# step = (动作参数构造函数, 是否计入结论)。构造函数拿到 Ctx,返回 computer 工具参数。
# expect = 对「本用例时间窗内的地面真值事件」的断言;None 表示只看工具是否报错。

def el(ctx, ident):
    return str(ctx.elements[ident]["i"])


def has(ev, **fields):
    def check(events):
        for e in events:
            if e.get("ev") == ev and all(e.get(k) == v for k, v in fields.items()):
                return True
        return False
    return check


def absent(ev):
    return lambda events: not any(e.get("ev") == ev for e in events)


def exactly_once(ev, **fields):
    return lambda events: sum(e.get("ev") == ev and all(e.get(k) == v for k, v in fields.items())
                              for e in events) == 1


def any_of(*checks):
    return lambda events: any(c(events) for c in checks)


def value_contains(ev, needle):
    return lambda events: any(e.get("ev") == ev and needle in str(e.get("value", "")) for e in events)


def scrolled_down(events):
    return any(e.get("ev") == "scroll.bounds" and e.get("y", 0) > 0 for e in events)


def dragged(events):
    return any(e.get("ev") == "pad.dragged" and abs(e.get("dx", 0)) >= 20 for e in events)


CASES = [
    {"name": "click · 元素 · AXPress 按钮", "expect": has("button.action"),
     "steps": [lambda c: {"action": "click", "app": APP, "element_index": el(c, "mx.button")}]},
    {"name": "click · 元素 · 勾选框", "expect": has("check.action"),
     "steps": [lambda c: {"action": "click", "app": APP, "element_index": el(c, "mx.check")}]},
    {"name": "click · 元素 · 无 AXPress 的自绘区(左键单击)", "expect": has("pad.leftDown", clicks=1),
     "steps": [lambda c: {"action": "click", "app": APP, "element_index": el(c, "mx.pad")}]},
    {"name": "click · 双击", "expect": has("pad.leftDown", clicks=2),
     "steps": [lambda c: {"action": "click", "app": APP, "element_index": el(c, "mx.pad"), "click_count": 2}]},
    {"name": "click · 三击", "expect": has("pad.leftDown", clicks=3),
     "steps": [lambda c: {"action": "click", "app": APP, "element_index": el(c, "mx.pad"), "click_count": 3}]},
    {"name": "click · 右键", "expect": has("pad.rightDown"),
     "steps": [lambda c: {"action": "click", "app": APP, "element_index": el(c, "mx.pad"), "mouse_button": "right"}]},
    {"name": "click · 中键", "expect": has("pad.otherDown"),
     "steps": [lambda c: {"action": "click", "app": APP, "element_index": el(c, "mx.pad"), "mouse_button": "middle"}]},
    {"name": "click · 坐标", "expect": has("pad.leftDown", clicks=1), "note_has": "pad", "coordinate": ("mx.pad", "point", 0),
     "steps": [lambda c: dict({"action": "click", "app": APP}, **c.pixel_xy("mx.pad"))]},
    {"name": "batch · 旧坐标只投递一次", "expect": exactly_once("pad.leftDown", clicks=1), "error_has": "stale", "coordinate": ("mx.pad", "point", 0),
     "steps": [lambda c: {"action": "batch", "steps": [
         dict({"action": "click", "app": APP}, **c.pixel_xy("mx.pad")),
         dict({"action": "click", "app": APP}, **c.pixel_xy("mx.pad"))]}]},
    {"name": "click · 坐标落在 AXPress 按钮上", "expect": has("button.action"), "path": "ax_press", "coordinate": ("mx.button", "point", 0),
     "steps": [lambda c: dict({"action": "click", "app": APP}, **c.pixel_xy("mx.button"))]},
    {"name": "set_value · 输入框", "expect": value_contains("poll.field", "set-by-ax"), "value_verified": True, "execution": "accepted",
     "steps": [lambda c: {"action": "set_value", "app": APP, "element_index": el(c, "mx.field"), "value": "set-by-ax"}]},
    {"name": "wait · 输入框值匹配", "expect": None, "status": "matched",
     "steps": [lambda c: {"action": "wait", "app": APP, "condition": "value_equals", "element_index": el(c, "mx.field"), "value": "set-by-ax", "timeout_ms": 5000}]},
    {"name": "wait · 非零超时", "expect": None, "status": "timed_out", "min_elapsed_ms": 150,
     "steps": [lambda c: {"action": "wait", "app": APP, "condition": "value_equals", "element_index": el(c, "mx.field"), "value": "never-matches", "timeout_ms": 150}]},
    {"name": "set_value · 滑杆", "expect": any_of(has("poll.slider", value="7.0"), has("slider.action", value=7.0)),
     "steps": [lambda c: {"action": "set_value", "app": APP, "element_index": el(c, "mx.slider"), "value": "7"}]},
    {"name": "select_text · 输入框内选中", "expect": has("poll.selection", value="4,2"),
     "steps": [(lambda c: {"action": "click", "app": APP, "element_index": el(c, "mx.field")}, False),
               lambda c: {"action": "select_text", "app": APP, "element_index": el(c, "mx.field"), "text": "by"}]},
    {"name": "type_text · 替换输入框选区", "expect": has("poll.field", value="set-OK-ax"), "value_verified": True, "execution": "accepted", "path": "ax_value",
     "steps": [lambda c: {"action": "type_text", "app": APP, "text": "OK"}]},
    {"name": "set_value · 清空输入框", "expect": has("poll.field", value=""), "value_verified": True, "execution": "accepted",
     "steps": [lambda c: {"action": "set_value", "app": APP, "element_index": el(c, "mx.field"), "value": ""}]},
    {"name": "wait · 空值匹配", "expect": None, "status": "matched",
     "steps": [lambda c: {"action": "wait", "app": APP, "condition": "value_equals", "element_index": el(c, "mx.field"), "value": "", "timeout_ms": 0}]},
    {"name": "press_key · 回车(提交输入框)", "expect": has("field.endEditing"),
     "steps": [lambda c: {"action": "press_key", "app": APP, "key": "Return"}]},
    {"name": "press_key · 裸字母键到自绘第一响应者", "expect": exactly_once("pad.keyDown", chars="a"), "execution": "posted", "path": "pid_key_event",
     "steps": [(lambda c: {"action": "click", "app": APP, "element_index": el(c, "mx.pad")}, False),
               lambda c: {"action": "press_key", "app": APP, "key": "a"}]},
    {"name": "type_text · Unicode 一次投递", "expect": lambda ev: exactly_once("pad.keyDown", chars="你")(ev) and exactly_once("pad.keyDown", chars="好")(ev), "execution": "posted", "path": "pid_key_event",
     "steps": [lambda c: {"action": "type_text", "app": APP, "text": "你好"}]},
    {"name": "press_key · ⌘⇧P 菜单快捷键", "expect": has("menu.ping"),
     "steps": [lambda c: {"action": "press_key", "app": APP, "key": "super+shift+p"}]},
    {"name": "scroll · 元素(滚动区内的文本视图)", "expect": scrolled_down,
     "steps": [lambda c: {"action": "scroll", "app": APP, "element_index": el(c, "mx.text"), "direction": "down", "pages": 1}]},
    {"name": "scroll · 坐标(滚轮事件)", "expect": has("pad.scrollWheel"), "coordinate": ("mx.pad", "point", 0),
     "steps": [lambda c: dict({"action": "scroll", "app": APP, "direction": "down", "pages": 1}, **c.pixel_xy("mx.pad"))]},
    {"name": "drag · 坐标", "expect": dragged, "coordinate": ("mx.pad", "drag", 120),
     "steps": [lambda c: dict({"action": "drag", "app": APP}, **c.pixel_drag("mx.pad", 120))]},
    {"name": "perform_secondary_action · 滑杆 AXIncrement",
     "expect": any_of(has("slider.action"), lambda ev: any(e.get("ev") == "poll.slider" for e in ev)),
     "steps": [lambda c: {"action": "perform_secondary_action", "app": APP, "element_index": el(c, "mx.slider"), "secondary_action": "AXIncrement"}]},
    {"name": "click · ⌘ 修饰键", "expect": lambda ev: any(e.get("ev") == "pad.leftDown" and "cmd" in e.get("mods", []) for e in ev),
     "steps": [lambda c: {"action": "click", "app": APP, "element_index": el(c, "mx.pad"), "modifiers": "cmd"}]},
    {"name": "click · 长按 600ms", "expect": lambda ev: any(e.get("ev") == "pad.leftUp" and e.get("held_ms", 0) >= 500 for e in ev),
     "steps": [lambda c: {"action": "click", "app": APP, "element_index": el(c, "mx.pad"), "hold_ms": 600}]},
    {"name": "drag · 元素起点 + ⇧", "expect": lambda ev: any(e.get("ev") == "pad.dragged" and abs(e.get("dx", 0)) >= 20 and "shift" in e.get("mods", []) for e in ev), "coordinate": ("mx.pad", "endpoint", 120),
     "steps": [lambda c: dict({"action": "drag", "app": APP, "from_element_index": el(c, "mx.pad"), "modifiers": "shift"},
                              **{k: v for k, v in c.pixel_drag("mx.pad", 120).items() if k.startswith("to_")})]},
    {"name": "select_menu · 无快捷键的菜单项", "expect": has("menu.plain"),
     "steps": [lambda c: {"action": "select_menu", "app": APP, "menu_path": "Matrix > Plain Item"}]},
    {"name": "wait · 300ms", "expect": None,
     "steps": [lambda c: {"action": "wait", "app": APP, "duration_ms": 300}]},
    {"name": "wait · 元素存在", "expect": None, "status": "matched",
     "steps": [lambda c: {"action": "wait", "app": APP, "condition": "element_exists", "query": "mx.button"}]},
    {"name": "wait · 标识符精确匹配", "expect": None, "status": "matched",
     "steps": [lambda c: {"action": "wait", "app": APP, "condition": "element_exists", "query": "id:mx.button"}]},
    {"name": "wait · 超时", "expect": None, "status": "timed_out",
     "steps": [lambda c: {"action": "wait", "app": APP, "condition": "element_exists", "query": "id:mx.never-present", "timeout_ms": 0}]},
    {"name": "batch · 未匹配等待停止后续动作", "expect": absent("button.action"), "status": "timed_out", "batch_stopped": True,
     "steps": [lambda c: {"action": "batch", "steps": [
         {"action": "wait", "app": APP, "condition": "element_exists", "query": "id:mx.never-present", "timeout_ms": 0},
         {"action": "click", "app": APP, "element_index": el(c, "mx.button")}]}]},
    {"name": "find_elements", "expect": None,
     "steps": [lambda c: {"action": "find_elements", "app": APP, "query": "Tap"}]},
    {"name": "inspect_element", "expect": None,
     "steps": [lambda c: {"action": "inspect_element", "app": APP, "element_index": el(c, "mx.button")}]},
    {"name": "zoom", "expect": None, "coordinate": ("mx.button", "point", 0),
     "steps": [lambda c: dict({"action": "zoom", "app": APP}, **c.need_image().pixel_xy("mx.button"))]},
    {"name": "list_apps", "expect": None,
     "steps": [lambda c: {"action": "list_apps"}]},
    {"name": "window · resize", "expect": has("window.frame", w=520, h=700),
     "steps": [lambda c: {"action": "window", "app": APP, "window_action": "resize", "width": 520, "height": 700}]},
    {"name": "window · move", "expect": has("window.frame", x=300),
     "steps": [lambda c: {"action": "window", "app": APP, "window_action": "move", "x": 300, "y": 240}]},
    {"name": "batch · find_elements + click", "expect": has("button.action"),
     "steps": [lambda c: {"action": "batch", "steps": [
         {"action": "find_elements", "app": APP, "query": "Tap"},
         {"action": "click", "app": APP, "element_index": el(c, "mx.button")}]}]},
]


class Skip(Exception):
    pass


class Ctx:
    """假网关侧的上下文:元素索引(按 AX identifier)与截图几何。"""

    def __init__(self, center_space):
        self.elements = {}
        self.window = None  # 顶左原点的窗口边框(靶子 ready 事件)
        self.img_w = None
        self.center_space = center_space
        self.fresh_ids = set()

    def absorb(self, text, image_urls):
        for block in re.findall(r"<elements_json[^>]*>(.*?)</elements_json>", text, re.S):
            try:
                for e in json.loads(block):
                    if e.get("id"):
                        self.elements[e["id"]] = e
                        self.fresh_ids.add(e["id"])
            except ValueError:
                pass
        for url in image_urls:
            size = image_size(url)
            if size:
                self.img_w = size[0]

    def pixel(self, ident, dx=0.0):
        self.need_image()
        if ident not in self.fresh_ids:
            raise Skip(f"新快照未找到 {ident}")
        cx, cy = self.elements[ident]["center"]
        scale = self.img_w / self.window["w"]
        if self.center_space == "pixel":
            return cx + dx * scale, cy
        return (cx - self.window["x"]) * scale + dx * scale, (cy - self.window["y"]) * scale

    def need_image(self):
        if self.img_w is None:
            raise Skip("本次读屏没有截图(窗口在台前调度侧边条里)")
        return self

    def pixel_xy(self, ident):
        x, y = self.pixel(ident)
        return {"x": round(x), "y": round(y)}

    def pixel_drag(self, ident, span):
        fx, fy = self.pixel(ident, -span / 2)
        tx, ty = self.pixel(ident, span / 2)
        return {"from_x": round(fx), "from_y": round(fy), "to_x": round(tx), "to_y": round(ty)}


def image_size(data_url):
    m = re.match(r"data:image/(\w+);base64,(.*)", data_url, re.S)
    if not m:
        return None
    raw = base64.b64decode(m.group(2)[:400000])
    if raw[:8] == b"\x89PNG\r\n\x1a\n":
        return struct.unpack(">II", raw[16:24])
    i = 2
    while i + 9 < len(raw):  # JPEG:找 SOF0/SOF2 段
        if raw[i] != 0xFF:
            i += 1
            continue
        marker, seg = raw[i + 1], struct.unpack(">H", raw[i + 2:i + 4])[0]
        if marker in (0xC0, 0xC2):
            h, w = struct.unpack(">HH", raw[i + 5:i + 9])
            return w, h
        i += 2 + seg
    return None


# ---------- 假网关 ----------

def sse(events):
    return "".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in events).encode()


def ev_created():
    return {"type": "response.created", "response": {"id": "r"}}


def ev_completed():
    return {"type": "response.completed", "response": {"id": "r", "usage": {
        "input_tokens": 0, "input_tokens_details": None,
        "output_tokens": 0, "output_tokens_details": None, "total_tokens": 0}}}


def ev_function_call(call_id, name, args):
    return {"type": "response.output_item.done",
            "item": {"type": "function_call", "call_id": call_id, "name": name,
                     "arguments": json.dumps(args)}}


def ev_custom_tool_call(call_id, name, input_text):
    return {"type": "response.output_item.done",
            "item": {"type": "custom_tool_call", "call_id": call_id, "name": name, "input": input_text}}


def ev_message(text_):
    return {"type": "response.output_item.done",
            "item": {"type": "message", "role": "assistant", "id": "m",
                     "content": [{"type": "output_text", "text": text_}]}}


def output_parts(item):
    """function_call_output / custom_tool_call_output → (文本, [图片 data URL])。"""
    output = item.get("output")
    texts, images = [], []
    if isinstance(output, dict):
        output = output.get("content", output)
    if isinstance(output, str):
        texts.append(output)
    elif isinstance(output, list):
        for c in output:
            if isinstance(c, dict):
                if c.get("text"):
                    texts.append(str(c["text"]))
                if c.get("image_url"):
                    images.append(c["image_url"])
    return "\n".join(texts), images


class Plan:
    """一次 turn 的回放计划:逐轮给出下一个工具调用,并把上一轮的输出记到对应步骤。"""

    def __init__(self, ctx, mode):
        self.ctx, self.mode = ctx, mode
        self.queue = [(ci, si) for ci, case in enumerate(CASES) for si in range(len(case["steps"]))]
        self.cursor = -1  # -1 = 首轮 get_app_state
        self.results = {}  # (ci, si) → {"args", "text", "t0", "t1"}
        self.exec_text = None
        self.done = False
        self.setup_error = None
        self.refreshed_cursor = None
        self.refreshed_steps = set()

    def next_events(self, body):
        outputs = {i.get("call_id"): i for i in body.get("input", [])
                   if isinstance(i, dict) and i.get("type", "").endswith("_output")}
        # 每轮先停半秒:上一步的异步后果与靶子轮询落盘后再开下一步,时间窗互不重叠。
        time.sleep(0.5)
        now = time.time() * 1000
        if self.cursor == -1:
            if "state-0" not in outputs:
                return [ev_function_call("state-0", "computer",
                                         {"action": "get_app_state", "app": APP, "disable_diff": True})]
            text, images = output_parts(outputs["state-0"])
            self.ctx.absorb(text, images)
            if "Accessibility permission is not granted" in text:
                self.setup_error = text
                self.done = True
                return [ev_message("matrix blocked: Accessibility permission is not granted")]
            # 紧凑树只列可交互元素;滚动区这类容器要从全量索引里按 id 前缀补齐。
            if "find-0" not in outputs:
                return [ev_function_call("find-0", "computer",
                                         {"action": "find_elements", "app": APP, "query": "mx.", "limit": 80})]
            self.ctx.absorb(output_parts(outputs["find-0"])[0], [])
            self.cursor = 0
            if self.mode == "exec":
                return [ev_custom_tool_call("exec-0", "exec", build_program(self.ctx))]
        if self.mode == "exec":
            if "exec-0" in outputs:
                self.exec_text = output_parts(outputs["exec-0"])[0]
            self.done = True
            return [ev_message("matrix done")]
        if self.cursor > 0:
            key = self.queue[self.cursor - 1]
            prev = outputs.get(f"case-{self.cursor - 1}")
            if prev is not None and self.results[key]["t1"] is None:
                self.results[key]["text"] = output_parts(prev)[0]
                self.results[key]["t1"] = now
        if self.cursor >= len(self.queue):
            self.done = True
            return [ev_message("matrix done")]
        ci, si = self.queue[self.cursor]
        if CASES[ci].get("coordinate") and self.refreshed_cursor != self.cursor:
            refresh_id = f"refresh-{self.cursor}"
            if refresh_id not in outputs:
                return [ev_function_call(refresh_id, "computer",
                                         {"action": "get_app_state", "app": APP, "disable_diff": True})]
            find_id = f"refresh-find-{self.cursor}"
            if find_id not in outputs:
                return [ev_function_call(find_id, "computer",
                                         {"action": "find_elements", "app": APP,
                                          "query": CASES[ci]["coordinate"][0]})]
            fresh_text, fresh_images = output_parts(outputs[refresh_id])
            found_text = output_parts(outputs[find_id])[0]
            fresh = Ctx(self.ctx.center_space)
            fresh.absorb(fresh_text, fresh_images)
            fresh.absorb(found_text, [])
            self.ctx.elements.update(fresh.elements)
            self.ctx.img_w = fresh.img_w
            self.ctx.fresh_ids = set(fresh.elements)
            self.refreshed_cursor = self.cursor
            self.refreshed_steps.add((ci, si))
        step = CASES[ci]["steps"][si]
        builder = step[0] if isinstance(step, tuple) else step
        try:
            args = builder(self.ctx)
        except Exception as e:  # 元素没索引到等:如实记成不可调用;Skip 是前提不满足
            args = None
            tag = "SKIP" if isinstance(e, Skip) else "BUILD ERROR"
            self.results[(ci, si)] = {"args": None, "text": f"{tag}: {e}", "t0": now, "t1": now}
            self.cursor += 1
            return self.next_events(body)
        self.results[(ci, si)] = {"args": args, "text": None, "t0": now, "t1": None}
        call_id = f"case-{self.cursor}"
        self.cursor += 1
        return [ev_function_call(call_id, "computer", args)]


def build_program(ctx):
    """exec 面:同一批用例写成一个程序,逐步记录结构化返回与时间窗。"""
    steps = []
    for ci, case in enumerate(CASES):
        for si, step in enumerate(case["steps"]):
            builder = step[0] if isinstance(step, tuple) else step
            try:
                steps.append({"ci": ci, "si": si, "args": builder(ctx),
                              "coordinate": case.get("coordinate")})
            except Exception as e:
                tag = "SKIP" if isinstance(e, Skip) else "BUILD ERROR"
                steps.append({"ci": ci, "si": si, "args": None, "error": f"{tag}: {e}"})
    geometry = {"scale": ctx.img_w / ctx.window["w"] if ctx.img_w else None,
                "window": ctx.window, "center_space": ctx.center_space}
    return (
        '// @exec: {"description": "Matrix: run every computer action once", '
        '"yield_time_ms": 240000, "max_output_tokens": 20000}\n'
        f"const steps = {json.dumps(steps)};\n"
        f"const geometry = {json.dumps(geometry)};\n"
        f"const app = {json.dumps(APP)};\n"
        + r'''
const out = [];
const record = row => { out.push(row); text("MATRIX_ROW:" + JSON.stringify(row)); };
for (const s of steps) {
  const row = { ci: s.ci, si: s.si, args: s.args, t0: Date.now() };
  if (!s.args) { row.error = s.error; record(row); continue; }
  try {
    if (s.coordinate) {
      const fresh = await tools.computer({ action: "get_app_state", app, disable_diff: true });
      const [ident, kind, span] = s.coordinate;
      const found = await tools.computer({ action: "find_elements", app, query: ident });
      const target = [...(found.elements || []), ...(fresh.elements || [])].find(e => e.id === ident);
      if (!fresh.image_url || !target || !geometry.scale) {
        row.error = "SKIP: fresh screenshot or target unavailable";
        row.t1 = Date.now(); record(row); continue;
      }
      const [cx, cy] = target.center;
      const x = delta => Math.round(geometry.center_space === "pixel"
        ? cx + delta * geometry.scale
        : (cx - geometry.window.x + delta) * geometry.scale);
      const y = Math.round(geometry.center_space === "pixel"
        ? cy : (cy - geometry.window.y) * geometry.scale);
      if (kind === "point") {
        for (const targetArgs of s.args.steps || [s.args]) Object.assign(targetArgs, { x: x(0), y });
      }
      if (kind === "drag") Object.assign(s.args, {
        from_x: x(-span / 2), from_y: y, to_x: x(span / 2), to_y: y
      });
      if (kind === "endpoint") Object.assign(s.args, { to_x: x(span / 2), to_y: y });
      row.coord_observed = true;
    }
    const r = await tools.computer(s.args);
    row.ok = r.ok;
    if (r.ok === false) row.error = String(r.result || "tool returned ok=false");
    row.full_result = JSON.stringify(r, (key, value) => key === "image_url" ? undefined : value).slice(0, 4000);
    row.elapsed_ms = r.elapsed_ms;
    row.effect = r.effect; row.path = r.path;
    row.execution = r.execution; row.value_verified = r.value_verified;
    row.status = r.status || (r.steps && r.steps[0] && r.steps[0].status);
    row.batch_steps = r.steps && r.steps.length;
    row.changes = r.changes; row.keys = Object.keys(r || {});
    row.result = String(r.result || "").slice(0, 160);
  } catch (e) { row.error = String(e && e.message || e).slice(0, 240); }
  await new Promise(r => setTimeout(r, 500));
  row.t1 = Date.now();
  record(row);
}
text("MATRIX_DONE:" + out.length);
''')


def make_gateway(plan):
    class Gw(BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", 0) or 0))
            try:
                events = plan.next_events(json.loads(body))
            except Exception as e:
                events = [ev_message(f"gateway error: {e!r}")]
                plan.done = True
            payload = sse([ev_created()] + events + [ev_completed()])
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def log_message(self, *a):
            pass
    return Gw


# ---------- 靶子与执行 ----------

def build_target():
    out_dir = os.path.join(os.environ.get("TMPDIR", "/tmp"), "wai-matrix-target")
    contents = os.path.join(out_dir, f"{APP}.app", "Contents")
    binary = os.path.join(contents, "MacOS", APP)
    src = os.path.join(ROOT, "MatrixTarget.swift")
    os.makedirs(os.path.dirname(binary), exist_ok=True)
    with open(os.path.join(contents, "Info.plist"), "wb") as f:
        plistlib.dump({"CFBundleName": APP, "CFBundleExecutable": APP,
                       "CFBundleIdentifier": BUNDLE_ID, "CFBundlePackageType": "APPL",
                       "NSHighResolutionCapable": True, "NSPrincipalClass": "NSApplication"}, f)
    if not os.path.exists(binary) or os.path.getmtime(binary) < os.path.getmtime(src):
        subprocess.run(["swiftc", "-O", "-o", binary, src], check=True)
    return binary


def read_log(path):
    events = []
    if os.path.exists(path):
        with open(path, errors="ignore") as f:
            for line in f:
                try:
                    events.append(json.loads(line))
                except ValueError:
                    pass
    return events


def run_pass(mode, center_space):
    log_path = os.path.join(os.environ.get("TMPDIR", "/tmp"), f"wai-matrix-{mode}.jsonl")
    if os.path.exists(log_path):
        os.remove(log_path)
    # `open -g`:靶子在后台启动,不激活、不抢用户前台;测的就是后台投递。
    app_bundle = os.path.dirname(os.path.dirname(os.path.dirname(build_target())))
    subprocess.run(["open", "-g", "-n", app_bundle, "--env", f"WAI_MATRIX_LOG={log_path}"], check=True)
    ctx = Plan(Ctx(center_space), mode)
    server = ThreadingHTTPServer(("127.0.0.1", PORT), make_gateway(ctx))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        ready = []
        for _ in range(40):
            time.sleep(0.25)
            ready = [e for e in read_log(log_path) if e.get("ev") == "ready"]
            if ready:
                break
        if not ready:
            raise SystemExit("靶子没有写出 ready 事件(窗口未建成?)")
        ctx.ctx.window = ready[0]
        result = run_turn_result(
            "MATRIX: drive WaiMatrixTarget",
            model="gpt-5", model_provider="local",
            config_overrides=[
                'model_providers.local.name="local"',
                f'model_providers.local.base_url="http://127.0.0.1:{PORT}/v1"',
                'model_providers.local.wire_api="responses"',
                "features.code_mode.enabled=true",
                f"features.code_mode.computer_code_first={'true' if mode == 'exec' else 'false'}",
            ],
            timeout=600,
        )
        time.sleep(0.5)
    finally:
        server.shutdown()
        server.server_close()
        subprocess.run(["pkill", "-f", f"{APP}.app/Contents/MacOS/{APP}"], capture_output=True)
    if ctx.setup_error:
        raise SystemExit("实机矩阵未执行：" + ctx.setup_error)
    return ctx, read_log(log_path), result


def window(events, t0, t1):
    return [e for e in events if t0 <= e.get("t", 0) <= (t1 or t0 + 1500)]


def report(mode, plan, events, result):
    rows = []
    if mode == "exec":
        output = plan.exec_text or ""
        if "MATRIX_DONE:" not in output:
            print("exec 未返回矩阵结果：", plan.exec_text or "empty output")
            print("app-server 诊断：", result.diagnostic if result else "no result")
        steps = [json.loads(line) for line in re.findall(r"MATRIX_ROW:(\{[^\n]*\})", output)]
        by_key = {(s["ci"], s["si"]): s for s in steps}
    for ci, case in enumerate(CASES):
        si = len(case["steps"]) - 1
        if mode == "exec":
            s = by_key.get((ci, si))
            if s is None:
                rows.append((case["name"], False, None, "-", "-", "程序未返回该步"))
                continue
            note = s.get("error") or s.get("result", "")
            callable_ok = None if note.startswith("SKIP") else "error" not in s and s.get("ok") is not False
            effect, path = s.get("effect") or "-", s.get("path") or "-"
            status = s.get("status")
            first = by_key.get((ci, 0), s)
            seen = window(events, first["t0"], s.get("t1"))
        else:
            r = plan.results.get((ci, si))
            if r is None:
                rows.append((case["name"], False, None, "-", "-", "未执行到"))
                continue
            text = r["text"] or ""
            callable_ok = None if text.startswith("SKIP") else bool(text) and not text.startswith("BUILD ERROR")
            args = r.get("args") or {}
            if args.get("action") not in {"list_apps", "find_elements", "inspect_element", "zoom", "wait"}:
                callable_ok = bool(re.search(r"API 已接受|事件已投递|执行状态未分类|\"status\"", text))
            note, effect, path = text, "-", "-"
            status_match = re.search(r'"status"\s*:\s*"([^"]+)"', text)
            status = status_match.group(1) if status_match else None
            first = plan.results.get((ci, 0), r)
            seen = window(events, first["t0"], r["t1"])
        received = case["expect"](seen) if case["expect"] else None
        contract_ok = True
        if case.get("status"):
            contract_ok &= status == case["status"]
        if case.get("min_elapsed_ms"):
            elapsed = s.get("elapsed_ms", 0) if mode == "exec" else int((re.search(r'"elapsed_ms"\s*:\s*(\d+)', note) or [None, "0"])[1])
            contract_ok &= case["min_elapsed_ms"] <= elapsed < 2000
        if case.get("error_has"):
            contract_ok &= case["error_has"] in (s.get("full_result", "") if mode == "exec" else note)
        if case.get("value_verified"):
            contract_ok &= (s.get("value_verified") is True if mode == "exec"
                            else "回读与请求一致" in note)
        if case.get("execution"):
            contract_ok &= (s.get("execution") == case["execution"] if mode == "exec"
                            else ("API 已接受" if case["execution"] == "accepted" else "事件已投递") in note)
        if case.get("batch_stopped"):
            contract_ok &= (s.get("batch_steps") == 1 if mode == "exec"
                            else note.count('"condition"') == 1)
        if case.get("coordinate"):
            contract_ok &= (s.get("coord_observed") is True if mode == "exec"
                            else (ci, si) in plan.refreshed_steps)
        if received is None and any(k in case for k in ("status", "value_verified", "execution", "batch_stopped", "coordinate")):
            received = contract_ok
        elif received is not None:
            received = received and contract_ok
        # 回执里点到的对象、实际执行路径也算地面真值的一部分(路径只有 exec 面带回)。
        if received and case.get("note_has") and case["note_has"] not in note:
            received = False
        if received and case.get("path") and mode == "exec" and path != case["path"]:
            received = False
        rows.append((case["name"], callable_ok, received, effect, path, note.replace("\n", " ")[:110]))

    c = plan.ctx
    print(f"\n[几何] window={c.window} img_w={c.img_w} 已索引 id={sorted(c.elements)}")
    print(f"\n===== CU 动作矩阵 · {mode} 面 · turn={result.status if result else 'none'} =====")
    print(f"{'用例':<40}{'可调用':<8}{'断言':<9}{'effect':<12}{'path':<20}工具回执")
    for name, ok, received, effect, path, note in rows:
        mark = {True: "PASS", False: "FAIL", None: "n/a"}
        print(f"{name:<40}{mark[ok]:<8}{mark[received]:<9}{effect:<12}{path:<20}{note}")
    failed = [r for r in rows if r[1] is False or r[2] is False]
    print(f"合计 {len(rows)} 项,未通过 {len(failed)} 项")
    return rows


# ---------- AX 唤醒用例(--suite wake) ----------
# 靶子是 tools/cu-ax-wake-fixtures 构建出的同内容案例应用(每个窗口 ≥40 个带 wake-* 标签的
# 可交互元素)。每个用例开局都是一个新进程(唤醒属性撤不回);WAI_HOME 指到临时目录,
# 名单与观察记录不碰用户真实的 ~/.wai/ax-wake。

FIXTURES = os.path.join(REPO, "tools", "cu-ax-wake-fixtures", "out")
NATIVE = "native"  # 原生 AppKit 对照组 = 动作矩阵的 WaiMatrixTarget

WAKE_CASES = [
    {"name": "Electron · AXManualAccessibility", "app": "WaiWakeElectron", "launch": "plain",
     "expect": {"framework": "electron", "wake": "manual", "verified": "ok"}, "tree_has": "wake-btn-01"},
    {"name": "改名 Electron · 靠 Electron/ 字样识别", "app": "WaiWakeRenamed", "launch": "plain",
     "expect": {"framework": "electron", "wake": "manual", "verified": "ok"}, "tree_has": "wake-btn-01"},
    {"name": "Flutter · EUI", "app": "WaiWakeFlutter", "launch": "plain",
     "expect": {"framework": "flutter", "wake": "eui", "verified": "ok"}, "tree_has": "wake-btn-01"},
    {"name": "CEF · 运行时 EUI(不重启)", "app": "WaiWakeCEF", "launch": "plain",
     "policy": {"cef_relaunch": "never"}, "expect": {"framework": "cef", "wake": "eui"}},
    # 内核拉起/重启时不带 --url,cefsimple 会打开它的默认页(内容随网络而变):
    # 断言落在新进程的命令行确实带上了无障碍开关。
    {"name": "CEF · 已记住「以后都自动重启」", "app": "WaiWakeCEF", "launch": "plain",
     "policy": {"cef_relaunch": "always"}, "note_has": "relaunched", "argv_has": "--force-renderer-accessibility"},
    {"name": "CEF · 由 CU 拉起时直接带开关", "app": "WaiWakeCEF", "launch": "kernel",
     "argv_has": "--force-renderer-accessibility"},
    {"name": "原生 AppKit 对照 · 不发任何唤醒", "app": NATIVE, "launch": "plain",
     "no_observation": True, "no_note": "asked"},
]


def fixture_path(app):
    if app == NATIVE:
        return os.path.dirname(os.path.dirname(os.path.dirname(build_target())))
    return os.path.join(FIXTURES, f"{app}.app")


def quit_fixture(app):
    name = APP if app == NATIVE else app
    subprocess.run(["pkill", "-f", f"{name}.app/Contents/MacOS/"], capture_output=True)
    time.sleep(1.0)


class WakePlan:
    """每个用例一轮 get_app_state;开局前在网关里把靶子拉成新进程、写好名单策略。"""

    def __init__(self, home):
        self.home, self.i, self.texts, self.argv, self.done = home, 0, {}, {}, False

    def setup(self, case):
        quit_fixture(case["app"])
        apps = {}
        if case.get("policy"):
            bundle_id = subprocess.run(["defaults", "read", os.path.join(fixture_path(case["app"]), "Contents", "Info"),
                                        "CFBundleIdentifier"], capture_output=True, text=True).stdout.strip()
            apps[bundle_id] = {"policy": dict(case["policy"], updated_at="2026-01-01T00:00:00.000Z")}
        os.makedirs(os.path.join(self.home, "ax-wake"), exist_ok=True)
        with open(os.path.join(self.home, "ax-wake", "list.json"), "w") as f:
            json.dump({"version": 1, "apps": apps}, f)
        if case["launch"] == "plain":
            if case["app"] == "WaiWakeCEF":  # cefsimple 要靠 --url 才加载夹具页
                subprocess.run([os.path.join(REPO, "tools", "cu-ax-wake-fixtures", "cef", "launch.sh")], check=True)
            else:
                subprocess.run(["open", "-g", "-n", fixture_path(case["app"])], check=True)
            time.sleep(5.0)

    def next_events(self, body):
        outputs = {i.get("call_id"): i for i in body.get("input", [])
                   if isinstance(i, dict) and i.get("type", "").endswith("_output")}
        prev = f"wake-{self.i - 1}"
        if self.i > 0 and prev in outputs and prev not in self.texts:
            self.texts[prev] = output_parts(outputs[prev])[0]
            ps = subprocess.run(["ps", "-axo", "command"], capture_output=True, text=True).stdout
            app = WAKE_CASES[self.i - 1]["app"]
            self.argv[prev] = [l for l in ps.splitlines() if f"{app}.app/Contents/MacOS/" in l]
        if self.i >= len(WAKE_CASES):
            self.done = True
            return [ev_message("wake done")]
        case = WAKE_CASES[self.i]
        self.setup(case)
        app = APP if case["app"] == NATIVE else case["app"]
        call = ev_function_call(f"wake-{self.i}", "computer",
                                {"action": "get_app_state", "app": app, "disable_diff": True})
        self.i += 1
        return [call]


def observations(home):
    out = []
    path = os.path.join(home, "ax-wake", "observations.jsonl")
    if os.path.exists(path):
        with open(path) as f:
            out = [json.loads(line) for line in f if line.strip()]
    return out


def run_wake():
    import tempfile
    missing = [c["app"] for c in WAKE_CASES if c["app"] != NATIVE and not os.path.exists(fixture_path(c["app"]))]
    if missing:
        raise SystemExit(f"缺少案例应用 {sorted(set(missing))}:先跑 tools/cu-ax-wake-fixtures/build.sh")
    home = tempfile.mkdtemp(prefix="wai-wake-home-")
    # CU 拉起靶子要靠 find_app_path 在 ~/Applications 里找到它:测试期间挂个软链,结束即撤。
    user_apps = os.path.expanduser("~/Applications")
    os.makedirs(user_apps, exist_ok=True)
    links = []
    for app in {c["app"] for c in WAKE_CASES if c["launch"] == "kernel"}:
        link = os.path.join(user_apps, f"{app}.app")
        if not os.path.exists(link):
            os.symlink(fixture_path(app), link)
            links.append(link)
    plan = WakePlan(home)
    server = ThreadingHTTPServer(("127.0.0.1", PORT), make_gateway(plan))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    os.environ["WAI_HOME"] = home
    try:
        result = run_turn_result(
            "MATRIX: AX wake suite", model="gpt-5", model_provider="local",
            config_overrides=[
                'model_providers.local.name="local"',
                f'model_providers.local.base_url="http://127.0.0.1:{PORT}/v1"',
                'model_providers.local.wire_api="responses"',
            ],
            timeout=600,
        )
    finally:
        server.shutdown()
        server.server_close()
        for link in links:
            os.remove(link)
        for c in WAKE_CASES:
            quit_fixture(c["app"])
    obs = observations(home)
    print(f"\n===== AX 唤醒用例 · turn={result.status if result else 'none'} · WAI_HOME={home} =====")
    bad = 0
    for i, case in enumerate(WAKE_CASES):
        text = plan.texts.get(f"wake-{i}", "")
        problems = []
        if not text:
            problems.append("没有拿到 get_app_state 的输出")
        if case.get("tree_has") and case["tree_has"] not in text:
            problems.append(f"树里没有 {case['tree_has']}")
        if case.get("min_elements"):
            n = len(re.findall(r'"role"\s*:', text))
            if n < case["min_elements"]:
                problems.append(f"元素只有 {n} 个")
        if case.get("argv_has") and not any(case["argv_has"] in l for l in plan.argv.get(f"wake-{i}", [])):
            problems.append(f"进程命令行没有 {case['argv_has']}")
        if case.get("note_has") and case["note_has"] not in text:
            problems.append(f"缺少说明「{case['note_has']}」")
        if case.get("no_note") and f"(note: {case['no_note']}" in text:
            problems.append(f"不该出现「{case['no_note']}」说明")
        bundle_obs = [o for o in obs if o.get("kind") == "wake" and o.get("name", "").startswith(case["app"])]
        if case.get("no_observation") and [o for o in obs if o.get("bundle_id") == BUNDLE_ID]:
            problems.append("原生 app 不该有唤醒记录")
        for k, v in (case.get("expect") or {}).items():
            if not any(o.get(k) == v for o in bundle_obs):
                problems.append(f"观察记录里没有 {k}={v}(有 {[o.get(k) for o in bundle_obs]})")
        mark = "PASS" if not problems else "FAIL"
        bad += bool(problems)
        note = next((line for line in text.splitlines() if "(note:" in line), "")
        print(f"{case['name']:<36}{mark:<6}{'; '.join(problems) or note[:110]}")
    print(f"合计 {len(WAKE_CASES)} 项,未通过 {bad} 项")
    return bad


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["direct", "exec", "both"], default="both")
    ap.add_argument("--center-space", choices=["screen", "pixel"], default="pixel",
                    help="elements_json 的 center 所在坐标系")
    ap.add_argument("--json", help="把矩阵结果写到这个文件")
    ap.add_argument("--suite", choices=["actions", "wake"], default="actions",
                    help="actions = 动作矩阵;wake = 按框架要 AX 树(需先构建 tools/cu-ax-wake-fixtures)")
    a = ap.parse_args()
    if a.suite == "wake":
        sys.exit(1 if run_wake() else 0)
    all_rows = {}
    for mode in (["direct", "exec"] if a.mode == "both" else [a.mode]):
        plan, events, result = run_pass(mode, a.center_space)
        all_rows[mode] = report(mode, plan, events, result)
    if a.json:
        with open(a.json, "w") as f:
            json.dump(all_rows, f, ensure_ascii=False, indent=1)
    bad = sum(1 for rows in all_rows.values() for r in rows if r[1] is False or r[2] is False)
    sys.exit(1 if bad else 0)
