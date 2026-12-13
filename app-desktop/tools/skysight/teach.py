#!/usr/bin/env python3
"""teach.py — 「教我做」演示录制 → Computer Playbook 的实际链路(Python 侧)。

Swift(WAI.app)只做**原生壳**:在进程内录制(events.jsonl + meta.json,辅助功能 TCC 认
这个签名进程)、弹胶囊、把蒸馏 turn 注入当前会话。真正的「逻辑」在这里,两个子命令:

  prompt <recording_dir>
      读 events.jsonl → 整理成逐步**演示轨迹**(computer-use 词汇 + 无 AX 应用的视觉锚) → 拼出蒸馏
      提示词打到 stdout。岛拿它注入**本次会话**,让在线 agent 看懂演示、写成一份**逐步择优**操作手册
      (每步挑最稳:专用工具/URL 优先,computer-use 仅纯 UI 兜底)。

  save   (从 stdin 读 JSON {slug,title,description,body,source})
      把 agent 写好的 Computer Playbook 落成草稿——复用 skill_store.write_draft,写到
      ~/.wai/evolve/skills/<slug>/(SKILL.md + meta.json,status=draft,内核直接加载)。把 slug 打到 stdout。

设计:**演示轨迹**按 computer-use 词汇(get_app_state / find_elements(role|label|identifier)/
click|type_text|press_key)组织、绝不写死坐标或 element_index(每次会话都变);但蒸馏出的**技能**逐步
择优——能用专用工具/URL 就用,computer-use 只在纯 UI 交互/需看屏验证时兜底(见 cmd_prompt)。
"""
from __future__ import annotations

import argparse
import http.client
import json
import os
import sys

# OmniParser sidecar 读超时(秒):首帧 OCR 可达数秒;连不上会即时被拒、不会真等满。
# 与内核 omniparser.rs 的 WAI_OMNIPARSER_TIMEOUT_MS 默认(20s)对齐。
_OMNI_TIMEOUT_S = 20

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # 同目录 skill_store:标准 SKILL.md 写盘 + slugify + 信任阶梯
import skill_store  # noqa: E402

# AX role → 中文称呼,让轨迹更好读;未列出的回退到原 role。
CN_ROLE = {
    "AXButton": "按钮", "AXMenuButton": "按钮", "AXMenuItem": "菜单项", "AXMenuBarItem": "菜单项",
    "AXCheckBox": "勾选框", "AXRadioButton": "单选项", "AXPopUpButton": "下拉框",
    "AXTextField": "输入框", "AXTextArea": "输入框", "AXSearchField": "输入框",
    "AXLink": "链接", "AXCell": "列表项", "AXRow": "列表项", "AXTab": "标签页", "AXImage": "图像",
}

# 滚动方向(录制时按滚轮 delta 主轴符号推出,仅作**提示**,蒸馏据目标语义化)。
CN_DIR = {"up": "上", "down": "下", "left": "左", "right": "右"}


def _at_app(o: dict) -> str:
    """ "  —— app · 窗口「…」" 上下文后缀。"""
    parts = []
    if o.get("app"):
        parts.append(o["app"])
    if o.get("window"):
        parts.append(f"窗口「{o['window']}」")
    return f"  —— {' · '.join(parts)}" if parts else ""


def _target_desc(o: dict) -> str:
    """点击目标 = computer-use find_elements 的锚:role + label + identifier + subrole + app/窗口。"""
    s = CN_ROLE.get(o.get("role", ""), o.get("role", "")) or "元素"
    if o.get("label"):
        s += f"「{o['label']}」"
    anchors = []
    if o.get("identifier"):
        anchors.append(f"id={o['identifier']}")
    if o.get("subrole"):
        anchors.append(f"subrole={o['subrole']}")
    if anchors:
        s += "(" + ", ".join(anchors) + ")"
    return s + _at_app(o)


def _drag_dest(o: dict) -> str:
    """拖拽落点简述:up 处 AX 元素(to_role/to_label);缺 AX 时退回落点坐标(仅示意,不写进技能)。"""
    role = o.get("to_role", "")
    s = CN_ROLE.get(role, role) or "落点"
    if o.get("to_label"):
        s += f"「{o['to_label']}」"
    if s in ("落点", "元素") and o.get("x2") is not None:
        return f"落点(~{o['x2']},{o['y2']})"
    return s


