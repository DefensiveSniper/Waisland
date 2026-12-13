#!/usr/bin/env python3
"""长链路 CU 离屏基准:靶子 app + 假网关脚本回放,零真实 token,确定性可重跑。

验证链路(默认 deterministic 模式):
  1) 直调变更类 computer 动作 → 断言被 R2 code-first 拦截并回自纠文案;
  2) exec 程序内 15 次嵌套 computer 调用(5 项 × set_value/click/get_app_state)
     消费结构化 elements 数组、按 count 标签做结构化验证 → 断言链路完成;
  3) 整条长链路 = 3 个模型轮(直调探针/exec/收尾),对照纯直调形态 ≈ 2+3N 轮。

--live 模式走真实网关(耗 token),只发任务 prompt,从 computer-events 统计轮次;
默认不跑。运行期间不要亲手操作靶子窗口(会触发 user_yield 让位)。
"""
import argparse
import glob
import json
import os
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(ROOT, "..", ".."))
sys.path.insert(0, os.path.join(REPO, "app-desktop", "tools"))
from runtime.app_server_turn import run_turn_result  # noqa: E402

PORT = 8412
N_ITEMS = 5
APP_NAME = "WaiBenchTarget"

JS_PROGRAM = r'''// @exec: {"description": "Bench: add 5 items via UI loop", "yield_time_ms": 120000, "max_output_tokens": 4000}
const APP = "WaiBenchTarget";
const state = await tools.computer({ action: "get_app_state", app: APP, disable_diff: true });
const els = state.elements || [];
const field = els.find(e => (e.id || "") === "bench.field")
  || els.find(e => (e.role || "").includes("TextField") && !((e.label || "").startsWith("count")));
const add = els.find(e => (e.id || "") === "bench.add")
  || els.find(e => (e.label || "") === "Add");
if (!field || !add) {
  text(JSON.stringify({ ok: false, reason: "anchors missing", sample: els.slice(0, 15) }));
  exit();
}
progress("anchors located");
const trail = [];
for (let i = 1; i <= 5; i++) {
  await tools.computer({ action: "set_value", app: APP, element_index: String(field.i), value: "item-" + i });
  await tools.computer({ action: "click", app: APP, element_index: String(add.i) });
  const s = await tools.computer({ action: "get_app_state", app: APP });
  const countEl = (s.elements || []).find(e => ((e.value || e.label || "") + "").startsWith("count:"));
  trail.push(countEl ? (countEl.value || countEl.label) : {
    miss: i, n: (s.elements || []).length,
    els: (s.elements || []).slice(0, 6).map(e => [e.label, e.value]),
  });
  progress("added item-" + i);
}
text(JSON.stringify({ ok: trail[trail.length - 1] === "count: 5", trail }));
'''

CAPTURED = []


def sse(events):
    return "".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in events).encode()


def ev_created():
    return {"type": "response.created", "response": {"id": "r"}}


def ev_completed():
    return {
        "type": "response.completed",
        "response": {"id": "r", "usage": {
            "input_tokens": 0, "input_tokens_details": None,
            "output_tokens": 0, "output_tokens_details": None, "total_tokens": 0}},
    }


def ev_function_call(call_id, name, args):
    return {"type": "response.output_item.done",
            "item": {"type": "function_call", "call_id": call_id, "name": name,
                     "arguments": json.dumps(args)}}


def ev_custom_tool_call(call_id, name, input_text):
    return {"type": "response.output_item.done",
            "item": {"type": "custom_tool_call", "call_id": call_id, "name": name,
                     "input": input_text}}


def ev_message(text_):
    return {"type": "response.output_item.done",
            "item": {"type": "message", "role": "assistant", "id": "m",
                     "content": [{"type": "output_text", "text": text_}]}}


class Gw(BaseHTTPRequestHandler):
    """按轮次回放:①直调 click(R2 探针) ②exec 程序 ③收尾。"""

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0) or 0))
        try:
            CAPTURED.append(json.loads(body))
        except Exception:
            CAPTURED.append({"_raw": body[:400].decode("utf8", "ignore")})
        turn = len(CAPTURED)
        if turn == 1:
            events = [ev_created(),
                      ev_function_call("probe-1", "computer",
                                       {"action": "click", "app": APP_NAME, "element_index": "1"}),
                      ev_completed()]
        elif turn == 2:
            events = [ev_created(),
                      ev_custom_tool_call("exec-1", "exec", JS_PROGRAM),
                      ev_completed()]
        else:
            events = [ev_created(), ev_message("bench done"), ev_completed()]
        payload = sse(events)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *a):
        pass


