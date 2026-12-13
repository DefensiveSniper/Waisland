#!/usr/bin/env python3
"""工单与 bot(ticket_*)冒烟:会真实拉起 wai-app-server 并调用模型。

先起一个无界面实例(只开回环 MCP 与一个没有窗口的视图模型,不动用户的岛与工单登记表):
  WAI_EVOLVE_SERVER_TEST=1 WAI_EVOLVE_PORT=8732 WAI_TICKETS_DIR=$(mktemp -d) .build/debug/Waisland &
再跑:
  python3 tools/ticket-smoke.py --port 8732
走一遍:开单并跑第一轮 → 运行中插话 → bot 汇报 ready、工单结束 → 读记录(游标前移)
→ 杀掉 bot 的进程 → 结束后再发一条(工单重新打开,接上历史) → 长任务里问进度 → 主会话结束工单
→ 结束后记录照样能读 → 同目录同标题再开单交回原工单 → 不传目录的工单有自己的目录。
"""
import argparse
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.request


class MCP:
    def __init__(self, port):
        self.url = f"http://127.0.0.1:{port}/mcp"
        self.seq = 0

    def rpc(self, method, params=None):
        self.seq += 1
        body = json.dumps({"jsonrpc": "2.0", "id": self.seq, "method": method, "params": params or {}}).encode()
        req = urllib.request.Request(self.url, data=body, headers={"Content-Type": "application/json"})
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with opener.open(req, timeout=130) as r:
            return json.loads(r.read())

    def call(self, name, quiet=False, **args):
        res = self.rpc("tools/call", {"name": name, "arguments": args})["result"]
        out = json.loads(res["content"][0]["text"])
        if not quiet:
            print(f"→ {name} {json.dumps(args, ensure_ascii=False)[:120]}\n  {json.dumps(out, ensure_ascii=False)[:400]}")
        return out


def check(cond, what):
    print(("  ✓ " if cond else "  ✗ ") + what)
    if not cond:
        sys.exit(1)


def bot_pids(port):
    """无界面实例的 wai-app-server 子进程(这里只有 bot 的,主会话是占位桥)。"""
    host = subprocess.run(["lsof", "-ti", f"tcp:{port}", "-sTCP:LISTEN"], capture_output=True, text=True).stdout.split()
    pids = []
    for parent in host:
        out = subprocess.run(["pgrep", "-P", parent, "-f", "wai-app-server"], capture_output=True, text=True).stdout
        pids += out.split()
    return pids


def settle(m, ticket, timeout=120):
    """等这张工单的一轮结束:阶段离开 working。没有等待工具,汇报是自己送到的,这里只为断言而轮询。"""
    deadline = time.time() + timeout
    while time.time() < deadline:
        item = m.call("ticket_list", quiet=True, ticket=ticket)["tickets"][0]
        if item["stage"] not in ("working", "working/queued"):
            print(f"  · 阶段 {item['stage']}")
            return item
        time.sleep(2)
    check(False, f"{timeout} 秒内一轮没有结束")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8732)
    port = ap.parse_args().port
    m = MCP(port)
    cwd = tempfile.mkdtemp(prefix="ticket-smoke-")

    o = m.call("ticket_open", title="冒烟测试", cwd=cwd,
               task="用 shell 运行 `sleep 6; echo pong`,然后用一句话汇报结果。")
    check(o["ok"] and o["stage"] in ("working", "working/queued"), "开单并开始第一轮")
    t = o["ticket"]

    time.sleep(3)
    s = m.call("ticket_send", ticket=t, message="另外,汇报摘要的最后加上「收到插话」四个字。", mode="steer")
    check(s["ok"] and s["disposition"] in ("steered", "queued"), "运行中插话被接受")

    item = settle(m, t)
    if item["stage"] != "ended":   # 插话来不及,排到下一轮
        item = settle(m, t)
    check(item["stage"] == "ended" and item["ended"] == {"outcome": "completed", "by": "bot"}, "bot 汇报 ready,工单结束")
    report = item["latest_report"]
    check(report["state"] == "ready" and "pong" in report["summary"], "汇报摘要里有 pong")
    check("收到插话" in report["summary"], "插话生效")

    r = m.call("ticket_read", ticket=t, **{"from": "start"})
    check(any(e["role"] == "tool" for e in r["entries"]), "记录里有工具调用")
    check(r["reports"] and r["reports"][-1]["state"] == "ready", "记录带汇报历史")
    r2 = m.call("ticket_read", ticket=t)
    check(r2["entries"] == [], "游标前移后没有新记录")

    pids = bot_pids(port)
    check(len(pids) == 1, f"找到 bot 的进程 {pids}")
    subprocess.run(["kill", "-9", pids[0]])
    time.sleep(2)

    s = m.call("ticket_send", ticket=t, message="你刚才用 shell 运行的完整命令是什么?汇报摘要里只写命令本身。")
    check(s["ok"] and s["disposition"] == "resumed", "已结束的工单重新打开")
    item = settle(m, t)
    check("sleep 6" in item["latest_report"]["summary"], "接上后记得之前的上下文")

    m.call("ticket_send", ticket=t, message="用 shell 运行 `sleep 40; echo done`,然后汇报结果。")
    time.sleep(8)
    p = m.call("ticket_send", ticket=t, mode="progress")
    check(p["ok"] and p["disposition"] == "steered", "运行中问进度")
    time.sleep(3)
    e = m.call("ticket_end", ticket=t)
    check(e["ok"] and e["stage"] == "ended" and e["outcome"] == "stopped", "主会话结束工单,在跑的一轮被中止")
    check(bot_pids(port) == [], "进程已收掉")

    r = m.call("ticket_read", ticket=t, **{"from": "start"}, limit=5)
    check(r["ok"] and r["total"] > 0, "结束后记录照样能读")
    o = m.call("ticket_open", title="冒烟测试", cwd=cwd, task="再回答一次:你最早用 shell 跑过的命令是什么?")
    check(o["ok"] and o.get("claimed") and o["ticket"] == t, "同目录同标题再开单,交回原来的工单")
    item = settle(m, t)
    check("sleep 6" in item["latest_report"]["summary"], "交回后记得之前的上下文")
    m.call("ticket_end", ticket=t)

    o = m.call("ticket_open", title="自己的目录", task="在当前目录写一个 note.txt,内容是 ok,然后汇报。")
    own = o["directory"]
    check(o["ok"] and own.endswith(o["ticket"]) and os.path.isdir(own), "不传目录的工单有自己的目录")
    settle(m, o["ticket"])
    check(os.path.isfile(os.path.join(own, "note.txt")), "bot 在自己的目录里干活")
    m.call("ticket_end", ticket=o["ticket"])
    check(bot_pids(port) == [], "全部结束后进程已收掉")
    print("全部通过")


if __name__ == "__main__":
    main()
