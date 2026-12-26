# Rúnir Pi plugin

## Purpose

Product-shipped Pi extension for Rúnir memory (recall/capture + OM lanes). Thin HTTP client only.

## Ownership

- `extensions/runir-memory.ts` — global Rúnir memory integration for Pi lifecycle recall/capture, the OM compaction-projection lanes (`pre_compaction` / `post_compaction_validation`), the `runir_recall` + `runir_store` LLM tools, `/runir remember`, plus `/runir` inspector and `/om:*` command UI.
- `mcp/runir-mcp.mjs` — byte-identical bundled stdio MCP adapter built from `src/mcp/` via `npm run build:runir-mcp` (same artifact as Claude Code and Codex) for opt-in scoped `runir_context`, `runir_source`, `runir_session_search`, `runir_session_read`, and `runir_store`.
- `skills/runir-search/SKILL.md` — packaged Pi skill registered in `package.json` (`"skills": ["./skills"]`) for scoped Rúnir MCP and separate `minni` desktop discovery.

Configure opt-in MCP servers in Pi's built-in `~/.pi/agent/mcp.json` (or `.pi/mcp.json`) with `exposure: "direct"`; `pi-mcp-adapter` / `~/.config/mcp/mcp.json` remains an optional legacy alternative.

## Local Contracts

- This package is the Rúnir Pi client only. Other Pi tools stay outside this product repo.
- Rúnir defaults for local daily-driver use:
  - `RUNIR_BASE=http://127.0.0.1:7700`
  - `RUNIR_USER_ID=<your-user-id>` (required; no default tenant)
  - `RUNIR_HOOK_TOKEN` (`rhk_<64-hex>`) for lifecycle hooks + OM lanes and `RUNIR_STORE_TOKEN` (`rst_<64-hex>`) for explicit `runir_store` / `/runir remember` are read from process env first, then from an explicitly configured `RUNIR_ENV_FILE` (never defaults to a service checkout `.env`, never falls back to owner `RUNIR_API_KEY`); never store credentials in this package. Pi's own `RUNIR_PI_HOOK_TOKEN` / `RUNIR_PI_STORE_TOKEN` win over the shared names whenever set (env or `RUNIR_ENV_FILE`), so a shell profile exporting another agent's token cannot reach Pi; a malformed Pi value is refused, never replaced by the shared one; status and errors name the variable, never the token. The bundled MCP store applies the same rule only when `RUNIR_CLIENT=pi`.
  - Per-turn capture timeout defaults to 45 seconds (`RUNIR_CAPTURE_TIMEOUT_MS=45000`) because live `/hooks/capture` extraction can exceed 10 seconds even when the local service and SurrealDB are healthy.
  - Footer status uses the `ᚱ` rune without memory counts: `ᚱ ready`, `ᚱ /runir`, `ᚱ skip`, `ᚱ err /runir`.
  - Memory counts/content, request durations, and opt-in nested timing breakdowns are visible only from `/runir`, `/runir:last`, `/runir:session`, `/runir:captures`, `/runir:errors`, and `/om:view`; `/runir:debug on|off` toggles debug capture timing breakdowns in capture entries; automatic recall must not emit visible `[runir]` chat messages.
- OM banded compaction trigger:
  - Bands evaluate RAW `ctx.getContextUsage().percent` on `turn_end` (Pi does not expose reserveTokens/usable-context to extensions), each with a once-per-crossing latch that re-arms below the threshold or after any compaction: soft `RUNIR_OM_SOFT_PERCENT=55` (full-branch capture flush — inherits the old single-threshold lane, NOT gated by `RUNIR_OM_DISABLED`; legacy `RUNIR_PRECOMPACT_PERCENT` overrides it), plan `RUNIR_OM_PLAN_PERCENT=70` (prepares a `pre_compaction` projection for the summarizer; success-only disarm with `RUNIR_OM_PLAN_RETRY_MS=60000` cooldown), forced `RUNIR_OM_FORCED_PERCENT=85` OR `RUNIR_OM_FORCED_TOKEN_CEILING=200000` tokens (absolute backstop for huge windows).
  - The forced band ARMS on `turn_end` but EXECUTES at `agent_end`: `ctx.compact()` aborts in-flight agent operations and `turn_end` fires mid-run inside tool loops. Mid-run overflow is left to Pi's native auto-compaction. Execution refreshes the prepared projection if older than `RUNIR_OM_PREPARED_FRESH_MS=120000` (reusing an in-flight plan fetch), then compacts with the projection as summarizer focus behind an ignore-embedded-instructions hygiene line — or without one on honest empty. A `compactGuardSince` timestamp (any pending/observed compaction; expires after `RUNIR_OM_COMPACT_PENDING_TTL_MS=120000`) prevents overlap.
  - The prepared slot is separate from the injection slot (staging it there would inject without a compaction); it is generation-guarded and dropped on `session_start`/`session_compact`. Band ordering: only plan < forced is enforced (soft is independent — legacy 75 above plan 70 is valid); invalid configs warn and use defaults.
