#!/usr/bin/env bash
# state.sh — Session-end hook state management library
# Source this file and call read_state, write_state, prune_old_sessions

# All per-session cursors live in one JSON file under ~/.claude/state/runir/ by default.
# Overridable via STATE_DIR env so tests can use a scratch path.
STATE_DIR="${STATE_DIR:-${HOME}/.claude/state/runir}"
STATE_FILE="${STATE_DIR}/session-end-state.json"

# Emit legacy `last_line=N` and `message_count=M` on stdout for the given session_id.
# The worker now stores a byte-size diagnostic in last_line; it no longer uses
# this field to slice filtered messages. Capture uses capture-watermarks.json.
# Caller invokes via `eval "$(read_state "$session_id")"` to pull both values into locals.
# Missing file / missing session / parse error all degrade to "0 / 0" (start from scratch).
read_state() {
  local session_id="$1"
  local last_line=0
  local message_count=0
  if [[ -f "$STATE_FILE" ]]; then
    local result
    # Inline python so we don't need jq here; also lets us be lenient on parse errors.
    # Success path prints two lines (last_line, message_count). Error path prints "0\n0"
    # and logs to stderr so we don't wedge a legit session on a corrupt state file.
    result=$(python3 -c "
import json, sys
try:
    data = json.loads(open('$STATE_FILE').read())
    s = data.get('sessions', {}).get(sys.argv[1], {})
    print(s.get('last_line', 0))
    print(s.get('message_count', 0))
except Exception as e:
    import sys as _sys
    print('ERROR: ' + str(e), file=_sys.stderr)
    print(0)
    print(0)
" "$session_id" 2>/dev/null)
    # Split the two-line result into separate variables.
    last_line=$(echo "$result" | sed -n '1p')
    message_count=$(echo "$result" | sed -n '2p')
    # Default to "0" if either line came back empty (defense-in-depth for `eval`).
    last_line="${last_line:-0}"
    message_count="${message_count:-0}"
  fi
  # These two echoes are the function's "return value" — consumed by `eval` in the caller.
  echo "last_line=${last_line}"
  echo "message_count=${message_count}"
}

# Upsert this session's cursor into the state file.
# Args: session_id, last_line (new cursor), message_count (running total).
write_state() {
  local session_id="$1"
  local last_line="$2"
  local message_count="$3"
  # Timestamp is what `prune_old_sessions` uses to age out stale entries.
  local updated_at
  updated_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  # Make sure the state dir exists before we try to write.
  mkdir -p "$STATE_DIR"
  # Start from the existing file, or an empty `{sessions:{}}` skeleton on first run.
  local current_json='{"sessions":{}}'
  [[ -f "$STATE_FILE" ]] && current_json=$(cat "$STATE_FILE")
  # Write to a .tmp sibling first, then `mv` atomically over the real file so a crash
  # mid-write can't leave the state file half-written / unparseable.
  python3 -c "
import json, sys
data = json.loads(sys.argv[1])
data.setdefault('sessions', {})[sys.argv[2]] = {
    'last_line': int(sys.argv[3]),
    'message_count': int(sys.argv[4]),
    'updated_at': sys.argv[5]
}
print(json.dumps(data, indent=2))
" "$current_json" "$session_id" "$last_line" "$message_count" "$updated_at" > "${STATE_FILE}.tmp" \
    && mv -f "${STATE_FILE}.tmp" "$STATE_FILE"
}

# Drop session entries that haven't been updated in 7+ days.
# Keeps the state file from growing unbounded as new sessions accumulate.
prune_old_sessions() {
  # No state file → nothing to prune.
  [[ -f "$STATE_FILE" ]] || return 0
  # Rebuild the sessions dict with only entries younger than the 7-day cutoff.
  # `replace('Z','+00:00')` lets fromisoformat handle the Z suffix on older Pythons.
  # Missing/unparseable updated_at defaults to the epoch → will be pruned.
  # Same atomic-rename pattern as write_state.
  python3 -c "
import json, sys
from datetime import datetime, timezone, timedelta
cutoff = datetime.now(timezone.utc) - timedelta(days=7)
data = json.loads(open(sys.argv[1]).read())
sessions = data.get('sessions', {})
kept = {k: v for k, v in sessions.items()
        if datetime.fromisoformat(v.get('updated_at','1970-01-01T00:00:00Z').replace('Z','+00:00')) > cutoff}
data['sessions'] = kept
print(json.dumps(data, indent=2))
" "$STATE_FILE" > "${STATE_FILE}.tmp" && mv -f "${STATE_FILE}.tmp" "$STATE_FILE"
}

RECALL_TURN_STATE_FILE="${STATE_DIR}/recall-turn-state.json"
RECALL_TURN_LOCK_FILE="${STATE_DIR}/recall-turn-state.lock"

# Claim a (session_id, normalized prompt) turn before calling /hooks/recall.
# Returns 0 if this turn should proceed, 2 if the exact same normalized prompt
# was already recalled for this session in the active turn (before Stop/SessionEnd).
# Fails open (returns 0) on invalid env values, corrupt state, or I/O errors so
# recall is never silently disabled globally.
claim_recall_turn() {
  local session_id="$1"
  local prompt="$2"
  local window_ms="${RUNIR_RECALL_DEDUP_WINDOW_MS:-15000}"
  [[ -z "$session_id" ]] && return 0
  mkdir -p "$STATE_DIR" 2>/dev/null || return 0
  python3 -c "
import fcntl, hashlib, json, os, sys, time

PRUNE_TTL_MS = 3600_000

def safe_int(val, default):
    try:
        return int(val)
    except (TypeError, ValueError):
        return default

try:
    state_path, lock_path, sid, prompt = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
    window_ms = safe_int(sys.argv[5], 15000)
    if window_ms <= 0:
        sys.exit(0)
    norm = ' '.join(prompt.split())
    digest = hashlib.sha256(norm.encode('utf-8')).hexdigest()
    now_ms = int(time.time() * 1000)

    with open(lock_path, 'a+', encoding='utf-8') as lockf:
        fcntl.flock(lockf.fileno(), fcntl.LOCK_EX)
        try:
            with open(state_path, encoding='utf-8') as f:
                data = json.load(f)
            if not isinstance(data, dict):
                data = {}
        except Exception:
            data = {}
        sessions = data.get('sessions')
        if not isinstance(sessions, dict):
            sessions = {}
        sessions = {
            k: v for k, v in sessions.items()
            if isinstance(v, dict) and now_ms - safe_int(v.get('ts_ms'), 0) < PRUNE_TTL_MS
        }
        prev = sessions.get(sid)
        if (
            isinstance(prev, dict)
            and prev.get('prompt_hash') == digest
            and now_ms - safe_int(prev.get('ts_ms'), 0) < window_ms
        ):
            sys.exit(2)
        sessions[sid] = {'prompt_hash': digest, 'ts_ms': now_ms}
        tmp = f'{state_path}.{os.getpid()}.tmp'
        try:
            with open(tmp, 'w', encoding='utf-8') as out:
                json.dump({'sessions': sessions}, out)
            os.replace(tmp, state_path)
        except Exception:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
except SystemExit:
    raise
except Exception:
    sys.exit(0)
" "$RECALL_TURN_STATE_FILE" "$RECALL_TURN_LOCK_FILE" "$session_id" "$prompt" "$window_ms" 2>/dev/null
}

# Clear a session's active recall-turn latch (called on Stop, SessionStart,
# SessionEnd, or non-2xx recall responses so next turns / retries proceed).
clear_recall_turn() {
  local session_id="$1"
  [[ -z "$session_id" || ! -f "$RECALL_TURN_STATE_FILE" ]] && return 0
  python3 -c "
import fcntl, json, os, sys

state_path, lock_path, sid = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(lock_path, 'a+', encoding='utf-8') as lockf:
        fcntl.flock(lockf.fileno(), fcntl.LOCK_EX)
        try:
            with open(state_path, encoding='utf-8') as f:
                data = json.load(f)
            sessions = data.get('sessions', {}) if isinstance(data, dict) else {}
        except Exception:
            sys.exit(0)
        if sid in sessions:
            del sessions[sid]
            tmp = f'{state_path}.{os.getpid()}.tmp'
            try:
                with open(tmp, 'w', encoding='utf-8') as out:
                    json.dump({'sessions': sessions}, out)
                os.replace(tmp, state_path)
            except Exception:
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
                raise
except Exception:
    pass
" "$RECALL_TURN_STATE_FILE" "$RECALL_TURN_LOCK_FILE" "$session_id" 2>/dev/null || true
}
