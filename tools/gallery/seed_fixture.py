#!/usr/bin/env python3
r"""为 README 图集生成一份合成的 ~/.wai 夹具(evolve / skills / skysight)。

图集要展示「学到的关于我」「蒸馏技能」「被动观察」这些页面，而这些页面读的是本机真实
记忆面。这里造一份虚构但合理的数据，配合 WAI_EVOLVE_ROOT / WAI_SKILLS_ROOT /
WAI_SKYSIGHT_ROOT 出图，真实个人数据不会进仓库。

    python3 tools/gallery/seed_fixture.py /Users/Shared/.wai
    swift build --product Waisland
    WAI_EVOLVE_ROOT=/Users/Shared/.wai/evolve \
    WAI_SKILLS_ROOT=/Users/Shared/.wai/skills \
    WAI_SKYSIGHT_ROOT=/Users/Shared/.wai/skysight \
    WAI_SNAPSHOT_SETTINGS_HEIGHT=2400 \
    WAI_SNAPSHOT_DIR=/tmp/shots "$(swift build --show-bin-path)/Waisland"

夹具根用 /Users/Shared/.wai 而非 /tmp:技能列表会显示 SKILL.md 全路径,
临时目录与家目录都会在图里留下无关信息。出图后删掉夹具目录。
"""
import json
import sys
from pathlib import Path

PROFILE = [
    ("preference", "回复语言", "中文回复，技术术语保留英文原词", 0.94, 12),
    ("communication", "沟通风格", "先给结论和取舍，再展开细节；不要长篇铺垫", 0.91, 9),
    ("tool", "常用工具链", "VS Code + zsh，Swift 与 Python 为主", 0.88, 15),
    ("identity", "身份", "独立开发者，做 macOS 与 iOS 客户端", 0.83, 7),
    ("context", "在做", "一个 SwiftUI 记账 app，正在接 iCloud 同步", 0.76, 4),
    ("preference", "验证习惯", "改完先跑单测再打包，不接受「应该没问题」", 0.71, 5),
]

ROUTINES = [("跑单测", "提交代码", 23), ("拉取远端", "重新构建", 17), ("导出报表", "归档到备份盘", 8)]

ENTITIES = [
    ("~/Projects/aurora", "路径", 41),
    ("Xcode", "App", 36),
    ("~/Documents/记账-需求.md", "路径", 12),
    ("Numbers", "App", 9),
]

RECIPES = [
    {
        "slug": "rebuild-and-test-aurora",
        "intent": "重新构建 aurora 并跑单测",
        "app": "终端",
        "trust": "trusted",
        "reversibility": "read_only",
        "source": "learned",
        "last_verified": "2026-09-05",
        "kind": "shell",
        "scope": "仅在 ~/Projects/aurora 下成立；依赖已装 Xcode 命令行工具",
        "script": "cd ~/Projects/aurora && swift build --product Aurora && swift test",
        "cmd": "swift test 全绿",
        "vetted": True,
        "created_from": ["episode-2026-08-29-14", "episode-2026-09-02-09"],
    },
    {
        "slug": "weekly-expense-export",
        "intent": "把本周记账数据导成表格",
        "app": "Numbers",
        "trust": "verified",
        "reversibility": "reversible",
        "source": "learned",
        "last_verified": "2026-09-06",
        "kind": "steps",
        "scope": "当月账本已在 Numbers 打开时成立",
        "steps": [
            "在 Numbers 里打开当月账本",
            "选中「本周」分组，导出为 CSV 到 ~/Downloads",
            "按分类汇总，写回账本的「周报」页",
        ],
        "cmd": "~/Downloads 下出现当周 CSV",
        "vetted": False,
        "created_from": ["episode-2026-09-06-20"],
    },
]

SKILLS = [
    {
        "slug": "release-checklist",
        "adopted": True,
        "title": "发版前自检",
        "description": "准备发布 macOS/iOS 构建时使用：按固定顺序跑单测、检查版本号与变更日志。",
        "goal": "帮我发版前把该检查的都过一遍",
        "status": "verified",
        "confidence": "high",
        "version": 3,
        "rate": 0.92,
        "up": 6,
        "down": 0,
        "ts": "2026-08-30",
        "body": "## 步骤\n\n1. `swift test` 全绿，失败即停。\n2. 核对 `Info.plist` 版本号与 CHANGELOG 顶部条目一致。\n3. 打包后确认产物能启动，再签名。\n\n## 验证\n\n构建产物存在且版本号与变更日志一致。",
    },
    {
        "slug": "triage-crash-log",
        "adopted": True,
        "title": "崩溃日志定位",
        "description": "收到 .ips 崩溃报告时使用：符号化、定位调用栈里属于本工程的那一帧。",
        "goal": "这个崩溃日志看不懂，帮我定位",
        "status": "adopted",
        "confidence": "medium",
        "version": 2,
        "rate": 0.78,
        "up": 3,
        "down": 1,
        "ts": "2026-08-22",
        "body": "## 步骤\n\n1. 用 `atos` 按 dSYM 符号化崩溃地址。\n2. 从栈顶往下找第一帧属于本工程的代码。\n3. 对照该处最近一次改动，给出可疑范围。",
    },
    {
        "slug": "weekly-review",
        "adopted": False,
        "title": "周复盘整理",
        "description": "周五整理本周进展时使用：从会话记录里提取完成项与遗留项。",
        "goal": "帮我把这周做完的事整理一下",
        "status": "draft",
        "confidence": "medium",
        "version": 1,
        "rate": None,
        "up": 1,
        "down": 0,
        "ts": "2026-09-06",
        "needs_refine": True,
        "body": "## 步骤\n\n1. 按天列出完成项，合并重复表述。\n2. 单独列出被推迟的事项与原因。",
    },
]

