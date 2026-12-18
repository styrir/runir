# Claude Code `UserPromptSubmit` HTTP hook

**Operational status: disabled by default (`NO-GO` for default cutover).** Retain `plugins/runir-claudecode/hooks/runir-recall.sh` as the shipped `UserPromptSubmit` command hook and keep `POST /hooks/claude/user-prompt-submit` off unless explicitly opted in for loopback experiments.

No live cutover was performed. `SessionStart` (`runir-opener.sh`), `Stop`/`StopFailure` (`runir-capture.sh`), `SessionEnd` (`runir-session-end.sh`), MCP stdio bundles, and Codex/Pi/Grok plugins are unchanged.

## Server handler contract (disabled by default)

`POST /hooks/claude/user-prompt-submit` (`src/app/claude-http-hook.ts`, `src/app/routes/claude-http-hook.ts`) is registered before Hono URL logging and general bearer middleware (mirroring `POST /context`) and returns `404` (`Cache-Control: no-store`) unless explicitly enabled on a loopback-bound service (`RUNIR_HOST` = `127.0.0.1` or `::1`) with `RUNIR_API_KEY` configured:

- `RUNIR_CLAUDE_HTTP_HOOK_ENABLED=1` (unset or `0` disables the route and returns `404`).
- `RUNIR_CLAUDE_HTTP_HOOK_GRANTS` — JSON array of dedicated host-only grant rows (fail-closed startup validation):

| Field | Requirement |
| --- | --- |
| `tokenSha256` | 64-char lowercase hex SHA-256 of a dedicated `rhh_<64-hex>` bearer token. |
| `userId` | Server-bound non-empty trimmed string (`<= 256` chars). |
| `client` | Must equal `"claudecode"`. |
| `provider` | Non-empty trimmed downstream provider string (e.g. `"anthropic"`). |
| `project` | Exact canonical project key (e.g. `"project:north"`); `null` is rejected. |
| `operations` | Must equal `["hook:claude_user_prompt_submit"]`. |
| `expiresAtMs` | Positive safe integer epoch timestamp in milliseconds. |
| `locality` *(optional)* | `"cloud"` (default) or `"same_device"`. |

### Security, event mapping, and bounded retention

- **Credential isolation & collision refusal:** `rhh_*` tokens are rejected on `/hooks/recall`, `/hooks/capture`, `/hooks/session-end`, `/memory/store`, `/memory/search`, `/admin/*` (`401`), `/hooks/maintenance` (`403`), `/context` (`403`), and `/context/passage` (`403`). Symmetrically, `RUNIR_API_KEY`, `rhk_*`, `rst_*`, `rctx_*`, and `rpsg_*` return `401` on `/hooks/claude/user-prompt-submit`. Policy loaders across `/context`, `/context/passage`, `RUNIR_SCOPED_GRANTS`, and `RUNIR_CLAUDE_HTTP_HOOK_GRANTS` bidirectionally reject shared `tokenSha256` hashes and collisions with `RUNIR_API_KEY`, `MAINTENANCE_SECRET`, or `RUNIR_EVIDENCE_SECRET`; malformed `RUNIR_CLAUDE_HTTP_HOOK_GRANTS` while the HTTP hook is disabled never disables peer routes.
- **Loopback & proxy guard:** Non-loopback `RUNIR_HOST` disables startup (`404`); non-loopback sockets or `Forwarded`/`X-Forwarded-For` headers return `403`.
- **Event translation & forged-input refusal:** Requires `Content-Type: application/json`, `hook_event_name === "UserPromptSubmit"`, streamed request body `<= 64 KiB`, and UTF-8 `prompt <= 16 KiB` (`413` above cap). Maps `prompt`, `session_id` (falling back to a sanitized `.jsonl` basename of `transcript_path` without filesystem access), and `cwd -> path`. Rejects missing/wrong `hook_event_name`, malformed JSON, non-string fields, and control characters (`400`), and rejects forged Rúnir identity/control overrides (`userId`, `client`, `provider`, `project`, `projectId`, `projectKey`, `sessionKind`, `hexisDebug`, `disableHexis`, `budgetTokens`, `git*`, `agentId`, `taskId`, etc. -> `403`).
- **Bounded retention & redacted diagnostics:** Extra Claude event fields (`prompt_id`, `permission_mode`, full `transcript_path`) are discarded immediately. Prompt text is stripped from `retrievalStats.recordQuery` and `debugLogger.recallResults`, suppressed from `retrieval_trace.entity_misses` (`suppressEntityMissPersistence: true`), never stored in `retrieval_trace.prompt`, never logged in auth warnings, and never echoed in `503 recall_unavailable` errors (including `embed_error`). `additionalContext` is capped at `64 KiB` (`503 response_too_large`).
- **Skips & mid-flight revocation:** Empty prompts and adaptive skips return `200 {}` with zero retrieval; mid-flight token expiry or revocation withholds `additionalContext` (`401` with redacted warning).

