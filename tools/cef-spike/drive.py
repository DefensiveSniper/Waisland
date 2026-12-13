#!/usr/bin/env python3
"""驱动 CEF 内嵌试验:经 stdin/stdout 给宿主发命令与原始 CDP 消息,收结果。

用法:
  drive.py interact <CEFSpike.app> <cache目录> [宿主额外参数…]   可信输入、无障碍树、跨域框、后台与收起
  drive.py persist  <CEFSpike.app> <cache目录> [宿主额外参数…]   开一次页面,记下启动时读到的 cookie 与 localStorage,正常退出
测试页要先用 http.server 起在 127.0.0.1:18761(main.html)与 localhost 框 18762(frame.html)。
"""
import json
import os
import statistics
import subprocess
import sys
import threading
import time

MAIN_URL = "http://127.0.0.1:18761/main.html"


class Spike:
    def __init__(self, app, cache, extra):
        exe = os.path.join(app, "Contents/MacOS/CEFSpike")
        os.makedirs(cache, exist_ok=True)
        args = ["--cache", cache, "--url", MAIN_URL] + extra
        self.events = []
        self.cv = threading.Condition()
        self.next_id = 0
        self.p = None
        if os.environ.get("SPIKE_LAUNCH") == "open":
            # 经 LaunchServices 在后台启动(open -g),和登录项一样不带前台激活;stdin/stdout 走命名管道
            fin, fout = os.path.join(cache, "in.fifo"), os.path.join(cache, "out.fifo")
            for f in (fin, fout):
                if os.path.exists(f):
                    os.remove(f)
                os.mkfifo(f)
            subprocess.Popen(["open", "-g", "-n", "-a", app, "--stdin", fin, "--stdout", fout,
                              "--stderr", os.path.join(cache, "stderr.log"), "--args"] + args)
            box = {}
            t = threading.Thread(target=lambda: box.setdefault("w", open(fin, "w", buffering=1)))
            t.start()
            self.out = open(fout, "r")
            t.join()
            self.inp = box["w"]
        else:
            self.err = open(os.path.join(cache, "stderr.log"), "a")
            self.p = subprocess.Popen([exe] + args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      stderr=self.err, text=True, bufsize=1)
            self.inp, self.out = self.p.stdin, self.p.stdout
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.out:
            if not line.startswith("@@"):
                continue
            kind, _, payload = line[2:].rstrip("\n").partition(" ")
            try:
                obj = json.loads(payload)
            except ValueError:
                obj = payload
            with self.cv:
                self.events.append((kind, obj))
                self.cv.notify_all()

    def send(self, obj):
        self.inp.write(json.dumps(obj, ensure_ascii=False) + "\n")
        self.inp.flush()

    def mark(self):
        with self.cv:
            return len(self.events)

    def wait(self, pred, timeout=15.0, since=0):
        deadline = time.time() + timeout
        with self.cv:
            i = since
            while True:
                while i < len(self.events):
                    kind, obj = self.events[i]
                    i += 1
                    if pred(kind, obj):
                        return obj
                left = deadline - time.time()
                if left <= 0:
                    return None
                self.cv.wait(left)

    def cdp(self, method, params=None, session=None, timeout=15.0):
        self.next_id += 1
        mid = self.next_id
        msg = {"id": mid, "method": method, "params": params or {}}
        if session:
            msg["sessionId"] = session
        m = self.mark()
        t0 = time.perf_counter()
        self.send({"cmd": "cdp", "msg": msg})
        r = self.wait(lambda k, o: k == "cdp" and isinstance(o, dict) and o.get("id") == mid, timeout, m)
        ms = (time.perf_counter() - t0) * 1000
        if r is None:
            raise TimeoutError(method)
        if "error" in r:
            raise RuntimeError(f"{method}: {r['error']}")
        return r.get("result", {}), ms

    def state(self):
        m = self.mark()
        self.send({"cmd": "state"})
        return self.wait(lambda k, o: k == "state", 5, m)

    def app_cmd(self, name):
        m = self.mark()
        self.send({"cmd": name})
        return self.wait(lambda k, o: k == "state", 5, m)

    def console_since(self, m, prefix):
        with self.cv:
            out = []
            for kind, obj in self.events[m:]:
                if kind == "console" and isinstance(obj, dict) and obj["message"].startswith(prefix):
                    out.append(obj["message"][len(prefix):])
            return out

    def quit(self):
        m = self.mark()
        try:
            self.send({"cmd": "quit"})
        except BrokenPipeError:
            pass
        bye = self.wait(lambda k, o: k == "bye", 20, m)
        if self.p is None:
            time.sleep(1.0)  # open 启动的不是子进程,等它自己退出
            return bye
        try:
            self.p.wait(10)
        except subprocess.TimeoutExpired:
            self.p.kill()
        return bye


