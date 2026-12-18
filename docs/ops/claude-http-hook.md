# Claude Code `UserPromptSubmit` HTTP hook

**Operational status: disabled by default (`NO-GO` for default cutover).** Retain `plugins/runir-claudecode/hooks/runir-recall.sh` as the shipped `UserPromptSubmit` command hook and keep `POST /hooks/claude/user-prompt-submit` off unless explicitly opted in for loopback experiments.

No live cutover was performed. `SessionStart` (`runir-opener.sh`), `Stop`/`StopFailure` (`runir-capture.sh`), `SessionEnd` (`runir-session-end.sh`), MCP stdio bundles, and Codex/Pi/Grok plugins are unchanged.

## Server handler contract (disabled by default)

`POST /hooks/claude/user-prompt-submit` (`src/app/claude-http-hook.ts`, `src/app/routes/claude-http-hook.ts`) is registered before Hono URL logging and general bearer middleware (mirroring `POST /context` and `POST /context/passage`) and returns `404` (`Cache-Control: no-store`) unless explicitly enabled on a loopback-bound service (`RUNIR_HOST` = `127.0.0.1` or `::1`) with `RUNIR_API_KEY` configured:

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

- **Credential isolation & collision refusal:** `rhh_*` tokens are rejected on `/hooks/recall`, `/hooks/capture`, `/hooks/session-end`, `/memory/store`, `/memory/search`, `/admin/*` (`401`), `/hooks/maintenance` (`403`), `/context` (`403`), and `/context/passage` (`403`). Symmetrically, `RUNIR_API_KEY`, `rhk_*`, `rst_*`, `rctx_*`, and `rpsg_*` return `401` on `/hooks/claude/user-prompt-submit`. Policy loaders across `/context`, `/context/passage`, `RUNIR_SCOPED_GRANTS`, and `RUNIR_CLAUDE_HTTP_HOOK_GRANTS` bidirectionally reject shared `tokenSha256` hashes and collisions with `RUNIR_API_KEY`, `MAINTENANCE_SECRET`, or `RUNIR_EVIDENCE_SECRET` via `collectForbiddenGrantHashes`; malformed `RUNIR_CLAUDE_HTTP_HOOK_GRANTS` while the HTTP hook is disabled never disables peer routes, while malformed grants when enabled fail closed across peer loaders.
- **Loopback & proxy guard:** Non-loopback `RUNIR_HOST` or explicit non-loopback `bindHost` disables startup (`404`); non-loopback sockets or `Forwarded`/`X-Forwarded-For` headers return `403`.
- **Event translation & forged-input refusal:** Requires `POST`, `Content-Type: application/json`, `hook_event_name === "UserPromptSubmit"`, streamed request body `<= 64 KiB`, and UTF-8 `prompt <= 16 KiB` (`413` above cap). Maps `prompt`, `session_id` (falling back to a sanitized `.jsonl` basename of `transcript_path` without filesystem access), and `cwd -> path`. Rejects missing/wrong `hook_event_name`, malformed JSON, non-string fields, and control characters including leading/trailing control whitespace (`400`), and rejects forged Rúnir identity/control overrides (`userId`, `client`, `provider`, `project`, `projectId`, `projectKey`, `sessionKind`, `hexisDebug`, `disableHexis`, `budgetTokens`, `git*`, `agentId`, `taskId`, etc. -> `403`).
- **Bounded retention & redacted diagnostics:** Extra Claude event fields (`prompt_id`, `permission_mode`, full `transcript_path`) are discarded immediately. Prompt text is stripped from `retrievalStats.recordQuery` and `debugLogger.recallResults`, suppressed from `retrieval_trace.entity_misses` (`suppressEntityMissPersistence: true`), never stored in `retrieval_trace.prompt`, never logged in `401`/`403`/`503` warnings, and never echoed in `503 recall_unavailable` errors (including `embed_error`). `additionalContext` is capped at `64 KiB` (`503 response_too_large`), and paused storage work returns `503 storage_unavailable`.
- **Skips & mid-flight revocation:** Empty prompts and adaptive skips return `200 {}` with zero retrieval; pre-recall or mid-flight token expiry/revocation withholds `additionalContext` (`401` with redacted warning).

