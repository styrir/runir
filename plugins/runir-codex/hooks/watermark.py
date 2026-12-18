"""Capture watermark for incremental message slicing.

Stores per-session message counts in ~/.codex/runir/capture-watermarks.json.
Atomic writes via temp-file-then-rename. Last-writer-wins in v1.
"""

import fcntl
import hashlib
import json
import os
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, Optional

WATERMARK_DIR = os.path.join(os.path.expanduser("~"), ".codex", "runir")
_WATERMARK_FILENAME = "capture-watermarks.json"
_RECALL_PRUNE_TTL_MS = 3600_000


def _safe_int(value: object, default: int = 0) -> int:
    try:
        return int(value)  # type: ignore[arg-type]
    except (TypeError, ValueError):
        return default


def _atomic_write_json(dir_path: Path, target: Path, data: Dict) -> None:
    dir_path.mkdir(parents=True, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(dir=str(dir_path), suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f)
        os.replace(tmp_path, str(target))
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def _watermark_path() -> Path:
    return Path(WATERMARK_DIR) / _WATERMARK_FILENAME


def _read_all() -> Dict:
    path = _watermark_path()
    if not path.exists():
        return {}
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, OSError):
        return {}


def _write_all(data: Dict) -> None:
    _atomic_write_json(Path(WATERMARK_DIR), _watermark_path(), data)


def _load_entry(data: Dict, session_id: str) -> Dict:
    entry = data.get(session_id)
    return entry if isinstance(entry, dict) else {}


def load_watermark(session_id: str) -> int:
    data = _read_all()
    entry = _load_entry(data, session_id)
    count = entry.get("messageCount", 0)
    return count if isinstance(count, int) and count >= 0 else 0


def load_epoch(session_id: str) -> int:
    value = _load_entry(_read_all(), session_id).get("sessionEpoch", 0)
    return value if isinstance(value, int) and value >= 0 else 0


def bump_epoch(session_id: str) -> int:
    data = _read_all()
    entry = _load_entry(data, session_id)
    epoch = load_epoch(session_id) + 1
    data[session_id] = {
        **entry, "messageCount": 0, "sessionEpoch": epoch,
        "updatedAt": datetime.now(timezone.utc).isoformat(),
    }
    _write_all(data)
    return epoch


def load_fallback_hash(session_id: str) -> Optional[str]:
    data = _read_all()
    entry = _load_entry(data, session_id)
    value = entry.get("lastFallbackHash")
    return value if isinstance(value, str) and value else None


def save_watermark(session_id: str, message_count: int) -> None:
    data = _read_all()
    entry = _load_entry(data, session_id)
    data[session_id] = {
        "messageCount": message_count,
        "updatedAt": datetime.now(timezone.utc).isoformat(),
        "lastFallbackHash": entry.get("lastFallbackHash"),
        "sessionEpoch": entry.get("sessionEpoch", 0),
    }
    _write_all(data)


def save_fallback_hash(session_id: str, fallback_hash: str) -> None:
    data = _read_all()
    entry = _load_entry(data, session_id)
    message_count = entry.get("messageCount", 0)
    data[session_id] = {
        "messageCount": message_count if isinstance(message_count, int) and message_count >= 0 else 0,
        "updatedAt": datetime.now(timezone.utc).isoformat(),
        "lastFallbackHash": fallback_hash,
        "sessionEpoch": entry.get("sessionEpoch", 0),
    }
    _write_all(data)


def resolve_session_id(event: Dict[str, Any]) -> Optional[str]:
    """Return session_id from hook event, falling back to transcript basename."""
    session_id = event.get("session_id")
    transcript_path = event.get("transcript_path")
    if not session_id and isinstance(transcript_path, str) and transcript_path:
        session_id = os.path.splitext(os.path.basename(transcript_path))[0]
    return session_id if isinstance(session_id, str) and session_id else None


def _recall_state_dir() -> Path:
    codex_home = (os.environ.get("CODEX_HOME") or "").strip()
    if codex_home:
        return Path(codex_home) / "runir"
    return Path(WATERMARK_DIR)


def claim_recall_turn(session_id: Optional[str], prompt: str) -> bool:
    """Claim a (session_id, normalized prompt) recall turn.

    Returns True if recall should proceed, False if the exact normalized prompt
    was already recalled for this session within the active turn (before Stop).
    Fails open (returns True) on invalid config, corrupt state, or I/O errors.
    """
    if not session_id:
        return True
    window_ms = _safe_int(os.environ.get("RUNIR_RECALL_DEDUP_WINDOW_MS", "15000"), 15000)
    if window_ms <= 0:
        return True
    norm = " ".join(prompt.split())
    digest = hashlib.sha256(norm.encode("utf-8")).hexdigest()
    now_ms = int(time.time() * 1000)

    state_dir = _recall_state_dir()
    state_path = state_dir / "recall-turn-state.json"
    lock_path = state_dir / "recall-turn-state.lock"

    try:
        state_dir.mkdir(parents=True, exist_ok=True)
        with lock_path.open("a+", encoding="utf-8") as lockf:
            fcntl.flock(lockf.fileno(), fcntl.LOCK_EX)
            try:
                data = json.loads(state_path.read_text(encoding="utf-8"))
                if not isinstance(data, dict):
                    data = {}
            except (json.JSONDecodeError, OSError):
                data = {}
            sessions = data.get("sessions")
            if not isinstance(sessions, dict):
                sessions = {}
            sessions = {
                k: v for k, v in sessions.items()
                if isinstance(v, dict) and now_ms - _safe_int(v.get("ts_ms"), 0) < _RECALL_PRUNE_TTL_MS
            }
            prev = sessions.get(session_id)
            if (
                isinstance(prev, dict)
                and prev.get("prompt_hash") == digest
                and now_ms - _safe_int(prev.get("ts_ms"), 0) < window_ms
            ):
                return False
            sessions[session_id] = {"prompt_hash": digest, "ts_ms": now_ms}
            _atomic_write_json(state_dir, state_path, {"sessions": sessions})
    except (OSError, ValueError, TypeError):
        return True
    return True


def clear_recall_turn(session_id: Optional[str]) -> None:
    """Clear a session's active recall-turn latch (called on Stop / SessionStart / failed recall)."""
    if not session_id:
        return
    state_dir = _recall_state_dir()
    state_path = state_dir / "recall-turn-state.json"
    if not state_path.exists():
        return
    lock_path = state_dir / "recall-turn-state.lock"
    try:
        with lock_path.open("a+", encoding="utf-8") as lockf:
            fcntl.flock(lockf.fileno(), fcntl.LOCK_EX)
            try:
                data = json.loads(state_path.read_text(encoding="utf-8"))
                sessions = data.get("sessions", {}) if isinstance(data, dict) else {}
            except (json.JSONDecodeError, OSError):
                return
            if session_id in sessions:
                del sessions[session_id]
                _atomic_write_json(state_dir, state_path, {"sessions": sessions})
    except (OSError, ValueError, TypeError):
        return