def evaluate(s, expr, session=None):
    r, ms = s.cdp("Runtime.evaluate", {"expression": expr, "returnByValue": True}, session)
    return r.get("result", {}).get("value"), ms


def rect_center(s, expr, session=None):
    v, _ = evaluate(s, f"JSON.stringify(({expr}).getBoundingClientRect())", session)
    r = json.loads(v)
    return r["x"] + r["width"] / 2, r["y"] + r["height"] / 2


CLICK_STEPS = []


def click(s, x, y):
    steps = []
    for p in ({"type": "mouseMoved", "x": x, "y": y},
              {"type": "mousePressed", "x": x, "y": y, "button": "left", "clickCount": 1},
              {"type": "mouseReleased", "x": x, "y": y, "button": "left", "clickCount": 1}):
        steps.append(round(s.cdp("Input.dispatchMouseEvent", p)[1], 1))
    CLICK_STEPS.append(steps)
    return sum(steps)


def key(s, ch):
    code = "Key" + ch.upper()
    s.cdp("Input.dispatchKeyEvent", {"type": "keyDown", "key": ch, "code": code, "text": ch,
                                     "windowsVirtualKeyCode": ord(ch.upper())})
    s.cdp("Input.dispatchKeyEvent", {"type": "keyUp", "key": ch, "code": code,
                                     "windowsVirtualKeyCode": ord(ch.upper())})


def events_after(s, m, settle=0.4):
    time.sleep(settle)
    return [json.loads(x) for x in s.console_since(m, "EVT ")]


def summarize(evts):
    """{frame/type: trusted} 的紧凑形式,同类事件只记一次。"""
    out = {}
    for e in evts:
        out.setdefault(f"{e['frame']}:{e['type']}@{e['id']}", e["trusted"])
    return out


def compact_snapshot(nodes):
    """把 AX 节点压成 Playwright 式的 `role "name" [ref]` 行,量一下给模型看的大小。"""
    lines = []
    for n in nodes:
        if n.get("ignored"):
            continue
        role = n.get("role", {}).get("value", "")
        name = n.get("name", {}).get("value", "")
        if role in ("none", "generic", "InlineTextBox", "StaticText", "LineBreak") and not name:
            continue
        lines.append(f'{role} "{name}" [ref={n.get("backendDOMNodeId")}]')
    return lines


def ax_lookup(nodes, name):
    for n in nodes:
        if n.get("name", {}).get("value") == name:
            return {"role": n.get("role", {}).get("value"), "value": n.get("value", {}).get("value")}
    return None


def probe_input(s, label, iframe_session):
    """在当前窗口状态下点主页面按钮、主页面输入框打字、点跨域框里的按钮,看事件到没到、可不可信。"""
    res = {}
    m = s.mark()
    CLICK_STEPS.clear()
    bx, by = rect_center(s, "document.getElementById('btn')")
    before = s.state()
    res["click_ms"] = round(click(s, bx, by), 1)
    after = s.state()
    res["cursor_moved_during_click"] = before["cursor"] != after["cursor"]
    res["frontmost_before_after"] = [before["frontmost"], after["frontmost"]]
    ux, uy = rect_center(s, "document.getElementById('user')")
    click(s, ux, uy)
    key(s, "a")
    s.cdp("Input.insertText", {"text": "hello"})
    if iframe_session:
        fx, fy = rect_center(s, "document.getElementById('f')")
        ix, iy = rect_center(s, "document.getElementById('fbtn')", iframe_session)
        fr, _ = evaluate(s, "JSON.stringify(document.getElementById('f').getBoundingClientRect())")
        fr = json.loads(fr)
        click(s, fr["x"] + 1 + ix, fr["y"] + 1 + iy)  # 框有 1px 边框
    res["events"] = summarize(events_after(s, m))
    res["user_value"], _ = evaluate(s, "document.getElementById('user').value")
    evaluate(s, "document.getElementById('user').value=''")
    res["state"] = s.state()
    res["click_steps_ms"] = list(CLICK_STEPS)
    print(f"[{label}]", json.dumps(res, ensure_ascii=False), flush=True)
    return res


