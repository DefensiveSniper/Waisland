"""One isolated app-server turn. Forward island requests to the desktop test bundle."""
import contextlib
import hashlib
import http.client
import http.server
import json
import os
from pathlib import Path
import re
import secrets
import select
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "app-desktop/tools/runtime"))
from app_server_turn import _JsonRpcSession

MODEL = "opencode-go/deepseek-v4.1-flash"
EFFORT = "high"
TOOLS = {t["name"] for t in json.loads((ROOT / "app-desktop/tools/runtime/island_specs/browser.json").read_text())}


def tool_outputs(items):
    # 只检查回传给模型的工具输出，任务、模型生成的代码和独立 DOM 断言都不计入。
    return "\n".join(str(item.get("output", "")) for item in items
                     if item.get("type") in ("function_call_output", "custom_tool_call_output"))


@contextlib.contextmanager
def gateway(config, requests, marker):
    # 内核仅持有本轮随机令牌。中继逐行转发 SSE，记录请求配置，不保存请求正文或密钥。
    token = secrets.token_hex(24)
    url = config["base_url"].rstrip("/") + "/responses"
    if not url.startswith("https://"):
        raise ValueError("expected HTTPS gateway")

    class Relay(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            if self.path != "/v1/responses" or self.headers.get("Authorization") != "Bearer " + token:
                return self.send_error(403)
            raw = self.rfile.read(int(self.headers["Content-Length"]))
            body = json.loads(raw)
            effort = (body.get("reasoning") or {}).get("effort")
            tools = body.get("tools", [])
            record = dict(model=body["model"], effort=effort,
                          tools=[t.get("name", t.get("type")) for t in tools],
                          instructions=hashlib.sha256(body.get("instructions", "").encode()).hexdigest(),
                          status=0)
            outputs = tool_outputs(body.get("input", []))
            record["feedback"] = bool(re.search(r'"execution"\s*:\s*"(observed|dispatched|dispatchedAndRead|closed)"', outputs))
            if marker:
                record["received"] = marker in outputs
            requests.append(record)
            if body["model"] != MODEL or effort != EFFORT or len(requests) > 15:
                return self.send_error(400, "benchmark request mismatch or round limit")
            headers = {"User-Agent":"WAI-BrowserBench/1.0","Authorization": "Bearer " + config["WAI_LOCAL_API_KEY"].strip(),
                       "Content-Type": "application/json", "Accept": "text/event-stream"}
            start = time.monotonic()
            try:
                req = urllib.request.Request(url, raw, headers)
                with urllib.request.urlopen(req, timeout=60) as stream:
                    record["status"] = stream.status
                    self.send_response(stream.status)
                    self.send_header("Content-Type", stream.headers["Content-Type"])
                    self.end_headers()
                    for line in stream:
                        self.wfile.write(line)
                        if line.startswith(b"data: ") and b'"response.completed"' in line:
                            response = json.loads(line[6:]).get("response", {})
                            record["returned"] = response.get("model")
                            record["outputs"] = [o.get("name", o["type"]) for o in response.get("output", [])]
                            code = "\n".join(str(o.get("input", "")) for o in response.get("output", [])
                                             if o.get("name") == "exec")
                            record["fields"] = sorted(set(re.findall(r"\b(structuredContent|highlights|isError)\b", code)))
                            record["usage"] = response.get("usage")
                            self.wfile.write(b"\n")
                            break
                    else:
                        record["error"] = "IncompleteResponse"
            except urllib.error.HTTPError as exc:
                record["status"] = exc.code
                self.send_error(exc.code)
            except (OSError, ValueError, http.client.HTTPException) as exc:
                record["error"] = type(exc).__name__
                if not record["status"]:
                    self.send_error(502)
            finally:
                record["seconds"] = round(time.monotonic() - start, 3)

    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Relay) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            yield server.server_port, token
        finally:
            server.shutdown()


def launch(binary, port, token, env, mode):
    options = dict(model_provider="bench", model=MODEL, model_reasoning_effort=EFFORT,
                   model_supports_reasoning_summaries=True, island_lane="main", web_search="disabled")
    options.update({"model_providers.bench." + k: v for k, v in dict(
        name="bench", base_url=f"http://127.0.0.1:{port}/v1", wire_api="responses",
        env_key="WAI_BENCH_TOKEN", request_max_retries=2, stream_max_retries=0).items()})
    options.update({"features." + k: v for k, v in dict(
        island_browser=True, image_generation=False, shell_tool=False, computer_tool=False, multi_agent=False, code_mode=mode == "code",
        code_mode_only=mode == "code", deferred_tool_loading=True).items()})
    argv = [str(binary)]
    for key, value in options.items():
        argv += ["-c", key + "=" + json.dumps(value)]
    process = subprocess.Popen(argv, cwd=env["HOME"], env=dict(env, WAI_BENCH_TOKEN=token),
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               text=True, bufsize=1)
    return _JsonRpcSession(process)


