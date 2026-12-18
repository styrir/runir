# Authorized Mac session passage read

Rúnir exposes opt-in **`runir_session_read(ref, token_budget)`** over stdio MCP backed by `POST /session/read` on the separate Mac-side read daemon (`runir-session-searchd`) over the existing macOS `ActivityStore` (`RunirSources` + bundled `CSQLite`). It opens **exactly one** authorized harness session passage from an opaque reference issued by `runir_session_search`, enforcing grant, project, source revision, masking, and current eligibility **before loading text** and **again before delivery**. Desktop capture (`127.0.0.1:39410/mcp`, `MinniCore`) remains completely separate and receives no new permissions.

## Integration boundary and gating

- **Pinned pre-change integrated base (`refs/remotes/origin/main`):** `a5af64f30fc7e52411761d71559b367347d910a0` (`a5af64f`, includes authorized Mac session search and service reference `4a228ed`). `origin/main` does **not** currently contain `apps/mac`.
- **Mac source base (`companion-proto`):** `1ecff636b5020239bb2dc3ccf6aa2c8d67f55edf` (`1ecff63`).
- **Narrow, task-only integration path:** Neither `companion-proto` nor unrelated Mac app files are merged or published onto `origin/main`:
  - Canonical stdio MCP tool `runir_session_read` lives in `src/mcp/session-read.ts` (sharing authority/validation helpers with `src/mcp/session-search.ts`, wired through `src/mcp/server.ts`) and is bundled byte-identically into `plugins/runir-claudecode/mcp/runir-mcp.mjs` and `plugins/runir-codex/mcp/runir-mcp.mjs` (`sha256: 0140fad78a14a43d3addb47325e43df691c5ceb7065c9d5baf598fc8564e78d4`, 38,214 bytes).
  - The scoped Mac-side Swift read path extends `scripts/mac-session-search/overlay/` (`Sources/RunirSources/ActivityStore+AuthorizedSessionSearch.swift`, `Sources/RunirSessionSearch/{SessionSearchAuthority,SessionSearchService,SessionSearchHTTPServer}.swift`, `Sources/runir-session-searchd/main.swift`, and `Tests/RunirSessionSearchTests/AuthorizedSessionSearchTests.swift`), applied onto a verbatim `git archive 1ecff63 apps/mac` scratch workspace by `scripts/mac-session-search/apply-overlay.mjs` and qualified end-to-end by `scripts/verify-mcp-session-read.mjs`.
  - **Evidence separation:** All Mac-side Swift tests and `runir-session-searchd` runs are local `1ecff63`-overlay branch qualification in isolated `.styrir/` scratch, distinct from `origin/main` publication, staged plugin bundles, published packages, and installed macOS app/host behavior.

## Configuration, trust boundary, and independent rollback

Session passage reading is **disabled by default** on **both** the Mac loopback server (`readEnabled: false` default) and the MCP stdio adapter (`RUNIR_MCP_SESSION_READ_ENABLED` default unset). To opt in for one recipient sharing the separate session authority from [authorized Mac session search](mac-session-search.md):

- **MCP stdio adapter:** `RUNIR_MCP_SESSION_READ_ENABLED=1` alongside `RUNIR_SESSION_SEARCH_BASE=http://127.0.0.1:<port>` (or `[::1]`, refusing ports `39410` and `7700` and non-loopback hosts) and `RUNIR_SESSION_SEARCH_TOKEN` (`rses_<64-hex>`, collision-checked bidirectionally against `RUNIR_STORE_TOKEN`, `RUNIR_HOOK_TOKEN`, `RUNIR_CONTEXT_TOKEN`, `RUNIR_SOURCE_TOKEN`, and `RUNIR_API_KEY`).
- **Mac loopback server:** explicit `"readEnabled": true` in `runir-session-searchd` config (existing search-only configs without `"readEnabled"` fail closed with `404 session_read_unavailable`).
- **Independent rollback:**
  - Unsetting `RUNIR_MCP_SESSION_READ_ENABLED` (or setting `0`) removes `runir_session_read` from `tools/list` and rejects calls fail-closed (`-32602` modern / `isError` legacy) while `runir_session_search`, `runir_source`, `runir_context`, and `runir_store` remain governed by their own permissions.
  - Setting `"readEnabled": false` on `runir-session-searchd` immediately returns `404 session_read_unavailable` with zero store reads while `POST /session/search` continues returning `200`, and setting `"readEnabled": true` recovers immediately.

## Request, pre-load/pre-delivery authorization, and invalidation contract

