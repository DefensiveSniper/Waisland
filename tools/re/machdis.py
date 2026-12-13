#!/usr/bin/env python3
"""带符号 / 字符串 / objc 注解的 arm64 Mach-O 反汇编器。

逆向 Codex Computer Use 一类 Swift 二进制时反复要做的三件事——解 Swift mangling、把
`bl` 目标落到符号、把 `adrp+add` 落到字符串——这里一次做完。符号表与 demangle 结果按
二进制路径缓存到 /tmp，第二次起是秒级。

    tools/re/machdis.py <binary> <symbol-substring|0xADDR> [length]
    tools/re/machdis.py <binary> --objc 0xADDR...     # 解 objc 类 / 选择子引用

依赖：Xcode 命令行工具（nm / otool / objdump）与 swift demangle。
"""
from __future__ import annotations

import bisect
import hashlib
import os
import re
import subprocess
import sys

CACHE_DIR = "/tmp/wai-re-cache"


class Image:
    def __init__(self, path: str):
        self.path = os.path.abspath(os.path.expanduser(path))
        if not os.path.exists(self.path):
            raise SystemExit(f"找不到二进制：{self.path}")
        self.buf = open(self.path, "rb").read()
        key = hashlib.sha1(self.path.encode()).hexdigest()[:12]
        os.makedirs(CACHE_DIR, exist_ok=True)
        self._prefix = os.path.join(CACHE_DIR, key)
        self._load_segments()
        self._load_symbols()
        self._load_stubs()

    # ── 缓存：外部命令输出按二进制路径存盘 ────────────────────────────────
    def _cached(self, name: str, argv: list[str], stdin: str | None = None) -> str:
        p = f"{self._prefix}.{name}"
        if not os.path.exists(p):
            out = subprocess.run(argv, input=stdin, capture_output=True, text=True).stdout
            open(p, "w").write(out)
        return open(p).read()

    def _load_segments(self):
        self.segs, cur = [], {}
        for ln in self._cached("load", ["otool", "-l", self.path]).splitlines():
            parts = ln.split()
            if len(parts) == 2 and parts[0] == "segname":
                cur = {}
            elif len(parts) == 2 and parts[0] == "vmaddr" and cur is not None:
                cur["va"] = int(parts[1], 16)
            elif len(parts) == 2 and parts[0] == "vmsize" and cur is not None:
                cur["vs"] = int(parts[1], 16)
            elif len(parts) == 2 and parts[0] == "fileoff" and cur is not None:
                cur["fo"] = int(parts[1])
                self.segs.append(cur)
                cur = {}

    def _load_symbols(self):
        pairs = []
        for ln in self._cached("nm", ["nm", "-n", "-a", self.path]).splitlines():
            m = re.match(r"^([0-9a-f]{16}) \S (.+)$", ln)
            if m and int(m.group(1), 16):
                pairs.append((int(m.group(1), 16), m.group(2)))
        pairs.sort()
        self.addrs = [a for a, _ in pairs]
        self.names = [n for _, n in pairs]
        mangled = sorted({n for n in self.names if n.startswith(("_$s", "$s", "_$S"))})
        demangled = self._cached(
            "demangle", ["swift", "demangle", "--compact"], stdin="\n".join(mangled)
        ).splitlines()
        self.demangled = dict(zip(mangled, demangled))

    def _load_stubs(self):
        self.stubs = {}
        for ln in self._cached("stubs", ["otool", "-Iv", self.path]).splitlines():
            m = re.match(r"^(0x[0-9a-f]+)\s+\d+\s+(\S+)", ln.strip())
            if m:
                self.stubs[int(m.group(1), 16)] = m.group(2)

    # ── 地址工具 ──────────────────────────────────────────────────────────
    def file_off(self, a: int) -> int | None:
        for s in self.segs:
            if "va" in s and s["va"] <= a < s["va"] + s.get("vs", 0):
                return s["fo"] + (a - s["va"])
        return None

    def cstring(self, a: int) -> str | None:
        o = self.file_off(a)
        if o is None or o >= len(self.buf):
            return None
        s = self.buf[o:o + 200].split(b"\x00")[0]
        return s.decode() if 2 <= len(s) <= 160 and all(32 <= c < 127 for c in s) else None

    def qword(self, a: int) -> int | None:
        o = self.file_off(a)
        return int.from_bytes(self.buf[o:o + 8], "little") if o is not None else None

    def chained(self, a: int) -> int | None:
        """跟一层 chained-fixup 指针（高位是 fixup 标记，低 40 位是偏移）。"""
        raw = self.qword(a)
        return None if raw is None else (raw & 0xFFFFFFFFFF) + 0x100000000

    def sym_for(self, a: int) -> str | None:
        if a in self.stubs:
            return self.stubs[a]
        i = bisect.bisect_right(self.addrs, a) - 1
        if i < 0 or a - self.addrs[i] > 0x8000:
            return None
        name = self.demangled.get(self.names[i], self.names[i])
        off = a - self.addrs[i]
        return name if off == 0 else f"{name}+{off:#x}"

    def objc_ref(self, a: int) -> str | None:
        """objc 选择子引用 → 选择子名；类引用 → `class <名>`。"""
        t = self.chained(a)
        if t is None:
            return None
        s = self.cstring(t)
        if s:
            return s
        ro = self.chained(t + 0x20)
        if ro:
            nm = self.chained(ro + 0x18)
            if nm and (v := self.cstring(nm)):
                return f"class {v}"
        return f"<{t:#x}>"

    def find(self, needle: str) -> list[tuple[int, str]]:
        out = []
        for a, n in zip(self.addrs, self.names):
            d = self.demangled.get(n, n)
            if needle in d or needle in n:
                out.append((a, d))
        return out