def desktop(host, params=None):
    if params is not None:
        host.stdin.write(json.dumps(params) + "\n")
        host.stdin.flush()
    while select.select([host.stdout], [], [], 45)[0]:
        line = host.stdout.readline()
        if not line:
            raise RuntimeError("desktop host exited")
        if line.startswith("@@bench "):
            return json.loads(line[8:])
    raise TimeoutError("desktop host timed out")


def read_reply(result):
    text = result["contentItems"][0]["text"]
    if text.startswith("{") and '"feedback"' in text:
        reply = json.loads(text)
        return reply["text"], reply["feedback"]
    return text, {}


def turn(session, host, row, cwd, task, origins, marker):
    deadline = time.monotonic() + 210
    thread = tid = None

    def handle(msg):
        method, p = msg.get("method"), msg.get("params", {})
        if method == "island/tool/call":
            name, args = p["tool"], p["arguments"]
            if not thread or not tid or p["threadId"] != thread or p["turnId"] != tid or name not in TOOLS:
                return session.respond_to_server_request(msg)
            start = time.monotonic()
            url = args.get("url")
            if url and not any(url.startswith(origin + "/") for origin in origins):
                result = {"success": False, "contentItems": [{"type":"inputText","text":"网址不属于本次测试站点"}]}
            else:
                result = desktop(host, p)
            text, feedback = read_reply(result)
            row["calls"].append(dict(name=name, args=args, ok=result["success"],
                                     ms=round(1000*(time.monotonic()-start), 2), bytes=len(text.encode()),
                                     request=len(row["requests"]), evidence=bool(marker and marker in text),
                                     feedback=feedback,
                                     snapshot="RootWebArea" in text, head=text[:200]))
            session._write({"id": msg["id"], "result": result})
        elif method == "item/completed":
            i = p["item"]
            row["items"].append(i["type"])
            if i["type"] == "agentMessage":
                row["answer"] = i.get("text", "")
        elif method == "thread/tokenUsage/updated":
            row["usage"] = p["tokenUsage"]["total"]
        elif method == "turn/completed":
            row["status"] = p["turn"]["status"]
            if p["turn"].get("error"):
                row["error"] = p["turn"]["error"]["message"][:250]
        else:
            session.respond_to_server_request(msg)

    def request(name, **params):
        return session.request(name, params, deadline, handle)

    request("initialize", clientInfo=dict(name="wai-island", version="1.0"),
            capabilities=dict(experimentalApi=True))
    session.notify("initialized", {})
    thread = request("thread/start", cwd=cwd, sandbox="read-only", approvalPolicy="never",
                     model=MODEL, modelProvider="bench", ephemeral=True)["thread"]["id"]
    start = time.monotonic()
    tid = request("turn/start", threadId=thread, input=[dict(type="text", text=task)],
                  effort=EFFORT, model=MODEL)["turn"]["id"]
    while "status" not in row:
        handle(session.next_message(deadline, keep=False))
    row["elapsed"] = round(time.monotonic() - start, 3)


@contextlib.contextmanager
def desktop_process(bundle):
    # 浏览器资料、截图和内核会话共享本次任务的临时目录，宿主退出后再删除。
    with tempfile.TemporaryDirectory() as home:
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=home, WAI_HOME=home, TMPDIR=home,
                   WAI_NO_KEYCHAIN="1", WAI_APP_SERVER_DISABLE_MANAGED_CONFIG="1", LANG="en_US.UTF-8",
                   WAI_BROWSER_ROOT=home+"/profile", WAI_SNAPSHOT_BROWSER="1")
        host = subprocess.Popen([bundle / "Contents/MacOS/BrowserBench"], cwd=home, env=env,
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                text=True, bufsize=1)
        try:
            yield host, env
        finally:
            host.stdin.close()
            try:
                host.wait(timeout=8)
            except subprocess.TimeoutExpired:
                host.kill()
                host.wait()
            finally:
                host.stdout.close()


def execute(binary, bundle, config, mode, task, setup, origins, marker=""):
    row = dict(requests=[], calls=[], items=[], answer="", mode=mode, task=task)
    with gateway(config, row["requests"], marker) as (port, token), desktop_process(bundle) as (host, env):
        home = env["HOME"]
        if "#ATTACHMENT#" in task:
            file = Path(home) / "fixture.txt"
            file.write_text("BENCH-ONLY")
            task = task.replace("#ATTACHMENT#", str(file))
        try:
            desktop(host)
            for url in setup:
                result = desktop(host, dict(tool="browser_open", arguments={"url":url}, callId="setup"))
                if not result["success"]:
                    raise RuntimeError("cannot prepare tab")
            session = launch(binary, port, token, env, mode)
            try:
                turn(session, host, row, home, task, origins, marker)
            finally:
                session.close()
            row["tabs"] = [json.loads(t["data"]) for t in desktop(host, {"inspect":True})["tabs"]]
        except Exception as exc:
            row["status"] = "infrastructure"
            row["error"] = str(exc)[:300]
        return json.loads(json.dumps(row).replace(home, "<profile>").replace(token, "<token>"))