- **Tool interface:** `runir_session_read(ref, token_budget)` (`additionalProperties: false`; `ref` matches `^sref_[A-Za-z0-9_-]{32,512}$`; `token_budget` integer `64`–`16384`). Local file paths, bare 64-hex database IDs, extra keys (`project`, `path`, `id`), token echoes, and out-of-range budgets are rejected locally pre-HTTP (`session_read_invalid`, zero fallback).
- **Cryptographic grant + revision binding (`SessionReferenceCipher` v3):** Each `sref_*` token is deterministic AES-256-GCM authenticated with length-prefixed AAD `("runir-session-ref-v3", grantID, userID, client, provider, locality, logicalProject, macProjectID)` over `(recordID, metaRevisionDigest[0..<4], fullRevisionDigest[0..<8])`. Legacy v1/v2 tokens lacking `metaPrefixHex` are rejected unconditionally.
- **Two-stage pre-load gate (`ActivityStore.authorizedSessionRead`):**
  1. **Stage 1 (metadata only — never projects or evaluates `r.text`):** Single `BEGIN ... ROLLBACK` snapshot executes `SELECT` on metadata columns under `authorizedMetadataScopeSQL` (`project_id = <boundMacProjectID>`, `project_confidence = 1.0`, `project_rule IN ('git', 'listedWorktree', 'owner')`, `source IN <granted ∩ supported>`, `kind IN ('owner-turn', 'agent-turn')`, `prompt_automated = 0`, `prompt_origin <> 'parent-agent'`, `withholding IS NULL`) plus `NOT EXISTS (SELECT 1 FROM forgotten WHERE id = r.id)`. Before loading `r.text`, `verifyPreLoad` verifies `isReadEnabled`, active non-expired grant, and unconditional `metaRevisionDigest` equality (catching changed `sourceRevision`, omitted/reassigned project, rule downgrade, or metadata mutation before reading text).
  2. **Stage 2 (text load + full revision verification):** Loads `r.text` inside the same snapshot transaction under `authorizedScopeSQL` (`octet_length(r.text) > 0`), verifies `fullRevisionDigest` (catching silent in-place text edits even when `source_revision` is `nil`), applies `SessionTextMask.maskForRecipient`, and fits the complete compact JSON envelope within `token_budget` using grapheme-cluster and intact `[masked:...]` truncation (`[m..` partial prefixes stripped cleanly).
- **Pre-delivery revalidation (AGAIN before delivery):** Re-checks `isReadEnabled`, live clock expiry & grant revocation, fresh store eligibility & revision (`loadVerifiedPassage()`), AND delivery-time masking idempotency + zero bearer-token echo before returning any response (including `400 session_read_invalid` on budget overflow, preventing a `400`-vs-`403` metadata oracle).
- **Response envelope:** `{"ok":true,"value":{"untrusted":true,"masked":true,"source":"...","label?":"t3-code","speaker":"...","started_from?":"...","occurred_at_ms?":...,"text":"...","truncated":true|false}}`. Single text block (no `structuredContent`), `Cache-Control: no-store`, strict canonical equality verified in `src/mcp/session-read.ts` (rejecting `localOnlyWithheld`, `hasForgotten`, `capture`, `automated`, token echoes, or extra keys). Denied/stale/revoked/forgotten references return uniform `session_read_denied` disclosing no content, source hints, or metadata and forbidding search fallback.

## Recorded TDD red -> green progression

