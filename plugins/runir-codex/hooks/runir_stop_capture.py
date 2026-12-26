#!/usr/bin/env python3
"""Codex Stop hook — incremental capture with watermark.

Reads transcript, slices to new-since-watermark messages, POSTs to
/hooks/capture. Advances watermark only on confirmed success.

The hook hands its event to a detached worker and returns at once. A capture
takes about 20 seconds, longer than Codex should wait at the end of a turn. A
worker that gives up early leaves the watermark behind, and the next turn posts
the same messages again. RUNIR_CAPTURE_FOREGROUND=1 runs in this process.
With RUNIR_DEBUG=1 the worker logs to ~/.codex/runir/capture.log.
"""

import fcntl
import json
import os
import re
import subprocess
import sys
import time
import urllib.request
import hashlib
from pathlib import Path
from typing import Any, Dict, List, Optional

import watermark
from runir_auth import redact_secrets, resolve_hook_token
from runir_git_root import main_checkout_root
from watermark import bump_epoch, clear_recall_turn, load_epoch, load_fallback_hash, load_watermark, resolve_session_id, save_fallback_hash, save_watermark

RUNIR_BASE = os.environ.get("RUNIR_BASE", "http://127.0.0.1:7700")
RUNIR_USER_ID = os.environ.get("RUNIR_USER_ID")
RUNIR_HOOK_TOKEN = resolve_hook_token()
RUNIR_CLIENT = os.environ.get("RUNIR_CODEX_CLIENT", "codex")
RUNIR_USER_AGENT = os.environ.get("RUNIR_CODEX_USER_AGENT", "runir-codex-hook/0.2")
RUNIR_DEBUG = os.environ.get("RUNIR_DEBUG") == "1"
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))
MAX_BOOTSTRAP_MESSAGES = int(os.environ.get("RUNIR_CAPTURE_BOOTSTRAP_MESSAGES", "8"))
CAPTURE_TIMEOUT = float(os.environ.get("RUNIR_CAPTURE_TIMEOUT", "120"))
LOCK_TIMEOUT = float(os.environ.get("RUNIR_CAPTURE_LOCK_TIMEOUT", "300"))
SKIP_PREFIXES = (
    "# AGENTS.md instructions",
    "<skill>",
)

KNOWN_TERMINAL_SKIP_REASONS = frozenset({
    "no messages",
    "no normalizable messages",
    "noise-bank",
    "already captured",
})
# Reasons that are NOT terminal (transient/config issues — retry may succeed):
# "no capture API key" — missing env var, might be set before next Stop


def _debug(msg: str) -> None:
    if RUNIR_DEBUG:
        print(f"[runir-capture] {redact_secrets(msg)}", file=sys.stderr)


def read_messages(transcript_path: Optional[str], limit: int = -1) -> List[Dict[str, Any]]:
    """Parse user/assistant messages from the first `limit` bytes (default: all)."""
    messages: List[Dict[str, Any]] = []
    if not transcript_path:
        return messages

    path = Path(transcript_path)
    if not path.exists():
        return messages

    try:
        with path.open("rb") as handle:
            for line in handle.read(limit).split(b"\n"):
                try:
                    item = json.loads(line)
                except Exception:
                    continue
                if item.get("type") != "response_item":
                    continue
                payload = item.get("payload") or {}
                if payload.get("type") != "message":
                    continue
                role = payload.get("role")
                if role not in ("user", "assistant"):
                    continue
                text_parts: List[str] = []
                for content in payload.get("content") or []:
                    if not isinstance(content, dict):
                        continue
                    if content.get("type") not in (None, "input_text", "output_text", "text"):
                        continue
                    text = content.get("text") or content.get("content")
                    if text:
                        text_parts.append(text)
                if text_parts:
                    content = "\n".join(text_parts)
                    if role == "user" and should_skip_capture_message(content):
                        continue
                    message: Dict[str, Any] = {"role": role, "content": content}
                    if role == "user" and is_t3_scheduled_prompt(content):
                        message["origin"] = "automation"
                    message["turnIndex"] = len(messages)
                    timestamp = item.get("timestamp")
                    if isinstance(timestamp, str) and timestamp:
                        message["timestamp"] = timestamp
                    messages.append(message)
    except Exception:
        return []

    return messages


