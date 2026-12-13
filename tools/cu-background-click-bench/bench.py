#!/usr/bin/env python3
"""后台点击离屏基准:假网关回放 + 编译好的内核 + 靶子 app,零真实 token,确定性可重跑。

回放 get_app_state → 双击 → 右键,目标全程在后台,断言:
  1) 光标 state 事件在 get_app_state 返回前到达,带窗口号与逻辑边框;
  2) 双击(cc=1/cc=2)与右键送达靶子视图;
  3) 用户的前台 app 不变、真实光标不动(运行期间有硬件输入则判不定);
  4) turn 结束后靶子收到失活通知(合成焦点已撤销)。
运行期间别点靶子窗口;结束后清掉本次会话的 computer-events/computer-sessions/截图。
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(ROOT, "..", ".."))
sys.path.insert(0, os.path.join(REPO, "app-desktop", "tools"))
from runtime import app_server_turn  # noqa: E402

APP_NAME = "WaiClickTarget"
GATEWAY_PORT = 8413
SINK_PORT = 8414
BUILD_DIR = os.path.join(tempfile.gettempdir(), "wai-click-bench")
REQUESTS = []
SINK_EVENTS = []
ELEMENT = {"index": None}


def sse(events):
    return "".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in events).encode()


def created():
    return {"type": "response.created", "response": {"id": "r"}}


def completed():
    return {"type": "response.completed", "response": {"id": "r", "usage": {
        "input_tokens": 0, "input_tokens_details": None, "output_tokens": 0,
        "output_tokens_details": None, "total_tokens": 0}}}


def computer_call(call_id, args):
    return {"type": "response.output_item.done", "item": {
        "type": "function_call", "call_id": call_id, "name": "computer",
        "arguments": json.dumps(args)}}


def tool_output_text(body):
    texts = []
    for item in body.get("input", []):
        if not isinstance(item, dict) or item.get("type") != "function_call_output":
            continue
        output = item.get("output")
        if isinstance(output, str):
            texts.append(output)
        elif isinstance(output, list):
            texts += [c.get("text", "") for c in output if isinstance(c, dict)]
        elif isinstance(output, dict):
            content = output.get("content")
            texts.append(content if isinstance(content, str) else json.dumps(output))
    return "\n".join(texts)


def pad_index(text):
    for line in text.splitlines():
        if "probe pad" in line:
            match = re.search(r"\[(\d+)\]", line)
            if match:
                return match.group(1)
    return None


class Gateway(BaseHTTPRequestHandler):
    """按轮次回放:①get_app_state ②双击 ③右键 ④收尾。"""

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0) or 0)))
        REQUESTS.append((time.time(), body))
        turn = len(REQUESTS)
        if turn == 1:
            events = [computer_call("state", {"action": "get_app_state", "app": APP_NAME})]
        elif turn == 2:
            ELEMENT["index"] = pad_index(tool_output_text(body))
            events = [computer_call("double", {"action": "click", "app": APP_NAME,
                                               "element_index": ELEMENT["index"] or "0",
                                               "click_count": 2})]
        elif turn == 3:
            events = [computer_call("right", {"action": "click", "app": APP_NAME,
                                              "element_index": ELEMENT["index"] or "0",
                                              "mouse_button": "right"})]
        else:
            events = [{"type": "response.output_item.done", "item": {
                "type": "message", "role": "assistant", "id": "m",
                "content": [{"type": "output_text", "text": "bench done"}]}}]
        payload = sse([created(), *events, completed()])
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *args):
        pass


class CursorSink(BaseHTTPRequestHandler):
    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0) or 0))
        try:
            SINK_EVENTS.append((time.time(), json.loads(raw)))
        except ValueError:
            pass
        # 旁路是 fire-and-forget,发完即断开,回写失败无需处理。
        try:
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"{}")
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *args):
        pass


def build():
    app_macos = os.path.join(BUILD_DIR, f"{APP_NAME}.app", "Contents", "MacOS")
    target = os.path.join(app_macos, APP_NAME)
    probe = os.path.join(BUILD_DIR, "probe_state")
    os.makedirs(app_macos, exist_ok=True)
    import plistlib
    with open(os.path.join(BUILD_DIR, f"{APP_NAME}.app", "Contents", "Info.plist"), "wb") as f:
        plistlib.dump({"CFBundleName": APP_NAME, "CFBundleExecutable": APP_NAME,
                       "CFBundleIdentifier": "com.wai.clickbench", "CFBundlePackageType": "APPL",
                       "NSPrincipalClass": "NSApplication"}, f)
    for src, out in (("ClickTarget.swift", target), ("probe_state.swift", probe)):
        src_path = os.path.join(ROOT, src)
        if not os.path.exists(out) or os.path.getmtime(out) < os.path.getmtime(src_path):
            subprocess.run(["swiftc", "-O", "-o", out, src_path], check=True)
    return target, probe


def probe_state(probe, *args):
    out = subprocess.check_output([probe, *args]).decode().strip().splitlines()[-1]
    return json.loads(out)


def cleanup_session(thread_id):
    if not thread_id:
        return
    home = os.path.expanduser("~/.wai")
    for path in (os.path.join(home, "computer-events", thread_id),
                 os.path.join(home, "computer-sessions", thread_id),
                 os.path.join(tempfile.gettempdir(), "wai-computer-shots", thread_id)):
        shutil.rmtree(path, ignore_errors=True)


def main():
    target_bin, probe = build()
    for port, handler in ((GATEWAY_PORT, Gateway), (SINK_PORT, CursorSink)):
        server = ThreadingHTTPServer(("127.0.0.1", port), handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()

    log_path = os.path.join(BUILD_DIR, "target.log")
    user_front = probe_state(probe)["front"]
    target = subprocess.Popen([target_bin], env=dict(os.environ, WAI_CLICK_LOG=log_path),
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(1.5)
    # 脚本拉起的 app 会自己成为真实前台;不还回去测到的就是前台路径。
    if probe_state(probe)["front"] == target.pid:
        probe_state(probe, "front", str(user_front))
        time.sleep(0.5)
    if probe_state(probe)["front"] == target.pid:
        target.terminate()
        print("ABORT: 靶子 app 停在前台,无法测后台路径")
        return 2

    os.environ["WAI_CURSOR_SINK"] = f"http://127.0.0.1:{SINK_PORT}/overlay/cursor"
    # turn 结束后合成焦点由内核异步撤销,关闭前多留一会儿才观察得到。
    original_close = app_server_turn._JsonRpcSession.close
    app_server_turn._JsonRpcSession.close = lambda self: (time.sleep(2.0), original_close(self))[1]
    rollout_dir = tempfile.mkdtemp(prefix="wai-click-bench-rollouts-")
    before = probe_state(probe)
    try:
        result = app_server_turn.run_turn_result(
            "BENCH: click a background target",
            model="gpt-5",
            model_provider="local",
            config_overrides=[
                'model_providers.local.name="local"',
                f'model_providers.local.base_url="http://127.0.0.1:{GATEWAY_PORT}/v1"',
                'model_providers.local.wire_api="responses"',
                "features.code_mode=false",
            ],
            timeout=180,
            rollout_dir=rollout_dir,
        )
        after = probe_state(probe)
    finally:
        app_server_turn._JsonRpcSession.close = original_close
        target.terminate()
        shutil.rmtree(rollout_dir, ignore_errors=True)
    cleanup_session(result.thread_id if result else None)

    lines = open(log_path).read().splitlines()
    state = next((b for t, b in SINK_EVENTS
                  if b.get("action") == "state" and b.get("pid") == target.pid
                  and len(REQUESTS) > 1 and t < REQUESTS[1][0]), None)
    last_click = max((i for i, line in enumerate(lines) if line.startswith("rightDown")), default=-1)
    hardware_quiet = after["moves"] == before["moves"] and after["clicks"] == before["clicks"]
    checks = {
        "光标 state 先于 get_app_state 返回,带窗口号与逻辑边框":
            bool(state and state.get("targetWindowId") and state.get("targetFrame")),
        "双击送达(cc=1 / cc=2)":
            any(line.startswith("down cc=1") for line in lines)
            and any(line.startswith("down cc=2") for line in lines),
        "右键送达": last_click >= 0,
        "turn 结束后合成焦点已撤销": "didResignActive" in lines[last_click + 1:],
    }
    print("\n===== CU 后台点击离屏基准 =====")
    print(f"turn 终态: {result.status if result else 'none'};靶子 pid {target.pid};元素 {ELEMENT['index']}")
    ok = True
    for name, passed in checks.items():
        print(f"  [{'PASS' if passed else 'FAIL'}] {name}")
        ok = ok and passed
    if hardware_quiet:
        for name, passed in (("用户前台 app 未被切换", before["front"] == after["front"]),
                             ("真实光标未移动", (before["x"], before["y"]) == (after["x"], after["y"]))):
            print(f"  [{'PASS' if passed else 'FAIL'}] {name}")
            ok = ok and passed
    else:
        print("  [SKIP] 前台与真实光标:运行期间有硬件鼠标输入,无法归因")
    if not ok:
        print("\n--- 靶子日志 ---\n" + "\n".join(lines))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
