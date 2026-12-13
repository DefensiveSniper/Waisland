#!/usr/bin/env python3
"""sources.py — 活动记忆的**多源事件读取层**（rollup.py 的输入面，从其拆出控行数）。

三条源流，各标 `_src` 供下游（渲染/摘要/taint/prune）分流；分桶与 watermark 只看
时间戳，天然兼容多源。路径根随 rollup 同款 env（WAI_SKYSIGHT_ROOT 等，测试先设
env 再 import）。
"""
from __future__ import annotations

import json
import os
import sys
from datetime import datetime

sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "runtime"))
from learned_paths import learned_dir  # noqa: E402

SKY = learned_dir("skysight", "WAI_SKYSIGHT_ROOT")
EVENTS = os.path.join(SKY, "events.jsonl")

# WAI 自己的 computer 动作流(由 wai 内核 event_stream.rs 写,每会话一目录)。
# 把它合流进活动记忆,让模型也"知道自己刚替用户做了什么",而不只是用户看了什么。
COMPUTER_EVENTS_DIR = os.path.expanduser(
    os.environ.get("WAI_COMPUTER_EVENTS_ROOT", "~/.wai/computer-events"))

# computer 动作 type → 摘要里的动词。**只有列在这里的(会改变状态的)动作才进活动记忆**;
# state.read(get_app_state)/element.refetched 是高频内部噪声,故意排除。
COMPUTER_VERBS = {
    "mouse.click": "clicked",
    "mouse.scroll": "scrolled",
    "mouse.drag": "dragged",
    "keyboard.text_input": "typed",
    "keyboard.shortcut": "pressed",
    "ax.set_value": "set",
    "ax.select_text": "selected text in",
    "ax.action": "actioned",
}

# 关键帧目录(FrameSensor dHash 择帧),随窗口摘要成功即弃。
FRAMES_DIR = os.path.join(SKY, "frames")
# P0-A 转写段(AudioTranscriber 写,{ts,app,dur,speech});独立文件不与 events 并发写坏行。
SPEECH_EVENTS = os.path.join(SKY, "speech.jsonl")


def include_computer_events() -> bool:
    """是否把 WAI 自身动作合流进活动记忆(默认开;WAI_SKYSIGHT_INCLUDE_COMPUTER=0 关)。"""
    return os.environ.get("WAI_SKYSIGHT_INCLUDE_COMPUTER", "1") not in ("0", "false")


def include_speech_events() -> bool:
    """是否合流转写段(默认开;WAI_SKYSIGHT_INCLUDE_SPEECH=0 关)。"""
    return os.environ.get("WAI_SKYSIGHT_INCLUDE_SPEECH", "1") not in ("0", "false")


def parse_ts(s: str) -> float:
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except Exception:
        return 0.0


def _read_jsonl(path: str, src: str) -> list[dict]:
    """通用行读取:合法 JSON 且带可解析 ts 的行,打 `_t`/`_src` 标。"""
    out = []
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                t = parse_ts(o.get("ts", ""))
                if t > 0:
                    o["_t"] = t
                    o["_src"] = src
                    out.append(o)
    except FileNotFoundError:
        return []
    return out


def read_skysight_events() -> list[dict]:
    """用户活动事件(ActivityObserver 写的 {ts, app, title, …}),标 _src=user。
    已删的全模态档留下的 `upstream` 档位标记行在此滤掉:无 app 无标题,下游渲染不成行。"""
    return [e for e in _read_jsonl(EVENTS, "user") if not e.get("upstream")]


def read_computer_events() -> list[dict]:
    """WAI 自己的 computer 动作流(跨 session 多目录的 events.jsonl),标 _src=wai。
    只纳入 COMPUTER_VERBS 列出的会改变状态的动作;state.read/refetched 噪声排除。"""
    import glob
    out = []
    for path in glob.glob(os.path.join(COMPUTER_EVENTS_DIR, "*", "events.jsonl")):
        try:
            with open(path, encoding="utf-8") as f:
                for line in f:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        o = json.loads(line)
                    except Exception:
                        continue
                    typ = o.get("type", "")
                    if typ not in COMPUTER_VERBS:
                        continue
                    t = parse_ts(o.get("ts", ""))
                    if t <= 0:
                        continue
                    out.append({
                        "_t": t, "_src": "wai", "type": typ,
                        "app": o.get("app"), "role": o.get("role"),
                        "label": o.get("label"), "detail": o.get("detail"),
                        "ok": o.get("ok", True),
                    })
        except OSError:
            continue
    return out


def read_speech_events() -> list[dict]:
    """转写段(speech.jsonl),标 _src=speech。段在传感器侧已过 A4 去噪门控(短段/语气词/
    相似去重);内容是「设备端 ASR 对本机播放声音的转写」= 非受信观察,渲染期 _clean 单行化。"""
    return _read_jsonl(SPEECH_EVENTS, "speech")


def read_events() -> list[dict]:
    """合并用户活动 + WAI 自身动作 + 转写段,按 unix ts 升序。"""
    out = read_skysight_events()
    if include_computer_events():
        out += read_computer_events()
    if include_speech_events():
        out += read_speech_events()
    out.sort(key=lambda e: e["_t"])
    return out
