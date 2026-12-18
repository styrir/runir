# Desktop pre-delivery authority recheck

This record documents the fix and verification ensuring desktop MCP recall in `apps/mac/` (`MinniCore` / `minni`) re-verifies live consumer authorization, local client policy, recipient tier/locality, and `config.json` immediately before releasing any response or writing `access_log` rows across affected search and detail paths (`search`, `timeline`, `get_events`, `get_conversation`, `tools/list`, JSON-RPC batches, and direct `MCPHandler.call`).

Desktop recall remains separate from project and session recall, preserves deliberate-only search, startup, capture, close, and least privilege, keeps all delivery switches held **OFF**, adds no consumer grants or public interfaces, and leaves unrelated follow-ups (range Forget on imports, summary contact masking, and authorized `get_events`/`timeline` anchor/withheld semantics) to their separate contracts.

## Root cause and fix summary

- **Pre-change base (`refs/remotes/origin/main`):** `c091c079f956aae0254b2fd12a73333891aa7d5d`.
- **Unchanged defects:**
  1. `ConsumerRegistry.authenticate(_:)` (`apps/mac/Sources/MinniCore/Recall.swift`) checked `consumers.json` only between requests and did not re-verify live policy (`approved-clients.json`, `policyBasis`, tier/provider rules, `reviewBy > approvedAt`, or symlink/non-regular file safety). Withdrawing a locally approved client in `approved-clients.json` left an already-registered token returning `200` with full data.
  2. `minni serve` (`apps/mac/Sources/MinniCLI/main.swift`) captured a single `MinniConfig` snapshot at process startup and passed it to `MCPHandler`. Narrowing `ownerEmails` or corrupting/deleting/denying `config.json` while `minni serve` was running kept serving `200` with stale unmasked owner contact hints and data until restart.
  3. `MCPHandler` ran no pre-delivery authority or config recheck before releasing rendered responses, cursors, `localOnlyWithheld` counts, `anchorId`, or committing `access_log` rows—leaving an in-flight window where mid-request revocation, expiry, tier downgrade, locality change, policy withdrawal, or config invalidation could deliver stale output.
- **Changes implemented:**
  - `apps/mac/Sources/MinniCore/Recall.swift`:
    - Added atomic regular-file reader `readRegularFileIfPresent(at:maxBytes:)` using `Darwin.open(..., O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)` + `fstat` (`S_IFREG`) so symlinks, FIFOs, unreadable (`chmod 000`), or oversized `consumers.json`, `approved-clients.json`, and `config.json` files fail closed.
    - Consolidated consumer registration and live authentication policy into a single `policyViolation(...)` helper used by both `validateRegistration(...)` and `isPolicyAuthorized(...)`; `authenticate(_:)` and `currentRegistration(for:)` enforce unique match, live `reviewBy > Clock.milliseconds()`, and live `approved-clients.json` policy.
    - Updated `MCPHandler(store:registry:config: nil)` to reload live `config.json` per request (`requireDiskConfig = (config == nil)` for `minni serve`), track `diskConfigObserved`/`diskConfigMutated` under `stateLock` without swallowing non-`ENOENT` errors, and fail closed (`403 config unavailable`) on corrupt, deleted, unreadable, or symlinked `config.json`.
    - Added pre-delivery `verifyPreDeliveryAuthority(...)` immediately after response/`nextCursor` assembly on `search`, `timeline`, `get_events`, `get_conversation`, `tools/list`, JSON-RPC batches, `tools/call` error paths, and direct `MCPHandler.call(...)`, deferring `access_log` commits via `PendingAccessLog` until after the final pre-delivery check passes. Batches hold one admitted `(consumer, activeConfig)` snapshot across all elements so mid-batch widening cannot leak unauthorized/unmasked output (ABA prevention) and mid-batch restriction aborts the entire batch with `0` `access_log` rows.
  - `apps/mac/Sources/MinniCLI/main.swift`:
    - Changed `minni serve` to construct `MCPHandler(store:store,registry:registry)` so production strictly enforces live on-disk `config.json` while preserving startup fail-closed `DataDirectory.loadConfig`.
  - `apps/mac/Tests/MinniCoreTests/DesktopAuthorityRecheckTests.swift`:
    - Added 5 focused Swift regression tests covering live policy & file safety, live `config.json` reload & fail-closed invalid/deleted/symlink/`chmod 000` handling, deterministic mid-request pre-delivery rechecks across all 6 MCP paths + batches + direct `call(...)`, atomic batch `access_log` rollback, direct-call expiry, batch ABA single-snapshot enforcement, and `fallbackConfig` hardening.
  - `scripts/verify-desktop-authority-recheck.mjs`:
    - Standalone isolated end-to-end verification driver exercising the real built `apps/mac` `minni serve --port <ephemeral>` binary over loopback HTTP JSON-RPC `/mcp` with bundled `CSQLite 3.55.0` and isolated `HOME`, `TMPDIR`, and `MINNI_DATA_DIR` under `.styrir/runs/`.

