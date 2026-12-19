#!/usr/bin/env python3
"""通过 ``wai-app-server`` JSON-RPC 运行一轮隔离的后台任务。

GUI 保持自己的长驻进程；后台工具另起 ``session-source=exec`` 进程，使 thread、通知、
身份、Provider 参数与生命周期都不进入前台 bridge。
"""
from __future__ import annotations

from dataclasses import dataclass, field
import base64
import glob
import json
import os
import queue
import re
import subprocess
import sys
import threading
import time
from typing import Any, Callable

SESSIONS_DIR = os.path.expanduser("~/.wai/sessions")
# 后台 turn(source=exec)的 rollout 保留期:文本在 turn 结束当场就被消费,落档只为
# 「后台会话」列表短期可查与 eval 即时拷走;超期即废料,防 ~/.wai/sessions 无界增长。
EXEC_SESSION_RETENTION_DAYS = 7


@dataclass
class TurnResult:
    """一次 app-server turn 的文本、终态和有界诊断。"""

    text: str
    thread_id: str
    turn_id: str
    status: str
    messages: list[dict[str, Any]] = field(default_factory=list)
    error: str | None = None
    stderr: str = ""
    rollout_path: str | None = None

    @property
    def succeeded(self) -> bool:
        """返回协议终态是否成功；可用文本与该状态相互独立。"""

        return self.status in {"completed", "succeeded"}

    @property
    def diagnostic(self) -> str:
        """合并结构化错误和 stderr 尾部，供日志与 eval 展示。"""

        return "\n".join(part for part in (self.error, self.stderr) if part).strip()


def text_only_overrides() -> list[str]:
    """纯文本后台回合的覆盖项:关掉执行类工具、联网、生图、子代理和 config.toml 里的全部连接器。

    后台回合的输入里混着屏幕文字、网页和聊天内容(不可信),审批又是 never、没人看着,
    所以凡是「材料给全、只出文本」的回合都不该有工具可调。view_image/send_image/apply_patch
    不归 feature 管,靠 turn/start 传空 environments 去掉(见 run_turn_result 的 text_only)。"""
    overrides = ['island_lane="text_only"', 'web_search="disabled"', "features.shell_tool=false",
                 "features.computer_tool=false", "features.code_mode=false",
                 "features.code_mode_only=false",
                 "features.multi_agent=false", "features.multi_agent_v2=false",
                 "features.image_generation=false",
                 # 下面三个不碰本机,但对后台回合同样不该有:目标会持久化并自动续跑,
                 # 申请权限与向用户提问在后台没人回应。config.toml 可能把它们打开,这里显式关。
                 "features.goals=false", "features.request_permissions_tool=false",
                 "tools.experimental_request_user_input.enabled=false",
                 # 关闭前台会话的默认注入（权限/技能/环境/记忆/AGENTS.md），让后台回合只带专用 system prompt。
                 "features.personality=false", "features.memories=false",
                 "memories.use_memories=false",
                 "include_permissions_instructions=false",
                 "include_apps_instructions=false",
                 "include_collaboration_mode_instructions=false",
                 "include_environment_context=false",
                 "skills.include_instructions=false",
                 "project_doc_max_bytes=0"]
    path = os.path.expanduser("~/.wai/config.toml")
    try:
        import tomllib
        with open(path, "rb") as f:
            servers = tomllib.load(f).get("mcp_servers") or {}
    except ImportError:
        # App 拉起的子进程用系统自带的 python3(3.9),没有 tomllib:按 [mcp_servers.<名>] 表头认名字
        try:
            text = open(path, encoding="utf-8").read()
        except OSError:
            text = ""
        names = re.findall(r'^\s*\[mcp_servers\.(?:"([^"]+)"|([A-Za-z0-9_-]+))', text, re.M)
        servers = dict.fromkeys(a or b for a, b in names)
    except (OSError, ValueError):
        servers = {}
    overrides += [f"mcp_servers.{name}.enabled=false" for name in servers]
    return overrides


