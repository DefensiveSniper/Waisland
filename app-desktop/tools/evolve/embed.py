"""embed.py — 个人向量库(设计 §9)的 embedding 客户端,OpenAI 兼容 /v1/embeddings。

前置条件(用户侧):本地起一个 embedding 服务,推荐 Qwen3-Embedding-4B-Q8_0.gguf:
    llama-server -m Qwen3-Embedding-4B-Q8_0.gguf --embedding --pooling last \
                 -c 8192 --port 8318
(LM Studio 加载同一 gguf 并开启本地服务亦可,默认 http://127.0.0.1:1234/v1。)

端点来源(优先级,base_url / api_key / model 各自独立按此优先级解析):
  1. 环境变量 WAI_EMBED_URL / WAI_EMBED_API_KEY / WAI_EMBED_MODEL
  2. ~/.wai/evolve/config.json 的 {"embed_url", "embed_api_key", "embed_model"}
  3. 默认 http://127.0.0.1:8318/v1 / 无 Key / 模型 "embedding"

本地 llama-server 无需 Key、模型名被忽略(serve 已加载的 gguf);远程 OpenAI 兼容端点
则需 Key(Authorization: Bearer)+ 真实 embedding 模型 id。可用时 pipeline 状态行显示
embedding=online;不可用 → 自动回退关键词检索,不报错。
"""
from __future__ import annotations

import json
import os
import urllib.request

EVOLVE = os.path.expanduser(os.environ.get("WAI_EVOLVE_ROOT", "~/.wai/evolve"))
DEFAULT = "http://127.0.0.1:8318/v1"
# 远程端点单条就要 3 秒上下、每多一条约多 0.8 秒(实测 emrank Qwen3-Embedding-0.6B:
# 32 条 29 秒,上千条一次发直接 400)。探活给足余量;批量按 BATCH 切开逐批发。
PROBE_TIMEOUT = 15
REQUEST_TIMEOUT = 120
BATCH = 32


def _cfg() -> dict:
    try:
        return json.load(open(os.path.join(EVOLVE, "config.json"), encoding="utf-8"))
    except Exception:
        return {}


def _enabled() -> bool:
    """总开关:config.json 的 embed_enabled 显式为 false 时判离线(不管是否有外部端点在跑)。
    缺省(老 config 无此键)视为开,保持向后兼容。"""
    v = _cfg().get("embed_enabled")
    return True if v is None else bool(v)


def base_url() -> str:
    env = os.environ.get("WAI_EMBED_URL", "").strip().rstrip("/")
    if env:
        return env
    u = str(_cfg().get("embed_url", "")).strip().rstrip("/")
    return u or DEFAULT


def _api_key() -> str:
    return (os.environ.get("WAI_EMBED_API_KEY", "").strip()
            or str(_cfg().get("embed_api_key", "")).strip())


def _model(override: str | None = None) -> str:
    if override:
        return override
    return (os.environ.get("WAI_EMBED_MODEL", "").strip()
            or str(_cfg().get("embed_model", "")).strip()
            or "embedding")


def _headers() -> dict:
    """构造远程兼容请求头，避免 Python 默认 User-Agent 被上游 WAF 误拦截。"""
    h = {
        "Content-Type": "application/json",
        "Accept": "application/json",
        "User-Agent": "Waisland/1.0",
    }
    key = _api_key()
    if key:
        h["Authorization"] = f"Bearer {key}"   # 远程 OpenAI 兼容端点;本地无 Key 则不带
    return h


def available() -> bool:
    if not _enabled():
        return False
    try:
        req = urllib.request.Request(
            f"{base_url()}/embeddings", method="POST",
            headers=_headers(),
            data=json.dumps({"input": "ping", "model": _model()}).encode())
        with urllib.request.urlopen(req, timeout=PROBE_TIMEOUT) as r:
            return r.status == 200
    except Exception:
        return False


def signature() -> str:
    """当前 embedding 后端的指纹:实测维度 + 端点 + 模型 id。换 backend 时它会变,
    pipeline 据此触发整表重 embed。
      - 维度抓「换了维度不同的模型」(如本地 Qwen 2560 → OpenAI 1536):异维度向量本就
        无法比较(cosine 直接判 -1 漏检)。
      - 端点 + 模型抓「同维度换模型」(如 OpenAI 3-small ↔ ada-002 都是 1536):维度相同
        但向量空间不同,只靠维度发现不了。
    探活成功后才调用(此时 embed 必通);拿不到维度则退化为「端点+模型」。"""
    dim = 0
    v = embed(["\x01"])
    if v and v[0]:
        dim = len(v[0])
    return f"{dim}|{base_url()}|{_model()}"


def embed(texts: list[str], model: str | None = None) -> list[list[float]] | None:
    """批量 embedding,按 BATCH 条一批逐批请求;任一批失败整体返回 None(调用方回退关键词)。
    model 不传则按优先级解析(远程取 config 的 embed_model,本地默认 "embedding")。
    要逐批落盘、断了能续的调用方(整表重建)自己按 BATCH 切片调用本函数。"""
    if not texts:
        return []
    if not _enabled():
        return None
    out: list[list[float]] = []
    for i in range(0, len(texts), BATCH):
        part = _embed_once(texts[i:i + BATCH], model)
        if part is None:
            return None
        out.extend(part)
    return out


def _embed_once(texts: list[str], model: str | None) -> list[list[float]] | None:
    try:
        req = urllib.request.Request(
            f"{base_url()}/embeddings", method="POST",
            headers=_headers(),
            data=json.dumps({"input": texts, "model": _model(model)}).encode())
        with urllib.request.urlopen(req, timeout=REQUEST_TIMEOUT) as r:
            body = json.load(r)
        rows = sorted(body.get("data", []), key=lambda d: d.get("index", 0))
        out = [d.get("embedding") for d in rows]
        return out if len(out) == len(texts) and all(out) else None
    except Exception:
        return None
