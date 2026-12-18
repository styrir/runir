#!/usr/bin/env bash
# Stop / StopFailure fire-and-forget wrapper for runir_capture.py (plan v5.1 §5 Stage 3).
# Hook runner exec's this script; we background the Python script in a subshell + disown
# so Claude Code's wait-for-child returns before the HTTP call completes.
#
# Why not exec python3 directly from settings.json?
#   - Python does fork()-portability work to stay detached; easier in bash.
#   - Keeps the bash convention consistent with runir-recall.sh / runir-session-end.sh
#     (which is what existing settings.json entries and docs reference).
#
# Configuration env vars (consumed by runir_capture.py directly via os.environ):
#   RUNIR_USER_ID, RUNIR_HOOK_TOKEN (or explicit RUNIR_ENV_FILE), RUNIR_CAPTURE_URL, RUNIR_CLIENT,
#   RUNIR_CAPTURE_TIMEOUT, RUNIR_CAPTURE_READ_BUDGET_BYTES, RUNIR_CAPTURE_MAX_LINE_BYTES.

set -euo pipefail

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="${CLAUDE_PLUGIN_ROOT:-$(cd "${HOOK_DIR}/.." && pwd)}"
PY="${HOOK_DIR}/runir_capture.py"

# Skip silently if the Python script is missing (e.g. partial rollback).
if [ ! -f "$PY" ]; then exit 0; fi

# Capture stdin once — we can't read it from the background subshell because Claude Code
# closes stdin after the hook process exits.
INPUT=$(cat)

# Clear the active recall-turn latch synchronously before returning so an
# immediate next turn with the same prompt is never suppressed.
if [ -f "${PLUGIN_ROOT}/hooks/lib/state.sh" ]; then
  source "${PLUGIN_ROOT}/hooks/lib/state.sh"
  SESSION_ID=$(echo "$INPUT" | python3 -c "import os,sys,json; d=json.load(sys.stdin); sid=d.get('session_id') or ''; tp=d.get('transcript_path') or ''; print(sid or (os.path.splitext(os.path.basename(tp))[0] if tp else ''))" 2>/dev/null || echo "")
  clear_recall_turn "$SESSION_ID"
fi

# Fire-and-forget: Python handles everything (transcript parse, watermark, POST, log).
# The subshell + disown pattern matches runir-session-end.sh:246-270. No temp files.
(
  echo "$INPUT" | python3 "$PY"
) &
disown

exit 0