def disassemble(img: Image, start: int, length: int) -> None:
    out = subprocess.run(
        ["objdump", "-d", f"--start-address={start:#x}",
         f"--stop-address={start + length:#x}", img.path],
        capture_output=True, text=True,
    ).stdout
    adrp: dict[str, int] = {}
    for ln in out.splitlines():
        m = re.match(r"^\s*([0-9a-f]+):\s+[0-9a-f]{8}\s+(.*)$", ln)
        if not m:
            continue
        addr, ins = int(m.group(1), 16), m.group(2)
        note = ""
        if mb := re.match(r"^(?:bl|b|blr|br)\s+(0x[0-9a-f]+)", ins):
            if s := img.sym_for(int(mb.group(1), 16)):
                note = f"   ; {s}"
        if ma := re.match(r"^adrp\s+(x\d+), (0x[0-9a-f]+)", ins):
            adrp[ma.group(1)] = int(ma.group(2), 16)
        if (mv := re.match(r"^add\s+(x\d+), (x\d+), #(0x[0-9a-f]+|\d+)", ins)) and mv.group(2) in adrp:
            v = adrp[mv.group(2)] + int(mv.group(3), 0)
            cs, sym = img.cstring(v), img.sym_for(v)
            note = f'   ; "{cs}"' if cs else (f"   ; &{sym}" if sym else f"   ; {v:#x}")
        if (ml := re.match(r"^ldr\s+(x\d+), \[(x\d+), #(0x[0-9a-f]+|\d+)\]", ins)) and ml.group(2) in adrp:
            v = adrp[ml.group(2)] + int(ml.group(3), 0)
            objc = img.objc_ref(v)
            note = f"   ; ptr→{objc}" if objc else f"   ; ptr@{v:#x}"
        print(f"{addr:#x}: {ins}{note}")


def main(argv: list[str]) -> int:
    if len(argv) < 3:
        print(__doc__)
        return 2
    img = Image(argv[1])
    if argv[2] == "--objc":
        for a in argv[3:]:
            print(a, "->", img.objc_ref(int(a, 16)))
        return 0
    target, length = argv[2], int(argv[3], 0) if len(argv) > 3 else 0x400
    if target.startswith("0x"):
        start = int(target, 16)
    else:
        hits = img.find(target)
        if not hits:
            print(f"没有符号匹配 {target!r}", file=sys.stderr)
            return 1
        start, name = hits[0]
        print(f"; === {name} @ {start:#x} ===")
        for a, n in hits[1:20]:
            print(f"; 另有 {n} @ {a:#x}")
    disassemble(img, start, length)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
