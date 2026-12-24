#!/usr/bin/env python3
# run-codex-appserver.py — AGENT-BUS v2 Codex 可见线程执行器
# 核心改进：
#   1. 安全收敛 writableRoots：只允许写任务 cwd + queue/inbox + state/progress（progress 自报的最小例外；收回 .agent-bus/bin、state 其它目录、.dsh、.claude 写权限）
#   2. 严禁目录不存在时静默回落 Path.cwd()，直接拒单报错
#   3. 注入 AGENT_BUS_AGENT / AGENT_BUS_MSG_ID / AGENT_BUS_ROOT 实现全链路自动防断链
#   4. 缓存 wait_response 期间到达的非匹配通知，避免事件丢失
#   5. 过滤海量流式 delta 日志（体积降 95%+），自动提取 touchedFiles / commandsCount / tokenUsage / model
#   6. 线程标题跳过【池】首行，取真实任务标题，不再全部同名撞脸
#   7. Windows 下使用 taskkill /T /F 强杀进程树，杜绝超时孤儿孙进程
from __future__ import annotations

import argparse
import json
import os
import queue
import re
import shutil
import subprocess
import sys
import threading
import time
from datetime import datetime
from pathlib import Path
from typing import Any

BUS_ROOT = Path.home() / ".agent-bus"
BUS_INBOX = BUS_ROOT / "queue" / "inbox"
CODEX_ROOT = BUS_ROOT / "codex"
INBOX = CODEX_ROOT / "inbox"
PROCESSING = CODEX_ROOT / "processing"
DONE = CODEX_ROOT / "done"
OUTBOX = CODEX_ROOT / "outbox"
LOGS = CODEX_ROOT / "logs"
THREADS = CODEX_ROOT / "threads"
UTF8 = "utf-8"
CREATE_NO_WINDOW = 0x08000000 if os.name == "nt" else 0
SAFE_TASK_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$")

NOISY_DELTA_METHODS = {
    "item/reasoning/summaryTextDelta",
    "item/reasoning/textDelta",
    "item/agentMessage/delta",
    "item/commandExecution/outputDelta",
    "item/fileChange/outputDelta",
}

# 到点前“强制交卷”（软截止）：长任务连续撞上硬超时只会被整单切断，
# 过程事件几百条、assistant 正文一条没有 —— 宁可让它在最后 10% 时间里把结论写出来。
HAND_IN_TEXT = (
    "【总线指令·立即收尾交卷】本轮时限即将到点，总线将在约 {left} 秒后强制切断执行。\n"
    "从现在起不要再开新的探索或取数，只做三件事：\n"
    "1) 立刻把已经完成的内容写进目标交付文件（现在写，不要留到最后）；\n"
    "2) 用一段话给出本轮结论：已完成什么、产物路径、未完成什么、下一步要不要继续；\n"
    "3) 结束本轮，不要再调用任何长耗时命令。\n"
    "提醒：没有落盘的内容，超时后会全部丢失。"
)

# v2.6.0：中途阶段交卷（首版交付）。到点后用 turn/steer 插到正在跑的轮次里，
# 先逼出一版“已确认成果 + 未决清单”，然后继续做；最终仍以最后一条答复为准。
CHECKPOINT_TEXT = (
    "【总线·阶段交卷】已到本轮阶段交卷点（约第 {elapsed} 分钟）。请先暂停扩展，做一次阶段交付后再继续：\n"
    "1) 把已经确认的成果先写进目标交付文件（标明当前版本/覆盖范围，未完成部分写清未决项）；\n"
    "2) 运行 agentmsg.ps1 progress -Id {msg_id} -Status stage -Comment \"阶段交付：<已落盘文件/当前结论；未决：…>\"；\n"
    "3) 之后继续完成剩余工作；最终仍以你本轮最后一条答复为准（stage 不是最终完成）。"
)


class EventGapTimeout(TimeoutError):
    """一段等待窗口内没有新事件（不是整轮超时，别拿它的秒数当总耗时）。"""


def now_iso() -> str:
    return datetime.now().astimezone().isoformat()


def clean_win_path(raw: str | None) -> str | None:
    if not raw:
        return None
    s = str(raw)
    if s.startswith("\\\\?\\"):
        s = s[4:]
    return s


def resolve_write_scope(write_scope: str, cwd_path: Path) -> list[str]:
    roots: list[str] = []
    invalid: list[str] = []
    for raw in re.split(r"[;,|；]+", write_scope):
        part = raw.strip().strip('"').strip("'")
        if not part:
            continue
        cand = Path(part) if Path(part).is_absolute() else (cwd_path / part)
        try:
            resolved = cand.resolve()
        except Exception as exc:
            invalid.append(f"{part!r}: 无法规范化（{exc}）")
            continue
        try:
            resolved.relative_to(cwd_path)
        except ValueError:
            invalid.append(f"{part!r}: 越出任务 cwd（{cwd_path}）")
            continue
        text = str(resolved)
        if text not in roots:
            roots.append(text)
    if not roots:
        raise ValueError("写域非空但没有解析出任何合法子目录")
    if invalid:
        raise ValueError("写域包含非法项：" + "；".join(invalid))
    return roots