def is_t3_scheduled_prompt(content: str) -> bool:
    """Match T3 Code's sender notice at the start of the user turn only."""
    return re.match(r'\[T3 Code: scheduled task "[^"\\\s]+" sent this prompt, '
                    r'not the user typing in this chat\.\](?:\n\n|\Z)', content) is not None


def should_skip_capture_message(content: str) -> bool:
    """Skip Codex-injected instruction payloads that are not user dialogue."""
    stripped = content.lstrip()
    return any(stripped.startswith(prefix) for prefix in SKIP_PREFIXES)


def select_new_messages(all_messages: List[Dict[str, Any]], watermark: int) -> List[Dict[str, Any]]:
    """Select new messages, bounding first-run backlog capture.

    A long-running Codex Desktop thread may install or resume hooks after many
    turns have already accumulated. Capturing that full backlog can exceed the
    Stop hook timeout and prevent the watermark from ever advancing.
    """
    new_messages = all_messages[watermark:]
    if watermark == 0 and MAX_BOOTSTRAP_MESSAGES > 0 and len(new_messages) > MAX_BOOTSTRAP_MESSAGES:
        return new_messages[-MAX_BOOTSTRAP_MESSAGES:]
    return new_messages


def _fallback_hash(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def _is_successful_response(status_code: int, body: dict) -> bool:
    """Check if response indicates successful capture (watermark should advance).

    Watermark advances when the server has terminally processed the slice:
    - Normal success (factsFound >= 0, no error)
    - Terminal skip reasons (noise-bank, no messages, no normalizable messages)

    Watermark holds when retrying might produce a different result:
    - HTTP errors, malformed JSON, error field in response
    - Transient skip reasons (no capture API key — config might be fixed)
    """
    if status_code < 200 or status_code >= 300:
        return False
    if "error" in body:
        return False
    if body.get("skipped") is True:
        reason = body.get("reason", "")
        return reason in KNOWN_TERMINAL_SKIP_REASONS
    return True


def main() -> int:
    if not RUNIR_USER_ID:
        return 0

    try:
        event = json.load(sys.stdin)
    except Exception:
        return 0

    session_id = resolve_session_id(event)
    # Only clear here in foreground mode; detached --worker already cleared synchronously in detach().
    if "--worker" not in sys.argv:
        clear_recall_turn(session_id)
    if not session_id:
        return _capture(event)
    # One worker per session: the next one waits, then reads the new watermark.
    lock_dir = Path(watermark.WATERMARK_DIR)
    lock_dir.mkdir(parents=True, exist_ok=True)
    name = hashlib.sha256(str(session_id).encode("utf-8")).hexdigest()
    with (lock_dir / f"{name}.lock").open("a+b") as lock:
        deadline = time.monotonic() + LOCK_TIMEOUT
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    _debug("another capture still holds this session, skipping")
                    return 0
                time.sleep(0.1)
        return _capture(event)


def _capture(event: Dict[str, Any]) -> int:
    session_id = event.get("session_id")
    cwd = event.get("cwd")
    transcript_path = event.get("transcript_path")
    last_assistant = event.get("last_assistant_message")

    limit = event.get("runirTranscriptBytes", -1)
    all_messages = read_messages(transcript_path, limit)
    using_fallback = False
    fallback_hash: Optional[str] = None

    # Fallback: if transcript is empty/missing but we have last_assistant_message,
    # use it as a single-message capture. This preserves the pre-watermark behavior
    # for cases where Codex fires Stop without a readable transcript.
    if not all_messages and last_assistant:
        using_fallback = True
        fallback_hash = _fallback_hash(str(last_assistant))
        if session_id and load_fallback_hash(session_id) == fallback_hash:
            _debug("duplicate last_assistant_message fallback, skipping")
            return 0
        all_messages = [{"role": "assistant", "content": str(last_assistant)}]
        _debug("using last_assistant_message fallback (no transcript)")

    if not all_messages:
        _debug("no messages in transcript or fallback")
        return 0

    total_count = len(all_messages)
    watermark = 0 if using_fallback else (load_watermark(session_id) if session_id else 0)

    # Workers may take the lock out of order. A later one has sent these messages.
    if limit >= 0 and total_count < watermark <= len(read_messages(transcript_path)):
        _debug("a later capture already covered this turn")
        return 0

    # Transcript shorter than watermark → reset (transcript truncation/compaction)
    if not using_fallback and total_count < watermark:
        _debug(f"transcript reset: {total_count} < watermark {watermark}, resetting to 0")
        if session_id:
            bump_epoch(session_id)
        watermark = 0

    # Slice to only new messages
    new_messages = select_new_messages(all_messages, watermark)
    if not using_fallback and session_id:
        epoch = f"epoch:{load_epoch(session_id)}"
        new_messages = [{**message, "sessionEpoch": epoch} for message in new_messages]
    if not new_messages:
        _debug(f"no new messages (watermark={watermark}, total={total_count})")
        return 0

    _debug(f"capturing {len(new_messages)} new messages (watermark={watermark}, total={total_count})")

    payload = {
        "messages": new_messages,
        "userId": RUNIR_USER_ID,
        "client": RUNIR_CLIENT,
        "sessionId": session_id,
        "path": cwd,
    }
    # Main checkout of the folder's git repository, so a worktree or subfolder
    # resolves to the same project as the main checkout (nothing on any failure).
    git_root = main_checkout_root(cwd)
    if git_root:
        payload["gitRepoRoot"] = git_root
    body = json.dumps(payload).encode("utf-8")

    headers = {
            "Content-Type": "application/json",
            "Accept": "application/json",
            "User-Agent": RUNIR_USER_AGENT,
        }
    hook_token = RUNIR_HOOK_TOKEN or resolve_hook_token()
    if hook_token:
        headers["Authorization"] = f"Bearer {hook_token}"

    req = urllib.request.Request(
        f"{RUNIR_BASE}/hooks/capture",
        data=body,
        headers=headers,
        method="POST",
    )

    try:
        with OPENER.open(req, timeout=CAPTURE_TIMEOUT) as resp:
            status_code = resp.status
            raw = resp.read()
            try:
                response_body = json.loads(raw)
            except (json.JSONDecodeError, ValueError):
                snippet = redact_secrets(raw[:200].decode("utf-8", errors="replace"))
                _debug(f"malformed response body: {snippet}")
                return 0
    except Exception as exc:
        _debug(f"capture request failed: {exc}")
        return 0

    if _is_successful_response(status_code, response_body):
        if session_id:
            if using_fallback and fallback_hash:
                save_fallback_hash(session_id, fallback_hash)
                _debug("saved fallback hash")
            else:
                save_watermark(session_id, total_count)
                _debug(f"watermark advanced to {total_count}")
    else:
        _debug(f"capture not successful (status={status_code}, body={response_body}), watermark held")

    return 0


def detach() -> int:
    """Start the worker in its own session so Codex neither waits for it nor ends it."""
    if not RUNIR_USER_ID:
        return 0
    try:
        event = json.load(sys.stdin)
    except Exception:
        return 0
    session_id = resolve_session_id(event)
    clear_recall_turn(session_id)
    # The worker may wait its turn. It must not read past the turn that just ended.
    try:
        event["runirTranscriptBytes"] = os.path.getsize(event["transcript_path"])
    except (KeyError, TypeError, OSError):
        pass
    log: Any = subprocess.DEVNULL
    if RUNIR_DEBUG:
        Path(watermark.WATERMARK_DIR).mkdir(parents=True, exist_ok=True)
        log = open(os.path.join(watermark.WATERMARK_DIR, "capture.log"), "ab")
    worker = subprocess.Popen(
        [sys.executable, os.path.abspath(__file__), "--worker"],
        stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=log,
        start_new_session=True,
    )
    worker.stdin.write(json.dumps(event).encode("utf-8"))
    worker.stdin.close()
    return 0


if __name__ == "__main__":
    foreground = "--worker" in sys.argv or os.environ.get("RUNIR_CAPTURE_FOREGROUND") == "1"
    raise SystemExit(main() if foreground else detach())
