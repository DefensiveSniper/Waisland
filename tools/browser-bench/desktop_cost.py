"""Compare two desktop bundles on identical local pages without a model or gateway."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import re
import statistics
import time

from bench import fingerprint
from engine import desktop, desktop_process, read_reply
from fixtures import PAGES, sites


SCENARIOS = [
    ("short", "arrow", "snapshot", {}),
    ("receipt", "arrow", "press", {"key":"Home", "snapshot":False}),
    ("key", "arrow", "press", {"key":"Home", "snapshot":True}),
    ("click", "switcher", "click", {"snapshot":True}),
    ("gallery", "gallery", "snapshot", {}),
    ("truncated", "many", "snapshot", {}),
    ("full", "many", "snapshot", {"max_chars":90000}),
    ("scroll", "feed", "scroll", {"dy":1800}),
]


def call(host, method, args):
    request = dict(tool="browser_" + method, arguments=args, callId="measure")
    start = time.perf_counter()
    result = desktop(host, request)
    text, feedback = read_reply(result)
    ms = round(1000 * (time.perf_counter() - start), 3)
    if not result["success"]:
        raise RuntimeError(text)
    return text, feedback, ms


def sample(host, method, args):
    text, feedback, ms = call(host, method, {"tab":"t1", **args})
    # 头部含版本相关的回执，逐对比较相同输入产生的快照正文与编号。
    body = text.partition("\n\n")[2]
    if args.get("snapshot", True) != ("RootWebArea" in body):
        raise ValueError(f"unexpected snapshot from {method}")
    body = re.sub(r"\[ref=e\d+\]", "[ref]", body)
    return dict(ms=ms, chars=len(body), sha256=hashlib.sha256(body.encode()).hexdigest(),
                state=feedback.get("snapshot"))


def measure(hosts, origin, page, method, args, orders, block_size=1):
    options = {}
    for arm, host in hosts.items():
        body, _, _ = call(host, "navigate", {"tab":"t1", "url":origin + "/" + page})
        options[arm] = dict(args)
        if method == "click":
            options[arm]["ref"] = re.search(r"ref=(e\d+)", body)[1]
        for _ in range(3):
            sample(host, method, options[arm])
    pairs = []
    for order in orders:
        block = [{} for _ in range(block_size)]
        for arm in order:
            for pair in block:
                pair[arm] = sample(hosts[arm], method, options[arm])
        for pair in block:
            if pair["A"]["sha256"] != pair["B"]["sha256"]:
                raise ValueError(f"{page} snapshot differs in pair {len(pairs) + 1}")
            pairs.append(pair)
    medians = {a:round(statistics.median(p[a]["ms"] for p in pairs), 3) for a in "AB"}
    delta = statistics.median(p["B"]["ms"] - p["A"]["ms"] for p in pairs)
    return dict(block_size=block_size, median_ms=medians, median_delta_ms=round(delta, 3), pairs=pairs)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--before-host", type=Path, required=True)
    parser.add_argument("--host", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    if args.out.exists():
        parser.error("use a new output file")
    os.umask(0o077)
    bundles = {"A":args.before_host.resolve(), "B":args.host.resolve()}
    hashes = {a:fingerprint(b / "Contents/MacOS/BrowserBench") for a,b in bundles.items()}
    PAGES["many"] = "".join(f"<p>条目 {n} 例行调拨说明与货物列表</p>" for n in range(860))
    PAGES["switcher"] = """<button onclick="let p=document.querySelector('p');
        p.innerText=p.innerText==='蓝色'?'黄色':'蓝色'">修改</button><p>蓝色</p>"""
    results = {}
    batches = {}
    with sites() as origin, desktop_process(bundles["A"]) as (a, _), desktop_process(bundles["B"]) as (b, _):
        hosts = {"A":a, "B":b}
        for host in hosts.values():
            if not desktop(host).get("ready"):
                raise RuntimeError("desktop host not ready")
            call(host, "open", {"url":origin + "/arrow"})
        for label, page, method, params in SCENARIOS:
            # 两帧同步会受运行顺序影响，两种先后顺序各占一半。
            orders = ["AB", "BA"] * 12
            if label in ("key", "click"):
                orders = random.Random(50).sample(["AB"] * 32 + ["BA"] * 32, 64)
            results[label] = measure(hosts, origin, page, method, params, orders)
            print(label, len(orders), results[label]["median_ms"], flush=True)
        # 连续操作同一标签，分开观察逐次切换两个宿主带来的帧相位差。
        for label, page, method, params in SCENARIOS:
            if label in ("key", "click"):
                batches[label] = measure(hosts, origin, page, method, params, ["AB", "BA", "BA", "AB"], block_size=32)
                print(label, "batches", batches[label]["median_ms"], flush=True)
    with args.out.open("x") as stream:
        json.dump(dict(host=hashes, results=results, batches=batches), stream, indent=2)


if __name__ == "__main__":
    main()