def gateway_base() -> str:
    """后台摘要用的 Provider 端点:岛下发的 WAI_SKYSIGHT_BASE_URL 优先,否则取 config.toml 的默认 base。
    两者都没有返回空串,由调用方判离线;端点只来自设置。"""
    base = os.environ.get("WAI_SKYSIGHT_BASE_URL", "").strip()
    if base:
        return base.rstrip("/")
    try:
        text = open(os.path.expanduser("~/.wai/config.toml"), encoding="utf-8").read()
        m = re.search(r'^base_url\s*=\s*"([^"]+)"', text, re.M)
        if m:
            return m.group(1).rstrip("/")
    except Exception:
        pass
    return ""


def find_app_server(start_dir: str | None = None) -> str | None:
    """优先解析 App 传入的 helper，再回退开发态构建产物。"""

    env = os.environ.get("WAI_APP_SERVER", "").strip()
    if _is_executable(env):
        return env

    base = os.path.abspath(start_dir or os.path.dirname(__file__))
    candidates = [
        os.path.join(base, "../../../wai/target/debug/wai-app-server"),
        os.path.join(base, "../../../wai/target/release/wai-app-server"),
        os.path.join(base, "../../../build/WAI.app/Contents/Helpers/wai-app-server"),
    ]
    for candidate in candidates:
        path = os.path.abspath(candidate)
        if _is_executable(path):
            return path
    return None


def locate_rollout(thread_id: str, base_dir: str | None = None) -> str | None:
    """按 thread id 定位内核写下的 rollout 文件（~/.wai/sessions/YYYY/MM/DD/…）。"""

    if not thread_id:
        return None
    pattern = os.path.join(base_dir or SESSIONS_DIR, "**", f"*{thread_id}*.jsonl")
    hits = glob.glob(pattern, recursive=True)
    return hits[0] if hits else None


def prune_exec_sessions(
    base_dir: str | None = None,
    retention_days: int = EXEC_SESSION_RETENTION_DAYS,
) -> int:
    """删除超过保留期的后台(source=exec) rollout,返回删除数。

    安全边界:先看 mtime 再读首行 session_meta,只有明确 source=exec 的超期文件才删;
    前台岛会话(vscode)与任何无法识别的文件一律不碰。单文件失败跳过,不中断清理。
    """

    base = base_dir or SESSIONS_DIR
    cutoff = time.time() - retention_days * 86400
    removed = 0
    for path in glob.glob(os.path.join(base, "**", "*.jsonl"), recursive=True):
        try:
            if os.path.getmtime(path) >= cutoff:
                continue
            with open(path, encoding="utf-8", errors="replace") as handle:
                meta = json.loads(handle.readline())
            if not isinstance(meta, dict):
                continue
            payload = meta.get("payload") if isinstance(meta.get("payload"), dict) else meta
            source = payload.get("source")
            if source is None and isinstance(payload.get("meta"), dict):
                source = payload["meta"].get("source")
            if source != "exec":
                continue
            os.unlink(path)
            removed += 1
        except (OSError, ValueError):
            continue
    return removed


def run_turn(
    prompt: str,
    app_server_bin: str | None = None,
    *,
    images: list[str] | None = None,
    cwd: str | None = None,
    model: str | None = None,
    model_provider: str | None = None,
    sandbox: str = "read-only",
    approval_policy: str = "never",
    config_overrides: list[str] | None = None,
    timeout: int = 300,
    rollout_dir: str | None = None,
    text_only: bool = False,
    inline_images: bool = False,
    image_detail: str | None = None,
    system_prompt: str | None = None,
    cache_key: str | None = None,
    diagnostic_sink: Callable[[str], None] | None = None,
) -> str | None:
    """运行后台 turn；即使终态失败，也保留已完成的 agentMessage 文本。
    images = 随 prompt 附带的本地图片路径(turn/start 的 localImage 输入项,P1-A)。"""

    result = run_turn_result(
        prompt,
        app_server_bin,
        images=images,
        cwd=cwd,
        model=model,
        model_provider=model_provider,
        sandbox=sandbox,
        approval_policy=approval_policy,
        config_overrides=config_overrides,
        timeout=timeout,
        rollout_dir=rollout_dir,
        text_only=text_only,
        inline_images=inline_images,
        image_detail=image_detail,
        system_prompt=system_prompt,
        cache_key=cache_key,
    )
    if result and result.diagnostic and not result.succeeded:
        if diagnostic_sink:
            diagnostic_sink(result.diagnostic)
        else:
            print(f"[wai-app-server] {result.diagnostic}", file=sys.stderr)
    if result and result.text:
        return result.text
    return None


