# runir-claudecode

Claude Code plugin that wires Rúnir into the native Claude plugin lifecycle. The install truth is the installed plugin representation that Claude creates after marketplace install, not a symlinked home-hook layout.

## Package surfaces

- Manifest: `.claude-plugin/plugin.json`
- Native hook config: `hooks/hooks.json`
- MCP: `.mcp.json` → bundled `mcp/runir-mcp.mjs` (`runir_store` tool)
- Marketplace entry: repo root `.claude-plugin/marketplace.json`

## What it does

| Phase | Hook event | Script | Purpose |
|-------|-----------|--------|---------|
| Session open | `SessionStart` (startup/resume/clear/compact) | `runir-opener.sh` | Fetches session-opener payload (project state + continuity hits + next-steps summary) and injects it via `hookSpecificOutput.additionalContext` |
| Each turn | `UserPromptSubmit` | `runir-recall.sh` | Recalls relevant memories from Rúnir before each user turn and prepends them via `hookSpecificOutput.additionalContext` |
| After turn | `Stop` + `StopFailure` | `runir-capture.sh` → `runir_capture.py` | Incrementally captures the new assistant turn to Rúnir with watermark tracking |
| Session end | `SessionEnd` | `runir-session-end.sh` | Flushes remaining messages, attaches git evidence for sparse sessions, advances cursor |
| Explicit save | MCP tool `runir_store` | `mcp/runir-mcp.mjs` | User-scope `POST /memory/store` when the model saves deliberately |

`RUNIR_USER_ID` and scoped `RUNIR_STORE_TOKEN` (`rst_<64-hex>`) must be present in the process environment or an explicit `RUNIR_ENV_FILE` for MCP `runir_store` (no credentials in plugin config; no default tenant; never falls back to owner `RUNIR_API_KEY`). Opt-in `runir_context` separately requires `RUNIR_MCP_CONTEXT_ENABLED=1`, `RUNIR_CONTEXT_BASE` (loopback only), and `RUNIR_CONTEXT_TOKEN` (`rctx_<64-hex>`). Opt-in `runir_source` separately requires `RUNIR_MCP_SOURCE_ENABLED=1`, `RUNIR_SOURCE_BASE` (loopback only), and `RUNIR_SOURCE_TOKEN` (`rpsg_<64-hex>`). Rebuild both bundled adapters together after changing `src/mcp/`: `npm run build:runir-mcp`.

## Install

From the repo root:

```bash
claude plugin validate .
claude plugin marketplace add ./.claude-plugin/marketplace.json --scope local
claude plugin install runir-claudecode@runir-local-claude --scope local
```

`hooks/hooks.json` uses `${CLAUDE_PLUGIN_ROOT}` so Claude can run the copied plugin from its installed cache layout without relying on repo checkout paths.

## Required env vars

Set scoped agent credentials in the active Claude scope (`~/.claude/settings.json`, project settings, or managed settings). Keep owner `RUNIR_API_KEY` out of Claude environments, readable settings files, and agent shells.

| Variable | Required | Description |
|----------|----------|-------------|
| `RUNIR_USER_ID` | Yes | Your Rúnir userId. Hooks skip silently if unset. |
| `RUNIR_HOOK_TOKEN` | Yes (hooks) | Scoped hook bearer token (`rhk_<64-hex>`) for `/hooks/recall`, `/hooks/capture`, and `/hooks/session-end`. Process env overrides explicit `RUNIR_ENV_FILE`. Never falls back to `RUNIR_API_KEY`. |
| `RUNIR_STORE_TOKEN` | Yes (MCP store) | Scoped explicit-store bearer token (`rst_<64-hex>`) for MCP `runir_store` (`POST /memory/store`). Separate from hook, context, passage, and owner credentials. |
| `RUNIR_ENV_FILE` | No | Optional explicit path to a scoped dotenv file containing `RUNIR_HOOK_TOKEN` and/or `RUNIR_STORE_TOKEN` (never defaults to a service checkout `.env`). |
| `RUNIR_MCP_CONTEXT_ENABLED` | No | Set to `1` with loopback `RUNIR_CONTEXT_BASE` and `RUNIR_CONTEXT_TOKEN` (`rctx_<64-hex>`) to opt in to exact-project MCP `runir_context`. |
| `RUNIR_MCP_PROJECT` | No | `folder`, or an exact canonical project key (`project:<slug>` or `git:<key>`), to advertise in reader instructions and tool descriptions. When set, calls (including `runir_store` with a `project`) naming any other project are refused before reaching the service, except `runir_session_search`, which is deliberately global and takes `project` only to narrow. `folder` binds each session to the project of the folder Claude Code opened, with the key the hooks use, and gives that project to a `runir_store` save that names none; use it with keys listing several projects, not a projectless store key. Without it, agents must supply the exact key themselves; wrong or bare keys are denied, never normalized. |
| `RUNIR_MCP_SOURCE_ENABLED` | No | Set to `1` with loopback `RUNIR_SOURCE_BASE` and `RUNIR_SOURCE_TOKEN` (`rpsg_<64-hex>`) to opt in to verified-passage MCP `runir_source` (separate passage grant; unset or set `0` to roll back independently). |