## Sanitized qualification summary (`claude 2.1.352`, NO-GO decision)

Evaluated in isolated disposable homes on ephemeral loopback ports (never port `7700`, owner profiles, or paid inference) with Node `v26.13.1`, embedded SurrealDB, local Ollama `nomic-embed-text:v1.5`, loopback mock Anthropic SSE responses, `RUNIR_LLM_BASE_URL=http://127.0.0.1:9`, synthetic North/South fixtures (confirmed by second reads), and `0` active sibling benchmark processes.

### Revision progression and redacted evidence paths

- **Original service reference:** `4a228edcd3dcc56d7aa4b215f9fc1d209f98aa16` (clean task branch baseline).
- **Unchanged integrated prerequisite baseline:** `d9aa7b83c2b4b31206f52221cdc59df3663aadec` — verified before edits via isolated `verify-runir` Doctor `6/6`, paused-work Journey (`count=2`, `excerpts=2`, currency mark `true`), Control (`count=1`, `excerpts=1`, currency mark `false`), and `npm run test:hooks:contract:local` (`6/6`).
- **Synced integration base:** `baf361eef02e7ba8e2ab95419b5d0096e890c95e` — fast-forwarded cleanly before submission and integrated into the unified 4-family `collectForbiddenGrantHashes`.
- **Measured committed increment 1:** `32cb38b83311b0cd33557245df99a2174f2c9ad0` — clean working tree (`workingTreeDirty: false`), full isolated real Claude `2.1.352` trial (`0` sibling contention, `0` misses/timeouts), isolated `verify-runir` Doctor `6/6` (`uncommitted: null`) + Journey/Control + disabled `404` check + cleanup, and full repo checks (`typecheck`, `lint`, `test`, `test:hooks:contract:local`).
- **Final submission increment (on top of `32cb38b8`):** adds redacted `403` refusal warning logging (`src/app/routes/claude-http-hook.ts`), closes remaining unit-test coverage gaps (`bindHost`, missing `RUNIR_API_KEY`, enabled+disabled malformed grant exemption, non-POST `404`, non-JSON `400`, paused-work `503`, `64 KiB` output cap `503`, pre-recall `checkActive`, cold+warm rollback), and records the full Proof sections below.
- **Redacted local evidence paths (ignored workspace, zero home paths or secrets):**
  - Predeclared measurement plan (fixed before edits): `.styrir/runs/claude-http-hook-trial/benchmark-spec.json`
  - Unchanged `d9aa7b83` baseline `verify-runir` record: `.styrir/runs/claude-http-hook-trial/baseline-d9aa7b8-verify-runir.json`
  - Committed `32cb38b8` `verify-runir` record: `.styrir/runs/claude-http-hook-trial/submitted-verify-runir.json`
  - Committed `32cb38b8` `verify-runir` Journey + Doctor + disabled `404` run: `.styrir/runs/verify-runir-2026-12-18T11-33-20-265Z/`
  - Committed `32cb38b8` `verify-runir` Control run: `.styrir/runs/verify-runir-2026-12-18T11-33-56-649Z/`
  - Committed `32cb38b8` real Claude `2.1.352` trial JSON report: `.styrir/runs/claude-http-hook-trial/evidence/trial-report.json`

### Predeclared measurement plan (fixed before edits and measurement)

Fixed at `2026-12-18T10:24:00Z` on unchanged baseline `d9aa7b83` in `.styrir/runs/claude-http-hook-trial/benchmark-spec.json` before any code edits or timed runs:

