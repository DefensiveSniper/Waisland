"""Live browser benchmark. One fresh app-server, chat and CEF profile per task."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import time
from urllib.parse import urlsplit

from cases import CASES, GROUPS, check
from engine import execute, ROOT, TOOLS, MODEL, EFFORT
from fixtures import sites


def fingerprint(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--before", required=True, type=Path)
    p.add_argument("--after", type=Path, default=ROOT / "wai/target/release-fast/wai-app-server")
    p.add_argument("--host", type=Path, required=True)
    p.add_argument("--before-host", type=Path, help="desktop bundle paired with --before")
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--gateway", type=Path, default=Path.home()/".config/wai-browser-bench/gateway.json")
    p.add_argument("--jobs", type=int, default=3)
    p.add_argument("--mode", choices=["code", "direct", "mixed"], default="mixed")
    p.add_argument("--only", nargs="+", choices=[c.key for c in CASES])
    p.add_argument("--live", action="store_true", required=True, help="send paid model requests")
    args = p.parse_args()
    os.umask(0o077)
    config = json.loads(args.gateway.read_text())
    binaries = {"A":args.before.resolve(), "B":args.after.resolve()}
    bundles = {"A": (args.before_host or args.host).resolve(), "B": args.host.resolve()}
    meta = dict(model=MODEL, effort=EFFORT, mode=args.mode, jobs=args.jobs,
                binaries={k:fingerprint(v) for k,v in binaries.items()},
                host={k:fingerprint(v/"Contents/MacOS/BrowserBench") for k,v in bundles.items()},
                sources={name:fingerprint(Path(__file__).with_name(name))
                         for name in ("bench.py", "cases.py", "engine.py", "fixtures.py")})
    if all(meta[k]["A"] == meta[k]["B"] for k in ("binaries", "host")):
        p.error("A and B must differ in kernel or desktop build")
    if config.get("wire_api","responses") != "responses":
        p.error("requires Responses")
    args.out.mkdir(parents=True, exist_ok=True)
    manifest = args.out/"manifest.json"
    if manifest.exists() and json.loads(manifest.read_text()) != meta:
        p.error("configuration differs from existing report")
    manifest.write_text(json.dumps(meta, indent=2))

    def pair(item):
        i, case = item
        mode = ("direct" if i % 3 == 2 else "code") if args.mode == "mixed" else args.mode
        with sites() as origin:
            task, setup = case.prepare(origin)
            origins = [origin]
            if case.page.startswith("https://"):
                origins.append("https://" + urlsplit(case.page).netloc)
            for arm in ("AB" if i % 2 == 0 else "BA"):
                path = args.out/f"{case.key}-{arm}.json"
                if path.exists():
                    continue
                print("start", case.key, arm, mode, flush=True)
                start = time.monotonic()
                row = execute(binaries[arm], bundles[arm], config, mode, task, setup, origins, case.state)
                row.update(case=case.key, group=GROUPS[i//3], arm=arm, setup=setup,
                           wall=round(time.monotonic()-start,3))
                row["failed"] = check(case, row)
                payload = json.dumps(row, ensure_ascii=False, indent=2)
                if config["WAI_LOCAL_API_KEY"].strip() in payload:
                    raise RuntimeError("sensitive output")
                path.with_suffix(".part").write_text(payload)
                path.with_suffix(".part").replace(path)
                print("done",case.key, arm, row["status"], row["failed"], len(row["requests"]),
                      row.get("elapsed"), [c["name"][8:] for c in row["calls"]],flush=True)

    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        list(pool.map(pair, [(i,c) for i,c in enumerate(CASES) if not args.only or c.key in args.only]))
    from report import report
    report(args.out)


if __name__ == "__main__":
    main()