def interact(app, cache, extra):
    report = {}
    s = Spike(app, cache, extra)
    init = s.wait(lambda k, o: k in ("initialized", "fatal"), 30)
    report["init"] = init
    load = s.wait(lambda k, o: k == "load" and o.get("main") and "main.html" in o.get("url", ""), 30)
    if not load:
        print(json.dumps({"error": "main page did not load", "init": init}))
        s.quit()
        return
    time.sleep(1.0)
    report["state0"] = s.state()

    # 进程内 DevTools 通道的往返延迟
    rts = [evaluate(s, "1+1")[1] for _ in range(30)]
    report["eval_rtt_ms"] = {"median": round(statistics.median(rts), 2), "max": round(max(rts), 2)}

    # 无障碍树:主页面
    s.cdp("Accessibility.enable")
    tree, ms = s.cdp("Accessibility.getFullAXTree")
    nodes = tree["nodes"]
    names = {n.get("name", {}).get("value") for n in nodes}
    lines = compact_snapshot(nodes)
    report["ax_main"] = {"nodes": len(nodes), "ms": round(ms, 1), "main_button": "Main Button" in names,
                         "frame_button": "Frame Button" in names, "snapshot_lines": len(lines),
                         "snapshot_chars": len("\n".join(lines))}

    # 跨域 iframe:flatten 模式自动挂上子目标,在它的 session 里取无障碍树
    m = s.mark()
    s.cdp("Target.setAutoAttach", {"autoAttach": True, "waitForDebuggerOnStart": False, "flatten": True})
    att = s.wait(lambda k, o: k == "cdp" and isinstance(o, dict) and o.get("method") == "Target.attachedToTarget", 5, m)
    sid = None
    if att:
        sid = att["params"]["sessionId"]
        info = att["params"]["targetInfo"]
        s.cdp("Accessibility.enable", session=sid)
        ftree, fms = s.cdp("Accessibility.getFullAXTree", session=sid)
        fnames = {n.get("name", {}).get("value") for n in ftree["nodes"]}
        report["ax_iframe"] = {"target_type": info.get("type"), "url": info.get("url"), "nodes": len(ftree["nodes"]),
                               "ms": round(fms, 1), "frame_button": "Frame Button" in fnames}
    else:
        report["ax_iframe"] = {"attached": False}

    print("[setup]", json.dumps(report, ensure_ascii=False), flush=True)

    # 输入:窗口显示但不是键盘窗口、应用不在前台
    report["visible_not_key"] = probe_input(s, "visible_not_key", sid)

    # 密码框:打进去之后,无障碍树里能不能读到明文
    px, py = rect_center(s, "document.getElementById('pass')")
    click(s, px, py)
    s.cdp("Input.insertText", {"text": "s3cr!t-pw"})
    tree, _ = s.cdp("Accessibility.getFullAXTree")
    report["password_in_ax"] = ax_lookup(tree["nodes"], "密码")
    print("[password]", json.dumps(report["password_in_ax"], ensure_ascii=False), flush=True)

    # 截图(给 computer 式兜底用)
    shot, sms = s.cdp("Page.captureScreenshot", {"format": "png"})
    report["screenshot"] = {"ms": round(sms, 1), "bytes": len(shot.get("data", "")) * 3 // 4}

    # 窗口藏起来(主窗口关掉)
    s.app_cmd("hide")
    time.sleep(0.8)
    report["hidden"] = probe_input(s, "hidden", sid)
    try:
        shot, sms = s.cdp("Page.captureScreenshot", {"format": "png"}, timeout=5)
        report["hidden"]["screenshot_ms"] = round(sms, 1)
    except Exception as e:  # noqa: BLE001
        report["hidden"]["screenshot_error"] = str(e)
    s.app_cmd("show")
    time.sleep(0.5)

    # 视图摘下窗口(右侧面板收起)
    s.app_cmd("detach")
    time.sleep(0.8)
    report["detached"] = probe_input(s, "detached", sid)
    try:
        shot, sms = s.cdp("Page.captureScreenshot", {"format": "png"}, timeout=5)
        report["detached"]["screenshot_ms"] = round(sms, 1)
    except Exception as e:  # noqa: BLE001
        report["detached"]["screenshot_error"] = str(e)
    s.app_cmd("attach")
    time.sleep(0.5)

    # 视图挪进一个从不显示的停放窗口(右侧面板收起的另一种做法)
    s.app_cmd("park")
    time.sleep(0.8)
    report["parked"] = probe_input(s, "parked", sid)
    s.app_cmd("attach")
    time.sleep(0.5)

    with s.cv:
        report["stages"] = [o for k, o in s.events if k == "stage"]
    report["vis_changes"] = s.console_since(0, "VIS ")
    report["state_end"] = s.state()
    s.quit()
    print("[report]", json.dumps(report, ensure_ascii=False), flush=True)


def persist(app, cache, extra):
    s = Spike(app, cache, extra)
    seed = s.wait(lambda k, o: k == "seed", 3)
    init = s.wait(lambda k, o: k in ("initialized", "fatal"), 30)
    boot = s.wait(lambda k, o: k == "console" and o["message"].startswith("BOOT "), 30)
    time.sleep(1.5)  # 让页面写 cookie 与 localStorage
    cookies, _ = s.cdp("Storage.getCookies")
    s.quit()
    print(json.dumps({"seed": seed, "init": init,
                      "boot": json.loads(boot["message"][5:]) if boot else None,
                      "cookies_now": [c["name"] + "=" + c["value"] for c in cookies.get("cookies", [])]},
                     ensure_ascii=False), flush=True)


def activation(app, cache, extra):
    """只看应用会不会被激活:启动后静置几秒,记下各阶段与 didBecomeActive。"""
    s = Spike(app, cache, extra)
    time.sleep(6)
    st = s.state()
    with s.cv:
        stages = [o.get("at") for k, o in s.events if k == "stage"]
    bye = s.quit()
    print(json.dumps({"args": extra, "stages": stages, "bye": bye is not None,
                      "end": {k: st[k] for k in ("appActive", "frontmost")}}))


def visit(app, cache, extra):
    """打开真实网页(只看,不填不提交):加载耗时、无障碍快照大小、有没有输入框,以及 UA。"""
    url, extra = extra[0], extra[1:]
    s = Spike(app, cache, extra)
    s.wait(lambda k, o: k == "load" and o.get("main"), 30)  # 先等测试页
    m = s.mark()
    t0 = time.perf_counter()
    s.send({"cmd": "load", "url": url})
    load = s.wait(lambda k, o: k == "load" and o.get("main") and "18761" not in o.get("url", ""), 40, m)
    load_ms = (time.perf_counter() - t0) * 1000
    time.sleep(2.0)
    s.cdp("Accessibility.enable")
    tree, ax_ms = s.cdp("Accessibility.getFullAXTree")
    lines = compact_snapshot(tree["nodes"])
    roles = [n.get("role", {}).get("value") for n in tree["nodes"] if not n.get("ignored")]
    ua, _ = evaluate(s, "navigator.userAgent")
    title, _ = evaluate(s, "document.title")
    s.quit()
    print(json.dumps({"url": url, "final": load and load.get("url"), "status": load and load.get("status"),
                      "load_ms": round(load_ms), "title": title, "ax_ms": round(ax_ms, 1),
                      "ax_nodes": len(tree["nodes"]), "snapshot_lines": len(lines),
                      "snapshot_chars": len("\n".join(lines)), "textboxes": roles.count("textbox"),
                      "ua": ua}, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    mode, app, cache, *extra = sys.argv[1:]
    {"interact": interact, "persist": persist, "activation": activation, "visit": visit}[mode](app, cache, extra)