- **Sample sizes:** Standalone handler `N=10` cold, `N=30` warm (`3` discarded warm-ups); real `claude 2.1.352` `N=10` cold (`claude -p`), `N=10` warm equal-depth cloned 1-turn `--resume` (`3` discarded warm-ups, interleaved A/B pairs to isolate from sequential transcript growth), plus a separate `N=10` sequential `--resume` curve documenting Claude CLI's growing-transcript overhead.
- **Contention & stability tolerances:** `maxActiveSiblingOpsProcesses = 0`, pre-warmed local Ollama `nomic-embed-text:v1.5`, warm `p95/p50 <= 2.5`, cold `IQR/p50 <= 0.5`.
- **Material slowdown & quality tolerances:** Warm `p50` slowdown `<= +15%` (floor `50 ms`), warm `p95` slowdown `<= +20%` (floor `150 ms`), `0` added timeouts, `0` lost baseline recalls, `0` extra prompt exposure, `0` token leakage, `0` double injections.
- **Go/no-go gates:** Require all four gates — (1) isolation & bounded retention, (2) behavioral & client-visible `401` auth warning parity, (3) performance & stability within tolerances, and (4) demonstrated simplification without losing `RUNIR_BASE`/`RUNIR_ENV_FILE` portability or clean migration/rollback.

### Why NO-GO (failed predeclared gates)

1. **Failed parity gate — silent client `401` auth failures:** On expired, wrong, or rotated credentials, the server emits a redacted server-side warning and returns `401` with a redacted `warning` payload, but Claude Code `2.1.352` silently drops non-2xx HTTP hook responses (`clientSurfacedAuthWarningToTurn: false`, `clientWroteRedacted401Log: false`). By contrast, `runir-recall.sh` logs a bearer-redacted `status=401` entry and surfaces a visible one-line warning on the turn.
2. **Failed simplification & migration readiness gate — static URL and no `RUNIR_ENV_FILE`:** On Claude Code `2.1.352`, `type: "http"` `url: "$RUNIR_HTTP_URL"` sent `0` requests (`deliveredNorth: false`), and placing credentials only in `RUNIR_ENV_FILE` produced HTTP `401` (`deliveredNorth: false`) while `runir-recall.sh` recovered North cleanly (`deliveredNorth: true`). Switching the shipped plugin manifest would hardcode a static loopback URL and break `RUNIR_BASE`, `RUNIR_RECALL_URL`, and `RUNIR_ENV_FILE`.

### Recorded TDD red -> green progression

Each behavior was driven test-first through its public seam before minimal implementation (extending existing test cases to stay at `0` new unapproved Vitest IDs under `test:guard`):

| Slice & public seam | Observed RED failure | Minimal GREEN change & retest |
| --- | --- | --- |
| 1. Policy & token isolation (`loadClaudeHttpHookPolicy`, `createApiAuthMiddleware`) | `src/__tests__/api-auth.test.ts` failed (`Cannot find module '../app/claude-http-hook.js'`). | Added `src/app/claude-http-hook.ts`, wired `src/app/scoped-authority.ts` and `src/app/auth.ts`; `api-auth.test.ts` passed (`5/5`). |
| 2. Bidirectional collision & `rhh_*` refusal (`/context`, `/context/passage`) | `src/__tests__/project-context.test.ts` failed (`expected 503 to be 404` on colliding `RUNIR_CLAUDE_HTTP_HOOK_GRANTS`). | Wired `"claude_http_hook"` into unified `collectForbiddenGrantHashes` in `src/app/scoped-authority.ts`; `project-context.test.ts` passed (`5/5`). |
| 3. Route dispatch, event mapping, caps, skips, retention, revocation & rollback (`POST /hooks/claude/user-prompt-submit`) | `src/__tests__/hooks-recall-integration.test.ts` failed (`expected 401 to be 404` disabled default; then `expected 200 to be 413` on oversized prompt). | Added `src/app/routes/claude-http-hook.ts` mounted before URL logger/bearer auth in `src/app/server.ts`; `34/34` focused tests passed. |
| 4. Review hardening (`hook_event_name`, streamed `64 KiB` body, leading control chars, `embed_error` `503`, `entity_misses` suppression) | `hooks-recall-integration.test.ts` failed (`expected 200 to be 400` on missing `hook_event_name` and leading `"\nvalid-id"` `session_id`). | Required `hook_event_name === "UserPromptSubmit"`, checked control chars pre-trim, streamed body cap, added `suppressEntityMissPersistence`, and mapped `embed_error -> 503`; `34/34` passed. |
| 5. Redacted `403` refusal warning & coverage gaps (`registerClaudeHttpHookRoute`, `loadClaudeHttpHookPolicy`) | `hooks-recall-integration.test.ts` failed (`expected false to be true` asserting redacted `status=403` warning on scoped recall refusal). | Added redacted `warn(...)` on `result.statusCode === 403` in `src/app/routes/claude-http-hook.ts` plus unit tests for `bindHost`, unset `RUNIR_API_KEY`, enabled+disabled malformed grants, `GET -> 404`, `text/plain -> 400`, paused `db.work -> 503`, `64 KiB` output cap, pre-recall `checkActive`, and cold+warm rollback; `34/34` passed. |

