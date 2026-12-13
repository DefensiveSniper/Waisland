#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
ablesci assist — 科研通「文献求助」全链路非交互脚本

来源 ~/Project/ablesci/ablesci_assist.py（2026-10-27 修复版）。岛内改动：状态文件走
ABLESCI_STATE、与会话守卫共用 cookie jar、预检单独成步、失败带错误代码、同名不覆盖、
请求超时 90 秒。岛内经 ablesci_mcp.py 调用，本文件的命令行入口仅供手工排障。

流程（与实测一致）
    1. publish   POST /assist/check-before-assist-create  预检
                 POST /assist/create                       发布 -> data.url=/assist/detail?id=XXX
    2. wait      轮询详情页，等他人应助（时间线出现"上传了文件"且状态为【待确认】）
    3. download  GET /assist/download?id=HASHID 拿到下载页，页面内嵌 config
                   -> POST /file/request-download-token (type=assistFile, id=HASHID,
                      channel=normal, file_server=2, remove_sensitive=1) 取 token
                   -> GET  {host}?token=... 取二进制
    4. verify    响应字节数 == expected_size；%PDF 魔数；pdfinfo 页数；pdftotext 文本命中
    5. accept    POST /assist/file-handle  {assist_file_id, note, type=accept}

关键点
    - 所有 POST 都要带 X-CSRF-Token（来自 <meta name="csrf-token">）；
      下载令牌接口缺该头会直接 400。
    - 下载是两段式：/assist/download 返回 HTML "下载页"，真正的文件
      在 filehub*.ablesci.com 上，需要一次性 token（expire_at=300 秒）。
    - 校验不通过时绝不能"驳回"（违规驳回扣 2-5 倍积分），脚本会抛错而非驳回。

用法
    python3 ablesci_assist.py publish --title "..." --doi 10.xxxx/yyy
    python3 ablesci_assist.py run --title "..." --doi 10.xxxx/yyy --timeout 1800
    python3 ablesci_assist.py wait --id O5Byl6 --timeout 1800
    python3 ablesci_assist.py download --id O5Byl6 --out ./downloads
    python3 ablesci_assist.py verify --file ./downloads/x.pdf --title "..."
    python3 ablesci_assist.py accept --id O5Byl6 --file-id AWDPRM --note "感谢"
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ablesci_signin import CookieStore  # noqa: E402

BASE = "https://www.ablesci.com"
UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36")
STATE = Path(os.environ.get("ABLESCI_STATE")
             or Path.home() / ".wai" / "ablesci" / "state.json").expanduser()


class AssistError(RuntimeError):
    """带错误代码的失败：ablesci_mcp.py 原样把 code 交给模型。"""

    def __init__(self, code: str, msg: str) -> None:
        super().__init__(msg)
        self.code = code