- OM recall bridge: `/om:recall <id> [lineage]` and the `runir_recall(id, lineage?)` LLM tool expand stored ids over owner-only routes (`GET /memory/get` + `GET /memory/lineage`; `userId` always explicit; no `/memory/think` or `/memory/search`). Kept registered but disabled by default on scoped agent environments under same-uid shell trust (`RUNIR_PI_OWNER_ID_READ=1` + process-env owner `RUNIR_API_KEY` opt-in required; never reads `RUNIR_ENV_FILE`, never accepts `rhk_`/`rst_`/`rctx_` tokens). When enabled, a get-404 always consults lineage before reporting not-found, chain states are labeled CURRENT vs stale, tool THROWS on infra failures, command is fail-soft, and retrieved text is wrapped in the UNTRUSTED-data envelope.
- Explicit remember: `runir_store(text, scope?, replaces?)` and `/runir remember <text>` POST `/memory/store` only (thin client — no extraction/tags/metadata). Explicit path requires non-empty `RUNIR_USER_ID` + scoped `RUNIR_STORE_TOKEN` (`rst_<64-hex>`, never `RUNIR_API_KEY`, no default tenant). Default scope `user`; `scope=session` requires a real session-file id (`getRealSessionId` — never `pi-default`) and is rejected with `403` by scoped-auth `rst_` grants. Outcomes formatted honestly (`create`/`skip`/`merge-update`/`supersede`), each requiring a non-empty `id`. Tool THROWS on validation/infra with redacted error snippets; slash is fail-soft. Unit gates: `test/store-harness.mjs`; live store→GET smoke: `test/store-live-smoke.mjs`.
- OM compaction projection (server side is OM-2):
  - `session_before_compact` awaits a `pre_compaction` budgeted projection fetch (bounded by `RUNIR_OM_RECALL_TIMEOUT_MS=4000`, composed with Pi's abort signal; fire-and-forget on overflow-recovery `willRetry`) and stages it; `session_compact` fire-and-forgets a `post_compaction_validation` fetch that REPLACES a staged pre projection when it lands. Never inject both.
  - The staged projection is injected ONE-SHOT into the next turn's system prompt ahead of per-turn recall, before the API-key check and the client skip filter, and even when per-turn recall fails. Every turn start closes the injection window (late in-flight fetches are discarded, even when the slot was empty). Staleness drops: TTL (`RUNIR_OM_STAGED_TTL_MS=900000`), session change, path change, any `session_start`.
  - Thin-client boundary: the adapter never parses, compares, or summarizes projections — the server renders; the adapter stages and injects. An honest-null `prependContext` means "compact without a projection", not an error. Nothing in the OM lanes may block or cancel a compaction or a turn beyond the single bounded awaited fetch.
  - Budgets: `RUNIR_OM_PRE_BUDGET_TOKENS=1000`, `RUNIR_OM_POST_BUDGET_TOKENS=500` (live-measured floors: projectState-only pre render >150 tokens; 5-item post render ≈300). Kill switch `RUNIR_OM_DISABLED=1` disables only the OM lanes (existing capture/recall unaffected).
  - `/om:ping` reports service reachability (auth-exempt `/health`) plus an authenticated `/hooks/recall` check (empty-prompt adaptive skip — cheap, no retrieval); `/om:view` (also `/runir om`) shows the staged slot and om-* traces. Invalid `RUNIR_OM_*` numeric values fall back to defaults with a console warning.
- MCP defaults:
  - configure opt-in `runir` (`plugins/runir-pi/mcp/runir-mcp.mjs`, stdio) and separate desktop `minni` (Streamable HTTP) in `~/.pi/agent/mcp.json` (or `.pi/mcp.json`)
  - use `exposure: "direct"` when scoped readers are intentionally enabled for fresh-agent discovery; remove or disable entries independently for rollback
  - never store bearer tokens or `RUNIR_API_KEY` in this package or git-tracked files.

## Work Guidance

- Install globally with `pi install <path-to-checkout>/plugins/runir-pi` rather than symlinking individual files.
- Configure opt-in MCP servers in `~/.pi/agent/mcp.json` (or `.pi/mcp.json`) rather than bundling live credentials or mutating global user profiles.
- Keep project-specific behavior in the relevant project repo.
- Secrets must come from environment variables or an external secret manager; do not write API keys into this repo.
- Reload Pi with `/reload` after changing extension source or MCP config.

## Verification

```bash
npx --yes esbuild extensions/runir-memory.ts --bundle --platform=node --format=esm --outfile=/tmp/runir-memory.mjs --external:@earendil-works/pi-coding-agent --external:@earendil-works/pi-tui
test/run.sh   # OM-4/5/6 regression harnesses (stub server; no Pi, no Runir needed)
node -e "JSON.parse(require('fs').readFileSync('package.json','utf8'))"
pi list
python3 -m json.tool ~/.pi/agent/settings.json
python3 -m json.tool ~/.pi/agent/mcp.json
curl http://127.0.0.1:7700/health
```

`test/om*-harness.mjs` and `test/store-harness.mjs` drive the bundled extension with fake Pi runtimes against a controllable stub Runir server (81 cases across staging/injection, band latching, recall bridge, and explicit store). `test/om*-live-smoke.mjs` hit a REAL service (`RUNIR_BASE`, default `:7700`) and require `RUNIR_USER_ID` and `RUNIR_ENV_FILE` — run individually, not in CI-style loops.
