"""列出页面里所有 文件名:行号 引用对应的那一行代码,方便人工核对引用没指错。
用法:python3 refs.py 页面.html [--bad]   (--bad 只列找不到文件或行号越界的)
同名文件有多个时全部列出;用 子目录/文件名:行号 的写法可以消歧(按路径后缀匹配)。
"""
import os, re, sys, subprocess
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", "..", "..", ".."))
page = sys.argv[1]; only_bad = "--bad" in sys.argv
src = open(os.path.join(REPO, "docs/Architecture", page) if not os.path.isabs(page) else page, encoding="utf-8").read()
files = subprocess.run(["git", "ls-files", "wai", "app-desktop"], cwd=REPO, capture_output=True, text=True).stdout.split()
refs = sorted(set(re.findall(r"([A-Za-z0-9_+./-]+\.(?:rs|swift|py|md|json|toml|sh|js)):(\d+)", src)))
for name, line in refs:
    cands = [f for f in files if f == name or f.endswith("/" + name)]
    if not cands:
        print(f"✗ {name}:{line}  找不到文件"); continue
    for f in cands:
        try:
            lines = open(os.path.join(REPO, f), encoding="utf-8", errors="replace").read().split("\n")
        except FileNotFoundError:
            print(f"✗ {f}:{line}  工作区里已删除"); continue
        n = int(line)
        if n > len(lines): print(f"✗ {f}:{line}  越界(共 {len(lines)} 行)"); continue
        if not only_bad: print(f"  {f}:{line}  {lines[n-1].strip()[:110]}")
