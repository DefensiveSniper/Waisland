"""wk_extract.py — raw 资料的文本抽取。

md/txt 原样;html 去标签取正文(stdlib)。PDF 与图片交给岛进程的 `POST /wiki/extract`:
GUI 进程里有 PDFKit(文本层)与 Vision(扫描页/图片 OCR),而工具链的 python3 没有 pyobjc。
pipeline 总由岛拉起,端点必然在线;离屏跑时端点不可达 → 抛 ExtractUnavailable,调用方判 failed 重试。
"""
from __future__ import annotations

import html.parser
import json
import os
import urllib.request

import wk_common as c

MAX_PDF_PAGES = 200


class ExtractUnavailable(Exception):
    pass


class Unsupported(Exception):
    pass


class _Text(html.parser.HTMLParser):
    SKIP = {"script", "style", "noscript", "nav", "footer", "header", "svg", "form"}
    BLOCK = {"p", "div", "br", "li", "h1", "h2", "h3", "h4", "h5", "h6", "tr", "pre", "section", "article",
             "blockquote"}

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.out: list[str] = []
        self.skip = 0
        self.title = ""
        self._in_title = False

    def handle_starttag(self, tag, attrs):
        if tag in self.SKIP:
            self.skip += 1
        if tag == "title":
            self._in_title = True
        if tag in self.BLOCK:
            self.out.append("\n")
        if tag in ("h1", "h2", "h3") and not self.skip:
            self.out.append("#" * int(tag[1]) + " ")
        if tag == "li" and not self.skip:
            self.out.append("- ")

    def handle_endtag(self, tag):
        if tag in self.SKIP and self.skip:
            self.skip -= 1
        if tag == "title":
            self._in_title = False
        if tag in self.BLOCK:
            self.out.append("\n")

    def handle_data(self, data):
        if self._in_title:
            self.title += data
        if not self.skip:
            self.out.append(data)


def html_to_text(raw: str) -> tuple[str, str]:
    parser = _Text()
    parser.feed(raw)
    text = "".join(parser.out)
    lines = [" ".join(line.split()) for line in text.split("\n")]
    cleaned, blank = [], 0
    for line in lines:
        if line:
            cleaned.append(line)
            blank = 0
        elif blank == 0 and cleaned:
            cleaned.append("")
            blank = 1
    return parser.title.strip(), "\n".join(cleaned).strip()


def _island_extract(path: str) -> dict:
    port = os.environ.get("WAI_EVOLVE_PORT", "").strip() or "8731"
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}/wiki/extract", method="POST",
        data=json.dumps({"path": path, "max_pages": MAX_PDF_PAGES}).encode("utf-8"),
        headers={"Content-Type": "application/json"})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(req, timeout=180) as resp:
            data = json.loads(resp.read().decode("utf-8"))
    except Exception as e:
        raise ExtractUnavailable(f"岛内抽取端点不可用：{e!r}") from e
    if not data.get("ok"):
        raise Unsupported(data.get("message") or "抽取失败")
    return data


def extract(path: str) -> dict:
    """返回 {kind, title, text, pages?, image?}。kind ∈ text/html/pdf/image。"""
    ext = os.path.splitext(path)[1].lower()
    size = os.path.getsize(path)
    if size > c.MAX_RAW_BYTES:
        raise Unsupported("资料超过 20MB")
    if ext in (".md", ".markdown", ".txt"):
        text = c.read_text(path)
        if text is None:
            raise Unsupported("文本不是 UTF-8")
        return {"kind": "text", "title": _first_heading(text), "text": text}
    if ext in (".html", ".htm"):
        raw = c.read_text(path)
        if raw is None:
            with open(path, "rb") as f:
                raw = f.read().decode("utf-8", "replace")
        title, text = html_to_text(raw)
        return {"kind": "html", "title": title, "text": text}
    if ext in c.PDF_EXT:
        data = _island_extract(path)
        pages = data.get("pages") or []
        if len(pages) > MAX_PDF_PAGES:
            raise Unsupported(f"PDF 超过 {MAX_PDF_PAGES} 页")
        text = "\n\n".join(f"<!-- p.{i + 1} -->\n{t.strip()}" for i, t in enumerate(pages))
        return {"kind": "pdf", "title": data.get("title") or "", "text": text, "pages": len(pages),
                "ocr_pages": data.get("ocr_pages") or []}
    if ext in c.IMAGE_EXT:
        data = _island_extract(path)
        return {"kind": "image", "title": "", "text": (data.get("text") or "").strip(), "image": path}
    raise Unsupported(f"不支持的资料类型：{ext or '(无扩展名)'}")


def _first_heading(text: str) -> str:
    for line in text.split("\n")[:40]:
        if line.startswith("# "):
            return line[2:].strip()
    return ""