## Sanitized qualification summary (`claude 2.1.352`, NO-GO decision)

Evaluated in isolated disposable homes on Node `v26.13.1`, embedded SurrealDB, local Ollama `nomic-embed-text:v1.5`, loopback mock Anthropic SSE responses, `RUNIR_LLM_BASE_URL=http://127.0.0.1:9`, synthetic North/South fixtures (confirmed by second reads), and `0` active sibling benchmark processes (never port `7700`, owner profiles, or paid inference). Full JSON artifacts are kept in the ignored `.styrir/` workspace.

### Why NO-GO (failed predeclared gates)

1. **Failed parity gate — silent client `401` auth failures:** On expired, wrong, or rotated credentials, the server emits a redacted server-side warning and returns `401` with a redacted `warning` payload, but Claude Code `2.1.352` silently drops non-2xx HTTP hook responses (`clientSurfacedAuthWarningToTurn: false`, `clientWroteRedacted401Log: false`). By contrast, `runir-recall.sh` logs a bearer-redacted `status=401` entry and surfaces a visible one-line warning on the turn.
2. **Failed simplification & migration readiness gate — static URL and no `RUNIR_ENV_FILE`:** On Claude Code `2.1.352`, `type: "http"` `url: "$RUNIR_HTTP_URL"` sent `0` requests (`deliveredNorth: false`), and placing credentials only in `RUNIR_ENV_FILE` produced HTTP `401` (`deliveredNorth: false`) while `runir-recall.sh` recovered North cleanly (`deliveredNorth: true`). Switching the shipped plugin manifest would hardcode a static loopback URL and break `RUNIR_BASE`, `RUNIR_RECALL_URL`, and `RUNIR_ENV_FILE`.

### Verified scenario matrix (1 `UserPromptSubmit` injector per profile)