def run_turn_result(
    prompt: str,
    app_server_bin: str | None = None,
    *,
    images: list[str] | None = None,
    cwd: str | None = None,
    model: str | None = None,
    model_provider: str | None = None,
    sandbox: str = "read-only",
    approval_policy: str = "never",
    config_overrides: list[str] | None = None,
    timeout: int = 300,
    rollout_dir: str | None = None,
    hold: Callable[[], None] | None = None,
    on_side_event: Callable[[dict[str, Any]], None] | None = None,
    text_only: bool = False,
    inline_images: bool = False,
    image_detail: str | None = None,
    system_prompt: str | None = None,
    cache_key: str | None = None,
) -> TurnResult | None:
    """运行隔离 app-server，并把预期的进程/协议错误收敛为 TurnResult。

    hold 非空时，turn 结束后先调用它再关进程：给内核里随 turn 起的后台任务(如记忆抽取)
    留出跑完的时间，hold 自己负责判断何时返回。

    on_side_event 非空时，别的线程(内核随本轮起的后台任务)的通知都交给它，不计入本轮的
    正文与终态;hold 期间另起一个线程接着读，读到的同样交给它，也不进 TurnResult.messages。

    rollout_dir 非空时，turn 结束后把本轮落档从 ~/.wai/sessions 搬进该目录：
    后台排气与 evolve 的语料扫描(只看 ~/.wai/sessions)物理隔离，source 过滤降为兜底。

    text_only=True 即纯文本回合:先叠上 text_only_overrides(),turn/start 再传空 environments,
    view_image/send_image/apply_patch 这类要碰本机的工具也一个都不注册。模型无工具可调。
    localImage 输入项由内核直接读盘,不依赖环境,照常可用。

    inline_images=True 时图片改以 data URL 的 image 输入项上行:模型看不到本地路径(localImage
    会在图前加一行带路径的标签),内核也不再按 1568 长边、50KB 重压。只给尺寸受控的图用
    (如帧传感器的关键帧与宫格);来路不明的大图仍走 localImage,让内核缩。
    image_detail 原样作为每张图的 detail("high" / "original" 等),None 时用内核默认。
    """

    binary = app_server_bin or find_app_server()
    if not _is_executable(binary):
        return None

    args = [binary, "--session-source", "exec"]
    overrides = list(config_overrides or [])
    if text_only:
        overrides = text_only_overrides() + [
            entry for entry in overrides if entry.partition("=")[0].strip() != "island_lane"
        ]
    for override in overrides:
        args += ["-c", override]

    env = dict(os.environ)
    env["no_proxy"] = "127.0.0.1,localhost"
    env["NO_PROXY"] = "127.0.0.1,localhost"
    env["WAI_APP_SERVER_DISABLE_MANAGED_CONFIG"] = "1"
    if cache_key:
        env["WAI_PROMPT_CACHE_KEY"] = cache_key
    else:
        env.pop("WAI_PROMPT_CACHE_KEY", None)

    process: subprocess.Popen[str] | None = None
    session: _JsonRpcSession | None = None
    deadline = time.monotonic() + timeout
    completed_texts: list[str] = []
    delta_texts: list[str] = []
    turn_status = ""
    turn_id = ""
    thread_id = ""
    error_message: str | None = None

    def handle_message(message: dict[str, Any]) -> None:
        """Collect assistant text and terminal status from server notifications."""

        nonlocal turn_status, error_message
        method = message.get("method")
        params = message.get("params") or {}
        if on_side_event and _is_side_event(message, thread_id):
            _deliver_side_event(on_side_event, message)
            if session:
                session.respond_to_server_request(message)
            return
        if method == "item/agentMessage/delta":
            delta = params.get("delta")
            if isinstance(delta, str):
                delta_texts.append(delta)
        elif method == "item/completed":
            item = params.get("item") or {}
            if item.get("type") == "agentMessage" and isinstance(item.get("text"), str):
                completed_texts.append(item["text"])
        elif method == "turn/completed":
            turn = params.get("turn") or {}
            turn_status = str(turn.get("status") or "completed")
            error = turn.get("error") or {}
            if isinstance(error, dict) and error.get("message"):
                error_message = str(error["message"])
        elif method == "turn/failed":
            turn_status = "failed"
            turn = params.get("turn") or {}
            error = turn.get("error") or {}
            if isinstance(error, dict) and error.get("message"):
                error_message = str(error["message"])
        elif method == "error" and not params.get("willRetry", False):
            error = params.get("error") or {}
            if isinstance(error, dict) and error.get("message"):
                error_message = str(error["message"])
        if session:
            session.respond_to_server_request(message)

    try:
        process = subprocess.Popen(
            args,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            # GUI spawn 无 LANG,不能依赖 locale 默认编码;errors=replace 保证一行坏字节
            # 只会变成非 JSON 行被跳过,而不是 UnicodeDecodeError 杀死读线程。
            encoding="utf-8",
            errors="replace",
            bufsize=1,
            env=env,
        )
        session = _JsonRpcSession(process)
        session.request(
            "initialize",
            {
                "clientInfo": {"name": "waisland_background_tools", "version": "1.0"},
                "capabilities": {"experimentalApi": True},
            },
            deadline,
            handle_message,
        )
        session.notify("initialized", {})

        # 不传 ephemeral = 与旧 wai-exec 一致始终持久化 rollout:「后台会话」列表可查,
        # eval 也依赖事后按 thread_id 拷 rollout 记分。
        thread_params: dict[str, Any] = {
            "cwd": os.path.abspath(os.path.expanduser(cwd or "~")),
            "approvalPolicy": approval_policy,
            "sandbox": sandbox,
        }
        if model:
            thread_params["model"] = model
        if model_provider:
            thread_params["modelProvider"] = model_provider
        if system_prompt:
            thread_params["baseInstructions"] = system_prompt
        thread_response = session.request(
            "thread/start", thread_params, deadline, handle_message
        )
        thread_id = str((thread_response.get("thread") or {}).get("id") or "")
        if not thread_id:
            raise RuntimeError("thread/start 未返回 thread id")

        # 图片输入项:缺失的文件跳过,不让一张已被即弃的帧毁掉整轮摘要。
        input_items: list[dict[str, Any]] = [{"type": "text", "text": prompt}]
        for image in images or []:
            item = _image_item(image, inline=inline_images, detail=image_detail)
            if item:
                input_items.append(item)
        turn_params: dict[str, Any] = {"threadId": thread_id, "input": input_items}
        if text_only:
            turn_params["environments"] = []
        turn_response = session.request(
            "turn/start",
            turn_params,
            deadline,
            handle_message,
        )
        turn_id = str((turn_response.get("turn") or {}).get("id") or "")
        if not turn_id:
            raise RuntimeError("turn/start 未返回 turn id")

        while not turn_status:
            handle_message(session.next_message(deadline))

    except (OSError, RuntimeError, TimeoutError, ValueError, subprocess.SubprocessError) as error:
        error_message = str(error)
        if not turn_status:
            turn_status = "error"
    finally:
        # turn 发出去了就守候:内核的后台任务随 turn 起,不论这一轮本身成败。
        pump: threading.Thread | None = None
        if hold and turn_id and on_side_event and session:
            pump = threading.Thread(target=_pump_side_events, args=(session, thread_id, on_side_event),
                                    daemon=True)
            pump.start()
        if hold and turn_id:
            try:
                hold()
            except Exception as error:  # noqa: BLE001 守候失败只影响等待,不影响收尾
                error_message = "\n".join(part for part in (error_message, f"hold: {error}") if part)
        if session:
            close_error = session.close()
            if close_error:
                error_message = "\n".join(part for part in (error_message, close_error) if part)
        if pump:
            pump.join(timeout=2)

    # 内核在 turn/completed 前已 flush 完 rollout,进程回收后搬移安全;
    # 搬移失败留在原地(evolve 的 source 过滤 + 保留期清理仍兜底)。
    rollout_path: str | None = None
    try:
        rollout_path = locate_rollout(thread_id)
        if rollout_path and rollout_dir:
            os.makedirs(rollout_dir, exist_ok=True)
            target = os.path.join(rollout_dir, os.path.basename(rollout_path))
            os.replace(rollout_path, target)
            rollout_path = target
    except OSError:
        pass

    # 顺手清理超期后台落档;绝不影响本轮结果。
    try:
        prune_exec_sessions()
        if rollout_dir:
            prune_exec_sessions(rollout_dir)
    except Exception:
        pass

    # 后台工具只认完整 item.completed；失败终态不应丢掉它，但不能把半截 delta 当成完成回答。
    text = "\n".join(part for part in completed_texts if part).strip()
    if not text and turn_status in {"completed", "succeeded"}:
        text = "".join(delta_texts).strip()
    stderr = session.diagnostic_text() if session else ""
    return TurnResult(
        text=text,
        thread_id=thread_id,
        turn_id=turn_id,
        status=turn_status or "error",
        messages=session.messages if session else [],
        error=error_message,
        stderr=stderr,
        rollout_path=rollout_path,
    )