def _has_ax_anchor(o: dict) -> bool:
    """有非空 label 或 identifier 才算「有 AX 锚」(find_elements 可据此重定位)。与 Swift `isWeakAX` 对齐。"""
    return bool((o.get("label") or "").strip() or (o.get("identifier") or "").strip())


def _describe_target(o: dict) -> str:
    """点击/拖拽/滚动目标描述:有 AX 锚 → role/label/id;无锚(非 AX 应用)→ 指向所附标注关键帧,
    让多模态模型**据图**判断点/拖/滚的是什么(视觉理解 >> OCR 标签,故不再在此做 OmniParser 反解)。"""
    if _has_ax_anchor(o):
        return _target_desc(o)
    if o.get("frame"):
        return "（该 app 无 AX 树；见所附标注关键帧——红圈/箭头处即我的操作点，据画面判断这是什么）" + _at_app(o)
    # 无锚也无关键帧(抓图失败):如实标注,让蒸馏据坐标/上下文判断,别假装有锚
    return _target_desc(o) + "（⚠️ 无 AX 锚、无关键帧，据坐标/上下文判断）"


def _omni_endpoint() -> tuple[str, int]:
    """OmniParser sidecar 地址,默认 127.0.0.1:8791;env `WAI_OMNIPARSER_URL` 覆盖(与内核 omniparser.rs 一致)。"""
    host, _, port = os.environ.get("WAI_OMNIPARSER_URL", "127.0.0.1:8791").partition(":")
    return host or "127.0.0.1", int(port) if port.isdigit() else 8791


def _omni_boxes(img_path: str) -> list:
    """POST 图给 OmniParser,返回 boxes 列表(防御式解析)。关闭/连不上/超时/畸形 → []。
    全 best-effort:sidecar 没起几乎零成本(localhost connect 立即被拒);绝不因视觉挂掉蒸馏。"""
    if os.environ.get("WAI_OMNIPARSER", "").lower() in ("0", "false", "no"):
        return []
    try:
        with open(img_path, "rb") as f:
            png = f.read()
    except OSError:
        return []
    host, port = _omni_endpoint()
    try:
        conn = http.client.HTTPConnection(host, port, timeout=_OMNI_TIMEOUT_S)
        conn.request("POST", "/parse", body=png, headers={"Content-Type": "image/png"})
        data = conn.getresponse().read()
        conn.close()
    except Exception:   # noqa: BLE001 —— 连不上/超时/协议错一律回退
        return []
    try:
        payload = json.loads(data)
    except (ValueError, TypeError):
        return []
    boxes = payload.get("boxes") if isinstance(payload, dict) else None
    return boxes if isinstance(boxes, list) else []


# 候选文字与点击点的最大归一化距离:超出即视为「与这次操作无关」而丢弃。OmniParser 在复杂 Electron UI
# 上 OCR 覆盖常不全(实测网易云仅识别到下半部 6 个文字框),不设距离闸就会把远处无关文字当"近邻"塞进来。
_HINT_MAX_DIST = 0.35


def _nearby_labels(rec_dir: str, o: dict, k: int = 8) -> list[str]:
    """对这步「操作前」帧跑 OmniParser,取**点击点附近(≤_HINT_MAX_DIST)**、最近的 k 个有文字标签——**候选集**
    (不替代看图,也不像旧 P2c 赌单个),给模型精确 OCR 文本锚 + 回放期同一 OmniParser 标签对齐。附近没有 OCR
    到文字(覆盖不全/纯图标区)则返回 [](宁可空,也不塞远处无关噪声)。需 `o.win=[x,y,w,h]`;缺 win/frame/
    sidecar 不可用 → []。"""
    frame = o.get("frame")
    win = o.get("win")
    if not frame or not (isinstance(win, list) and len(win) == 4):
        return []
    wx, wy, ww, wh = win
    if not (ww and wh):
        return []
    cx = (o.get("x", wx) - wx) / ww    # 点击点归一化到窗口(与 OmniParser 的 [0,1] 同系)
    cy = (o.get("y", wy) - wy) / wh
    scored = []
    for b in _omni_boxes(os.path.join(rec_dir, frame)):
        if not isinstance(b, dict):
            continue
        bb = b.get("bbox")
        lbl = (b.get("label") or "").strip() if isinstance(b.get("label"), str) else ""
        if not isinstance(bb, (list, tuple)) or len(bb) != 4 or not lbl:
            continue
        try:
            x1, y1, x2, y2 = float(bb[0]), float(bb[1]), float(bb[2]), float(bb[3])
        except (TypeError, ValueError):
            continue
        d = (((x1 + x2) / 2 - cx) ** 2 + ((y1 + y2) / 2 - cy) ** 2) ** 0.5
        if d <= _HINT_MAX_DIST:      # 只留点击点附近的,远的丢(否则是无关噪声)
            scored.append((d, lbl))
    scored.sort(key=lambda t: t[0])
    seen: set[str] = set()
    out: list[str] = []
    for _, lbl in scored:      # 去重保序,取最近 k 个
        if lbl not in seen:
            seen.add(lbl)
            out.append(lbl)
        if len(out) >= k:
            break
    return out