## TDD red -> green record

| Slice & public seam | What it catches / misses | Observed RED failure | Minimal GREEN result |
| --- | --- | --- | --- |
| 1. `ConsumerRegistry.authenticate(_:)` (`DesktopAuthorityRecheckTests.swift`) | *Catches:* stale `approved-clients.json` withdrawal, corrupt `approved-clients.json`, tampered cloud raw-tier policy, symlinked `consumers.json`. *Misses:* HTTP handler & live config reload. | `4` assertions failed: removed local approval still authenticated; corrupt `approved-clients.json` and symlinked `consumers.json` did not throw; tampered `hermes/openai` raw tier authenticated. | Added `readRegularFileIfPresent` (`O_NOFOLLOW` + `S_IFREG`) and live `isPolicyAuthorized` check in `ConsumerRegistry`; `1/1` passed (`0.017s`). |
| 2a. `MCPHandler.handle` live config reload (`DesktopAuthorityRecheckTests.swift`) | *Catches:* stale `ownerEmails` contact hint after config narrowing; serving `200` on corrupt, deleted, or symlinked `config.json`. *Misses:* mid-request in-flight changes. | `10` assertions failed: `owner@example.test` stayed unmasked after narrowing; corrupt, deleted, and symlinked `config.json` all returned `200` with data and wrote `access_log`. | Added `loadCurrentConfig()` in `MCPHandler` and switched `MinniCLI/main.swift` to live disk config (`config: nil`); `47/47` MCP tests passed (`4.68s`). |
| 2b. `MCPHandler.handle` pre-delivery recheck (`DesktopAuthorityRecheckTests.swift`) | *Catches:* mid-request revocation across `search`, `timeline`, `get_events`, `get_conversation`, `tools/list`, and batch; mid-request expiry, tier downgrade, locality/identity change, `approved-clients.json` withdrawal, `ownerEmails` narrowing, and `config.json` corruption leaking text, `local-anchor`, `localOnlyWithheld`, `nextCursor`, contact hints, or `access_log`. *Misses:* 2nd-element batch log rollback & `chmod 000`. | `60` assertions failed across all 6 paths and 7 transition classes (`200` returned with leaked `allowed-delta`, `local-anchor`, `localOnlyWithheld`, `owner@example.test`, and stale `access_log`). | Added `verifyPreDeliveryAuthority(...)` and locked internal `beforeDeliveryHook`; `51/51` MCP tests passed (`5.96s`). |
| 2c. Atomic batch `access_log` & `chmod 000` (`DesktopAuthorityRecheckTests.swift`) | *Catches:* 2nd-element batch revocation leaving stale `access_log` row for element 1; `chmod 000` `config.json`; direct `handler.call(...)` mid-request revocation. *Misses:* live `minni serve` binary. | `XCTAssertEqual failed: ("1") is not equal to ("0")` — element 1 wrote a stale `access_log` row before element 2 aborted the batch. | Deferred `access_log` writes via `PendingAccessLog` + `commitLogs` after final batch pre-delivery recheck; `4/4` passed (`0.158s`). |
| 3. `evaluateDesktopAuthorityTransition` & real `minni serve` driver (`scripts/verify-desktop-authority-recheck.mjs`) | *Catches:* live `minni serve` policy withdrawal, tier downgrade, `ownerEmails` narrowing, corrupt/unreadable/deleted/symlinked `config.json`, rollback recovery, live revocation, unaffected local consumer, concurrent in-flight revocation race (`race401 > 0` & `raceAccessLogDelta === race200`), and `PRAGMA integrity_check`. *Misses:* installed app bundle / live `:39410`. | Scratch `node:test` failed with `ERR_MODULE_NOT_FOUND` on `scripts/verify-desktop-authority-recheck.mjs`; first live smoke caught `timeline` arg names (`start`/`end`) and `tools/list` description prose vs listed tool names. | Implemented `scripts/verify-desktop-authority-recheck.mjs`; `node:test` passed (`2/2`) and live `minni serve` driver passed (`52/52`). |
| 4. Review-driven hardening (`DesktopAuthorityRecheckTests.swift`) | *Catches:* direct `handler.call` ignoring `reviewBy` expiry (`approvedAt < reviewBy < now`); batch ABA widen-then-narrow releasing unmasked `owner@example.test`; `MCPHandler(config:)` falling back after unreadable-then-deleted or reverted `config.json`; mid-request `consumers.json` corruption and tier downgrade on `search`/`tools/list`. | `8` assertions failed: direct `call` allowed expired `reviewBy` (`2` stale `access_log` rows), batch element 2 leaked unmasked `owner@example.test`, and deleted/reverted `config.json` fell back to stale `fallbackConfig`. | Enforced expiry in `currentRegistration(for:)` + `call` entry, locked single-snapshot batch handling, added `-32602` catch recheck, deduplicated `policyViolation`, locked `beforeDeliveryHook`, and tracked `diskConfigObserved`/`diskConfigMutated`; `5/5` passed (`0.240s`). |

