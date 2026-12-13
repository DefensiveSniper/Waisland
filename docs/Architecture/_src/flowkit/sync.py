"""把 flowkit.css / flowkit.js 同步进 docs/Architecture 下用到它的页面。

页面里用注释标出两段:/* flowkit:css:begin ... flowkit:css:end */ 与 /* flowkit:js:begin ... flowkit:js:end */。
改了渲染器就跑一次:python3 sync.py;再跑 node check.mjs 自检。
"""
import os, re, sys
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, "..", ".."))
css = open(os.path.join(HERE, "flowkit.css"), encoding="utf-8").read().strip()
js = open(os.path.join(HERE, "flowkit.js"), encoding="utf-8").read().strip()
pat = {
    "css": re.compile(r"/\* flowkit:css:begin.*?flowkit:css:end \*/", re.S),
    "js": re.compile(r"/\* flowkit:js:begin.*?flowkit:js:end \*/", re.S),
}
changed = 0
for name in sorted(os.listdir(ROOT)):
    if not name.endswith(".html"):
        continue
    path = os.path.join(ROOT, name)
    src = open(path, encoding="utf-8").read()
    if "flowkit:js:begin" not in src:
        continue
    out = pat["css"].sub(lambda m: css, src)
    out = pat["js"].sub(lambda m: js, out)
    if out != src:
        open(path, "w", encoding="utf-8").write(out)
        changed += 1
        print("synced", name)
print(f"{changed} page(s) updated")
