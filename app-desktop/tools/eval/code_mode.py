"""code_mode.py — code mode `exec` 单元的 JS 源码 → 嵌套工具调用。

嵌套调用不写进 rollout,离线侧只能静态切分;切法与岛侧 CodeModeSummarizer 一致。
"""
from __future__ import annotations

import json

PRAGMA = "// @exec:"


def body(src: str) -> str:
    """去掉首行 pragma 后的脚本正文。"""
    text = (src or "").strip()
    if not text.startswith(PRAGMA):
        return text
    newline = text.find("\n")
    return text[newline + 1:] if newline >= 0 else ""


def intent(src: str) -> str:
    """pragma 里模型自报的意图;没有 pragma 或 JSON 不合法时返回空串。"""
    text = (src or "").strip()
    if not text.startswith(PRAGMA):
        return ""
    try:
        obj = json.loads(text.split("\n", 1)[0][len(PRAGMA):].strip())
    except ValueError:
        return ""
    desc = obj.get("description") if isinstance(obj, dict) else None
    return desc.strip() if isinstance(desc, str) else ""


def tool_calls(src: str) -> list[tuple[str, dict]]:
    """脚本里全部 `tools.NAME(ARG)`,按出现序;参数不是对象字面量时给空 dict。"""
    text = body(src)
    found: list[tuple[str, dict]] = []
    i, n = 0, len(text)
    while i < n:
        j = text.find("tools.", i)
        if j < 0:
            break
        if j > 0 and (text[j - 1].isalnum() or text[j - 1] in "_$."):
            i = j + 6
            continue
        k = j + 6
        while k < n and (text[k].isalnum() or text[k] in "_$"):
            k += 1
        name = text[j + 6:k]
        while k < n and text[k] in " \t\r\n":
            k += 1
        if not name or k >= n or text[k] != "(":
            i = max(k, j + 6)
            continue
        argument, end = _balanced(text, k)
        found.append((name, _object(argument)))
        i = end
    return found


def _balanced(text: str, open_at: int) -> tuple[str, int]:
    """从左括号扫到配对的右括号,返回括号内原文与右括号之后的下标。"""
    depth = 0
    quote = ""
    escaped = False
    k = open_at
    while k < len(text):
        c = text[k]
        if escaped:
            escaped = False
        elif quote:
            if c == "\\":
                escaped = True
            elif c == quote:
                quote = ""
        elif c in "'\"`":
            quote = c
        elif c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return text[open_at + 1:k].strip(), k + 1
        k += 1
    return text[open_at + 1:].strip(), len(text)


def _object(argument: str) -> dict:
    """参数对象;模板串、表达式等解不开的形态给空 dict。"""
    for candidate in (argument, _normalize(argument)):
        try:
            obj = json.loads(candidate)
        except ValueError:
            continue
        if isinstance(obj, dict):
            return obj
    return {}


def _normalize(text: str) -> str:
    """JS 对象字面量 → JSON 文本:裸键补双引号、单引号串换双引号;模板串直接放弃。"""
    out: list[str] = []
    quote = ""
    escaped = False
    at_key = False
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if escaped:
            out.append(c)
            escaped = False
            i += 1
            continue
        if quote:
            if c == "\\":
                out.append(c)
                escaped = True
            elif c == quote:
                quote = ""
                out.append('"')
            elif c == '"' and quote == "'":
                out.append('\\"')
            else:
                out.append(c)
            i += 1
            continue
        if c == "`":
            return text
        if c in "'\"":
            quote = c
            out.append('"')
            i += 1
            continue
        if c in "{,":
            at_key = True
        elif c == ":" or c in "[(":
            at_key = False
        elif at_key and (c.isalpha() or c in "_$"):
            j = i
            while j < n and (text[j].isalnum() or text[j] in "_$"):
                j += 1
            k = j
            while k < n and text[k] in " \t\r\n":
                k += 1
            ident = text[i:j]
            out.append(f'"{ident}"' if k < n and text[k] == ":" else ident)
            at_key = False
            i = j
            continue
        out.append(c)
        i += 1
    return "".join(out)
