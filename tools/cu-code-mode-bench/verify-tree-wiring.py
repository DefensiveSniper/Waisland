#!/usr/bin/env python3
"""端到端验证父子树接线:跑 CU 基准,抓 cursor_sink 四条信号,核对归属闭合。"""
import json, os, subprocess, sys, threading, collections
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SINK = []
PORT = 8741


class S(BaseHTTPRequestHandler):
    def do_POST(self):
        try:
            b = self.rfile.read(int(self.headers.get("Content-Length", 0) or 0))
            SINK.append(json.loads(b))
        except Exception:
            pass
        try:
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"{}")
        except Exception:
            pass          # 内核 fire-and-forget,提前关连接是常态

    def log_message(self, *a): pass


def main():
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), S)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    env = dict(os.environ, WAI_CURSOR_SINK=f"http://127.0.0.1:{PORT}/overlay/cursor")
    bench = os.path.join(os.path.dirname(os.path.abspath(__file__)), "bench.py")
    r = subprocess.run([sys.executable, bench], capture_output=True, text=True,
                       timeout=420, env=env, cwd=os.path.dirname(bench))
    ok_bench = "FAIL" not in r.stdout
    srv.shutdown()

    kinds = collections.Counter(str(x.get("kind")) for x in SINK)
    cells = {x["cell"]: x.get("callId") for x in SINK if x.get("kind") == "cell"}
    nested = [x for x in SINK if x.get("kind") == "nested"]
    steps = [x for x in SINK if x.get("kind") == "step"]
    ends = [x for x in SINK if x.get("kind") == "cellEnd"]
    srcs = [x for x in SINK if x.get("kind") == "cell" and x.get("source")]

    print("=" * 66)
    print("父子树接线端到端验证")
    print("=" * 66)
    print(f"基准自身: {'PASS 5/5' if ok_bench else 'FAIL'}")
    print("cursor_sink 载荷:", dict(kinds))
    print(f"  cell → exec callId : {cells}")
    print(f"  cell 带 JS 源码     : {len(srcs)}/{len(cells)}")
    print(f"  nested 条数         : {len(nested)}  工具={collections.Counter(n.get('tool') for n in nested)}")
    print(f"  step(CU 动作)       : {len(steps)},其中带 cell 的 {sum(1 for s in steps if s.get('cell'))}")
    print(f"  cellEnd             : {[(e.get('cell'), e.get('ok')) for e in ends]}")

    checks = {
        "基准无回归": ok_bench,
        "cell 建索引且带 callId": bool(cells) and all(cells.values()),
        "cell 带 JS 源码(父行详情窗)": len(srcs) == len(cells) and len(cells) > 0,
        "nested 全部归属到已知 cell": bool(nested) and all(n.get("cell") in cells for n in nested),
        # 直调动作(含被 code-first 拦下的)本就不属于任何 cell,只要求 nested 那批带 cell。
        "cell 内的 CU step 全部带 cell": bool(steps)
        and sum(1 for s in steps if s.get("cell")) == len(nested),
        "cellEnd 到达且成功": bool(ends) and all(e.get("ok") for e in ends),
    }
    print("\n判定:")
    allok = True
    for k, v in checks.items():
        print(f"  [{'PASS' if v else 'FAIL'}] {k}")
        allok = allok and v
    if not allok:
        print("\nbench stdout 尾部:\n" + r.stdout[-600:])
    return 0 if allok else 1


if __name__ == "__main__":
    sys.exit(main())