class Assist:
    def __init__(self, state: Path = STATE, verbose: bool = True,
                 store: CookieStore | None = None) -> None:
        self.state = state
        self.verbose = verbose
        if store is None:
            data = json.loads(state.read_text(encoding="utf-8"))
            store = CookieStore.load(data.get("cookies", []))
        self.store = store   # 与会话守卫共用一个 jar，重登后的 cookie 直接生效
        self.opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(self.store.jar))
        self._csrf = ""

    # ---------------------------------------------------------------- http --
    def _open(self, url: str, data: dict | None = None, ref: str = BASE + "/",
              xhr: bool = True, raw: bool = False):
        h = {"User-Agent": UA, "Referer": ref, "Origin": BASE}
        if xhr:
            h["X-Requested-With"] = "XMLHttpRequest"
            h["Accept"] = "application/json, text/javascript, */*; q=0.01"
        body = None
        if data is not None:
            body = urllib.parse.urlencode(data).encode()
            h["Content-Type"] = "application/x-www-form-urlencoded; charset=UTF-8"
            if self._csrf:
                h["X-CSRF-Token"] = self._csrf
        req = urllib.request.Request(url, data=body, headers=h,
                                     method="POST" if body is not None else "GET")
        return self.opener.open(req, timeout=90)   # 留在 MCP 120 秒超时之内

    def get_html(self, url: str, ref: str = BASE + "/") -> str:
        with self._open(url, ref=ref, xhr=False) as r:
            txt = r.read().decode("utf-8", "replace")
        m = re.search(r'<meta\s+name="csrf-token"\s+content="([^"]+)"', txt)
        if m:
            self._csrf = m.group(1)
        return txt

    def post_json(self, url: str, data: dict, ref: str) -> dict:
        with self._open(url, data=data, ref=ref) as r:
            txt = r.read().decode("utf-8", "replace")
        try:
            return json.loads(txt)
        except json.JSONDecodeError:
            return {"code": -1, "msg": "non-json: " + txt[:200]}

    def log(self, msg: str) -> None:
        if self.verbose:
            print(msg, file=sys.stderr, flush=True)

    def save(self) -> None:
        data = json.loads(self.state.read_text(encoding="utf-8"))
        data["cookies"] = self.store.dump()
        self.state.write_text(json.dumps(data, ensure_ascii=False, indent=2),
                              encoding="utf-8")

    # ------------------------------------------------------------- publish --
    def precheck(self, title: str, doi: str, point: int = 10, url: str = "") -> dict:
        """只做预检，不发布：返回 {msg, close_at}；不通过抛 precheck_failed。"""
        html = self.get_html(BASE + "/assist/create")
        m = re.search(r"\$\('#Assist-close_at'\)\.val\('([^']+)'\)", html)
        close_at = m.group(1) if m else ""
        pre = self.post_json(BASE + "/assist/check-before-assist-create",
                             {"title": title, "doi": doi, "url": url,
                              "point": str(point)}, BASE + "/assist/create")
        self.log("[precheck] %s" % pre.get("msg", ""))
        if pre.get("code") != 0:
            raise AssistError("precheck_failed", _plain(pre.get("msg")) or "预检未通过")
        return {"msg": _plain(pre.get("msg")), "close_at": close_at}

    def publish(self, title: str, doi: str, point: int = 10, note: str = "",
                remark: str = "", url: str = "", atype: int = 1,
                close_at: str = "") -> dict:
        pre = self.precheck(title, doi, point, url)
        close_at = close_at or pre["close_at"]
        payload = {
            "Assist[title]": title, "Assist[doi]": doi, "Assist[url]": url,
            "Assist[type]": str(atype), "Assist[point]": str(point),
            "Assist[note]": note, "Assist[remark]": remark,
            "Assist[suppl]": "0", "Assist[close_at]": close_at,
        }
        res = self.post_json(BASE + "/assist/create", payload, BASE + "/assist/create")
        self.save()
        if res.get("code") != 0:
            raise AssistError("publish_failed", _plain(res.get("msg")) or "发布失败")
        target = (res.get("data") or {}).get("url", "")
        hid = urllib.parse.parse_qs(urllib.parse.urlparse(target).query).get("id", [""])[0]
        self.log("[publish] 成功 id=%s" % hid)
        return {"id": hid, "url": BASE + target, "point": point,
                "close_at": close_at, "precheck": pre["msg"]}

    # ---------------------------------------------------------------- wait --
    # <title> 里的【状态】是唯一可靠的状态源；正文里的"待确认/已完结"会出现在
    # 撤销驳回等提示文案中，直接全文匹配会误判。
    TITLE_STATE = {
        "求助中": "waiting",
        "待确认": "confirm",
        "已完结": "closed",
        "已关闭": "closed",
        "已驳回": "rejected",
    }

    def status(self, hid: str) -> dict:
        detail_url = BASE + "/assist/detail?id=" + hid
        html = self.get_html(detail_url)

        st = "unknown"
        m = re.search(r"<title>【([^】]+)】", html)
        if m:
            st = self.TITLE_STATE.get(m.group(1).strip(), "unknown")

        # 下载页 id 与"求助 id"是两个不同的标识：只有下载页 id 能打开
        # /assist/download，求助 id 会返回"请求出错"。必须从详情页链接里取。
        dl_id = ""
        name = ""
        m = re.search(r'/assist/download\?id=([A-Za-z0-9_-]+)', html)
        if m:
            dl_id = m.group(1)
        # 文件名：下载链接锚文本，退化为 assist-file-id 隐藏域附近的文本
        m = re.search(r'/assist/download\?id=' + re.escape(dl_id) + r'"[^>]*>\s*([^<]+?)\s*</a>',
                      html) if dl_id else None
        if m:
            name = m.group(1).strip()
        file_id = ""
        m = re.search(r'<input[^>]*class="assist-file-id"[^>]*value="([^"]+)"', html) or \
            re.search(r'<input[^>]*value="([^"]+)"[^>]*class="assist-file-id"', html)
        if m:
            file_id = m.group(1)
        return {"state": st, "dl_id": dl_id, "file_id": file_id,
                "name": name, "html": html}

    def wait(self, hid: str, timeout: int = 3600, interval: int = 20) -> dict:
        start = time.time()
        while True:
            s = self.status(hid)
            self.log("[wait] %s state=%s" % (time.strftime("%H:%M:%S"), s["state"]))
            if s["state"] in ("confirm", "closed"):
                return s
            if time.time() - start > timeout:
                raise TimeoutError("等待应助超时 (%ss)" % timeout)
            time.sleep(interval)

    # ------------------------------------------------------------ download --
    def download(self, dl_id: str, out_dir: Path, hid: str = "") -> dict:
        """
        dl_id 必须是详情页下载链接里的 id（如 AWDPRM），不是求助 id（如 O5Byl6）。
        传求助 id 会拿到「请求出错」页。找不到打开入口时直接报错，不盲猜。
        """
        if not dl_id:
            raise AssistError("no_file", "缺少下载页 id：请从求助详情页的下载链接中获取")
        page_url = BASE + "/assist/download?id=" + dl_id
        ref = BASE + "/assist/detail?id=" + (hid or dl_id)
        html = self.get_html(page_url, ref=ref)
        cfg = re.search(r"const config = (\{.*?\});", html, re.S)
        if not cfg:
            t = re.search(r"<title>([^<]*)</title>", html)
            raise AssistError("no_file", "下载页缺少 config（%s），可能无权限或文件已删除: %s"
                              % ((t.group(1) if t else "无标题"), dl_id))
        c = json.loads(cfg.group(1))
        self.log("[download] hashid=%s expected=%s" % (c.get("hashid"), c.get("expectedSize")))
        tok = self.post_json(BASE + c["tokenUrl"], {
            "type": "assistFile", "id": c["hashid"], "channel": "normal",
            "highspeed": "0", "fallback": "0",
            "file_server": str(c.get("defaultServerId", "2")), "remove_sensitive": "1",
        }, page_url)
        if tok.get("code") != 0:
            raise AssistError("token_failed", _plain(tok.get("msg")) or "取下载令牌失败")
        d = tok["data"]
        url = d["host"] + "?token=" + urllib.parse.quote(d["token"], safe="")
        with self._open(url, xhr=False, ref=page_url) as r:
            blob = r.read()
        out_dir.mkdir(parents=True, exist_ok=True)
        name = d.get("output_filename") or (dl_id + ".pdf")
        name = re.sub(r"[\\/:*?\"<>|]+", "_", name)
        path = _unique_path(out_dir / name)   # 同名不覆盖，追加序号
        path.write_bytes(blob)
        meta = {
            "path": str(path),
            "bytes": len(blob),
            "expected_size": d.get("expected_size") or c.get("expectedSize"),
            "sha256": hashlib.sha256(blob).hexdigest(),
            "magic": blob[:5].decode("latin1"),
            "output_filename": d.get("output_filename"),
        }
        self.log("[download] %s (%d bytes)" % (path.name, len(blob)))
        return meta

    # -------------------------------------------------------------- verify --
    @staticmethod
    def _norm(s: str) -> str:
        """归一化：小写、去标点、压缩空白、统一全角/连字符。"""
        s = s.replace("\u2010", "-").replace("\u2011", "-").replace("\u2013", "-")
        s = s.replace("\u2014", "-").replace("\u2019", "'").replace("\u201c", '"')
        s = s.replace("\u201d", '"').replace("\ufb01", "fi").replace("\ufb02", "fl")
        s = s.lower()
        s = re.sub(r"[^a-z0-9]+", " ", s)
        return re.sub(r"\s+", " ", s).strip()

    @staticmethod
    def _doi_hit(doi: str, raw_text: str, text_norm: str) -> tuple[bool, str]:
        """DOI 在正文里的多种写法：原串、去标点词串、arXiv:id 形态、末段标识。"""
        d = doi.strip().lower()
        low = raw_text.lower()
        loose = re.sub(r"[^a-z0-9]+", "", d)
        cands: list[tuple[str, str]] = [(d, "原串"), (loose, "去标点串")]
        m = re.match(r"10\.48550/arxiv\.(.+)$", d)
        if m:
            cands.append(("arxiv:" + m.group(1), "arXiv:id"))
        tail = d.rsplit("/", 1)[-1]
        if tail and tail != d:
            cands.append((tail, "末段标识"))
        for form, label in cands:
            if not form:
                continue
            if form in low:
                return True, label
            nf = re.sub(r"[^a-z0-9]+", " ", form).strip()
            if nf and (" " + nf + " ") in text_norm:
                return True, label
        return False, ""

    @classmethod
    def _similarity(cls, a: str, b: str) -> float:
        """标题相似度：token 覆盖率（Dice / 词集合重叠）。"""
        ta = set(t for t in cls._norm(a).split() if len(t) > 1)
        tb = set(t for t in cls._norm(b).split() if len(t) > 1)
        if not ta or not tb:
            return 0.0
        return 2.0 * len(ta & tb) / (len(ta) + len(tb))

    def extract(self, path: Path) -> dict:
        """从本地 PDF 抽 title / authors / keywords / 首页正文。"""
        info: dict = {}
        text = ""
        first = ""
        try:
            out = subprocess.run(["pdfinfo", str(path)], capture_output=True, text=True).stdout
            for line in out.splitlines():
                if ":" in line:
                    k, v = line.split(":", 1)
                    k, v = k.strip(), v.strip()
                    # 跳过 pdfinfo 的折行（如 "  Author: xxx" 落在 Keywords 里）
                    if k and v and k not in info:
                        info[k] = v
        except FileNotFoundError:
            pass
        try:
            text = subprocess.run(["pdftotext", str(path), "-"],
                                  capture_output=True, text=True).stdout or ""
            first = subprocess.run(["pdftotext", "-f", "1", "-l", "2", str(path), "-"],
                                   capture_output=True, text=True).stdout or ""
        except FileNotFoundError:
            pass
        return {
            "meta_title": info.get("Title", ""),
            "meta_author": info.get("Author", ""),
            "meta_keywords": info.get("Keywords", ""),
            "meta_subject": info.get("Subject", ""),
            "pages": info.get("Pages", ""),
            "text": text,
            "first_pages": first,
            "words": len(text.split()),
        }

    def verify(self, path: Path, expect_size: int | None = None,
               keywords: list[str] | None = None, title: str = "",
               doi: str = "", threshold: float = 0.6) -> dict:
        """
        三段校验
          A 传输完整性：大小 == expected_size、%PDF 魔数、可解析
          B 内容一致性：标题相似度 / DOI 命中 / 作者命中 / 期刊命中
          C 可选关键词
        内容一致性为 warn 级别：PDF 元数据常缺失，不能一律判死。
        """
        blob = path.read_bytes()
        checks: list[tuple[str, bool, str]] = []          # 硬性
        warns: list[tuple[str, bool, str]] = []           # 软性（不拦）
        ex = self.extract(path)
        info = {k: ex[k] for k in ("meta_title", "meta_author", "meta_keywords",
                                   "meta_subject", "pages") if ex[k]}
        text_norm = self._norm(ex["text"])
        head_norm = self._norm(ex["first_pages"])

        # ---- A 传输完整性 ----
        checks.append(("非空", len(blob) > 1024, "%d bytes" % len(blob)))
        if expect_size:
            checks.append(("大小与 expected_size 一致", len(blob) == expect_size,
                           "%d vs %d" % (len(blob), expect_size)))
        checks.append(("PDF 魔数", blob[:5] == b"%PDF-", blob[:8].decode("latin1")))
        checks.append(("可解析", bool(ex["pages"]), "%s 页" % (ex["pages"] or "?")))
        checks.append(("有正文", ex["words"] > 100, "%d 词" % ex["words"]))

        # ---- B 内容一致性 ----
        detail = {}
        if title:
            # 只认首页标题区：全文匹配会被参考文献里的引用误命中
            # （例如讨论 ResNet 的论文会在 REFERENCES 里出现完整标题）
            # 实测：首页整页的泛化相似度噪声大（无关标题也能到 0.03~0.07），
            # 有区分力的只有两个信号 —— 元数据 Title 相似度、首页标题区精确命中。
            # 标题区取首页前 2000 字符（arXiv/IEEE 版式标题都在这个范围内）。
            sim_meta = self._similarity(title, ex["meta_title"])
            head_zone = self._norm(ex["first_pages"][:2000])
            exact_head = 1.0 if self._norm(title) in head_zone else 0.0
            sim = max(sim_meta, exact_head)
            detail["title_similarity"] = round(sim, 3)
            detail["matched_in"] = ("metadata" if sim_meta >= exact_head and sim_meta
                                    else ("head" if exact_head else "none"))
            detail["title_detail"] = {"meta": round(sim_meta, 3), "exact_head": exact_head}
            warns.append(("标题匹配 (≥%.2f)" % threshold, sim >= threshold,
                          "相似度 %.2f (%s)" % (sim, detail["matched_in"])))
        if doi:
            hit, form = self._doi_hit(doi, ex["text"], text_norm)
            detail["doi_found"] = hit
            detail["doi_matched_as"] = form
            # DOI 不是所有 PDF 都印（arXiv 版常只印 arXiv:id），所以只作软性佐证
            warns.append(("DOI 命中正文", hit,
                          ("以 %s 命中" % form) if hit else ("正文未印 DOI（预印本常见）" if not hit else "")))
        # Author 行可能被 pdfinfo 折进 Keywords 行（pdfinfo 的列宽所致），两处都取
        author_raw = ex["meta_author"] or ""
        if not author_raw and "Author:" in (ex["meta_keywords"] or ""):
            author_raw = ex["meta_keywords"].split("Author:", 1)[1].strip()
        if not author_raw:
            author_raw = info.get("Author", "")
        if author_raw:
            authors = [a.strip() for a in re.split(r"[,;]", author_raw) if a.strip()]
            found = [a for a in authors if self._norm(a) and
                     self._norm(a).split()[-1] in text_norm]
            detail["authors"] = authors
            warns.append(("作者命中 (≥1)", bool(found),
                          "%d/%d 命中: %s" % (len(found), len(authors),
                                             ", ".join(found[:3]) or "-")))
        else:
            warns.append(("作者可核对", False, "PDF 无 Author 元数据（常见，不阻断）"))

        for kw in keywords or []:
            hit = self._norm(kw) in text_norm
            warns.append(("关键词 %r" % kw[:30], hit, ""))

        hard_ok = all(c[1] for c in checks)

        # 硬门槛：给了标题就必须对得上，给了 DOI 就必须命中，否则视为拿错文件。
        # 作者只在"取得到元数据"时才作为软性佐证——很多 PDF 根本没有 Author 字段。
        content_ok = True
        if title and not detail.get("title_similarity", 0) >= threshold:
            content_ok = False
        # DOI 不参与硬判定：arXiv 版 PDF 通常只印 arXiv:id 而非 10.48550/ DOI。
        # 标题是唯一可靠的正文锚点。

        warn_fail = [w for w in warns if not w[1]]
        return {
            "ok": hard_ok and content_ok,
            "confidence": ("high" if content_ok and not warn_fail else
                           ("medium" if content_ok and len(warn_fail) <= 1 else "low")),
            "checks": checks,
            "content_checks": warns,
            "detail": detail,
            "info": info,
            "sha256": hashlib.sha256(blob).hexdigest(),
            "words": ex["words"],
        }

    # -------------------------------------------------------------- accept --
    def accept(self, hid: str, file_id: str, note: str = "感谢应助，文件校验无误") -> dict:
        ref = BASE + "/assist/detail?id=" + hid
        self.get_html(ref)
        res = self.post_json(BASE + "/assist/file-handle", {
            "assist_file_id": file_id, "note": note, "type": "accept"}, ref)
        self.save()
        if res.get("code") != 0:
            raise AssistError("accept_failed", _plain(res.get("msg")) or "采纳失败")
        self.log("[accept] 成功")
        return res