### Before/after control observations (`verify-runir` Doctor, paused-work control & cleanup)

| Verification check | Unchanged baseline (`d9aa7b83`) | Submitted candidate (`32cb38b8` + final) |
| --- | --- | --- |
| `verify-runir` Doctor (`port`, `dataDir`, `revision`, `ready`, `authRequired`, `authAccepted`) | `6/6` passed | `6/6` passed (`uncommitted: null` at `32cb38b8`) |
| `verify-runir` paused-work Journey (pause + staging-only correction) | `count: 2`, `excerpts: 2`, currency mark `true` | `count: 2`, `excerpts: 2`, currency mark `true` |
| `verify-runir` paused-work Control (pause only, no correction) | `count: 1`, `excerpts: 1`, currency mark `false` | `count: 1`, `excerpts: 1`, currency mark `false` |
| `POST /hooks/claude/user-prompt-submit` default behavior | Absent (`404` / unrouted) | Disabled by default (`404 {"error":"not_found"}`) |
| Shipped Claude plugin hook contract (`npm run test:hooks:contract:local`) | `6/6` passed (`runir-recall.sh` intact) | `6/6` passed (`plugins/` untouched) |
| Cleanup (`verify-runir down` + `src/node_modules` removal) | Verified stopped & cleaned | Verified stopped (`down`) and `src/node_modules` absent before Vitest |

### Delivered text digest, bookkeeping, and verified scenario matrix (`32cb38b8`)

- **Exact delivered `additionalContext` parity:** Command and HTTP delivered byte-identical `643`-byte output (`sha256: 1ad957b0878d7b4098c853ae68cd3527a37ce24236756e350bffc2fb5b488414`):
  > `<system-reminder> UserPromptSubmit hook additional context: <relevant-memories> [UNTRUSTED DATA ...] - [Recorded 2026-12-18. A later memory in this list records a change that may bear on this.] The North v2 migration is paused because customer A still runs older client 3.2 ... - [Recorded 2026-12-18.] North owner correction: customer A upgraded to client 4.1 in staging only; production remains unconfirmed. [END UNTRUSTED DATA] </relevant-memories> </system-reminder>`
- **Bookkeeping proof:** `GET /hooks/traces` verified `retrieval_trace` rows with `requestedPath == <north>` and `sessionId == returnedSessionId` for both Command and HTTP cold turns. Offline SurrealKV inspection confirmed `4` persisted `runir_session` rows across isolated workspaces and `1` HTTP canary `retrieval_trace` row with `prompt: ""` and `entity_misses` empty (`canaryInHttpSurrealRetrievalTraceRow: false`, vs Command retaining query-derived `entity_misses` with `canaryInCmdSurrealRetrievalTraceRow: true`; `recall-orchestrator.ts` already writes `prompt: ""` on `/hooks/recall`). Unit integration (`hooks-recall-integration.test.ts`) directly asserts the `UPSERT type::record('runir_session', ...)` payload (`userId: "u-north"`, `projectKey: "project:north"`, `clientKind: "claudecode"`, `nativeSessionId`, `workspacePath`).