**Trust boundary:** Unsandboxed Claude Code runs same-uid shells that can inspect inherited process environment variables and `~/.claude/settings.json`. Classify this host as *same-uid operator-equivalent*, keep owner `RUNIR_API_KEY` out of Claude environments/files, and leave restricted passage/session/capture delivery off unless host-level isolation is separately proven.

Optional overrides:

| Variable | Default | Description |
|----------|---------|-------------|
| `RUNIR_BASE` | `http://127.0.0.1:7700` | Service base URL |
| `RUNIR_RECALL_URL` | `$RUNIR_BASE/hooks/recall` | Recall endpoint |
| `RUNIR_CAPTURE_URL` | `$RUNIR_BASE/hooks/capture` | Capture endpoint |
| `RUNIR_SESSION_END_URL` | `$RUNIR_BASE/hooks/session-end` | Session-end endpoint |
| `RUNIR_OPENER_URL` | `$RUNIR_BASE/hooks/recall` | Opener endpoint |
| `RUNIR_CLIENT` | `claudecode` | Client identity tag sent to server |
| `RUNIR_DEBUG` | `0` | Set to `1` to log 2xx and transport failures (4xx/5xx always log) |
| `RUNIR_RECALL_TIMEOUT` | `20` | Recall curl max-time (seconds) |
| `RUNIR_CAPTURE_TIMEOUT` | `50` | Capture HTTP timeout (seconds) |
| `RUNIR_SESSION_END_TIMEOUT` | `60` | Session-end curl max-time (seconds) |
| `RUNIR_OPENER_TIMEOUT` | `10` | Opener curl max-time (seconds) |
| `RUNIR_CAPTURE_READ_BUDGET_BYTES` | `16777216` | Max transcript bytes scanned per Stop or SessionEnd flush; remaining bytes wait for the next invocation |
| `RUNIR_CAPTURE_MAX_LINE_BYTES` | `8388608` | Lines above this limit are counted and skipped through their newline |
| `RUNIR_CAPTURE_BATCH_MESSAGES` | `200` | Max messages per capture POST (hard cap 200) |
| `RUNIR_CAPTURE_BOOTSTRAP_MESSAGES` | `8` | Recent messages sent on first sight of a session |
| `RUNIR_SPARSE_THRESHOLD` | `10` | Sessions below this message count get git evidence attached |
| `RUNIR_MAX_DIFF_CHARS` | `2000` | Max chars of git diff to include per session |
| `RUNIR_GIT_SRC_PREFIX` | `src/` | git diff path prefix for sparse-session evidence |

The localhost default is the local daily-driver profile. Packaged or remote deployments should set `RUNIR_BASE` or the endpoint-specific URL variables explicitly rather than relying on that default.

## Validation

```bash
claude plugin validate .
npm run test:hooks:contract:local
```

For a reinstall or version bump, update `.claude-plugin/plugin.json`, run `claude plugin marketplace update runir-local-claude`, then reinstall or update the plugin so Claude refreshes the cached copy.

## Logs and state

The plugin still writes runtime state to `~/.claude/state/runir/`:

| File | Written by |
|------|-----------|
| `recall-debug.log` | `runir-recall.sh` |
| `opener-debug.log` | `runir-opener.sh` |
| `session-end.log` | `runir-session-end.sh` |
| `capture.log` | `runir_capture.py` |
| `capture-watermarks.json` | `runir_capture.py` (v2 byte offsets, native turn keys, migration checkpoints) |
| `session-end-state.json` | `runir-session-end.sh` |

When debugging `SessionEnd`, do **not** rely on transcript attachments alone. Claude Code writes most hook stdout to debug logs rather than the transcript, and `SessionEnd` is especially easy to misread if you only inspect the JSONL tail. Use `~/.claude/state/runir/session-end.log` (plus `--debug` when needed) as the authoritative signal for whether the hook ran and which exit reason it saw.

Capture reads complete JSONL lines from the saved byte offset and holds an open assistant snapshot until the hook confirms its final text or SessionEnd flushes it. The first sight of a session sends only its last eight turns and saves EOF; v1 message-count cursors migrate by a capped, resumable scan. A replacement file with a changed prefix or smaller size bootstraps its tail, while an inode change with the same prefix keeps the offset. State updates are atomic and locked; concurrent Stop workers for one session exit after a short lock timeout and the next hook catches up. No whole-transcript size refusal remains.

SessionEnd runs the same capped flush first and then sends a bounded tail body to `/hooks/session-end` so the session row closes even if capture has already caught up. Sparse git evidence and `terminationReason` remain on that request. The bounded flush may leave backlog for a later Stop if the session ends during a large catch-up.

The session-end hook also forwards Claude’s lifecycle reason to the server as `terminationReason` (for example `resume`, `clear`, or `prompt_input_exit`) so downstream processing can distinguish a resumed handoff from a true prompt exit.

On the server side, `/hooks/session-end` marks the `runir_session` row closed, and later active routes (opener/recall/capture) re-mark that same row active when work resumes on the same native session identity.