| Scenario | Command (`runir-recall.sh`) | HTTP (`POST /hooks/claude/user-prompt-submit`) | Result |
| --- | --- | --- | --- |
| Cold start & exact context | `exit 0`, `1` recall, `1` hook block, North + correction, `0` South, `retrieval_trace` & `runir_session` recorded | `exit 0`, `1` recall, `1` hook block, **byte-identical** `additionalContext`, `0` South, `retrieval_trace` & `runir_session` recorded | **PASS** |
| Close (`SessionEnd`) + Resume (`--resume`) | `close 200`, `1` preserved opener + `1` recall, North, `0` South | `close 200`, `1` preserved opener + `1` recall, North, `0` South | **PASS** |
| Real `/compact` + post-compaction recall | `compact` exit `0`, opener saw `["resume","compact"]`, post-compact North (`0` South) | `compact` exit `0`, opener saw `["resume","compact"]`, post-compact North (`0` South) | **PASS** |
| Adaptive skips (`"ok"`, `"/help"`) | `exit 0`, `0` hook blocks, `0` North | `exit 0`, `0` hook blocks, `0` North | **PASS** |
| Repeated identical prompts (2 turns) | `1` call/turn, `1 -> 2` history blocks, `0` double injection | `1` call/turn, `1 -> 2` history blocks, `0` double injection | **PASS** |
| In-session `cwd` change (`north -> north-wt2`) | Same session resumed, wire path switched `north -> north-wt2`, North (`0` South) | Same session resumed, wire `cwd` switched `north -> north-wt2`, North (`0` South) | **PASS** |
| Two concurrent sessions (`Promise.all`) | `2/2` exit `0`, distinct sessions, both North, `0` South | `2/2` exit `0`, distinct sessions, both North, `0` South | **PASS** |
| Missing service, slow timeout, `500`, malformed JSON | `exit 0`, quiet turn continuation, `0` unauthorized context | `exit 0`, quiet turn continuation, `0` unauthorized context | **PASS** |
| Oversize `1.25 MiB` proxy fault | `exit 0`, dropped cleanly (`88,891 B` prompt) | `exit 0`, Claude persisted `2.6 KiB` preview (`91,482 B` prompt; real server caps at `64 KiB`) | **NOTE** |
| Steady-state service restart (same creds) | Resumed same session cleanly, North (`0` South) | Resumed same session cleanly, North (`0` South) | **PASS** |
| Forged inputs & prompt exposure (`GET /hooks/traces` + offline SurrealKV) | `403` on identity/project/proxy spoofs; `0` token leaks; `retrieval_trace` stored prompt as expected | `403`/`400`/`413` on all 12 forged/malformed/oversize controls; `0` canary prompt in logs, admin stats, or SurrealDB `retrieval_trace` (`prompt` & `entity_misses` empty) | **PASS** |
| Wrong/rotated credential (`401`) & recovery | Quiet turn, **surfaced redacted 401 warning + client log**; rotated token recovered | Quiet turn, **0 client warning, 0 client log** (server logged redacted warning); rotated token recovered | **FAIL (Parity)** |
| `$RUNIR_HTTP_URL` & `RUNIR_ENV_FILE` controls | `RUNIR_ENV_FILE` recovered North (`true`) | `$RUNIR_HTTP_URL` sent `0` requests; `RUNIR_ENV_FILE`-only returned `401` (`false`) | **FAIL (Migration)** |
| True HTTP -> Command rollback (same home + service off) | Disabled HTTP route returned `404`; rolled-back home passed cold + warm North turns (`0` South) | Started from live HTTP turn on same home prior to disabling HTTP route | **PASS** |

### Matched 5-stage timings, variance, measured launches, and token cost (`0` sibling contention)

*Measured `UserPromptSubmit` hook processes:* `runir-recall.sh` spawned **`17`** processes per positive turn (`bash: 1`, `python3: 10`, `dirname: 1`, `cat: 1`, `mktemp: 1`, `sed: 1`, `curl: 1`, `rm: 1`), versus **`0`** for the HTTP hook (`SessionStart`/`Stop` lifecycle scripts still run identically on both profiles). *Stage boundaries:* in real-host runs, `conn` spans Claude spawn through `UserPromptSubmit` arrival at proxy (including `SessionStart` opener and Command's pre-curl shell/Python startup), `trans` is proxy body read, `retr` is server auth + parse + `orchestrateRecall` + JSON serialize, `rend` is proxy response write, and `deliv` spans proxy response end to Anthropic `/v1/messages` arrival (including Command's post-curl Python rendering).