## Before / after observations on real isolated `minni serve`

All live runs used disposable invented data, ephemeral loopback ports, and isolated `HOME`, `TMPDIR`, and `MINNI_DATA_DIR` under `.styrir/runs/` (never port `7700`, port `39410`, live capture, or owner profiles):

| Control arm (without restarting `minni serve`) | Unchanged baseline (`c091c079`) | Candidate (submitted revision) |
| --- | --- | --- |
| Arm 1: Initial authorized calls (`cloudRaw`, `cloudApproved`, `cloudTier`, `localRaw`) + unauth denial control | `cloudRaw`: `200`, `cloudApproved`: `200`, `localRaw`: `200`. | All authorized paths `200` (`owner@example.test` unmasked, `peer@other.test` masked, `HIDDEN_LOCAL_ONLY_SECRET` absent on cloud); unauth `401` (`0` `access_log` delta). |
| Arm 2: Withdraw `example-assistant` from `approved-clients.json` | **FAIL — `200` with leaked data** (`policyDropLeakedData: true`). | **PASS — `401`** across `search`, `timeline`, `get_events`, `get_conversation`, `tools/list`, and batch (`0` stale tokens/counts/`anchorId`/`access_log`); unaffected `localRaw` stays `200`. |
| Arm 3: Downgrade `cloudTier` from `["summaries","raw"]` to `["summaries"]` | Not enforced mid-request; raw tools still exposed until next request. | **PASS** — `tools/list` lists only `["search","timeline"]`; `get_events`/`get_conversation` return `-32602` (`raw tier required`, zero stale data/anchorId/counts, zero-count audit log); `search` returns `sum-1` only. |
| Arm 4: Narrow `config.json` `ownerEmails` (`["owner@example.test"] -> []`) | **FAIL — `200` with leaked stale `owner@example.test`** (`ownerEmailDropLeakedStaleOwnerHint: true`). | **PASS** — `cloudRaw` `search` & `get_events` immediately mask `owner@example.test` as `[masked:email]`. |
| Arm 5: Invalid/denied `config.json` (corrupt JSON, `chmod 000`, deleted, symlinked) | **FAIL — `200` with leaked data** (`corruptConfigLeakedData: true`). | **PASS — `403`** across all 6 paths for `cloudRaw` and `localRaw` with `0` stale text/counts/`anchorId`/`nextCursor`/`access_log`. |
| Arm 6: Rollback valid `config.json` + live `cloudRaw` revocation | Between-request revocation `401`; `localRaw` `200`. | Restoring valid `config.json` recovers `cloudRaw` (still honoring narrowed `ownerEmails: []`) and `localRaw` to `200`, while withdrawn `cloudApproved` stays `401`; revoking `cloudRaw` returns `401` across all 6 paths (`0` `access_log` delta) while unaffected `localRaw` stays `200`. |
| Arm 7: Concurrent live in-flight revocation race (`16` mixed requests + async `revoke`) | No pre-delivery recheck window protection. | **PASS** — `16/16` clean responses (`preRevoke200` + `postRevoke401 > 0`), `0` stale tokens on `401`, `0` forbidden tokens on `200`, `raceAccessLogDelta === preRevoke200`, follow-up call `401` (`0` `access_log` delta). |
| Arm 8: Independent read-only SQLite integrity & audit check | `check-sqlite.sh --smoke` OK (`CSQLite 3.55.0`). | `EventStore.reading` + `ReadOnlyStore.withConnection(duringCleanup: false)` confirm `PRAGMA integrity_check == "ok"`, `events: 3`, `summaries: 1`, `messages: 2`, bundled `CSQLite 3.55.0`. |