def _omni_hint_enabled() -> bool:
    """#4 候选标签辅助总开关(env `WAI_TEACH_OMNI_HINT`,岛「Computer Use ▸ 教我做」控制)。默认关——
    可选/锦上添花,开着每张非 AX 帧多跑一次 OmniParser(略慢)。"""
    return os.environ.get("WAI_TEACH_OMNI_HINT", "0").lower() in ("1", "true", "yes", "on")


def _omni_hint_k() -> int:
    """候选数量阈值(env `WAI_TEACH_OMNI_HINT_K`);非法/缺 → 8。"""
    try:
        return max(1, int(os.environ.get("WAI_TEACH_OMNI_HINT_K", "8")))
    except ValueError:
        return 8


def build_steps(events_path: str) -> list[dict]:
    """events.jsonl → 逐步列表 `[{"text": "N. …", "frame": "frames/…"|None}, …]`。
    连续普通输入合并成一条 type_text(无帧);无 AX 锚的动作带 `frame`(标注关键帧,供多模态模型看图)。"""
    try:
        raw = open(events_path, encoding="utf-8").read()
    except OSError:
        return []

    rec_dir = os.path.dirname(events_path)   # 关键帧相对路径 + OmniParser 近邻据此解析
    _hint_on = _omni_hint_enabled()          # #4 候选标签开关(设置控制),求一次
    steps: list[dict] = []
    n = 0
    typing = ""

    def flush() -> None:
        nonlocal typing, n
        if typing:
            n += 1
            steps.append({"text": f"{n}. [type_text] 输入「{typing}」", "frame": None})
            typing = ""

    for line in raw.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            o = json.loads(line)
        except ValueError:
            continue
        kind = o.get("kind", "")
        frame = o.get("frame")             # 无 AX 锚动作的「操作前」标注帧(相对录制目录);AX 富动作为 None
        after = o.get("frame_after")       # 「操作后」结果帧(下个事件时抓);可空
        # 无 AX 锚的鼠标动作 + 用户在设置里开了 #4:跑一次 OmniParser 取点击点近邻的候选文字标签(副手,不替代看图)。
        labels = (_nearby_labels(rec_dir, o, k=_omni_hint_k())
                  if _hint_on and frame and kind in ("click", "right_click", "drag", "scroll") else [])
        if kind == "click":
            flush(); n += 1
            steps.append({"text": f"{n}. [click] 点击 " + _describe_target(o),
                          "frame": frame, "after": after, "labels": labels})
        elif kind == "right_click":
            flush(); n += 1
            steps.append({"text": f"{n}. [click mouse_button=right] 右键 " + _describe_target(o),
                          "frame": frame, "after": after, "labels": labels})
        elif kind == "drag":
            flush(); n += 1
            steps.append({"text": f"{n}. [drag] 拖拽 从 " + _describe_target(o) + " 到 " + _drag_dest(o),
                          "frame": frame, "after": after, "labels": labels})
        elif kind == "scroll":
            flush(); n += 1
            dir_cn = CN_DIR.get(o.get("direction", ""), o.get("direction", ""))
            steps.append({"text": f"{n}. [scroll direction={o.get('direction', '')}] 向{dir_cn}滚动 "
                          + _describe_target(o), "frame": frame, "after": after, "labels": labels})
        elif kind == "key":
            mods = o.get("mods", "")
            if mods:
                flush(); n += 1
                combo = mods + (f"+{o['text']}" if o.get("text") else "")
                steps.append({"text": f"{n}. [press_key] 快捷键 {combo}" + _at_app(o), "frame": None})
            else:
                t = o.get("text", "")
                if t and t != "•":   # • = 安全输入框已打码,跳过(从不记密码)
                    typing += t
    flush()
    return steps