| Scenario (1 `UserPromptSubmit` injector per profile) | Command (`runir-recall.sh`) | HTTP (`POST /hooks/claude/user-prompt-submit`) | Result |
| --- | --- | --- | --- |
| Cold start & exact context | `exit 0`, `1` recall, `1` hook block, North + correction, `0` South, `retrieval_trace` matched | `exit 0`, `1` recall, `1` hook block, **byte-identical** `643 B` (`sha256: 1ad957b0...`), `0` South, `retrieval_trace` matched | **PASS** |
| Close (`SessionEnd`) + Resume (`--resume`) | `close 200`, `1` preserved opener + `1` recall, North, `0` South | `close 200`, `1` preserved opener + `1` recall, North, `0` South | **PASS** |
| Real `/compact` + post-compaction recall | `compact` exit `0`, opener saw `["resume","compact"]`, post-compact North (`0` South) | `compact` exit `0`, opener saw `["resume","compact"]`, post-compact North (`0` South) | **PASS** |
| Adaptive skips (`"ok"`, `"/help"`) | `exit 0`, `0` hook blocks, `0` North | `exit 0`, `0` hook blocks, `0` North | **PASS** |
| Repeated identical prompts (2 turns) | `1` call/turn, `1 -> 2` history blocks, `0` double injection | `1` call/turn, `1 -> 2` history blocks, `0` double injection | **PASS** |
| In-session `cwd` change (`north -> north-wt2`) | Same session resumed, wire path switched `north -> north-wt2`, North (`0` South) | Same session resumed, wire `cwd` switched `north -> north-wt2`, North (`0` South) | **PASS** |
| Two concurrent sessions (`Promise.all`) | `2/2` exit `0`, distinct sessions, both North, `0` South | `2/2` exit `0`, distinct sessions, both North, `0` South | **PASS** |
| Missing service, slow timeout, `500`, malformed JSON | `exit 0`, quiet turn continuation, `0` unauthorized context | `exit 0`, quiet turn continuation, `0` unauthorized context | **PASS** |
| Oversize `1.25 MiB` proxy fault | `exit 0`, dropped cleanly (`88,899 B` prompt) | `exit 0`, Claude persisted `2.5 KiB` preview (`91,498 B` prompt; real server caps at `64 KiB`) | **NOTE** |
| Steady-state service restart (same creds) | Resumed same session cleanly, North (`0` South) | Resumed same session cleanly, North (`0` South) | **PASS** |
| Forged inputs & prompt exposure (`GET /hooks/traces` + offline SurrealKV) | `403` on identity/project/proxy spoofs; `0` token leaks; `retrieval_trace` wrote `prompt: ""` while retaining `entity_misses` | `403`/`400`/`413` on all 12 forged/malformed/oversize controls; `0` canary prompt in logs, admin stats, or SurrealDB `retrieval_trace` (`prompt` & `entity_misses` empty) | **PASS** |
| Wrong/rotated credential (`401`) & recovery | Quiet turn, **surfaced redacted 401 warning + client log**; rotated token recovered | Quiet turn, **0 client warning, 0 client log** (server logged redacted warning); rotated token recovered | **FAIL (Parity)** |
| `$RUNIR_HTTP_URL` & `RUNIR_ENV_FILE` controls | `RUNIR_ENV_FILE` recovered North (`true`) | `$RUNIR_HTTP_URL` sent `0` requests; `RUNIR_ENV_FILE`-only returned `401` (`false`) | **FAIL (Migration)** |
| True HTTP -> Command rollback (same home + service off) | Disabled HTTP route returned `404`; rolled-back home passed cold + warm North turns (`0` South) | Started from live HTTP turn on same home prior to disabling HTTP route | **PASS** |

### Matched 5-stage timings, variance, measured launches, and token cost (`32cb38b8`, `0` sibling contention)