## Review record (Standards and Spec)

- **Reviewed base:** `c091c079f956aae0254b2fd12a73333891aa7d5d` (covering `apps/mac/Sources/MinniCore/Recall.swift`, `apps/mac/Sources/MinniCLI/main.swift`, `apps/mac/Tests/MinniCoreTests/DesktopAuthorityRecheckTests.swift`, and `scripts/verify-desktop-authority-recheck.mjs`).
- **Standards Review (pass 1 -> re-review):** Pass 1 found `0` blocking, `5` important (`beforeDeliveryHook` synchronization on `@unchecked Sendable`, `requireUnexpired` toggle on `currentRegistration`, batch single-snapshot drift, duplicated registration/auth policy logic, `init` error swallowing on `config.json`), and `4` nits. All 9 items were fixed and re-tested; Standards Re-Review returned **PASS** (`0` blocking, `0` important, `3` optional nits).
- **Spec Review (pass 1 -> re-review):** Pass 1 found `2` blocking (`requireUnexpired: false` on direct `MCPHandler.call`, JSON-RPC batch ABA widen-then-narrow drift), `3` important (`-32602` catch recheck, `fallbackConfig` deletion/reversion hardening, Arm 7 `race401 > 0` & `raceAccessLogDelta === race200` assertions), and `1` nit. All 6 items were fixed with TDD Slice 4 RED->GREEN proof and re-tested; Spec Re-Review returned **PASS** (`0` blocking, `0` important, `2` optional nits).

## Evidence paths and verification commands

- **Baseline evidence (redacted scratch, ignored):** `.styrir/runs/desktop-authority-recheck/baseline/baseline-report.json` and `.styrir/runs/desktop-authority-recheck/baseline/sqlite-smoke.txt` (at `c091c079f956aae0254b2fd12a73333891aa7d5d`).
- **Candidate E2E evidence (redacted scratch, ignored):** `.styrir/runs/desktop-authority-recheck/<timestamp>/report.json` (`52/52` checks passed, per-arm/consumer/endpoint response counts recorded, `check-sqlite.sh` OK on `minni`, `runir-reader`, `runir-session-searchd`, and `helper`, `check-reader-dependencies.sh` OK on `runir-reader`).
- **Full repository gates:**
  - `cd apps/mac && swift build --disable-sandbox && swift test --disable-sandbox`
  - `node scripts/verify-desktop-authority-recheck.mjs` (`52/52` passed)
  - `npm run typecheck`, `npm run lint` (`eslint --max-warnings=0` + `test:guard`: `+0` new Vitest IDs), `npm run test`, `npm run workspace:check`, and `src/__tests__/repository-artifact-boundary.test.ts`.

## Rollback, limitations, and drift check

- **Rollback:** Code rollback is a clean revert of this single commit; runtime rollback of `config.json` recovery and live consumer/policy revocation is exercised in Arm 6 (`minni serve`) and `DesktopAuthorityRecheckTests.swift`.
- **Limitations:**
  - Authorized `get_events` and `timeline` paths intentionally preserve existing `Store.swift` delta-anchor and `localOnlyWithheld` semantics (tracked separately); all denied/stale outputs across all 6 MCP paths emit zero text, `anchorId`, `localOnlyWithheld`, `nextCursor`, contact hints, or `access_log` rows.
  - Verification exercises integrated `apps/mac/` in isolated `.styrir/runs/` scratch with synthetic data. It proves neither signed installed macOS app bundles, live Accessibility/OCR capture, nor live `:39410`/`:7700` endpoints.
  - Under concurrent CPU contention (e.g., running `vitest run` alongside `swift test`), timing-sensitive `RunirSourcesTests` (`TurnWaitTests`/`CoverageTests`) can time out; run `swift test` without competing test suites.
- **No recall changes or policy drift:** `src/app/`, `src/recall/`, `src/capture/`, and `src/storage/` are untouched (turn-by-turn recall replay not triggered); Project, Session, and Desktop delivery remain held **OFF**; no drift against `STRATEGY.md` or `IDEAL_STATE.md`.

## Reproduce deterministically

```bash
set -euo pipefail
node scripts/verify-desktop-authority-recheck.mjs
npm run typecheck
npm run lint
npm run test
npm run workspace:check
```