def _is_side_event(message: dict[str, Any], thread_id: str) -> bool:
    """识别来自其他线程的通知。"""

    if not thread_id or "method" not in message:
        return False
    params = message.get("params") or {}
    other = params.get("threadId")
    if isinstance(other, str) and other and other != thread_id:
        return True
    if message.get("method") == "thread/started":
        started = (params.get("thread") or {}).get("id")
        return isinstance(started, str) and bool(started) and started != thread_id
    return False


def _deliver_side_event(callback: Callable[[dict[str, Any]], None], message: dict[str, Any]) -> None:
    """回调出错只丢这一条,不影响本轮与守候。"""

    try:
        callback(message)
    except Exception:  # noqa: BLE001
        pass


def _pump_side_events(session: "_JsonRpcSession", thread_id: str,
                      callback: Callable[[dict[str, Any]], None]) -> None:
    """守候期间接着读:后台任务的通知交给回调,服务端请求照常拒掉;进程关掉就退出。"""

    while True:
        try:
            message = session.next_message(time.monotonic() + 24 * 3600, keep=False)
        except (RuntimeError, TimeoutError, ValueError, OSError):
            return
        if _is_side_event(message, thread_id):
            _deliver_side_event(callback, message)
        try:
            session.respond_to_server_request(message)
        except (OSError, ValueError):
            return