def ensure_dirs() -> None:
    for p in (INBOX, PROCESSING, DONE, OUTBOX, LOGS, THREADS, BUS_INBOX):
        p.mkdir(parents=True, exist_ok=True)


def write_json_atomic(path: Path, obj: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{int(time.time() * 1000) % 10000}.tmp")
    tmp.write_text(json.dumps(obj, ensure_ascii=False, indent=2), encoding=UTF8)
    os.replace(tmp, path)


def append_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a", encoding=UTF8, newline="") as fh:
        fh.write(text)


class CodexAppServer:
    def __init__(self, exe: str, cwd: str, protocol_log: Path, extra_env: dict[str, str]):
        env = os.environ.copy()
        env["CODEX_INTERNAL_ORIGINATOR_OVERRIDE"] = "codex_vscode"
        env.update(extra_env)
        self.protocol_log = protocol_log
        self.err_lines: list[str] = []
        self.logger: Any = None          # 由 main 注入，用于把 runner 侧事件写进 msg 日志
        self.buffered: list[dict[str, Any]] = []
        self.q: queue.Queue[dict[str, Any] | None] = queue.Queue()
        self.next_id = 0
        self.proc = subprocess.Popen(
            [exe, "app-server", "--listen", "stdio://"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding=UTF8,
            errors="replace",
            bufsize=1,
            cwd=cwd,
            env=env,
            creationflags=CREATE_NO_WINDOW,
        )
        threading.Thread(target=self._read_stdout, daemon=True).start()
        threading.Thread(target=self._read_stderr, daemon=True).start()

    def _read_stdout(self) -> None:
        assert self.proc.stdout is not None
        for line in self.proc.stdout:
            line = line.rstrip("\r\n")
            if not line:
                continue
            try:
                obj = json.loads(line)
            except Exception:
                append_text(self.protocol_log, json.dumps({"raw": line}, ensure_ascii=False) + "\n")
                continue
            method = obj.get("method")
            if method not in NOISY_DELTA_METHODS:
                append_text(self.protocol_log, json.dumps(obj, ensure_ascii=False) + "\n")
            self.q.put(obj)
        self.q.put(None)

    def _read_stderr(self) -> None:
        assert self.proc.stderr is not None
        for line in self.proc.stderr:
            line = line.rstrip("\r\n")
            if line:
                self.err_lines.append(line)
                if len(self.err_lines) > 200:
                    del self.err_lines[:100]

    def send(self, method: str, params: dict[str, Any], *, request: bool = True) -> int | None:
        msg: dict[str, Any] = {"method": method, "params": params}
        if request:
            self.next_id += 1
            msg["id"] = self.next_id
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps(msg, ensure_ascii=False) + "\n")
        self.proc.stdin.flush()
        return msg.get("id")

    def _take_event(self, timeout: float) -> dict[str, Any]:
        try:
            item = self.q.get(timeout=max(0.05, timeout))
        except queue.Empty as exc:
            raise EventGapTimeout(f"等待 Codex app-server 事件超时（本片等待 {timeout:.1f}s，不是总耗时）") from exc
        if item is None:
            raise RuntimeError("Codex app-server 已退出")
        return item

    def wait_response(self, req_id: int, timeout: float) -> dict[str, Any]:
        deadline = time.time() + timeout
        while time.time() < deadline:
            try:
                obj = self._take_event(deadline - time.time())
            except EventGapTimeout:
                break
            if obj.get("id") == req_id and "method" not in obj:
                if obj.get("error"):
                    raise RuntimeError(f"app-server {req_id}: {obj['error']}")
                return obj
            # 缓存期间收到的通知，供后续 wait_turn 消费
            if "method" in obj:
                self.buffered.append(obj)
        raise TimeoutError(f"等待 app-server 响应超时（id={req_id}，预算 {timeout:.0f}s 内没收到应答）")

    def request(self, method: str, params: dict[str, Any], timeout: float = 30.0) -> dict[str, Any]:
        req_id = self.send(method, params)
        assert req_id is not None
        return self.wait_response(req_id, timeout)

    def wait_turn(
        self,
        turn_id: str,
        timeout_seconds: int,
        *,
        thread_id: str = "",
        grace_seconds: int = 0,
        hand_in_text: str = "",
        checkpoint_seconds: int = 0,
        checkpoint_text: str = "",
        heartbeat_cb: Any = None,
        heartbeat_interval: float = 2.0,
    ) -> tuple[dict[str, Any] | None, list[str], dict[str, Any], bool]:
        """等 turn 结束。

        返回 (完成事件或 None, 已见 assistant 正文, 审计块, 是否硬超时)。
        硬超时不再抛异常丢掉半成品：正文与 touchedFiles 一起带回，由调用方落盘成 partial。
        到点前 grace_seconds 秒投一条收尾指令（turn/steer），让它先交卷。
        v2.6.0：阶段交卷点（checkpoint_seconds）到了也投 turn/steer；heartbeat_cb 定期上报活动摘要供总线 running 快照。
        """
        texts: list[str] = []
        touched_files: list[str] = []
        touched_seen: set[str] = set()
        seen_item_ids: set[str] = set()
        commands_count = 0
        usage: dict[str, Any] | None = None
        model_name: str | None = None
        last_activity_at = now_iso()
        last_summary = "执行器已接单，等待 Codex 首个事件…"
        events_count = 0

        def record_file(p: Any) -> None:
            if not p or not isinstance(p, str):
                return
            cleaned = clean_win_path(p) or p
            key = cleaned.lower()
            if key not in touched_seen:
                touched_seen.add(key)
                touched_files.append(cleaned)

        def summarize_item(item: dict[str, Any], completed: bool = False) -> None:
            nonlocal last_summary
            itype = str(item.get("type") or "")
            text = ""
            if itype == "commandExecution":
                cmd = str(item.get("command") or item.get("commandLine") or "").replace("\n", " ").strip()
                if len(cmd) > 84:
                    cmd = cmd[:84] + "…"
                text = ("命令完成：" if completed else "执行命令：") + (cmd or "(未提供命令文本)")
            elif itype in ("fileChange", "fileEdit", "patch", "applyPatch"):
                names: list[str] = []
                for ch in item.get("changes") or []:
                    if isinstance(ch, dict):
                        p = ch.get("path") or ch.get("filePath") or ch.get("newPath")
                        if p:
                            names.append(str(p).replace("\\", "/").rsplit("/", 1)[-1])
                if not names and (item.get("path") or item.get("filePath")):
                    names.append(str(item.get("path") or item.get("filePath")).replace("\\", "/").rsplit("/", 1)[-1])
                text = ("已编辑：" if completed else "编辑文件：") + (", ".join(names[:3]) or "(文件变更)")
            elif itype == "agentMessage":
                if completed:
                    text = f"已生成答复文本（{len(str(item.get('text') or ''))} 字）"
                else:
                    text = "正在撰写答复…"
            elif itype == "userMessage":
                text = "读取任务要求…"
            elif itype == "mcpToolCall":
                text = f"调用工具：{str(item.get('server') or '').strip()}/{str(item.get('tool') or item.get('name') or '').strip()}"
                text = text.rstrip("/")
            elif itype == "webSearch":
                q = str(item.get("query") or "").replace("\n", " ").strip()
                text = "联网搜索：" + (q[:70] + "…" if len(q) > 70 else q)
            elif itype in ("reasoning", "plan"):
                text = "规划/思考中…" if not completed else ("规划已完成" if itype == "plan" else "思考完成")
            else:
                text = ("工具完成：" if completed else "调用工具：") + str(item.get("name") or itype or "工具")
            if len(text) > 120:
                text = text[:120] + "…"
            last_summary = text

        def inspect_item(item: dict[str, Any]) -> None:
            nonlocal commands_count
            iid = item.get("id")
            if iid is not None:
                iid_str = str(iid)
                if iid_str in seen_item_ids:
                    return
                seen_item_ids.add(iid_str)
            itype = str(item.get("type") or "")
            if itype == "agentMessage" and item.get("text"):
                texts.append(str(item["text"]))
            elif itype == "commandExecution":
                commands_count += 1
            elif itype in ("fileChange", "fileEdit", "patch", "applyPatch"):
                for ch in item.get("changes") or []:
                    if isinstance(ch, dict):
                        record_file(ch.get("path") or ch.get("filePath") or ch.get("newPath"))
                record_file(item.get("path") or item.get("filePath"))

        def process_event(obj: dict[str, Any]) -> tuple[bool, dict[str, Any] | None]:
            nonlocal usage, model_name, last_activity_at, last_summary, events_count
            method = obj.get("method")
            params = obj.get("params") or {}
            if method:
                events_count += 1
                last_activity_at = now_iso()
            if method == "thread/started":
                th = params.get("thread") or {}
                if th.get("model"):
                    model_name = str(th["model"])
            elif method == "thread/tokenUsage/updated":
                tu = params.get("tokenUsage") or params
                if isinstance(tu, dict):
                    usage = tu
            elif method == "item/started":
                item = params.get("item") or {}
                if isinstance(item, dict) and item:
                    summarize_item(item, completed=False)
            elif method == "item/completed":
                item = params.get("item") or {}
                if isinstance(item, dict):
                    inspect_item(item)
                    if str(item.get("type") or "") in ("commandExecution", "fileChange", "fileEdit", "patch", "applyPatch", "agentMessage", "mcpToolCall", "webSearch"):
                        summarize_item(item, completed=True)
            elif method == "item/agentMessage/delta":
                last_summary = "正在撰写答复…"
            elif method == "turn/completed":
                turn = params.get("turn") or {}
                if str(turn.get("id")) != str(turn_id):
                    return False, None
                for item in turn.get("items") or []:
                    if isinstance(item, dict):
                        inspect_item(item)
                return True, obj
            elif method == "turn/failed":
                turn = params.get("turn") or {}
                if not turn.get("id") or str(turn.get("id")) == str(turn_id):
                    return True, obj
            return False, None

        started = time.time()
        deadline = started + timeout_seconds
        soft_at: float | None = None
        if hand_in_text and grace_seconds and 0 < grace_seconds < timeout_seconds:
            soft_at = deadline - grace_seconds
        checkpoint_at: float | None = None
        if checkpoint_text and checkpoint_seconds and 0 < checkpoint_seconds < timeout_seconds:
            checkpoint_at = started + checkpoint_seconds
            if soft_at is not None and checkpoint_at >= soft_at:
                checkpoint_at = None
        hand_in_sent = False
        hand_in_error: str | None = None
        hand_in_elapsed: float | None = None
        checkpoint_sent = False
        checkpoint_error: str | None = None
        checkpoint_elapsed: float | None = None
        last_heartbeat = 0.0

        def audit_snapshot() -> dict[str, Any]:
            return {
                "touchedFiles": touched_files,
                "commandsCount": commands_count,
                "usage": usage,
                "model": model_name,
                "handInSent": hand_in_sent,
                "handInError": hand_in_error,
                "handInAtSeconds": hand_in_elapsed,
                "timeoutSeconds": timeout_seconds,
                "graceSeconds": grace_seconds,
                "checkpointSeconds": checkpoint_seconds,
                "checkpointSent": checkpoint_sent,
                "checkpointError": checkpoint_error,
                "checkpointAtSeconds": checkpoint_elapsed,
                "lastActivityAt": last_activity_at,
                "lastSummary": last_summary,
                "eventsCount": events_count,
                "assistantMessages": len(texts),
            }

        def note(msg: str) -> None:
            cb = self.logger
            if cb is not None:
                try:
                    cb(msg)
                except Exception:
                    pass

        def heartbeat(force: bool = False) -> None:
            nonlocal last_heartbeat
            if heartbeat_cb is None:
                return
            current = time.time()
            if not force and (current - last_heartbeat) < heartbeat_interval:
                return
            last_heartbeat = current
            try:
                heartbeat_cb(audit_snapshot())
            except Exception:
                pass

        def drain_buffered() -> tuple[bool, dict[str, Any] | None]:
            pending_local = list(self.buffered)
            self.buffered.clear()
            for ev in pending_local:
                is_done, final_local = process_event(ev)
                if is_done and final_local is not None:
                    return True, final_local
            return False, None

        # 先消费 wait_response 期间缓存的事件
        done0, final0 = drain_buffered()
        if done0 and final0 is not None:
            return final0, texts, audit_snapshot(), False
        heartbeat(force=True)

        while True:
            now = time.time()
            if checkpoint_at is not None and (not checkpoint_sent) and now >= checkpoint_at:
                checkpoint_sent = True
                checkpoint_elapsed = round(now - started, 1)
                try:
                    elapsed_min = max(1, int(round(checkpoint_elapsed / 60.0)))
                    self.request(
                        "turn/steer",
                        {
                            "threadId": thread_id,
                            "expectedTurnId": turn_id,
                            "input": [{"type": "text", "text": checkpoint_text.replace("{elapsed}", str(elapsed_min))}],
                        },
                        timeout=20,
                    )
                    note(f"阶段交卷提醒已投出（第 {checkpoint_elapsed}s，约第 {elapsed_min} 分钟）")
                except Exception as exc:
                    checkpoint_error = str(exc)
                    note(f"WARN 阶段交卷提醒投递失败（继续等硬截止）：{exc}")
                done_cp, final_cp = drain_buffered()
                if done_cp and final_cp is not None:
                    return final_cp, texts, audit_snapshot(), False
                heartbeat(force=True)
            if soft_at is not None and (not hand_in_sent) and now >= soft_at:
                hand_in_sent = True
                hand_in_elapsed = round(now - started, 1)
                left = max(1, int(round(deadline - now)))
                try:
                    self.request(
                        "turn/steer",
                        {
                            "threadId": thread_id,
                            "expectedTurnId": turn_id,
                            "input": [{"type": "text", "text": hand_in_text.replace("{left}", str(left))}],
                        },
                        timeout=20,
                    )
                    note(f"收尾指令已投出（第 {hand_in_elapsed}s，剩 {left}s 硬截止）")
                except Exception as exc:  # 老版本 app-server 不支持 steer 时不许把整轮带崩
                    hand_in_error = str(exc)
                    note(f"WARN 收尾指令投递失败（继续等硬截止）：{exc}")
                done_hi, final_hi = drain_buffered()
                if done_hi and final_hi is not None:
                    return final_hi, texts, audit_snapshot(), False
                heartbeat(force=True)
            if now >= deadline:
                break
            slice_s = deadline - now
            if soft_at is not None and not hand_in_sent:
                slice_s = min(slice_s, max(0.05, soft_at - now))
            if checkpoint_at is not None and not checkpoint_sent:
                slice_s = min(slice_s, max(0.05, checkpoint_at - now))
            if heartbeat_cb is not None:
                slice_s = min(slice_s, max(0.05, (last_heartbeat + heartbeat_interval) - now))
            try:
                obj = self._take_event(slice_s)
            except EventGapTimeout:
                heartbeat()
                continue
            done, final_obj = process_event(obj)
            if done and final_obj is not None:
                return final_obj, texts, audit_snapshot(), False
            heartbeat()

        # 硬截止：再扫一遍残余事件，避免正好卡在边界上的 turn/completed 被漏掉
        while True:
            try:
                obj = self._take_event(0.01)
            except EventGapTimeout:
                break
            done, final_obj = process_event(obj)
            if done and final_obj is not None:
                return final_obj, texts, audit_snapshot(), False
        return None, texts, audit_snapshot(), True

    def stderr_tail(self, n: int = 20) -> str:
        return " / ".join(self.err_lines[-n:])

    def close(self) -> None:
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except Exception:
            pass
        if os.name == "nt" and self.proc.poll() is None:
            # Windows 下强杀整棵进程树，杜绝超时留下孤儿孙进程继续改文件
            try:
                subprocess.run(
                    ["taskkill", "/PID", str(self.proc.pid), "/T", "/F"],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    timeout=8,
                    creationflags=CREATE_NO_WINDOW,
                )
            except Exception:
                pass
        try:
            if self.proc.poll() is None:
                self.proc.terminate()
                self.proc.wait(timeout=5)
        except Exception:
            try:
                self.proc.kill()
            except Exception:
                pass


def find_codex_exe() -> str | None:
    ext_root = Path.home() / ".vscode" / "extensions"
    if ext_root.exists():
        dirs = sorted(ext_root.glob("openai.chatgpt-*"), key=lambda p: p.stat().st_mtime, reverse=True)
        for d in dirs:
            cand = d / "bin" / "windows-x86_64" / "codex.exe"
            if cand.is_file():
                return str(cand)
    return shutil.which("codex")


def prompt_excerpt(prompt: str, limit: int = 56) -> str:
    lines = [ln.strip() for ln in prompt.splitlines()]
    start = 0
    for i, line in enumerate(lines):
        if re.fullmatch(r"[═=]{6,}", line):
            start = i + 1
    skip_prefixes = (
        "msg_id", "发件人", "类型", "工作目录", "root", "层级", "链路",
        "任务标签", "会话键", "写权限", "允许写域", "可再派", "再派命令",
        "转发命令", "异议命令", "回复方式", "【池】", "【自动补声明】",
    )
    for line in lines[start:]:
        if not line:
            continue
        if re.fullmatch(r"[-_*═=]{3,}", line):
            continue
        if line.startswith(skip_prefixes):
            continue
        cleaned = re.sub(r"^#+\s*", "", line)
        cleaned = re.sub(r"\s+", " ", cleaned).strip()
        if cleaned and cleaned not in ("这是新会话",):
            return cleaned[:limit].rstrip("，。；;:： ") or "任务"
    text = re.sub(r"\s+", " ", prompt).strip()
    return (text[:limit].rstrip() if text else "任务") or "任务"


def make_thread_name(source: str, prompt: str, task_tag: str = "") -> str:
    excerpt = prompt_excerpt(prompt)
    if task_tag:
        return f"[AgentBus] {source}→codex｜{task_tag}｜{excerpt}"[:96]
    return f"[AgentBus] {source}→codex｜{excerpt}"[:96]


def move_task(work: Path, task_id: str) -> None:
    try:
        dest = DONE / f"{task_id}.json"
        if dest.exists():
            dest = DONE / f"{task_id}.{int(time.time())}.json"
        os.replace(work, dest)
    except Exception:
        pass


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--id", required=True)
    args = ap.parse_args()
    task_id = args.id
    if not SAFE_TASK_ID_RE.fullmatch(task_id):
        print(f"invalid task id: {task_id!r}", file=sys.stderr)
        return 2
    ensure_dirs()
    src = INBOX / f"{task_id}.json"
    work = PROCESSING / f"{task_id}.json"
    if not src.is_file():
        return 0
    try:
        os.replace(src, work)
    except Exception:
        return 0

    log_path = LOGS / f"{task_id}.log"
    protocol_log = LOGS / f"{task_id}.jsonl"
    thread_record = THREADS / f"{task_id}.json"
    out_path = OUTBOX / f"{task_id}.json"
    started_at = now_iso()

    def log(msg: str) -> None:
        append_text(log_path, f"{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}  {msg}\n")

    task: dict[str, Any] = {}
    session_id: str | None = None
    thread_name: str | None = None
    rollout_clean: str | None = None
    server: CodexAppServer | None = None
    failed_phase: str | None = None
    salvage_audit: dict[str, Any] | None = None

    def write_running(activity: dict[str, Any] | None = None, phase: str = "working") -> None:
        """v2.6.0：运行中快照（供 deliver-one 镜像进总线 outbox）。任何失败只记日志，不影响主流程。"""
        act = activity or {}
        payload = {
            "id": task_id, "status": "running", "phase": phase,
            "sessionId": session_id or None,
            "reply": None, "error": None,
            "source": str(task.get("source") or "unknown"),
            "cwd": str(task.get("cwd") or ""),
            "startedAt": started_at, "finishedAt": None,
            "threadName": thread_name,
            "nativeLogPath": rollout_clean,
            "lastActivityAt": act.get("lastActivityAt") or now_iso(),
            "lastSummary": act.get("lastSummary") or "执行器已接单，正在运行…",
            "heartbeatAt": now_iso(),
            "checkpointSent": bool(act.get("checkpointSent")),
            "checkpointError": act.get("checkpointError"),
            "checkpointAtSeconds": act.get("checkpointAtSeconds"),
            "activity": {
                "phase": phase,
                "eventsCount": int(act.get("eventsCount") or 0),
                "commandsCount": int(act.get("commandsCount") or 0),
                "assistantMessages": int(act.get("assistantMessages") or 0),
                "touchedFilesCount": len(act.get("touchedFiles") or []),
                "model": act.get("model"),
                "lastActivityAt": act.get("lastActivityAt"),
                "lastSummary": act.get("lastSummary"),
            },
        }
        try:
            write_json_atomic(out_path, payload)
        except Exception as exc:
            try:
                log(f"WARN running snapshot failed: {exc}")
            except Exception:
                pass

    try:
        task = json.loads(work.read_text(encoding=UTF8))
        raw_cwd = str(task.get("cwd") or "").strip()
        if not raw_cwd or not Path(raw_cwd).is_dir():
            failed_phase = "workspace"
            raise RuntimeError(f"工作目录不存在或非法（拒绝回退默认目录）：{raw_cwd!r}")
        cwd = str(Path(raw_cwd).resolve())

        source = str(task.get("source") or "unknown")
        prompt = str(task.get("prompt") or "")
        bus_meta = task.get("busMeta") if isinstance(task.get("busMeta"), dict) else {}
        task_tag = str(bus_meta.get("taskTag") or "")
        bus_msg_id = str(bus_meta.get("msgId") or task_id)
        bus_root_id = str(bus_meta.get("root") or "")
        read_only = bool(bus_meta.get("readOnly"))
        write_scope = str(bus_meta.get("writeScope") or "").strip()

        timeout_min = max(1, min(240, int(task.get("timeoutMinutes") or 90)))
        timeout_total = timeout_min * 60
        # 收尾窗口：deliver-one 按统一规则算好传进来；没传就按 10%（夹在 60s~600s）
        try:
            hand_in_seconds = int(task.get("handInSeconds") or 0)
        except Exception:
            hand_in_seconds = 0
        if hand_in_seconds <= 0:
            hand_in_seconds = max(60, min(600, int(round(timeout_total * 0.1))))
        if hand_in_seconds >= timeout_total:
            hand_in_seconds = 0
        # 阶段交卷点（v2.6.0）：deliver-one 算好 checkpointSeconds / checkpointMinutes
        try:
            checkpoint_seconds = int(task.get("checkpointSeconds") or 0)
        except Exception:
            checkpoint_seconds = 0
        if checkpoint_seconds <= 0:
            try:
                checkpoint_seconds = max(0, int(task.get("checkpointMinutes") or 0)) * 60
            except Exception:
                checkpoint_seconds = 0
        if checkpoint_seconds <= 0 or checkpoint_seconds >= (timeout_total - hand_in_seconds):
            checkpoint_seconds = 0
        checkpoint_text = CHECKPOINT_TEXT.replace("{msg_id}", bus_msg_id)
        codex_exe = find_codex_exe()
        if not codex_exe:
            failed_phase = "binary_missing"
            raise RuntimeError("找不到 codex.exe（VS Code 的 openai.chatgpt 扩展内也未找到）")

        # 安全收敛（v2.0.2）：
        # - readOnly=True：启用 Codex 原生 readOnly 沙箱（彻底禁止落盘写入，连同 cwd 一并只读）
        # - writeScope 非空：优先收缩 writableRoots 至合法的 cwd 内子目录 + queue/inbox（并由 deliver-one 事后核验越界）
        # - 默认：仅开放 [任务 cwd, queue/inbox, state/progress]；progress 只用于 agentmsg progress 自报
        inbox_root = str(BUS_INBOX.resolve())
        progress_root = str((BUS_ROOT / "state" / "progress").resolve())
        cwd_path = Path(cwd)
        if read_only:
            sandbox_mode = "read-only"
            sandbox_label = "readOnly"
            valid_roots: list[str] = []
            turn_sandbox_policy: dict[str, Any] = {
                "type": "readOnly",
                "networkAccess": True,
            }
        else:
            sandbox_mode = "workspace-write"
            sandbox_label = "workspaceWrite"
            if write_scope:
                failed_phase = "write_scope"
                try:
                    scoped_roots = resolve_write_scope(write_scope, cwd_path)
                except ValueError as exc:
                    raise RuntimeError(f"写域非法，任务已拒绝（不会回落到整个 cwd）：{exc}") from exc
                valid_roots = scoped_roots + [inbox_root, progress_root]
            else:
                valid_roots = [cwd, inbox_root, progress_root]
            turn_sandbox_policy = {
                "type": "workspaceWrite",
                "writableRoots": valid_roots,
                "networkAccess": True,
            }

        thread_name = make_thread_name(source, prompt, task_tag)
        resume_id = str(task.get("resumeThreadId") or "").strip()
        if resume_id and not session_id:
            session_id = resume_id
        log(f"launch app-server v2.0.2: {codex_exe}")
        log(f"cwd={cwd} source={source} timeout={timeout_min}m handIn={hand_in_seconds}s checkpoint={checkpoint_seconds}s resume={resume_id or '-'} sandbox={sandbox_label} readOnly={read_only} writeScope={write_scope or '-'} writableRoots={valid_roots}")
        write_running(phase="starting")

        extra_env = {
            "AGENT_BUS_AGENT": "codex",
            "AGENT_MSG_FROM": "codex",
            "AGENT_BUS_MSG_ID": bus_msg_id,
            "AGENT_BUS_ROOT": bus_root_id,
        }
        if resume_id:
            extra_env["AGENT_BUS_CALLER_SESSION"] = resume_id
        server = CodexAppServer(codex_exe, cwd, protocol_log, extra_env)
        server.logger = log
        server.request("initialize", {
            "clientInfo": {"name": "codex_vscode", "title": "Codex", "version": "0.174.0-alpha.17"}
        }, timeout=30)
        server.send("initialized", {}, request=False)

        resumed = False
        if resume_id:
            log(f"thread/resume: {resume_id}")
            try:
                start = server.request("thread/resume", {
                    "threadId": resume_id,
                    "cwd": cwd,
                    "approvalPolicy": "never",
                    "sandbox": sandbox_mode,
                }, timeout=60)
            except Exception as exc:
                failed_phase = "resume"
                raise RuntimeError(f"thread/resume 失败（{resume_id}）：{exc}")
            th = start.get("result", {}).get("thread", {})
            session_id = str(th.get("id") or resume_id) or None
            actual_source = str(th.get("source") or "vscode")
            resumed = True
        else:
            start = server.request("thread/start", {
                "cwd": cwd,
                "approvalPolicy": "never",
                "sandbox": sandbox_mode,
                "threadSource": "vscode",
            }, timeout=30)
            th = start.get("result", {}).get("thread", {})
            session_id = str(th.get("id") or th.get("sessionId") or "") or None
            actual_source = str(th.get("source") or "")
            if not session_id:
                failed_phase = "session"
                raise RuntimeError("thread/start 未返回 thread id")
            if actual_source != "vscode":
                log(f"WARN source={actual_source!r} (expected vscode)")
            server.request("thread/name/set", {"threadId": session_id, "name": thread_name}, timeout=20)

        rollout_clean = clean_win_path(th.get("path"))
        write_json_atomic(thread_record, {
            "id": task_id, "threadId": session_id, "sessionId": session_id,
            "threadName": thread_name, "source": actual_source or "vscode",
            "originator": "codex_vscode", "cwd": cwd, "status": "running",
            "createdAt": started_at, "rolloutPath": rollout_clean,
        })
        log(f"visible thread: {session_id} name={thread_name!r} source={actual_source}")
        write_running(phase="waiting")

        turn = server.request("turn/start", {
            "threadId": session_id,
            "input": [{"type": "text", "text": prompt}],
            "sandboxPolicy": turn_sandbox_policy,
        }, timeout=30)
        turn_id = str(turn.get("result", {}).get("turn", {}).get("id") or "")
        if not turn_id:
            failed_phase = "turn_start"
            raise RuntimeError("turn/start 未返回 turn id")
        log(f"turn started: {turn_id}")
        write_running(phase="working")

        completed, texts, turn_audit, timed_out = server.wait_turn(
            turn_id,
            timeout_total,
            thread_id=session_id or "",
            grace_seconds=hand_in_seconds,
            hand_in_text=HAND_IN_TEXT,
            checkpoint_seconds=checkpoint_seconds,
            checkpoint_text=checkpoint_text,
            heartbeat_cb=lambda snap: write_running(activity=snap, phase="working"),
            heartbeat_interval=2.0,
        )
        reply = next((t.strip() for t in reversed(texts) if t and t.strip()), "")
        finished_at = now_iso()
        audit_block = {
            "deliveryId": task_id,
            "threadId": session_id,
            "turnId": turn_id,
            "model": turn_audit.get("model") or th.get("model"),
            "usage": turn_audit.get("usage"),
            "commandsCount": turn_audit.get("commandsCount", 0),
            "touchedFiles": turn_audit.get("touchedFiles", []),
            "sandboxPolicy": sandbox_label,
            "readOnly": read_only,
            "writeScope": write_scope,
            "writableRoots": valid_roots,
            "handInSent": bool(turn_audit.get("handInSent")),
            "handInError": turn_audit.get("handInError"),
            "handInAtSeconds": turn_audit.get("handInAtSeconds"),
            "timeoutSeconds": turn_audit.get("timeoutSeconds"),
            "graceSeconds": turn_audit.get("graceSeconds"),
            "checkpointSeconds": checkpoint_seconds,
            "checkpointSent": bool(turn_audit.get("checkpointSent")),
            "checkpointError": turn_audit.get("checkpointError"),
            "checkpointAtSeconds": turn_audit.get("checkpointAtSeconds"),
            "lastActivityAt": turn_audit.get("lastActivityAt"),
            "timedOut": bool(timed_out),
        }
        salvage_audit = audit_block

        def write_soft_finish(*, phase: str, err: str) -> str:
            """半成品也要落盘：reply + touchedFiles + audit 一起回传（v2.3.6 核心修复）。"""
            st = "partial" if reply else "error"
            write_json_atomic(out_path, {
                "id": task_id, "status": st, "phase": "finished", "failedPhase": phase,
                "sessionId": session_id, "resumed": resumed, "reply": (reply or None),
                "error": err,
                "source": source, "cwd": cwd, "startedAt": started_at, "finishedAt": finished_at,
                "threadName": thread_name, "threadSource": "vscode",
                "nativeLogPath": rollout_clean,
                "audit": audit_block,
                "partial": True,
                "historyHint": "在 Codex 历史中搜索 [AgentBus] 或线程名",
            })
            write_json_atomic(thread_record, {
                "id": task_id, "threadId": session_id, "sessionId": session_id,
                "threadName": thread_name, "source": "vscode", "originator": "codex_vscode",
                "cwd": cwd, "status": st, "createdAt": started_at, "finishedAt": finished_at,
                "rolloutPath": rollout_clean, "turnId": turn_id,
                "touchedFiles": turn_audit.get("touchedFiles", []),
                "error": err,
            })
            log(f"{st.upper()} session={session_id} replyLen={len(reply)} touched={len(turn_audit.get('touchedFiles') or [])} err={err}")
            return st

        if timed_out:
            hand_note = ""
            if turn_audit.get("handInSent"):
                try:
                    at_min = round(float(turn_audit.get("handInAtSeconds") or 0) / 60.0, 1)
                except Exception:
                    at_min = 0
                hand_note = f"；收尾指令已在第 {at_min} 分钟投出"
            elif turn_audit.get("handInError"):
                hand_note = f"；收尾指令投出失败（{turn_audit.get('handInError')}）"
            err = f"Codex turn 超时（预算 {timeout_min} 分钟）" + hand_note
            if reply:
                err += "；已按强制交卷回传半成品，未完成部分请用同一任务标签续派（会复用本会话）"
            else:
                err += "；本轮没有任何可回传的答复（正文 0 条），已保留会话与 touchedFiles 以便续跑"
            st = write_soft_finish(phase="timeout", err=err)
            move_task(work, task_id)
            return 0 if st == "partial" else 1

        turn_obj = (completed or {}).get("params", {}).get("turn") or {}
        status = str(turn_obj.get("status") or "")
        if status != "completed" or turn_obj.get("error"):
            if reply:
                st = write_soft_finish(
                    phase="interrupted" if status == "interrupted" else "run",
                    err=("turn " + (status or "failed") + "，但有正文，按半成品收口：" + str(turn_obj.get("error") or "")).strip(),
                )
                move_task(work, task_id)
                return 0 if st == "partial" else 1
            failed_phase = "run"
            raise RuntimeError(f"turn {status or 'failed'}: {turn_obj.get('error') or completed}")
        if not reply:
            failed_phase = "empty_reply"
            raise RuntimeError("Codex 没有产出末条答复")
        write_json_atomic(out_path, {
            "id": task_id, "status": "done", "phase": "finished", "failedPhase": None,
            "sessionId": session_id, "resumed": resumed, "reply": reply, "error": None,
            "source": source, "cwd": cwd, "startedAt": started_at, "finishedAt": finished_at,
            "threadName": thread_name, "threadSource": "vscode",
            "nativeLogPath": rollout_clean,
            "audit": audit_block,
            "historyHint": "在 Codex 历史中搜索 [AgentBus] 或线程名",
        })
        write_json_atomic(thread_record, {
            "id": task_id, "threadId": session_id, "sessionId": session_id,
            "threadName": thread_name, "source": "vscode", "originator": "codex_vscode",
            "cwd": cwd, "status": "done", "createdAt": started_at, "finishedAt": finished_at,
            "rolloutPath": rollout_clean, "turnId": turn_id,
            "touchedFiles": turn_audit.get("touchedFiles", []),
        })
        log(f"done session={session_id} replyLen={len(reply)} touched={len(turn_audit.get('touchedFiles', []))}")
        move_task(work, task_id)
        return 0
    except Exception as exc:
        finished_at = now_iso()
        if isinstance(exc, TimeoutError):
            failed_phase = "timeout"
        elif not failed_phase:
            failed_phase = "run"
        err = str(exc)
        if server is not None:
            tail = server.stderr_tail()
            if tail:
                err = f"{err}；stderr尾: {tail}"
        try:
            err_record = {
                "id": task_id, "status": "error", "phase": "finished", "failedPhase": failed_phase,
                "sessionId": session_id, "reply": None, "error": err,
                "source": str(task.get("source") or "unknown"),
                "cwd": str(task.get("cwd") or ""),
                "startedAt": started_at, "finishedAt": finished_at,
                "threadName": thread_name,
                "nativeLogPath": rollout_clean,
                "historyHint": ("在 Codex 历史中搜索 [AgentBus]" if session_id else None),
            }
            if salvage_audit:
                # 就算整轮失败，也把已经看到的改动与命令数交回去，别让写域核验退回“无信息”
                err_record["audit"] = salvage_audit
            write_json_atomic(out_path, err_record)
        except Exception:
            pass
        try:
            log(f"ERROR [{failed_phase}] {err}")
        except Exception:
            pass
        if session_id:
            try:
                write_json_atomic(thread_record, {
                    "id": task_id, "threadId": session_id, "sessionId": session_id,
                    "threadName": thread_name, "source": "vscode", "originator": "codex_vscode",
                    "cwd": str(task.get("cwd") or ""), "status": "error",
                    "createdAt": started_at, "finishedAt": finished_at,
                    "rolloutPath": rollout_clean, "error": err,
                })
            except Exception:
                pass
        move_task(work, task_id)
        return 1
    finally:
        if server is not None:
            server.close()


if __name__ == "__main__":
    raise SystemExit(main())