def build_target():
    # 必须是 .app 包:内核 pid_of_app 只认 `.app/Contents/MacOS` 内的进程(防 Helper 误命中)。
    out_dir = os.path.join(os.environ.get("TMPDIR", "/tmp"), "wai-bench-target")
    macos_dir = os.path.join(out_dir, f"{APP_NAME}.app", "Contents", "MacOS")
    binary = os.path.join(macos_dir, APP_NAME)
    src = os.path.join(ROOT, "TargetApp.swift")
    if not os.path.exists(binary) or os.path.getmtime(binary) < os.path.getmtime(src):
        os.makedirs(macos_dir, exist_ok=True)
        info = {
            "CFBundleName": APP_NAME,
            "CFBundleExecutable": APP_NAME,
            "CFBundleIdentifier": "com.wai.benchtarget",
            "CFBundlePackageType": "APPL",
            "NSHighResolutionCapable": True,
            "NSPrincipalClass": "NSApplication",
        }
        import plistlib
        with open(os.path.join(out_dir, f"{APP_NAME}.app", "Contents", "Info.plist"), "wb") as f:
            plistlib.dump(info, f)
        subprocess.run(["swiftc", "-O", "-o", binary, src], check=True)
    return binary


def call_outputs(body, type_name):
    out = []
    for item in body.get("input", []):
        if isinstance(item, dict) and item.get("type") == type_name:
            out.append(item)
    return out


def output_text(item):
    output = item.get("output")
    if isinstance(output, str):
        return output
    if isinstance(output, dict):
        content = output.get("content")
        if isinstance(content, str):
            return content
        if isinstance(content, list):
            return "\n".join(str(c.get("text", "")) for c in content if isinstance(c, dict))
    if isinstance(output, list):
        return "\n".join(str(c.get("text", "")) for c in output if isinstance(c, dict))
    return json.dumps(output, ensure_ascii=False)


def count_events_since(start_ts):
    base = os.path.expanduser("~/.wai/computer-events")
    calls = 0
    for path in glob.glob(os.path.join(base, "*", "events.jsonl")):
        if os.path.getmtime(path) < start_ts:
            continue
        with open(path, "r", errors="ignore") as f:
            for line in f:
                if '"' in line:
                    calls += 1
    return calls


def run_deterministic():
    target_bin = build_target()
    target = subprocess.Popen([target_bin])
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Gw)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    started = time.time()
    try:
        time.sleep(1.5)
        result = run_turn_result(
            "BENCH: drive WaiBenchTarget",
            model="gpt-5",
            model_provider="local",
            config_overrides=[
                'model_providers.local.name="local"',
                f'model_providers.local.base_url="http://127.0.0.1:{PORT}/v1"',
                'model_providers.local.wire_api="responses"',
                "features.code_mode=true",
            ],
            timeout=300,
        )
    finally:
        server.shutdown()
        target.terminate()

    wall = time.time() - started
    if len(CAPTURED) < 3:
        print(f"FAIL: expected ≥3 model rounds, got {len(CAPTURED)}; "
              f"turn status={result and result.status} diag={result and result.diagnostic}")
        return 1

    checks = {}
    probe_outputs = call_outputs(CAPTURED[1], "function_call_output")
    probe_text = "\n".join(output_text(i) for i in probe_outputs)
    checks["R2 拦截直调 click(自纠文案在场)"] = "code-first" in probe_text and "exec" in probe_text
    checks["R2 文案含逃生口"] = "computer_code_first" in probe_text

    exec_outputs = call_outputs(CAPTURED[2], "custom_tool_call_output")
    exec_text = "\n".join(output_text(i) for i in exec_outputs)
    checks["exec 单轮完成(未跨 yield)"] = "Script completed" in exec_text
    checks["程序结构化验证通过(count: 5)"] = '"ok":true' in exec_text.replace(" ", "") \
        or '"ok": true' in exec_text
    checks["trail 含 5 步计数"] = '"count: 5"' in exec_text

    print("\n===== CU 长链路离屏基准(deterministic) =====")
    print(f"模型轮数: {len(CAPTURED)}(观察探针→exec→收尾;直调形态同任务 ≈ {2 + 3 * N_ITEMS} 轮)")
    print(f"墙钟: {wall:.1f}s;turn 终态: {result.status if result else 'none'}")
    print(f"computer-events 近似动作数(运行窗口内): {count_events_since(started)}")
    ok = True
    for name, passed in checks.items():
        print(f"  [{'PASS' if passed else 'FAIL'}] {name}")
        ok = ok and passed
    if not ok:
        print("\n--- probe output ---\n" + probe_text[:800])
        print("\n--- exec output ---\n" + exec_text[:1500])
    return 0 if ok else 1


def run_live():
    target_bin = build_target()
    target = subprocess.Popen([target_bin])
    started = time.time()
    try:
        time.sleep(1.5)
        result = run_turn_result(
            "用 computer 工具操作 WaiBenchTarget 应用:向输入框依次填入 item-1 到 item-5,"
            "每次填完点击 Add 按钮,最后确认计数标签显示 count: 5,汇报每一步的计数变化。",
            config_overrides=["features.code_mode=true"],
            timeout=600,
        )
    finally:
        target.terminate()
    print("\n===== CU 长链路基准(live,耗真实 token) =====")
    print(f"turn 终态: {result.status if result else 'none'};墙钟 {time.time() - started:.0f}s")
    print(f"computer-events 近似动作数: {count_events_since(started)}")
    print((result.text or "")[:1200] if result else "no result")
    return 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--live", action="store_true", help="真实网关模式(耗 token),默认假网关确定性回放")
    args = parser.parse_args()
    sys.exit(run_live() if args.live else run_deterministic())