def cmd_prompt(args: argparse.Namespace) -> None:
    """录制目录 → **结构化 segments**(JSON, stdout),供岛(TeachTurnBuilder)组成多模态输入注入本次会话。
    输出 `{"segments": [{"text": …}|{"image": "frames/…"}, …]}`:导语 + 交错的「步骤文字 / 标注关键帧」。"""
    d = args.dir.rstrip("/")
    meta = {}
    try:
        meta = json.load(open(os.path.join(d, "meta.json"), encoding="utf-8"))
    except Exception:
        pass
    goal = (meta.get("goal") or "").strip()
    no_goal = goal in ("", "未命名演示")
    rec_id = meta.get("id") or os.path.basename(d)
    steps = build_steps(os.path.join(d, "events.jsonl"))
    has_frames = any(s.get("frame") for s in steps)
    has_labels = any(s.get("labels") for s in steps)   # #4 开着且真识别到候选,才在说明里提「🔎」

    goal_line = (
        "我没有预先告诉你这次要做什么——请你**自己**从演示里总结出这份 Computer Playbook 的**名字**"
        "（简短中文动词短语）和**一句话描述**。"
        if no_goal
        else f"我这次想教你做的是：「{goal}」。"
    )
    frame_note = (
        "有几步在**非 AX 应用**里（读不到控件语义），我给这些步骤附了**标注关键帧**，紧跟对应步骤文字：\n"
        "- 「操作前」图：**红圈=我的点击点、箭头=拖拽/滚动方向**，据它判断我点/拖/滚的是什么控件；\n"
        "- 「操作后」图（标『↳ 操作后』）：这步做完界面变成什么样，据它理解这步**做成了什么**、并写出**完成验证**。\n"
        + ("部分步骤图后还有一行「🔎 …」= OmniParser 从画面识别的**点击点附近文字候选**（本地视觉、非权威，"
           "**以图为准**）——用于给你精确的 OCR 文本锚、且与回放期同一个 OmniParser 的标签对齐，写语义锚时可优先"
           "选其中与目标吻合的词。\n" if has_labels else "")
        + "请**据图**（可见的文字、图标、相对位置、前后变化）把这些步写成语义锚（回放时用 computer-use 视觉"
        "定位画面里可见的文字/图标，绝不写死坐标或索引）。\n\n"
        if has_frames else ""
    )
    preamble = f"""我刚用「教我做」亲手演示了一遍。下面是逐步**演示轨迹**：每步带动作（[click] / [type_text] / [press_key] / [scroll] / [drag]）和定位信息——AX 应用给出控件 role/label/id；非 AX 应用附一张**标注关键帧**。滚动方向只是提示，请据我的目标判断真实意图。

{goal_line}

{frame_note}这份 Computer Playbook 将来是给**你**回放用的，请据这份轨迹写成一份可执行的操作手册：
1. 看懂我的**意图**与**关键步骤**，忽略误点/重复这类噪声；
2. **逐步择优**——每一步挑**最稳**的做法，而不是无脑点点点：
   - 能用你已有的**专用工具**完成的就用它（提醒 `add_reminder`/`update_reminder`/`complete_reminders`/`delete_reminders`、日历 `add_event`/`update_event`/`delete_event`、记忆 `remember` 等原生 API），写明工具名 + 参数；
   - 能用 **`open <url>`**（如 `music.apple.com/cn/search?term=…` 搜歌、`x-apple.systempreferences:<pane>` 直达设置面板）一步到位的，就用它；
   - 只有**纯 UI 交互 / 需看屏验证**的步骤才落 **computer-use**：`get_app_state` 拿带索引 AX 树 → `find_elements` 按 **role/label/identifier** 定位 → `click`/`type_text`/`set_value`/`press_key`（快捷键 xdotool 写法，cmd→super）/`scroll`；**绝不写死坐标或 element_index**（每次会话都变），一律语义锚重定位；非 AX 应用据关键帧里可见的文字/图标做语义锚。
3. 每步标注**用的哪种**（专用工具 / URL / computer-use）；写明**前置条件**（哪个 app、从哪起步）与**完成验证**（该出现什么算成功——AX 树里的值 / 可见文字 / 工具返回）；
4. 调用 `save_skill` 存成草稿：`body` 用上面这套择优步骤；slug 英文小写连字符；title/description 用中文；source 传「{rec_id}」。

—— 演示轨迹 ——"""

    segments: list[dict] = [{"text": preamble}]
    if not steps:
        segments.append({"text": "(无操作记录)"})
    for s in steps:
        segments.append({"text": s["text"]})
        if s.get("frame"):
            segments.append({"image": s["frame"]})            # 「操作前」标注帧(相对录制目录→Swift 转 localImage)
        if s.get("labels"):                                    # OmniParser 近邻候选文字(副手,给精确锚/回放对齐)
            segments.append({"text": "　🔎 画面点击点附近可见文字（OmniParser 识别，供精确锚定/回放对齐参考，"
                             "以图为准）：" + " · ".join(s["labels"])})
        if s.get("after"):
            segments.append({"text": "↳ 操作后（这步做完的界面）："})
            segments.append({"image": s["after"]})            # 「操作后」结果帧(可能不存在→Swift fileExists 跳过)
    sys.stdout.write(json.dumps({"segments": segments}, ensure_ascii=False))