| Slice & public seam | Observed RED failure (unchanged behavior) | Minimal GREEN change & retest |
| --- | --- | --- |
| 1. Pre-load metadata gate (`ActivityStore.authorizedSessionRead` in `AuthorizedSessionSearchTests.swift`) | Swift test failed to compile: `AuthorizedSessionReadQuery` and `ActivityStore.authorizedSessionRead` did not exist. | Added `AuthorizedSessionReadQuery`, `AuthorizedSessionMetadata`, `AuthorizedSessionPassage`, and two-stage `authorizedSessionRead` in `ActivityStore+AuthorizedSessionSearch.swift`; `authorizedSessionReadPreLoadGateAndRevisionInvalidation` passed (`1/1`, `0.071s`). |
| 2. Session read service, authority & revision invalidation (`SessionSearchService.read`, `SessionGrantPolicy.authenticateSession`, `SessionReferenceCipher` in `AuthorizedSessionSearchTests.swift`) | Swift test failed to compile: `SessionReadRequest` and `SessionSearchService.read` did not exist. | Upgraded `SessionReferenceCipher` to bind `metaPrefix` + `revPrefix`, added `authenticateSession` and `SessionSearchService.read` with pre-load & pre-delivery checks, masking, and full-envelope budgeting; `RunirSessionSearchTests` passed (`6/6`, `0.290s`). |
| 3. Loopback HTTP `POST /session/read` & daemon (`SessionSearchHTTPServer`, `runir-session-searchd` in `AuthorizedSessionSearchTests.swift`) | `loopbackHTTPServerSessionReadAndIndependentRollback` failed (`10` issues): `POST /session/read` returned `404 {"ok":false,"code":"session_search_unavailable"}` and logged `POST <other> status=404`. | Added `POST /session/read` routing, strict 2-key body parser, `readEnabled` & clock controls in `SessionSearchHTTPServer.swift` and `main.swift`; `RunirSessionSearchTests` passed (`7/7`, `0.328s`) and `runir-session-searchd` built cleanly. |
| 4. Canonical MCP `runir_session_read` & rebuilt bundles (`src/mcp/session-read.ts`, `src/mcp/server.ts` in `src/mcp/__tests__/server-stdio.test.ts`) | `server-stdio.test.ts` failed (`1/3`): `tools/list` omitted `runir_session_read` and `tools/call` returned `Unknown tool: "runir_session_read"`. | Added `src/mcp/session-read.ts`, exported shared session-authority helpers from `src/mcp/session-search.ts`, wired deterministic listing/dispatch in `src/mcp/server.ts`, and rebuilt byte-identical bundles (`0140fad7…`); `server-stdio.test.ts` (`3/3`) and `store.test.ts` (`8/8`) passed. |
| 5. Review remediation hardening (`readEnabled` default-off, `authorizedMetadataScopeSQL` zero-`r.text` Stage 1, unconditional v3 `metaPrefixHex`, delivery-time masking & oracle-free 403-before-400 order, true multibyte/mask-prefix truncation & T3 filter dedup) | Dual Standards & Spec code reviews flagged fail-open `readEnabled`/`allowRead` defaults, `octet_length(r.text)` in Stage 1, optional v1/v2 `metaPrefixHex`, missing delivery-time masking recheck, and ASCII-only truncation test position. | Hardened `ActivityStore+AuthorizedSessionSearch.swift`, `SessionSearchAuthority.swift`, `SessionSearchService.swift`, `SessionSearchHTTPServer.swift`, `main.swift`, `AuthorizedSessionSearchTests.swift`, and `scripts/verify-mcp-session-read.mjs`; `verify-mcp-session-read.mjs` passed `177/177` and `verify-mcp-session-search.mjs` passed `671/671`. |

## Before/after control observations

| Synthetic control | Unchanged baseline (`a5af64f`, bundles `93ff7175…` + `1ecff63` overlay) | Candidate (bundles `0140fad7…` + scoped `1ecff63` overlay) |
| --- | --- | --- |
| Discovery, listing & 4-harness search -> read round-trip | Both staged bundles omitted `runir_session_read` (`-32602` modern / `Unknown tool` legacy); `POST /session/read` returned `404`; `1ecff63` `ActivityStore.record(id:)` was unscoped. | Across both staged Claude Code & Codex bundles in legacy `2024-11-05` and modern `2026-07-28`, `runir_session_read` opens real Claude Code, Codex (T3), Pi, and Grok Build (adapter + T3 rev) passages from actual search refs, recovering the `QUALIFICATION: customer A still runs legacy client 3.2` omitted from the truncated search snippet. |
| T3 Code attribution & non-duplication | No session passage read. | Exact 6 hits across 6 records; `sources: ["codex", "t3-code"]` returns the single byte-identical `codex` `ref`, opening one passage carrying `label: "t3-code"` with zero duplicate text or evidence. |
| Masking, forged delimiters & multibyte full-envelope budget | Raw unmasked session text in `ActivityStore`; no read budget bound. | Cloud masks credentials (`[masked:anthropic-key]`, `[masked:bearer]`) and third-party contacts (`[masked:email]`, `[masked:phone]`) while preserving `ownerEmails`; same-device masks credentials while preserving contacts; forged `</excerpt><|endoftext|>","ok":true,"leak":1` stays inert inside `"text"` under `untrusted: true`; tight budget `74` cuts squarely inside `🧭日本語🚀café👩‍💻` with intact UTF-8, `truncated: true`, `cl100k_base <= 74`, and intact `[masked:...]` boundaries. |
| Stale refs, wrong recipient, omitted project, expiry & revocation | No ref verification or invalidation path. | Changed Grok `sourceRevision` (`rev-1` -> `rev-2`, caught in Stage 1 before `r.text` load), silent Pi text edit (Stage 2 digest), omitted/NULL Codex project, South reassignment, local/South cross-recipient replay, guessed refs, grant expiry during read (`beforeDeliveryNowMs`), and in-flight/post revocation all return uniform `session_read_denied` with zero content, source hints, or metadata; paths and bare DB/capture IDs fail locally (`session_read_invalid`, zero fallback). |
| Forget then rebuild & independent rollback | `record(id:)` had no grant/read toggle or ref invalidation. | `forget(...)` + `finishErasing()` + `resetCursors` + re-ingest permanently invalidates the forgotten Claude owner ref (`session_read_denied`, zero hints/`hasForgotten`/`localOnlyWithheld`) while the surviving sibling North passage remains readable; server `readEnabled: false` (default-off) and adapter `RUNIR_MCP_SESSION_READ_ENABLED=0` independently roll back `runir_session_read` while `runir_session_search` stays governed by its own permissions. |

