"""turns.py — 把 rollout JSONL 按真实 task 边界解析成独立任务轮次。

每个 TurnTrace 只包含该次 task_started → task_complete 之间的用户指令与工具调用。
环境注入不算用户指令；未完成轮次保留在解析结果中，但不会进入固结。
"""
from __future__ import annotations

import glob
import json
import os
from dataclasses import dataclass, field

import score
import sensor

REPLY_CHARS = 300
PLAN_STEPS = 12
PLAN_STEP_CHARS = 120


@dataclass
class TurnTrace:
    """一次用户任务的完整本地轨迹。"""

    turn_id: str
    session_id: str
    session_path: str
    originator: str
    start: float | None
    end: float | None = None
    prompt: str = ""
    calls: list[score.Call] = field(default_factory=list)
    completed: bool = False
    index: int = 0                 # rollout 内的轮次序号(含无用户指令的内核任务轮)
    reply: str = ""                # 本轮最后一段助手正文(截断)
    plan: list[dict] = field(default_factory=list)   # 本轮最后一次 update_plan 的步骤

    @property
    def wall(self) -> float | None:
        """返回该轮次从开始到完成的墙钟时长。"""
        if self.start is not None and self.end is not None and self.end >= self.start:
            return self.end - self.start
        return None


@dataclass
class RolloutTrace:
    """一个 rollout 文件的会话元信息与任务轮次集合。"""

    path: str
    session_id: str = ""
    originator: str = ""
    memory_mode: str | None = None
    turns: list[TurnTrace] = field(default_factory=list)

    @property
    def is_real(self) -> bool:
        """返回该 rollout 是否来自 Waisland 用户会话。"""
        return self.originator == "wai-island"

    @property
    def memory_enabled(self) -> bool:
        """返回该 rollout 是否允许作为记忆与学习素材。"""
        return self.memory_mode != "disabled"


disabled_memory_threads = sensor.disabled_memory_threads
is_path_disabled = sensor.is_path_disabled
is_thread_memory_disabled = sensor.is_thread_memory_disabled


def rollout_paths(session_root: str) -> list[str]:
    """返回 session 根下全部 rollout 文件(排序稳定)；capture 与 rebuild 共用同一发现规则。"""
    return sorted(glob.glob(os.path.join(session_root, "**", "rollout-*.jsonl"), recursive=True))


def rollout_version(path: str) -> str | None:
    """返回可识别 rollout 追加变化的文件版本。"""
    try:
        stat = os.stat(path)
        return f"{stat.st_size}:{stat.st_mtime_ns}"
    except OSError:
        return None


def plan_of(call: score.Call) -> list[dict]:
    """调用(或 exec 单元里的嵌套调用)中最后一次 update_plan 的步骤;没有则为空。"""
    plan: list[dict] = []
    for candidate in [call, *call.nested]:
        if candidate.name != "update_plan":
            continue
        steps = candidate.args.get("plan")
        if not isinstance(steps, list):
            continue
        plan = [
            {"step": str(item.get("step", ""))[:PLAN_STEP_CHARS], "status": str(item.get("status", ""))}
            for item in steps[:PLAN_STEPS]
            if isinstance(item, dict) and item.get("step")
        ]
    return plan


def load_rollout(path: str) -> RolloutTrace | None:
    """解析一个 rollout 文件，按 task_started/task_complete 生成 TurnTrace。"""
    trace = RolloutTrace(path=path)
    pending_calls: dict[str, score.Call] = {}
    current: TurnTrace | None = None
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            lines = handle.readlines()
    except OSError:
        return None

    for line in lines:
        try:
            event = json.loads(line)
        except Exception:
            continue
        kind = event.get("type")
        payload = event.get("payload", {})
        if not isinstance(payload, dict):
            continue
        timestamp = score.parse_ts(event.get("timestamp"))

        if kind == "session_meta":
            trace.session_id = payload.get("id", "") or trace.session_id
            trace.originator = payload.get("originator", "") or trace.originator
            if payload.get("memory_mode") is not None:
                trace.memory_mode = str(payload.get("memory_mode"))
            continue

        if kind == "event_msg" and payload.get("type") == "task_started":
            turn_id = payload.get("turn_id", "")
            if not turn_id:
                continue
            current = TurnTrace(
                turn_id=turn_id,
                session_id=trace.session_id,
                session_path=path,
                originator=trace.originator,
                start=timestamp,
                index=len(trace.turns),
            )
            trace.turns.append(current)
            pending_calls = {}
            continue

        if current is None:
            continue

        if kind == "response_item":
            item_type = payload.get("type")
            user_text = score.user_text_from_item(payload)
            if user_text and not current.prompt:
                current.prompt = user_text
            elif item_type == "message" and payload.get("role") == "assistant":
                text = score.assistant_text_from_item(payload)
                if text:
                    current.reply = text[:REPLY_CHARS]
            elif item_type in ("function_call", "custom_tool_call"):
                build = score.call_from_item if item_type == "function_call" else score.call_from_custom_item
                call = build(payload, timestamp, pending_calls)
                current.calls.append(call)
                current.plan = plan_of(call) or current.plan
            elif item_type in ("function_call_output", "custom_tool_call_output"):
                score.settle_call_output(payload, timestamp, pending_calls)

        if kind == "event_msg" and payload.get("type") == "task_complete":
            if payload.get("turn_id") == current.turn_id:
                current.end = timestamp
                current.completed = True
                current = None
                pending_calls = {}

    return trace