CURRENT = """## 最近活动

_由被动观察固结，只存本地_

这两天主要在 **aurora** 这个记账 app 上：先把 iCloud 同步的冲突合并改完，
随后反复在 Xcode 与终端之间切换跑单测。周五下午转去整理了一版周复盘，
用 Numbers 汇总了本周的支出分类。
"""

DAILIES = {
    "2026-09-06": "# 2026-09-06\n\n## 叙事\n\n上午改 iCloud 同步的冲突合并，下午整理周复盘。\n\n## 时间轴\n\n- 09:40 Xcode · aurora\n- 14:10 终端 · swift test\n- 16:30 Numbers · 本周支出\n",
    "2026-09-05": "# 2026-09-05\n\n## 叙事\n\n排查了一个同步后本地记录被覆盖的问题，最后定位到时间戳比较。\n\n## 时间轴\n\n- 10:05 Xcode · aurora\n- 15:20 终端 · swift test\n",
    "2026-09-04": "# 2026-09-04\n\n叙事暂缺（模型不可用，仅保留时间轴）。\n\n## 时间轴\n\n- 11:00 Xcode · aurora\n- 17:45 备忘录 · 需求整理\n",
}


def toml_escape(s):
    return s.replace("\\", "\\\\").replace('"', '\\"')


def write_recipe(path, r):
    lines = []
    for key in ("slug", "intent", "app", "trust", "reversibility", "source",
                "last_verified", "kind", "scope", "cmd"):
        if r.get(key):
            lines.append(f'{key} = "{toml_escape(r[key])}"')
    if r.get("script"):
        lines.append(f'script = "{toml_escape(r["script"])}"')
    if r.get("steps"):
        lines.append("steps = [")
        lines += [f'  "{toml_escape(s)}",' for s in r["steps"]]
        lines.append("]")
    lines.append("created_from = [" + ", ".join(f'"{c}"' for c in r["created_from"]) + "]")
    if r.get("vetted"):
        lines.append("vetted = true")
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def main():
    root = Path(sys.argv[1] if len(sys.argv) > 1 else "/tmp/wai-fixture").expanduser()
    evolve, skills, sky = root / "evolve", root / "skills", root / "skysight"
    for d in (evolve / "recipes", skills / ".drafts", sky / "daily"):
        d.mkdir(parents=True, exist_ok=True)

    with (evolve / "profile.jsonl").open("w", encoding="utf-8") as f:
        for i, (cat, key, value, conf, n) in enumerate(PROFILE):
            f.write(json.dumps({
                "id": f"fact-{i}", "category": cat, "key": key, "value": value,
                "confidence": conf, "source": "distill", "first_seen": "2026-07-18",
                "last_confirmed": "2026-09-06", "confirmations": n,
                "provenance": ["distill"],
            }, ensure_ascii=False) + "\n")

    with (evolve / "routines.jsonl").open("w", encoding="utf-8") as f:
        for a, b, n in ROUTINES:
            f.write(json.dumps({"a": a, "b": b, "n": n}, ensure_ascii=False) + "\n")

    with (evolve / "entities.jsonl").open("w", encoding="utf-8") as f:
        for name, kind, n in ENTITIES:
            f.write(json.dumps({"name": name, "type": kind, "n": n}, ensure_ascii=False) + "\n")

    (evolve / "status.json").write_text(json.dumps(
        {"episodes": 412, "struggle_success": 37, "last_run": "2026-09-06 21:40"},
        ensure_ascii=False), encoding="utf-8")

    for r in RECIPES:
        write_recipe(evolve / "recipes" / f"{r['slug']}.toml", r)

    for s in SKILLS:
        d = (skills if s["adopted"] else skills / ".drafts") / s["slug"]
        d.mkdir(parents=True, exist_ok=True)
        front = (f"---\nname: {s['slug']}\ndescription: \"{s['description']}\"\n"
                 f"metadata:\n  origin: wai-evolve\n---\n\n")
        (d / "SKILL.md").write_text(front + f"# {s['title']}\n\n" + s["body"] + "\n", encoding="utf-8")
        meta = {"title": s["title"], "goal": s["goal"], "status": s["status"],
                "confidence": s["confidence"], "version": s["version"], "ts": s["ts"],
                "origin": "wai-evolve", "source": f"session-{s['ts']}",
                "feedback": {"up": s["up"], "down": s["down"]}}
        if s["rate"] is not None:
            meta["exec"] = {"rate": s["rate"], "runs": 14}
        if s.get("needs_refine"):
            meta["needs_refine"] = True
        (d / "meta.json").write_text(json.dumps(meta, ensure_ascii=False, indent=2), encoding="utf-8")

    (sky / "CURRENT.md").write_text(CURRENT, encoding="utf-8")
    for day, text in DAILIES.items():
        (sky / "daily" / f"{day}.md").write_text(text, encoding="utf-8")

    print(f"fixture ready: {root}")
    print(f"  WAI_EVOLVE_ROOT={evolve}")
    print(f"  WAI_SKILLS_ROOT={skills}")
    print(f"  WAI_SKYSIGHT_ROOT={sky}")


if __name__ == "__main__":
    main()