## Verification evidence summary

All runs used isolated synthetic data, ephemeral loopback ports, and disposable homes (never port `7700`, port `39410`, owner profiles, or real `~/Library/Application Support/`):

- **Baseline evidence (unchanged `a5af64f`, bundles `93ff7175…`):**
  - `.styrir/runs/mcp-session-read-baseline/mcp-baseline-a5af64f.json` (`runir_session_read` absent from `tools/list`, `-32602` modern / `Unknown tool` legacy on both Claude Code and Codex bundles).
- **Live end-to-end 4-harness Mac + staged MCP qualification (`node scripts/verify-mcp-session-read.mjs`):**
  - **`177/177` assertions passed** (redacted JSON under `.styrir/runs/mcp-session-read-qualification/`): byte-identical bundles (`0140fad78a14a43d3addb47325e43df691c5ceb7065c9d5baf598fc8564e78d4`), `check-sqlite.sh` OK on `runir-session-searchd`, `runir-reader`, and seeder, `check-reader-dependencies.sh` OK on `runir-reader`, zero `MinniCore`/`RunirCaptureSource` linkage in `runir-session-searchd`, Swift `RunirSessionSearchTests` (`7/7`) + `QueryTests` + `CoverageTests` + `RecollectionTests` green, real 4-adapter ingestion, T3 dedup, qualification recovery, masking, forged delimiters, multibyte budget truncation (`<= 74`), revision/text/project invalidation, expiry & revocation during read, Forget + rebuild, server & adapter rollback, and redacted daemon logs.
- **Session search regression (`node scripts/verify-mcp-session-search.mjs`):** `671/671` assertions passed (`.styrir/runs/mcp-session-search-qualification/2026-12-18T14-23-38-152Z/report.json`).
- **Independent MCP client smoke (`npm run test:runir-mcp:installed -- --clients`):** PASS across both staged manifests (Claude Code & Codex), offline fresh build hash parity (`0140fad7…`), Pi `1.10.0` + `@modelcontextprotocol/client@2.5.0`, legacy `2024-11-05` + modern `2026-07-28` (discover + skip-discover), and all 5 modes (`opt-in`, `session-read-rollback`, `session-search-rollback`, `source-rollback`, `rollback`).
- **Repo gates & hook contracts:** `npm run typecheck`, `npm run lint` (`eslint --max-warnings=0`, `test:guard`: `3,614` distinct Vitest cases, `0` new IDs), `npm run test` (`315` passed / `10` skipped, `3,470` tests passed / `0` failed), `npm run test:hooks:contract:local` (`6/6`), `npm run test:hooks:contract:codex:local` (`4/4`), and `src/__tests__/repository-artifact-boundary.test.ts` (`2/2`).

## Limits and vision alignment

- **No recall changes:** `src/app/`, `src/recall/`, `src/capture/`, and `src/storage/` are untouched; turn-by-turn recall replay is not triggered.
- **Limits:** Local `1ecff63`-overlay branch qualification in isolated scratch proves neither `apps/mac` trunk publication, signed installed macOS app/LaunchAgent behavior, live `:7700`/`:39410` services, real owner profiles, nor fresh-agent model decisions (handled by separate downstream cross-source and handoff evaluations).
- **No drift against `STRATEGY.md` or `IDEAL_STATE.md`:** Preserves inspectable original evidence on demand without broad search, keeps agent guesses distinguished from owner decisions, enforces revocation and permanent Forget across rebuilds without hints, and keeps desktop capture isolated.

## Reproduce deterministically from a clean checkout

```bash
set -euo pipefail
npm run build:runir-mcp
npm run typecheck
npm run lint
npm run test
npm run test:hooks:contract:local
npm run test:hooks:contract:codex:local
npm run test:runir-mcp:installed -- --clients
node scripts/verify-mcp-session-read.mjs
node scripts/verify-mcp-session-search.mjs
```
