#!/usr/bin/env python3
"""
run.py — 把 tasks.jsonl 喂给后台 wai-app-server，产出一次可复跑的语料运行，再交给 score.py 记分。

每条任务：
  1) 用隔离的 `wai-app-server` JSON-RPC turn 跑（mutating 任务需 --mutate）
  2) 从 thread.started 抓 thread_id，定位它写到 ~/.wai/sessions 的 rollout 文件，拷进本次 run 目录
  3) 可选跑 task.verify（只读成功校验，best-effort）
  4) 全部跑完后 score.py --run <dir> 出记分卡

用法：
  ./run.py                       # 只跑只读任务（安全），注入层与岛等价
  ./run.py --mutate              # 含会改系统状态的任务（加日程/建备忘录/改设置…）
  ./run.py --only cal,note       # 只跑某些 cat（设置=set 日历=cal 备忘录=note 提醒=rem 音乐=music）
  ./run.py --inject none         # 消融：不注入 COOKBOOK/CURRENT，只留基底 prompt.md
  ./run.py --inject cookbook     # 只注入自进化配方（单层消融）
  ./run.py --mutate --ablate     # 一次跑两臂（none vs 当前 --inject）并出配对对照
  ./run.py --provider config       # 不跟随岛设置，沿用 ~/.wai/config.toml
  ./run.py --tasks tasks.jsonl --bin ../../wai/target/debug/wai-app-server

⚠️ 注意：
  - 慢路 computer/AX 需要 Accessibility/Screen Recording 授权给「跑 wai-app-server 的进程」（通常是你的终端）。
    从终端 headless 跑未必有这权限 → AX 任务可能失败。本 runner 的强项是量**快路**（osascript/defaults）
    加配方前后的差异；慢路行为请继续用 `score.py`（默认读刘海真实会话）来看。
  - --mutate 会真的改系统状态（加日程、建备忘录、切深浅色…）。语料里多是可逆操作，但请知情。
  - 语料只有 24 条、其中 18 条是 mutating。不加 --mutate 只剩 6 条，样本量不足以支撑对照结论。
  - 网关若需鉴权，先 `export WAI_LOCAL_API_KEY=…`：Key 在钥匙串里，本工具不读也不该读。
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import plistlib
import shutil
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
# eval 是开发期工具,住在根 tools/(不随包分发);复用的工程模块仍在 app-desktop/tools/ 下。
_EVOLVE_DIR = os.path.abspath(os.path.join(HERE, "..", "..", "app-desktop", "tools", "evolve"))
_RUNTIME_DIR = os.path.abspath(os.path.join(HERE, "..", "..", "app-desktop", "tools", "runtime"))
_SCORE = os.path.abspath(os.path.join(HERE, "..", "..", "app-desktop", "tools", "eval", "score.py"))
_SCORE_DIR = os.path.dirname(_SCORE)
for path in (_EVOLVE_DIR, _RUNTIME_DIR, _SCORE_DIR):
    if path not in sys.path:
        sys.path.insert(0, path)
import safety  # noqa: E402  — 配方执行安全闸(verify 受限校验)
import score  # noqa: E402  — 复用同一套 rollout 解析(与 evolve turns 同账)
from app_server_turn import find_app_server, run_turn_result  # noqa: E402
CAT_ALIAS = {"set": "设置", "cal": "日历", "note": "备忘录", "rem": "提醒", "music": "音乐"}

# ── 注入层（消融维度）─────────────────────────────────────────────────────────
# 岛在基底指令之后按固定顺序追加自进化产物;顺序与岛不一致就不是同一份 prompt。
_BASE_INSTRUCTIONS = os.path.abspath(
    os.path.join(HERE, "..", "..", "wai", "models-manager", "prompt.md"))
INJECT_LAYERS = (
    ("cookbook", "~/.wai/evolve/COOKBOOK.md"),
    ("skysight", "~/.wai/evolve/skysight/CURRENT.md"),
)


def _sha(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()[:12]


def parse_inject(spec: str) -> set[str]:
    """--inject 值 → 启用的层集合。all/none 或逗号分隔的层名。"""

    names = {n for n, _ in INJECT_LAYERS}
    spec = (spec or "all").strip().lower()
    if spec == "all":
        return set(names)
    if spec == "none":
        return set()
    picked = {x.strip() for x in spec.split(",") if x.strip()}
    bad = picked - names
    if bad:
        sys.exit(f"--inject 未知层:{','.join(sorted(bad))}（可选 {'/'.join(sorted(names))}/all/none）")
    return picked


def build_instructions(layers: set[str], out_dir: str) -> tuple[str | None, dict]:
    """按启用层拼出本次运行的 model_instructions_file，并返回可比对的来源清单。

    落在 run 目录而非 ~/.wai/evolve/instructions-merged.md —— 后者是岛正在使用的活文件,
    eval 覆写会污染用户正在跑的会话。两臂都显式传基底,保证差异只来自被追加的层。
    """

    manifest: dict = {"enabled": sorted(layers), "layers": {}}
    if not os.path.isfile(_BASE_INSTRUCTIONS):
        # 内核已 include_str! 同一份基底,缺失时不传覆盖即优雅降级(但两臂将无法保证同基底)。
        manifest["base"] = None
        manifest["note"] = "找不到 prompt.md,未传 model_instructions_file,内核回退自带指令"
        return None, manifest
    with open(_BASE_INSTRUCTIONS, encoding="utf-8") as handle:
        merged = handle.read()
    manifest["base"] = {"path": _BASE_INSTRUCTIONS,
                        "bytes": len(merged.encode("utf-8")), "sha": _sha(merged)}
    for name, raw in INJECT_LAYERS:
        path = os.path.expanduser(raw)
        entry: dict = {"path": path, "present": os.path.isfile(path), "injected": False}
        if name in layers and entry["present"]:
            with open(path, encoding="utf-8") as handle:
                extra = handle.read()
            if extra.strip():
                merged += "\n\n" + extra
                entry.update(injected=True, bytes=len(extra.encode("utf-8")), sha=_sha(extra))
        manifest["layers"][name] = entry
    out = os.path.join(out_dir, "instructions.md")
    with open(out, "w", encoding="utf-8") as handle:
        handle.write(merged)
    manifest["merged"] = {"path": out, "bytes": len(merged.encode("utf-8")), "sha": _sha(merged)}
    return out, manifest


# ── provider 平价 ─────────────────────────────────────────────────────────────
# config.toml 的 provider 是装机残留,直接吃必断流;非密配置跟随岛,Key 只走环境变量。
_BUNDLE_ID_FALLBACK = "com.example.waisland"
API_KEY_ENV = "WAI_LOCAL_API_KEY"


def _bundle_id() -> str:
    """岛的 UserDefaults 域 = App bundle id，以 Info.plist 为唯一来源。"""

    plist = os.path.abspath(os.path.join(HERE, "..", "..", "app-desktop", "App", "Info.plist"))
    try:
        with open(plist, "rb") as handle:
            return plistlib.load(handle).get("CFBundleIdentifier") or _BUNDLE_ID_FALLBACK
    except (OSError, ValueError):
        return _BUNDLE_ID_FALLBACK


def _defaults_read(domain: str, key: str) -> str:
    try:
        done = subprocess.run(["defaults", "read", domain, key],
                              capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return ""
    return done.stdout.strip() if done.returncode == 0 else ""


def adjusted_base_url(base: str, wire: str) -> str:
    """与 WireRouting.adjustedBaseURL 同规则：gemini 走 /v1beta，其余走 /v1。"""

    trimmed = base.strip().rstrip("/")
    if wire == "gemini":
        return trimmed[:-3] + "/v1beta" if trimmed.endswith("/v1") else trimmed
    return trimmed[:-7] + "/v1" if trimmed.endswith("/v1beta") else trimmed


def provider_overrides() -> tuple[list[str], str | None, dict]:
    """复刻岛的 provider 启动参数。返回 (overrides, model, 可打印的来源摘要)。"""

    domain = _bundle_id()
    base = _defaults_read(domain, "wai.baseURL")
    model = _defaults_read(domain, "wai.model") or None
    wire = _defaults_read(domain, "wai.wireApi") or "responses"
    if not base:
        return [], None, {"source": "config.toml", "note": f"{domain} 里没有 wai.baseURL，沿用 config.toml"}
    base = adjusted_base_url(base, wire)
    pid = "local"
    overrides = [f'model_provider="{pid}"',
                 f'model_providers.{pid}.name="Local"',
                 f'model_providers.{pid}.base_url="{base}"',
                 f'model_providers.{pid}.wire_api="{wire}"',
                 f"model_providers.{pid}.requires_openai_auth=false",
                 f"model_providers.{pid}.supports_websockets=false"]
    has_key = bool(os.environ.get(API_KEY_ENV, "").strip())
    if has_key:
        # Key 经 env_key 下发,不进命令行参数 —— 避免 ps 泄露。
        overrides.append(f'model_providers.{pid}.env_key="{API_KEY_ENV}"')
    if wire == "responses":
        # 未收录 slug 走 fallback ModelInfo 会把 include 发成空数组,严网关判非法请求。
        overrides.append("model_supports_reasoning_summaries=true")
    beta = _defaults_read(domain, "wai.anthropicBeta")
    if wire == "anthropic" and beta:
        overrides.append(f'model_providers.{pid}.http_headers={{ "anthropic-beta" = "{beta}" }}')
    meta = {"source": domain, "base_url": base, "wire_api": wire, "model": model or "(内核默认)",
            "api_key": f"env {API_KEY_ENV}" if has_key else f"未设 {API_KEY_ENV}（网关若需鉴权会 401）"}
    return overrides, model, meta


def find_bin(explicit: str | None) -> str:
    """解析评测使用的 app-server 二进制。"""

    if explicit:
        path = os.path.abspath(explicit)
        if os.path.isfile(path) and os.access(path, os.X_OK):
            return path
        sys.exit(f"--bin 不是可执行文件:{path}")
    # 不传 start_dir:让 find_app_server 按 runtime 模块位置解析开发树回退,
    # 根 tools/ 的目录深度与 app-desktop/tools 不同,按 HERE 解析会指到 repo 外。
    found = find_app_server() or shutil.which("wai-app-server")
    if not found:
        sys.exit("找不到 wai-app-server，用 --bin 指定。")
    return found


def load_tasks(path: str) -> list[dict]:
    out = []
    for line in open(path, encoding="utf-8"):
        line = line.strip()
        if line:
            out.append(json.loads(line))
    return out


def run_task(task: dict, binp: str, run_dir: str, mutate_ok: bool, timeout: int,
             instructions: str | None = None, provider: list[str] | None = None,
             model: str | None = None) -> dict:
    """运行一条评测任务并保存 app-server 原始事件与 rollout。"""

    tid = task["id"]
    prompt = task["prompt"]
    rec = {"id": tid, "app": task.get("app"), "cat": task.get("cat"), "prompt": prompt}

    if task.get("mutate"):
        if not mutate_ok:
            rec["skipped"] = "mutating（加 --mutate 才跑）"
            print(f"  ⏭  {tid}  跳过（mutating）")
            return rec
        sandbox = "danger-full-access"
    else:
        sandbox = "read-only"

    exec_log = os.path.join(run_dir, f"{tid}.appserver.jsonl")
    t0 = time.time()
    thread_id = ""
    overrides = list(provider or [])
    if instructions:
        overrides.append(f'model_instructions_file="{instructions}"')
    result = run_turn_result(
        prompt,
        binp,
        cwd=os.path.expanduser("~"),
        model=model,
        sandbox=sandbox,
        approval_policy="never",
        config_overrides=overrides,
        timeout=timeout,
    )
    if result:
        thread_id = result.thread_id
        with open(exec_log, "w", encoding="utf-8") as output:
            for message in result.messages:
                output.write(json.dumps(message, ensure_ascii=False) + "\n")
        rec["status"] = result.status
        if result.error:
            rec["error"] = result.error
        if result.diagnostic:
            diagnostic_log = os.path.join(run_dir, f"{tid}.appserver.stderr.log")
            with open(diagnostic_log, "w", encoding="utf-8") as output:
                output.write(result.diagnostic + "\n")
            rec["diagnostic"] = os.path.basename(diagnostic_log)
        if not result.succeeded:
            rec["failed"] = True
            if result.error and "timed out" in result.error.lower():
                rec["timeout"] = True
    else:
        rec["failed"] = True
    rec["wall_s"] = round(time.time() - t0, 1)
    rec["thread_id"] = thread_id

    # eval 不传 rollout_dir(留在 ~/.wai/sessions,由 7 天清理兜底),runtime 已定位好路径。
    roll = result.rollout_path if result else None
    if roll:
        dst = os.path.join(run_dir, f"{tid}.rollout.jsonl")
        shutil.copy(roll, dst)
        rec["rollout"] = os.path.basename(dst)

    verify = task.get("verify")
    if verify:
        # 安全闸:verify 来自 tasks/learned-tasks.jsonl,经受限校验(黑名单高危命令)后执行。
        _, vout = safety.run_verify(verify, timeout=30)
        rec["verify"] = vout[:40]

    mark = "✗" if rec.get("failed") else "✓"
    print(f"  {mark}  {tid}  {rec['wall_s']}s  verify={rec.get('verify','—')}")
    return rec


AUTH_FAIL = ("401", "403", "Missing API key", "Unauthorized", "invalid_api_key")


def _auth_failure(rec: dict) -> bool:
    """鉴权类失败:重试无用，整轮语料都会以同样方式失败。"""

    blob = f"{rec.get('error') or ''}"
    return bool(rec.get("failed")) and any(marker in blob for marker in AUTH_FAIL)


def run_arm(tasks: list[dict], binp: str, run_dir: str, args, layers: set[str],
            provider: list[str] | None = None, model: str | None = None) -> tuple[list[dict], dict]:
    """跑一臂语料：拼注入层 → 逐任务执行 → 落 results/manifest → 出记分卡。"""

    os.makedirs(run_dir, exist_ok=True)
    instructions, manifest = build_instructions(layers, run_dir)
    with open(os.path.join(run_dir, "instructions.manifest.json"), "w", encoding="utf-8") as output:
        json.dump(manifest, output, ensure_ascii=False, indent=2)
    print(f"run: {run_dir}")
    print(f"注入: {describe_manifest(manifest)}")
    results = []
    for task in tasks:
        record = run_task(task, binp, run_dir, args.mutate, args.timeout, instructions, provider, model)
        results.append(record)
        if _auth_failure(record):
            print(f"\n✗ 网关拒绝鉴权，中止本臂（剩余 {len(tasks) - len(results)} 条未跑）。")
            print(f"  {record.get('error', '')[:160]}")
            print(f"  设置页里的 Key 在钥匙串,本工具不读；跑之前先 export {API_KEY_ENV}=…")
            break
    with open(os.path.join(run_dir, "results.json"), "w", encoding="utf-8") as output:
        json.dump(results, output, ensure_ascii=False, indent=2)
    print("\n— 记分 —")
    subprocess.run([sys.executable, _SCORE, "--run", run_dir, "--per-task",
                    "--md", os.path.join(run_dir, "scorecard.md")])
    print(f"\n记分卡: {os.path.join(run_dir, 'scorecard.md')}")
    return results, manifest


def describe_manifest(manifest: dict) -> str:
    """把注入清单压成一行人读摘要（层名 + 字节数 + 内容指纹）。"""

    if manifest.get("base") is None:
        return manifest.get("note", "无")
    bits = []
    for name, entry in manifest["layers"].items():
        if entry.get("injected"):
            bits.append(f"{name}({entry['bytes']}B sha={entry['sha']})")
        elif not entry["present"]:
            bits.append(f"{name}=缺文件")
        else:
            bits.append(f"{name}=off")
    return f"base sha={manifest['base']['sha']} + " + " · ".join(bits)


# ── 消融对照 ──────────────────────────────────────────────────────────────────
def per_task_stats(run_dir: str, results: list[dict]) -> dict[str, dict]:
    """逐任务过程指标，用 score.py 的解析（同一套账）。跳过的任务不计入。"""

    out: dict[str, dict] = {}
    for rec in results:
        if rec.get("skipped"):
            continue
        stat = {"ok": not rec.get("failed"), "wall": rec.get("wall_s"),
                "verify": (rec.get("verify") or "").strip().upper().startswith("PASS"),
                "has_verify": bool(rec.get("verify")), "calls": 0, "slow": 0, "fail": 0}
        roll = rec.get("rollout")
        if roll:
            session = score.load_session(os.path.join(run_dir, roll))
            if session:
                stat["calls"] = len(session.calls)
                stat["slow"] = sum(1 for c in session.calls if c.family == "slow")
                stat["fail"] = sum(1 for c in session.calls if not c.ok)
        out[rec["id"]] = stat
    return out


def sign_test_p(better: int, worse: int) -> float:
    """双侧符号检验：改善/退化两个方向在 H0 下各占一半。"""

    n = better + worse
    if n == 0:
        return 1.0
    k = min(better, worse)
    tail = sum(math.comb(n, i) for i in range(k + 1))
    return min(1.0, 2 * tail / (2 ** n))


def _emit(lines: list[str], out_path: str) -> str:
    """对照表落盘并回传，供调用方直接打印。"""

    text = "\n".join(lines)
    with open(out_path, "w", encoding="utf-8") as handle:
        handle.write(text)
    return text


def compare_arms(a_dir: str, a_res: list[dict], a_man: dict,
                 b_dir: str, b_res: list[dict], b_man: dict, out_path: str) -> str:
    """两臂配对对照。差异只应来自注入层——基底指纹不一致时对照无效，直接点名。"""

    lines: list[str] = []
    w = lines.append
    a, b = per_task_stats(a_dir, a_res), per_task_stats(b_dir, b_res)
    shared = [t for t in a if t in b]

    w("# 消融对照 — 注入层的实际贡献\n")
    w(f"- A 臂：`{os.path.basename(a_dir)}`  {describe_manifest(a_man)}")
    w(f"- B 臂：`{os.path.basename(b_dir)}`  {describe_manifest(b_man)}")
    a_base = (a_man.get("base") or {}).get("sha")
    b_base = (b_man.get("base") or {}).get("sha")
    if a_base != b_base:
        w(f"\n> ⚠️ **基底不一致**（A `{a_base}` vs B `{b_base}`）——两臂差异不能归因于注入层，本对照无效。")
    w(f"- 配对任务：**{len(shared)}** 条（跳过的 mutating 任务不计）\n")
    if not shared:
        w("（没有可配对的任务。mutating 语料需要 --mutate。）")
        return _emit(lines, out_path)

    def agg(stats: dict, key: str) -> int:
        return sum(stats[t][key] for t in shared)

    w("## 汇总")
    w("| 指标 | A | B | Δ(B−A) |")
    w("|---|--:|--:|--:|")
    for label, key, lower_better in (("完成任务数", "ok", False), ("工具调用总数", "calls", True),
                                     ("慢路 computer 往返", "slow", True), ("失败调用数", "fail", True)):
        av, bv = agg(a, key), agg(b, key)
        delta = bv - av
        arrow = "" if delta == 0 else ("↓好" if (delta < 0) == lower_better else "↑差")
        w(f"| {label} | {av} | {bv} | {delta:+d} {arrow} |")
    verifiable = [t for t in shared if a[t]["has_verify"] and b[t]["has_verify"]]
    if verifiable:
        av = sum(1 for t in verifiable if a[t]["verify"])
        bv = sum(1 for t in verifiable if b[t]["verify"])
        w(f"| verify PASS | {av}/{len(verifiable)} | {bv}/{len(verifiable)} | {bv-av:+d} |")
    w("")

    # 配对分析:逐题比方向。总量相减会被少数长尾任务主导,配对才看得出普遍性。
    w("## 配对分析（逐题方向）")
    w("| 主指标 | 改善 | 退化 | 持平 | 符号检验 p |")
    w("|---|--:|--:|--:|--:|")
    for label, key in (("工具调用数", "calls"), ("慢路往返", "slow"), ("失败调用数", "fail")):
        better = sum(1 for t in shared if b[t][key] < a[t][key])
        worse = sum(1 for t in shared if b[t][key] > a[t][key])
        same = len(shared) - better - worse
        w(f"| {label}（越低越好） | {better} | {worse} | {same} | {sign_test_p(better, worse):.3f} |")
    w("")

    n = len(shared)
    p_hat = agg(a, "ok") / n if n else 0.0
    se = math.sqrt(max(p_hat * (1 - p_hat), 1e-9) / n) if n else 0.0
    w(f"> **样本量 n={n}**：完成率标准误 ≈ {se*100:.1f}pp，95% 置信区间约 ±{se*196:.0f}pp。")
    w("> 单轮运行只能筛方向；小于该区间的差异不构成证据，需多随机种子复跑或扩大语料。")
    w("")
    w("## 逐任务明细")
    w("| 任务 | A 调用/慢路/失败 | B 调用/慢路/失败 | Δ调用 |")
    w("|---|---|---|--:|")
    for tid in sorted(shared, key=lambda t: b[t]["calls"] - a[t]["calls"]):
        sa, sb = a[tid], b[tid]
        w(f"| {tid} | {sa['calls']}/{sa['slow']}/{sa['fail']} | "
          f"{sb['calls']}/{sb['slow']}/{sb['fail']} | {sb['calls']-sa['calls']:+d} |")

    return _emit(lines, out_path)


def main():
    """解析评测参数，顺序执行任务并在记分后返回真实失败状态。"""

    ap = argparse.ArgumentParser(description="跑 WAI 系统级 App 语料并记分")
    ap.add_argument("--tasks", default=os.path.join(HERE, "tasks.jsonl"))
    ap.add_argument("--bin", help="wai-app-server 路径")
    ap.add_argument("--mutate", action="store_true", help="含会改系统状态的任务")
    ap.add_argument("--timeout", type=int, default=240, help="单条任务超时秒数(默认 240)")
    ap.add_argument("--only", help="只跑这些 cat，逗号分隔：set,cal,note,rem,music")
    ap.add_argument("--label", default="", help="本次 run 目录后缀（如 baseline / with-recipes）")
    ap.add_argument("--inject", default="all",
                    help="注入哪些自进化层：all(默认,与岛等价) / none / cookbook / skysight（可逗号组合）")
    ap.add_argument("--provider", choices=("island", "config"), default="island",
                    help="island(默认)=跟随岛的设置；config=沿用 ~/.wai/config.toml（多为装机残留）")
    ap.add_argument("--ablate", action="store_true",
                    help="跑两臂对照：A=--inject none，B=当前 --inject，出配对对照表")
    args = ap.parse_args()

    if args.timeout <= 0:
        ap.error("--timeout 必须大于 0")
    layers = parse_inject(args.inject)
    if args.ablate and not layers:
        ap.error("--ablate 需要 B 臂有注入层；--inject none 时两臂相同，无可对照")

    binp = find_bin(args.bin)
    provider, model, pmeta = ([], None, {"source": "config.toml"})
    if args.provider == "island":
        provider, model, pmeta = provider_overrides()
    tasks = load_tasks(args.tasks)
    if args.only:
        keep = {CAT_ALIAS.get(x.strip(), x.strip()) for x in args.only.split(",")}
        tasks = [t for t in tasks if t.get("cat") in keep]
    if not tasks:
        sys.exit("语料为空（检查 --only / --tasks）。")

    stamp = time.strftime("%Y%m%d-%H%M%S", time.localtime())
    suffix = f"-{args.label}" if args.label else ""
    print(f"bin: {binp}")
    if pmeta.get("note"):
        print(f"provider: {pmeta['source']} — {pmeta['note']}")
    elif pmeta.get("base_url"):
        print(f"provider: {pmeta['base_url']}  wire={pmeta['wire_api']}  "
              f"model={pmeta['model']}  key={pmeta['api_key']}")
    else:
        print("provider: ~/.wai/config.toml（未跟随岛设置）")
    print(f"任务: {len(tasks)} 条  mutate={'on' if args.mutate else 'off'}")
    if not args.mutate:
        skipped = sum(1 for t in tasks if t.get("mutate"))
        if skipped:
            print(f"⚠️  {skipped}/{len(tasks)} 条 mutating 任务将被跳过，样本量会很小（加 --mutate 跑全量）")
    print()

    if not args.ablate:
        results, _ = run_arm(tasks, binp, os.path.join(HERE, "runs", stamp + suffix),
                             args, layers, provider, model)
        if any(r.get("failed") for r in results):
            sys.exit(1)
        return

    root = os.path.join(HERE, "runs", f"{stamp}-ablate{suffix}")
    print(f"═══ A 臂：inject=none（对照）═══")
    a_dir = os.path.join(root, "A-none")
    a_res, a_man = run_arm(tasks, binp, a_dir, args, set(), provider, model)
    print(f"\n═══ B 臂：inject={','.join(sorted(layers))} ═══")
    b_dir = os.path.join(root, "B-" + "+".join(sorted(layers)))
    b_res, b_man = run_arm(tasks, binp, b_dir, args, layers, provider, model)

    out_path = os.path.join(root, "ablation.md")
    print("\n" + "=" * 60)
    print(compare_arms(a_dir, a_res, a_man, b_dir, b_res, b_man, out_path))
    print(f"\n对照表: {out_path}")
    if any(r.get("failed") for r in a_res + b_res):
        sys.exit(1)


if __name__ == "__main__":
    main()