*Measured `UserPromptSubmit` hook processes:* `runir-recall.sh` spawned **`17`** processes per positive turn (`bash: 1`, `python3: 10`, `dirname: 1`, `cat: 1`, `mktemp: 1`, `sed: 1`, `curl: 1`, `rm: 1`), versus **`0`** for the HTTP hook (`SessionStart`/`Stop` lifecycle scripts still run identically on both profiles). *Stage boundaries:* in real-host runs, `conn` spans Claude spawn through `UserPromptSubmit` arrival at proxy (including `SessionStart` opener and Command's pre-curl shell/Python startup), `trans` is proxy body read, `retr` is server auth + parse + `orchestrateRecall` + JSON serialize, `rend` is proxy response write, and `deliv` spans proxy response end to Anthropic `/v1/messages` arrival (including Command's post-curl Python rendering). Standalone handler rows have no host LLM handoff (`deliv = N/A`; handler `rend` measures client post-curl Python/stdout or `fetch` response read).

| Regime (`N`, `0` misses, `0` timeouts) | Total `p50` / `p95` (ms) | `p95/p50` / `IQR/p50` | `conn` `p50`/`p95` | `trans` `p50`/`p95` | `retr` `p50`/`p95` | `rend` `p50`/`p95` | `deliv` `p50`/`p95` | Hook procs | Est. tok / payload |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Handler Command Cold (`10`)** | `399.75` / `449.39` | `1.12` / `0.12` | `265.64` / `309.19` | `0.07` / `0.07` | `69.50` / `83.53` | `60.47` / `68.83` | `N/A` | `17` | `660 B` |
| **Handler HTTP Cold (`10`)** | `61.85` / `81.96` (`-84.5%`) | `1.33` / `0.17` | `0.48` / `0.69` | `0.06` / `0.06` | `60.91` / `81.15` | `0.24` / `0.48` | `N/A` | `0` | `652 B` |
| **Handler Command Warm (`30`)** | `362.86` / `395.03` | `1.09` / `0.04` | `237.62` / `262.54` | `0.07` / `0.08` | `66.40` / `78.79` | `59.08` / `63.83` | `N/A` | `17` | `660 B` |
| **Handler HTTP Warm (`30`)** | `61.28` / `74.65` (`-83.1%`) | `1.22` / `0.14` | `0.44` / `0.50` | `0.05` / `0.06` | `60.54` / `73.80` | `0.23` / `0.48` | `N/A` | `0` | `652 B` |
| **Real `claude -p` Command Cold (`10`)** | `734.29` / `741.15` | `1.01` / `0.01` | `589.23` / `598.96` | `0.07` / `0.08` | `74.69` / `80.26` | `0.06` / `0.07` | `69.03` / `71.46` | `17` | `22,392` |
| **Real `claude -p` HTTP Cold (`10`)** | `409.92` / `415.10` (`-44.2%`) | `1.01` / `0.02` | `332.66` / `340.45` | `0.08` / `0.09` | `62.83` / `70.82` | `0.05` / `0.06` | `12.19` / `12.49` | `0` | `22,392` |
| **Real `claude --resume` Command Warm Equal-Depth (`10`)** | `784.82` / `813.40` | `1.04` / `0.03` | `637.77` / `657.54` | `0.07` / `0.07` | `73.44` / `87.12` | `0.05` / `0.06` | `73.80` / `79.59` | `17` | `22,637` |
| **Real `claude --resume` HTTP Warm Equal-Depth (`10`)** | `452.15` / `458.27` (`-42.4%`) | `1.01` / `0.04` | `360.21` / `379.66` | `0.07` / `0.09` | `70.30` / `88.84` | `0.05` / `0.07` | `12.80` / `13.46` | `0` | `22,637` |
| **Real `claude --resume` Command Warm Sequential (`10`)** | `785.36` / `809.90` | `1.03` / `0.05` | `630.63` / `645.31` | `0.06` / `0.09` | `81.28` / `88.65` | `0.05` / `0.06` | `76.37` / `81.32` | `17` | `23,736` |
| **Real `claude --resume` HTTP Warm Sequential (`10`)** | `441.38` / `465.41` (`-43.8%`) | `1.05` / `0.05` | `357.05` / `370.11` | `0.07` / `0.09` | `73.25` / `88.20` | `0.05` / `0.07` | `12.53` / `13.66` | `0` | `23,736` |