def cmd_save(args: argparse.Namespace) -> None:
    """stdin JSON {slug,title,description,body,source} → 写 Computer Playbook 草稿。"""
    try:
        data = json.load(sys.stdin)
    except Exception as e:  # noqa: BLE001
        sys.stderr.write(f"save: 读不到合法 JSON: {e}\n")
        sys.exit(2)
    title = (data.get("title") or "").strip()
    desc = (data.get("description") or "").strip()
    body = data.get("body") or ""
    if not title or not body.strip():
        sys.stderr.write("save: title / body 不能为空\n")
        sys.exit(2)
    slug = skill_store.slugify(data.get("slug") or title, fallback="teach-skill")
    skill = {"slug": slug, "title": title, "goal": desc, "status": "draft", "confidence": "medium"}
    skill_store.write_draft(
        skill,
        source=(data.get("source") or "teach"),
        ts=skill_store.now_iso(),
        event_count=0,
        app=None,
        body=body,
        origin=skill_store.ORIGIN_PLAYBOOK,
    )
    sys.stdout.write(slug)


def cmd_revise(args: argparse.Namespace) -> None:
    """stdin JSON {slug,body,improvement} → 原地修订 WAI 自己产的技能(保采纳态,不降级,旧版进 .history)。
    岛内 skill_revise 工具调用:用过技能、任务完成后在同一会话里直接修订。第三方技能会被拒。"""
    try:
        data = json.load(sys.stdin)
    except Exception as e:  # noqa: BLE001
        sys.stderr.write(f"revise: 读不到合法 JSON: {e}\n")
        sys.exit(2)
    slug = (data.get("slug") or "").strip()
    body = data.get("body") or ""
    if not slug or not body.strip():
        sys.stderr.write("revise: slug / body 不能为空\n")
        sys.exit(2)
    res = skill_store.revise_in_place(slug, body, improvement=data.get("improvement", ""),
                                      ts=skill_store.now_iso())
    if not res.get("ok"):
        sys.stderr.write(f"revise: {res.get('reason', '失败')}\n")
        sys.exit(3)
    sys.stdout.write(json.dumps(
        {"slug": slug, "status": res["status"], "version": res["version"], "adopted": res["adopted"]},
        ensure_ascii=False))


def main() -> None:
    ap = argparse.ArgumentParser(description="教我做：演示录制 → Computer Playbook")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("prompt", help="录制目录 → 蒸馏提示词(stdout)")
    p.add_argument("dir", help="~/.wai/recordings/<id> 录制目录")
    p.set_defaults(func=cmd_prompt)

    s = sub.add_parser("save", help="stdin JSON → 写 Computer Playbook 草稿,slug 打到 stdout")
    s.set_defaults(func=cmd_save)

    r = sub.add_parser("revise", help="stdin JSON → 原地修订已有技能(保采纳态)")
    r.set_defaults(func=cmd_revise)

    args = ap.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
