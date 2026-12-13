#!/usr/bin/env python3
"""按函数名从 Rust 源文件里剜除整个函数（连同其上方的属性与文档注释）。

内核裁剪时的高频动作：删掉一条能力后，散落各处的测试与辅助函数要逐个摘掉。
手工删容易漏掉 `#[test]` / `#[tokio::test]` 属性行或误判闭合花括号，故用大括号
配平定位函数体末尾，并顺带吃掉紧随其后的一个空行。

用法：
    tools/rm-rust-fn.py <file.rs> <fn_name> [<fn_name> ...]

已剜除的打印 "removed"，没找到的打印 "MISS"（不报错，便于批量调用）。
剜除后务必重跑 cargo check --all-targets：本脚本不管失效的 use 与辅助函数。
"""

import pathlib
import re
import sys


def remove_fn(path: str, name: str) -> bool:
    p = pathlib.Path(path)
    lines = p.read_text().split("\n")

    hit = None
    for i, line in enumerate(lines):
        if re.match(
            rf"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?fn\s+{re.escape(name)}\s*[(<]",
            line,
        ):
            hit = i
            break
    if hit is None:
        return False

    # 向上吃掉属性行与文档注释（#[test]、#[tokio::test]、/// …）
    start = hit
    while start > 0 and re.match(r"^\s*(#\[|///|//!|//)", lines[start - 1]):
        start -= 1

    # 向下用大括号配平找函数体末尾
    depth = 0
    started = False
    end = hit
    for j in range(hit, len(lines)):
        depth += lines[j].count("{") - lines[j].count("}")
        if "{" in lines[j]:
            started = True
        if started and depth <= 0:
            end = j
            break

    if end + 1 < len(lines) and lines[end + 1].strip() == "":
        end += 1

    del lines[start : end + 1]
    p.write_text("\n".join(lines))
    return True


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    path, names = sys.argv[1], sys.argv[2:]
    for name in names:
        verb = "removed" if remove_fn(path, name) else "MISS   "
        print(f"  {verb} {path}::{name}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