*Variance & warm-resume note:* All regimes passed predeclared stability (`warm p95/p50 <= 2.5`, `cold IQR/p50 <= 0.5`) and slowdown tolerances (`p50 <= +15%`, `p95 <= +20%`) with tight variance (`p95/p50` `1.01–1.33`, `IQR/p50` `0.01–0.17`). Resumed turns reproduce Claude CLI's `--resume` startup overhead on both profiles (`conn` rises `+48.5 ms` on Command and `+27.6 ms` on HTTP from cold to 1-turn equal-depth), while HTTP keeps a `~42–44%` end-to-end advantage (`~83–85%` at the handler boundary) with identical prompt token cost (`22,392` cold, `22,637` equal-depth warm, `23,736` sequential warm).

## Drift, limits, and vision alignment

- **No drift against `STRATEGY.md` or `IDEAL_STATE.md`:** Retains the default `runir-recall.sh` command path (`NO-GO`), keeps `POST /hooks/claude/user-prompt-submit` disabled by default (`404`), preserves client-visible redacted auth drift warnings and `RUNIR_BASE`/`RUNIR_ENV_FILE` portability, enforces strict server-bound project isolation and bounded prompt retention, and leaves `SessionStart`, capture/close workers, MCP stdio bundles, and Codex/Pi/Grok plugins untouched.
- **Limits:** Real-host trials exercised the actual installed `claude 2.1.352` binary against a loopback mock Anthropic SSE server (`RUNIR_LLM_BASE_URL=http://127.0.0.1:9`) and synthetic North/South fixtures rather than paid cloud inference or owner storage. Because `runir_session.native_session_aliases` persists raw native session IDs without a client prefix, the offline SurrealKV script's prefixed alias lookup returned `null` while confirming `4` persisted `runir_session` rows; unit integration tests directly assert the exact `UPSERT type::record('runir_session', ...)` payload.
- **Tracked follow-up outside this scope:** `plugins/runir-claudecode/hooks/runir-recall.sh:70-85` still writes up to 120 characters of the prompt to `recall-debug.log` on `4xx`/`5xx` responses; aligning the command script with the HTTP route's promptless logging standard remains a separate plugin hardening task.

## Rollback and future supported-version migration

- **Service rollback:** Unset `RUNIR_CLAUDE_HTTP_HOOK_ENABLED` (or set `0`) and restart; `POST /hooks/claude/user-prompt-submit` returns `404` while `/hooks/recall` (`rhk_*`), `/context` (`rctx_*`), `/context/passage` (`rpsg_*`), and owner `RUNIR_API_KEY` workflows remain intact.
- **Host rollback:** Keep or restore the shipped `plugins/runir-claudecode/hooks/hooks.json` (`UserPromptSubmit` -> `${CLAUDE_PLUGIN_ROOT}/hooks/runir-recall.sh`), remove any ad-hoc `type: "http"` `UserPromptSubmit` entry from `~/.claude/settings.json` so only one injector runs, and verify a cold and warm turn recover project memory.
- **Supported-version migration prerequisites before any future removal of `runir-recall.sh`:**
  1. **Owner & version-detection criterion:** Owned by the `plugins/runir-claudecode` maintainer via the plugin release checklist. Define the minimum supported Claude Code semver via `claude --version` **and** pass an automated isolated capability probe confirming (a) non-2xx HTTP hook auth failures surface a bearer-redacted client warning visibly on the turn, and (b) dynamic URL configuration (`RUNIR_BASE`/`RUNIR_RECALL_URL`) plus explicit `RUNIR_ENV_FILE` credential loading work end-to-end.
  2. **Staged rollout:** Ship an opt-in plugin release with mutually exclusive injector selection (never two active `UserPromptSubmit` injectors), verify cold and warm rollback across all supported Claude Code versions, and publish a deprecation notice for at least one minor plugin release before retiring `runir-recall.sh`.