| Regime (`N`, `0` misses, `0` timeouts) | Total `p50` / `p95` (ms) | `p95/p50` / `IQR/p50` | `conn` `p50`/`p95` | `trans` `p50`/`p95` | `retr` `p50`/`p95` | `rend` `p50`/`p95` | `deliv` `p50`/`p95` | Hook procs | Est. tok |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Handler Command Cold (`10`)** | `369.92` / `401.41` | `1.09` / `0.02` | `236.58` / `262.96` | `0.07` / `0.08` | `72.22` / `82.76` | `58.37` / `61.88` | — | `17` | `660 B` |
| **Handler HTTP Cold (`10`)** | `69.35` / `81.52` (`-81.3%`) | `1.18` / `0.22` | `0.50` / `0.76` | `0.05` / `0.07` | `68.43` / `80.72` | `0.25` / `0.42` | — | `0` | `652 B` |
| **Handler Command Warm (`30`)** | `368.05` / `384.57` | `1.04` / `0.03` | `236.77` / `246.15` | `0.07` / `0.08` | `72.09` / `80.83` | `58.90` / `65.11` | — | `17` | `660 B` |
| **Handler HTTP Warm (`30`)** | `72.24` / `86.07` (`-80.4%`) | `1.19` / `0.13` | `0.46` / `0.71` | `0.05` / `0.07` | `71.45` / `85.24` | `0.24` / `0.37` | — | `0` | `652 B` |
| **Real `claude -p` Command Cold (`10`)** | `710.53` / `728.40` | `1.03` / `0.02` | `576.00` / `590.71` | `0.07` / `0.07` | `64.68` / `77.94` | `0.06` / `0.07` | `67.68` / `72.56` | `17` | `22,392` |
| **Real `claude -p` HTTP Cold (`10`)** | `400.23` / `415.68` (`-43.7%`) | `1.04` / `0.04` | `323.43` / `340.12` | `0.07` / `0.08` | `61.94` / `67.91` | `0.05` / `0.07` | `12.10` / `12.60` | `0` | `22,392` |
| **Real `claude --resume` Command Warm Equal-Depth (`10`)** | `778.75` / `799.20` | `1.03` / `0.02` | `619.00` / `642.40` | `0.06` / `0.07` | `80.45` / `97.51` | `0.06` / `0.07` | `73.56` / `77.56` | `17` | `22,637` |
| **Real `claude --resume` HTTP Warm Equal-Depth (`10`)** | `440.69` / `463.18` (`-43.4%`) | `1.05` / `0.04` | `353.91` / `369.31` | `0.08` / `0.08` | `70.96` / `92.31` | `0.06` / `0.06` | `12.15` / `13.29` | `0` | `22,637` |
| **Real `claude --resume` Command Warm Sequential (`10`)** | `791.83` / `830.65` | `1.05` / `0.05` | `630.38` / `656.69` | `0.06` / `0.07` | `80.97` / `99.40` | `0.05` / `0.06` | `76.29` / `86.22` | `17` | `23,736` |
| **Real `claude --resume` HTTP Warm Sequential (`10`)** | `453.45` / `477.67` (`-42.7%`) | `1.05` / `0.07` | `360.74` / `380.86` | `0.07` / `0.08` | `80.21` / `93.91` | `0.06` / `0.07` | `12.94` / `13.27` | `0` | `23,736` |

*Variance & warm-resume note:* All runs passed `warm p95/p50 <= 2.5` and `cold IQR/p50 <= 0.5` with tight stability (`p95/p50` `1.03–1.19`, `IQR/p50` `0.02–0.22`). Resumed turns reproduce Claude CLI's `--resume` startup overhead on both profiles (`conn` rises `+43.0 ms` on Command and `+30.5 ms` on HTTP from cold to 1-turn equal-depth, plus `+11.4 ms` / `+6.8 ms` across 10 sequential turns), while HTTP retains a `~42–44%` end-to-end advantage (`~80–81%` at the handler boundary) with identical prompt token cost (`22,392` cold, `22,637` equal-depth warm, `23,736` sequential warm).

## Rollback and future supported-version migration

- **Service rollback:** Unset `RUNIR_CLAUDE_HTTP_HOOK_ENABLED` (or set `0`) and restart; `POST /hooks/claude/user-prompt-submit` returns `404` while `/hooks/recall` (`rhk_*`), `/context` (`rctx_*`), and owner `RUNIR_API_KEY` workflows remain intact.
- **Host rollback:** Keep or restore the shipped `plugins/runir-claudecode/hooks/hooks.json` (`UserPromptSubmit` -> `${CLAUDE_PLUGIN_ROOT}/hooks/runir-recall.sh`), remove any ad-hoc `type: "http"` `UserPromptSubmit` entry from `~/.claude/settings.json` so only one injector runs, and verify a cold and warm turn recover project memory.
- **Prerequisites before any future removal of `runir-recall.sh`:**
  1. Require a minimum Claude Code version that (a) surfaces non-2xx HTTP hook auth warnings visibly without leaking bearer tokens, and (b) supports dynamic URL configuration (`RUNIR_BASE` / `RUNIR_RECALL_URL`) and explicit scoped env-file workflows.
  2. Ship an opt-in release with mutually exclusive selection (never two active `UserPromptSubmit` injectors), verify cold/warm rollback across supported Claude Code versions, and announce deprecation for at least one minor plugin release before retiring `runir-recall.sh`.