def _plain(msg) -> str:
    """站点 msg 可能夹 HTML，去标签留文字。"""
    return re.sub(r"<[^>]+>", "", str(msg or "")).strip()


def _unique_path(path: Path) -> Path:
    """path 已存在时依次试 name (2).ext、name (3).ext……"""
    if not path.exists():
        return path
    n = 2
    while True:
        cand = path.with_name("%s (%d)%s" % (path.stem, n, path.suffix))
        if not cand.exists():
            return cand
        n += 1


def main(argv: "list[str] | None" = None) -> int:
    ap = argparse.ArgumentParser(description="科研通文献求助全链路")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("publish", help="发布求助")
    p.add_argument("--title", required=True)
    p.add_argument("--doi", default="")
    p.add_argument("--url", default="")
    p.add_argument("--point", type=int, default=10)
    p.add_argument("--note", default="")
    p.add_argument("--remark", default="")
    p.add_argument("--type", type=int, default=1)

    w = sub.add_parser("wait", help="等待应助")
    w.add_argument("--id", required=True)
    w.add_argument("--timeout", type=int, default=3600)
    w.add_argument("--interval", type=int, default=20)

    d = sub.add_parser("download", help="下载应助文件")
    d.add_argument("--assist", default="", help="求助 id（如 O5Byl6），自动解析下载链接 id")
    d.add_argument("--dl-id", default="", help="下载页 id（如 AWDPRM），已知时可直接给")
    d.add_argument("--out", default="downloads")

    v = sub.add_parser("verify", help="校验文件")
    v.add_argument("--file", required=True)
    v.add_argument("--size", type=int, default=0)
    v.add_argument("--title", default="")
    v.add_argument("--doi", default="")
    v.add_argument("--threshold", type=float, default=0.6)
    v.add_argument("--keyword", action="append", default=[])

    a = sub.add_parser("accept", help="采纳文件")
    a.add_argument("--id", required=True)
    a.add_argument("--file-id", required=True)
    a.add_argument("--note", default="感谢应助，文件校验无误")

    r = sub.add_parser("run", help="发布→等待→下载→校验→采纳")
    r.add_argument("--title", required=True)
    r.add_argument("--doi", default="")
    r.add_argument("--point", type=int, default=10)
    r.add_argument("--note", default="")
    r.add_argument("--remark", default="")
    r.add_argument("--out", default="downloads")
    r.add_argument("--timeout", type=int, default=3600)
    r.add_argument("--threshold", type=float, default=0.6)
    r.add_argument("--keyword", action="append", default=[])

    args = ap.parse_args(argv)
    api = Assist()

    if args.cmd == "publish":
        print(json.dumps(api.publish(args.title, args.doi, args.point, args.note,
                                     args.remark, args.url, args.type),
                         ensure_ascii=False))
    elif args.cmd == "wait":
        s = api.wait(args.id, args.timeout, args.interval)
        print(json.dumps({k: v for k, v in s.items() if k != "html"}, ensure_ascii=False))
    elif args.cmd == "download":
        dl_id, aid = args.dl_id, args.assist
        if not dl_id:
            if not aid:
                raise SystemExit("需要 --assist 或 --dl-id")
            s = api.status(aid)
            dl_id = s["dl_id"]
            if not dl_id:
                raise SystemExit("求助 %s 当前状态 %s，没有可下载文件" % (aid, s["state"]))
        print(json.dumps(api.download(dl_id, Path(args.out), hid=aid), ensure_ascii=False))
    elif args.cmd == "verify":
        res = api.verify(Path(args.file), args.size or None, args.keyword,
                         title=args.title, doi=args.doi, threshold=args.threshold)
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res["ok"] else 2
    elif args.cmd == "accept":
        print(json.dumps(api.accept(args.id, args.file_id, args.note), ensure_ascii=False))
    else:  # run
        pub = api.publish(args.title, args.doi, args.point, args.note, args.remark)
        hid = pub["id"]
        s = api.wait(hid, args.timeout)
        if s["state"] == "closed":
            print(json.dumps({"id": hid, "state": "closed", "note": "已被他人处理"}, ensure_ascii=False))
            return 0
        if not s.get("dl_id"):
            print(json.dumps({"id": hid, "state": s.get("state"),
                              "note": "详情页没有下载链接 id，跳过"}, ensure_ascii=False))
            return 1
        meta = api.download(s["dl_id"], Path(args.out), hid=hid)
        ver = api.verify(Path(meta["path"]), meta.get("expected_size"), args.keyword,
                         title=args.title, doi=args.doi, threshold=args.threshold)
        for name, ok, detail in ver["checks"]:
            print(("  [OK]   " if ok else "  [FAIL] ") + name + (" " + detail if detail else ""))
        for name, ok, detail in ver["content_checks"]:
            print(("  [OK]   " if ok else "  [WARN] ") + name + (" " + detail if detail else ""))
        if not ver["ok"]:
            print(json.dumps({"id": hid, "state": "verify_failed", "meta": meta,
                              "checks": ver["checks"]}, ensure_ascii=False))
            return 2
        api.accept(hid, s["file_id"] or s["dl_id"])
        print(json.dumps({"id": hid, "state": "completed", "file": meta,
                          "sha256": ver["sha256"]}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
