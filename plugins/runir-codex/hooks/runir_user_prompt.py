#!/usr/bin/env python3
"""Codex UserPromptSubmit hook — gated recall.

Thin client-side negative filter skips obviously pointless prompts.
All positive recall decisions stay on the server.
"""

import json
import os
import sys
import urllib.request

from recall_filter import should_skip_client_recall
from runir_auth import redact_secrets, resolve_hook_token
from runir_git_root import main_checkout_root
from watermark import claim_recall_turn, clear_recall_turn, resolve_session_id

OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def _debug(msg: str, debug: bool = False) -> None:
    if debug:
        print(f"[runir-recall] {redact_secrets(msg)}", file=sys.stderr)


def main() -> int:
    runir_base = os.environ.get("RUNIR_BASE", "http://127.0.0.1:7700")
    runir_user_id = os.environ.get("RUNIR_USER_ID")
    runir_hook_token = resolve_hook_token()
    runir_client = os.environ.get("RUNIR_CODEX_CLIENT", "codex")
    runir_user_agent = os.environ.get("RUNIR_CODEX_USER_AGENT", "runir-codex-hook/0.2")
    debug = os.environ.get("RUNIR_DEBUG") == "1"

    if not runir_user_id:
        return 0

    try:
        event = json.load(sys.stdin)
    except Exception:
        return 0

    prompt = event.get("prompt", "")
    session_id = resolve_session_id(event)
    cwd = event.get("cwd")

    if not isinstance(prompt, str) or not prompt.strip():
        return 0

    if should_skip_client_recall(prompt):
        _debug(f"skipped: {prompt[:60]}", debug)
        return 0

    if not claim_recall_turn(session_id, prompt):
        _debug(f"duplicate turn suppressed: {prompt[:60]}", debug)
        return 0

    payload = {
        "prompt": prompt,
        "userId": runir_user_id,
        "client": runir_client,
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
        "User-Agent": runir_user_agent,
    }
    if runir_hook_token:
        headers["Authorization"] = f"Bearer {runir_hook_token}"

    req = urllib.request.Request(
        f"{runir_base}/hooks/recall",
        data=body,
        headers=headers,
        method="POST",
    )

    try:
        with OPENER.open(req, timeout=5) as resp:
            recall = json.load(resp)
    except Exception as exc:
        clear_recall_turn(session_id)
        _debug(f"recall request failed: {exc}", debug)
        return 0

    prepend = recall.get("prependContext")
    if prepend:
        json.dump(
            {
                "hookSpecificOutput": {
                    "hookEventName": "UserPromptSubmit",
                    "additionalContext": prepend,
                }
            },
            sys.stdout,
        )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