class _JsonRpcSession:
    """单个 app-server 子进程上的逐行 JSON-RPC 传输。"""

    def __init__(self, process: subprocess.Popen[str]) -> None:
        self.process = process
        self.messages: list[dict[str, Any]] = []
        self._next_id = 1
        self._stdout_queue: queue.Queue[str | None] = queue.Queue()
        self._stderr_tail: list[str] = []
        self._non_json_tail: list[str] = []
        threading.Thread(target=self._read_stdout, daemon=True).start()
        threading.Thread(target=self._drain_stderr, daemon=True).start()

    def request(
        self,
        method: str,
        params: dict[str, Any],
        deadline: float,
        handler: Any,
    ) -> dict[str, Any]:
        """发送请求；等待对应响应期间继续处理通知和服务端请求。"""

        request_id = self._next_id
        self._next_id += 1
        self._write({"id": request_id, "method": method, "params": params})
        while True:
            message = self.next_message(deadline)
            if message.get("id") == request_id and "method" not in message:
                if "error" in message:
                    raise RuntimeError(str(message["error"]))
                result = message.get("result")
                return result if isinstance(result, dict) else {}
            handler(message)

    def notify(self, method: str, params: dict[str, Any]) -> None:
        """发送无需响应的客户端通知。"""

        self._write({"method": method, "params": params})

    def next_message(self, deadline: float, keep: bool = True) -> dict[str, Any]:
        """在绝对截止时间前读取下一条合法协议消息;keep=False 不记进 messages(长时间守候时用)。"""

        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("app-server turn timed out")
            try:
                line = self._stdout_queue.get(timeout=remaining)
            except queue.Empty as error:
                raise TimeoutError("app-server turn timed out") from error
            if line is None:
                detail = "".join(self._stderr_tail[-20:]).strip()
                raise RuntimeError(detail or "app-server stdout closed")
            try:
                message = json.loads(line)
            except json.JSONDecodeError:
                self._remember_non_json(line)
                continue
            if not isinstance(message, dict):
                self._remember_non_json(line)
                continue
            if keep:
                self.messages.append(message)
            return message

    def respond_to_server_request(self, message: dict[str, Any]) -> None:
        """取消后台无法交互处理的服务端请求，避免 Turn 永久挂起。"""

        if "id" not in message or "method" not in message:
            return
        method = str(message["method"])
        if method == "mcpServer/elicitation/request":
            self._write({
                "id": message["id"],
                "result": {"action": "cancel", "content": None, "_meta": None},
            })
        else:
            self._write({
                "id": message["id"],
                "error": {
                    "code": -32000,
                    "message": f"{method} is not supported in background mode",
                },
            })

    def close(self) -> str | None:
        """尽力回收子进程且绝不向上抛异常；失败原因作为诊断字符串返回。"""

        errors: list[str] = []
        try:
            if self.process.stdin:
                self.process.stdin.close()
            if self.process.poll() is None:
                try:
                    self.process.wait(timeout=0.5)
                except subprocess.TimeoutExpired:
                    self.process.terminate()
                    try:
                        self.process.wait(timeout=1)
                    except subprocess.TimeoutExpired:
                        self.process.kill()
                        self.process.wait(timeout=1)
        except (OSError, subprocess.SubprocessError) as error:
            errors.append(str(error))
        for handle in (self.process.stdout, self.process.stderr):
            if handle:
                try:
                    handle.close()
                except OSError as error:
                    errors.append(str(error))
        return "\n".join(errors).strip() or None

    def diagnostic_text(self) -> str:
        """返回非 JSON stdout 与 stderr 的有界尾部，避免后台失败静默。"""

        parts = self._non_json_tail[-10:] + self._stderr_tail[-20:]
        return "".join(parts).strip()

    def _write(self, message: dict[str, Any]) -> None:
        """向 stdin 写一帧紧凑 JSON-RPC。"""

        if not self.process.stdin:
            raise RuntimeError("app-server stdin is unavailable")
        self.process.stdin.write(json.dumps(message, separators=(",", ":")) + "\n")
        self.process.stdin.flush()

    def _read_stdout(self) -> None:
        """持续把 stdout 行搬入支持超时读取的队列。"""

        try:
            if self.process.stdout:
                for line in self.process.stdout:
                    self._stdout_queue.put(line)
        except Exception:
            # 读线程死亡也必须留下哨兵,否则消费端会空等满整个 deadline 而不是快速失败。
            pass
        finally:
            self._stdout_queue.put(None)

    def _drain_stderr(self) -> None:
        """持续排空 stderr 防止反压，并只保留有界尾部。"""

        if not self.process.stderr:
            return
        for line in self.process.stderr:
            self._stderr_tail.append(line)
            if len(self._stderr_tail) > 40:
                del self._stderr_tail[:20]

    def _remember_non_json(self, line: str) -> None:
        """保留少量非协议 stdout 供诊断，同时继续解析后续合法 JSON。"""

        self._non_json_tail.append(line)
        if len(self._non_json_tail) > 20:
            del self._non_json_tail[:10]


def _image_item(image: str, *, inline: bool, detail: str | None) -> dict[str, Any] | None:
    """本地图片 → turn/start 输入项:inline 时读成 data URL 的 image 项,否则交内核读的 localImage。"""
    path = os.path.abspath(os.path.expanduser(image))
    if not os.path.isfile(path):
        return None
    if inline:
        mime = {".png": "image/png", ".webp": "image/webp"}.get(
            os.path.splitext(path)[1].lower(), "image/jpeg")
        try:
            with open(path, "rb") as f:
                data = base64.b64encode(f.read()).decode("ascii")
        except OSError:
            return None
        item: dict[str, Any] = {"type": "image", "url": f"data:{mime};base64,{data}"}
    else:
        item = {"type": "localImage", "path": path}
    if detail:
        item["detail"] = detail
    return item


def _is_executable(path: str | None) -> bool:
    """判断路径是否为可执行普通文件。"""

    return bool(path and os.path.isfile(path) and os.access(path, os.X_OK))
