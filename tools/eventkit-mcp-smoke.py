#!/usr/bin/env python3
"""岛内 /mcp 日历与提醒工具冒烟。

只读(默认):tools/list 核对 10 个工具 + list_calendars / list_events / list_reminders 各跑一次。
--write:在 2030 年建一条测试日程和测试提醒,改、查、删,全程只动自己建的这两条。

不想动正在用的岛时,另起一个只跑服务的实例(不开界面):
  open -n -g --env WAI_EVOLVE_SERVER_TEST=1 --env WAI_EVOLVE_PORT=8732 build/WAI.app
  python3 tools/eventkit-mcp-smoke.py --port 8732 --write
"""
import argparse
import json
import sys
import urllib.request

TOOLS = {"list_calendars", "list_events", "add_event", "update_event", "delete_event",
         "list_reminders", "add_reminder", "update_reminder", "complete_reminders", "delete_reminders"}
TAG = "WAI EventKit 自测(可删除)"


class MCP:
    def __init__(self, port):
        self.url = f"http://127.0.0.1:{port}/mcp"
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        self.seq = 0

    def rpc(self, method, params=None):
        self.seq += 1
        body = json.dumps({"jsonrpc": "2.0", "id": self.seq, "method": method, "params": params or {}}).encode()
        req = urllib.request.Request(self.url, body, {"Content-Type": "application/json"})
        with self.opener.open(req, timeout=30) as r:
            msg = json.loads(r.read())
        if "error" in msg:
            raise RuntimeError(f"{method}: {msg['error']}")
        return msg["result"]

    def call(self, name, **args):
        res = self.rpc("tools/call", {"name": name, "arguments": args})
        text = res["content"][0]["text"]
        if res.get("isError"):
            raise RuntimeError(f"{name} 失败:{text}")
        return text


def last_json(text):
    """写类工具回「一句话 + 换行 + JSON」,读类工具直接回 JSON。"""
    return json.loads(text.splitlines()[-1])


def check(cond, what):
    print(("  ok  " if cond else "  FAIL ") + what)
    if not cond:
        sys.exit(1)


def read_only(m):
    names = {t["name"] for t in m.rpc("tools/list")["tools"]}
    check(TOOLS <= names, f"tools/list 含全部 {len(TOOLS)} 个日历/提醒工具")
    cals = last_json(m.call("list_calendars"))
    check("calendars" in cals, f"list_calendars:{len(cals.get('calendars', []))} 个日历,"
          f"{len(cals.get('reminder_lists', []))} 个提醒列表 {cals.get('calendars_error', '')}")
    ev = last_json(m.call("list_events"))
    check("events" in ev, f"list_events 默认 7 天:{ev['count']} 条")
    rem = last_json(m.call("list_reminders"))
    check("reminders" in rem, f"list_reminders 未完成:{rem['count']} 条")


def write_round_trip(m):
    ev = last_json(m.call("add_event", title=TAG, start="2030-01-07T10:00", end="2030-01-07T11:00",
                          location="测试地点", alarms=[15], recurrence={"frequency": "weekly", "count": 3}))
    eid = ev["id"]
    check(ev["recurrence"]["frequency"] == "weekly" and ev["alarms"] == [15], "add_event 带重复与提醒")
    try:
        got = last_json(m.call("list_events", start="2030-01-07", end="2030-01-21", query=TAG))
        check(got["count"] == 3, f"list_events 展开重复:3 次,实得 {got['count']}")
        second = got["events"][1]["start"]
        try:
            m.call("update_event", event_id=eid, title="x")
            check(False, "重复日程不带 occurrence 应拒绝")
        except RuntimeError:
            check(True, "重复日程不带 occurrence 被拒绝")
        upd = last_json(m.call("update_event", event_id=eid, occurrence=second, title=TAG + "·改", location=""))
        check(upd["title"].endswith("·改") and "location" not in upd, "update_event 只改第二次并清空地点")
        got = last_json(m.call("list_events", start="2030-01-07", end="2030-01-21", query=TAG))
        titles = [e["title"] for e in got["events"]]
        check(titles.count(TAG) == 2 and titles.count(TAG + "·改") == 1, "其余两次未受影响")
    finally:
        print("  .. " + m.call("delete_event", event_id=eid, span="all"))
    got = last_json(m.call("list_events", start="2030-01-07", end="2030-01-21", query=TAG))
    check(got["count"] == 0, "delete_event span=all 清掉整个系列")

    r = last_json(m.call("add_reminder", title=TAG, due="2030-01-07T09:00", priority="high",
                         recurrence={"frequency": "monthly", "days_of_month": [7]}))
    rid = r["id"]
    check(r["priority"] == "high" and r["alarms"] == ["2030-01-07T09:00"], "add_reminder 默认准点提醒 + 优先级")
    try:
        upd = last_json(m.call("update_reminder", reminder_id=rid, due="2030-01-08T10:30", notes="备注"))
        check(upd["due"] == "2030-01-08T10:30" and upd["alarms"] == ["2030-01-08T10:30"], "update_reminder 改到期,默认提醒跟着挪")
        found = last_json(m.call("list_reminders", query=TAG))
        check(any(x["id"] == rid for x in found["reminders"]), "list_reminders 按关键词查得到")
        msg = m.call("complete_reminders", ids=[rid])
        print("  .. " + msg)
        # 重复提醒完成 = 另存一条已完成副本,原 id 顺延到下个月
        rows = last_json(m.call("list_reminders", status="all", query=TAG))["reminders"]
        orig = next((x for x in rows if x["id"] == rid), None)
        copies = [x["id"] for x in rows if x["id"] != rid and x["completed"]]
        check(orig is not None and not orig["completed"] and orig["due"] == "2030-02-07T10:30" and "顺延" in msg,
              "complete_reminders 重复提醒:原 id 顺延到下个月并在回执里说明")
        check(len(copies) == 1, "另存了一条已完成的副本")
    finally:
        rows = last_json(m.call("list_reminders", status="all", query=TAG))["reminders"]
        print("  .. " + m.call("delete_reminders", ids=[x["id"] for x in rows] or [rid]))
    left = last_json(m.call("list_reminders", status="all", query=TAG))
    check(left["count"] == 0, "delete_reminders 按 id 删除")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8731)
    ap.add_argument("--write", action="store_true", help="跑写入往返(只动自建的 2030 年测试项)")
    a = ap.parse_args()
    m = MCP(a.port)
    print(f"[read] :{a.port}")
    read_only(m)
    if a.write:
        print("[write]")
        write_round_trip(m)
    print("全部通过")


if __name__ == "__main__":
    main()
