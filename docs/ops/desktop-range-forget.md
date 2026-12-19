# Desktop range Forget for imported evidence

This record documents the fix and verification ensuring the existing desktop range Forget operation (`minni forget range <start-ISO> <end-ISO>` / `EventStore.forgetRange(start:end:)`) in `apps/mac/` (`MinniCore` / `minni`) removes targeted imported summaries, conversation messages, emptied conversations, and controlled annotations alongside captured and imported events, invalidates dependent results and pagination cursors, scrubs raw bytes on disk (main database, WAL, snapshots, and restore copies), and prevents resurrection after restart, snapshot restore, FTS5 rebuild, crash recovery, or re-import (`PiecesImporter.run` / `minni import`).

Desktop recall remains separate from project and session recall, adds no model-facing Forget tool, no new public interfaces, and no broadened grants, preserves least privilege, startup, capture, close, and `allSources: false` (`forgetLast`) semantics, and keeps Project, Session, and Desktop delivery held **OFF**.

## Root cause and fix summary

- **Pre-change base (`refs/remotes/origin/main`):** `eb5529317c2d727a811f71fecf8784e7bf85a9b5`.
- **Unchanged defects:**
  1. `EventStore.forgetRange(start:end:allSources:)` defaulted `allSources` to `false`, and `RestoreCopy.Retraction.tables` only targeted `["events"]` — so `minni forget range <start> <end>` printed `forgot` while retaining all imported events (`source='pieces-import'`), all overlapping or derived summaries (`summaries`), all in-range conversation messages (`messages`), and all emptied conversations (`conversations`).
  2. `RestoreCopy.apply`, `Snapshot`, and `StoreUpkeep` did not record non-reversible tombstones for forgotten time ranges or forgotten event IDs, so restarting, restoring a pre-Forget snapshot, rebuilding FTS5, or re-running `minni import` could resurrect forgotten imported evidence or re-derive summaries from forgotten events.
  3. Surviving cross-range conversations retained `annotation_texts` that could carry controlled contributions from forgotten messages, and conversations whose metadata timestamps did not overlap `[start, end]` could survive even after all of their messages were deleted.
- **Changes implemented:**
  - `apps/mac/Sources/MinniCore/Store.swift`:
    - Added `forgotten_ranges(start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, CHECK(start_ms <= end_ms), UNIQUE(start_ms, end_ms))` and `forgotten_event_hashes(id_hash TEXT PRIMARY KEY)` inside the atomic schema migration transaction (storing only timestamps and non-reversible SHA-256 digests — zero raw text, IDs, or PII).
    - Added `EventStore.eventIDHash(_:)`, single-snapshot `isForgottenRange(start:end:)`, chunked single-snapshot `hasForgottenEventReference(_:)`, and atomic `inWriteTransaction(_:)`.
    - Hardened `insertImportedEvent`, `insertSummary`, `insertConversation`, and `insertMessage` to call `requireWritable()` first and check forgotten ranges/hashes atomically inside `inWriteTransaction`.
    - Changed `forgetRange(start:end:allSources: Bool = true)` default to `true` so existing `minni forget range` and `store.forgetRange(start:end:)` cover captured and imported evidence, while `forgetLast(minutes:now:)` explicitly passes `allSources: false`.
  - `apps/mac/Sources/MinniCore/StoreUpkeep.swift`:
    - Added optional `touchedConversations: [Int64]?` to `PendingForget` (recorded at `begin()`).
    - Extended `RestoreCopy.Retraction.tables` for `.range`: `["messages", "conversations", "summaries", "events"]` when `allSources == true` and `["summaries", "events"]` when `allSources == false`.
    - Updated `RestoreCopy.Retraction.condition(_:)` with normalized `min/max` timestamps on `conversations` and `summaries`, parenthesized `OR` + `CASE WHEN json_valid(event_ids) THEN EXISTS (...) ELSE 0 END` for derived summaries, and `hasTable(table)` guards in `holds(_:_:)`.
    - Added shared helpers on `RestoreCopy.Retraction`: `touchedConversations(in:)`, `cleanTouchedConversationsBeforeMessageDelete(in:rows:between:)`, `recordEventHashes(in:patience:through:)` (bounded by `work.through["events"]` so concurrent live captures after `begin()` stay unhashed), `recordForgottenRange(in:)`, and shared conversation-cleanup SQL constants.
    - Deletes emptied `touchedConversations` and scrubs `annotation_texts='[]'` on surviving cross-range `touchedConversations`.
  - `apps/mac/Sources/MinniCore/RestoreCopy.swift`:
    - Runs `recordEventHashes`, `cleanTouchedConversationsBeforeMessageDelete` (before `messages` deletion so crash/retry remains crash-safe), table deletion, and `recordForgottenRange` on restore copies while verifying `PRAGMA quick_check` and `pragma_foreign_key_check`.
  - `apps/mac/Sources/MinniCore/Snapshot.swift`:
    - Added `"forgotten_ranges"` and `"forgotten_event_hashes"` to `optionalSnapshotTables`.
  - `apps/mac/Sources/MinniCore/Import.swift`:
    - Checks `store.isForgottenRange` before `gate.authorize` on events (preventing later app/domain exclusions from reclassifying forgotten events into contaminated local-only summaries), filters summaries by `isForgottenRange` + `forgottenEventIDs` + `hasForgottenEventReference`, wraps conversations/messages in 200-item `store.importBatch` chunks, drops emptied/forgotten conversations, and scrubs `annotations` to `[]` on surviving cross-range conversations when any message is dropped as `"forgotten"`.
  - `apps/mac/Tests/StoreHelper/main.swift`:
    - Added `forget-range <folder> <start-ms> <end-ms> [change <n> | step <name> <n>]` with early argument validation for real cross-process `KillingVFS` interruption/retry testing.
  - `apps/mac/Tests/MinniCoreTests/DesktopRangeForgetTests.swift`:
    - Added 5 focused Swift regression tests covering range deletion + boundaries + local-only anchor/withheld controls + raw disk bytes + FTS5 rebuild, re-import/restart/snapshot-restore non-resurrection, authorization + cursor invalidation + crash/retry, review-driven hardening (partial/post-exclusion/direct re-import, non-overlapping conversation metadata, cross-range annotation scrubbing, read-only store refusal, live in-flight MCP refusal), and concurrent post-`begin()` capture + restore-copy crash safety.
  - `scripts/verify-desktop-range-forget.mjs`:
    - Standalone isolated end-to-end verification driver exercising the real built `apps/mac` `minni import`, `minni forget range`, `minni snapshot now`, `minni serve`, and `store-helper` binaries with bundled `CSQLite 3.55.0` and isolated `HOME`, `TMPDIR`, and `MINNI_DATA_DIR` under `.styrir/runs/`.

## TDD red -> green record

| Slice & public seam | What it catches / misses | Observed RED failure | Minimal GREEN result |
| --- | --- | --- | --- |
| 1. `EventStore.forgetRange(start:end:)` + `MCPHandler` + `ForgetLab.count` (`DesktopRangeForgetTests.swift`) | *Catches:* retained imported events/summaries/conversations/messages, boundary leaks (`start-1`/`start`/`end`/`end+1`), forgotten `local-only` anchor IDs, raw disk bytes across DB/WAL/snapshots/restore copies, FTS5 rebuild resurrection, derived summary leak on `forgetLast`. *Misses:* re-import non-resurrection and cross-process crashes. | `25` assertions failed on `eb55293`: imported events, summaries, messages, and `conv-in` survived; `19` raw disk hits remained across DB/snapshot/restore copy; FTS5 rebuild returned forgotten needle; derived summary on `forgetLast` survived. | Defaulted `allSources = true` on `forgetRange`, extended `RestoreCopy.Retraction.tables`/`condition` for `messages`/`conversations`/`summaries`/`events`, preserved `allSources: false` on `forgetLast`; `5/5` passed. |
| 2. `PiecesImporter.run` + `EventStore.restoreSnapshot` + `EventStore` restart (`DesktopRangeForgetTests.swift`) | *Catches:* resurrection of forgotten imported events, overlapping/derived summaries, messages, or conversations after restart, pre-Forget snapshot restore, or re-import; preserves unrelated outside-range imports. *Misses:* partial/post-exclusion re-import of derived summaries (covered in Slice 5). | `29` assertions failed: re-import resurrected forgotten events, summaries, messages, and `conv-in` into both DB and search results. | Added `forgotten_ranges` tombstone table, snapshot inclusion, and `Import.swift`/`Store.swift` enforcement; `24/24` passed. |
| 3. Authorization, cursor invalidation, and fresh-process SIGKILL + retry (`DesktopRangeForgetTests.swift` + `Tests/StoreHelper/main.swift`) | *Catches:* model-facing Forget tool exposure, denied-tier read access, stale `search`/`get_conversation` cursors leaking forgotten data, and cross-process `KillingVFS` interruption/retry leaving raw bytes or unfinished state. *Misses:* live HTTP `minni serve` transport. | `StoreHelper` failed with unknown subcommand before `forget-range` support was added. | Added `forget-range` to `StoreHelper/main.swift` and verified cursor invalidation + `KillingVFS` kill/retry (`0` raw disk bytes); `3/3` passed. |
| 4. `evaluateDesktopRangeForget` & live `minni` E2E driver (`scripts/verify-desktop-range-forget.mjs`) | *Catches:* end-to-end `minni import` -> `minni forget range` -> `minni serve` across permitted (`localRaw`, `cloudRaw`, `cloudSum`) and denied (`unauth`, `cloudSum` raw tools, unknown `forget` tool) paths, live in-flight HTTP refusal, restart, FTS5 rebuild, snapshot restore, re-import block, fresh-process crash/retry, rollback, and `PRAGMA integrity_check`. *Misses:* installed app bundles / live `:39410`. | Scratch `node:test` failed `ERR_MODULE_NOT_FOUND` on `scripts/verify-desktop-range-forget.mjs`. | Implemented `scripts/verify-desktop-range-forget.mjs`; `node:test` passed (`2/2`), live isolated `minni` driver passed (`49/49`), `eslint --max-warnings=0` clean. |
| 5. Review-driven hardening (`DesktopRangeForgetTests.swift`) | *Catches:* derived summary resurrection on partial re-import, post-app-exclusion re-import, or direct `insertSummary`; non-overlapping-metadata conversations surviving after all messages deleted; cross-range `annotation_texts` surviving on disk; read-only `EventStore.reading` mutation; live in-flight `MCPHandler` calls during interrupted Forget. *Misses:* concurrent capture during Forget (covered in Slice 6). | `8` assertions failed: partial/post-exclusion/direct `insertSummary` resurrected `sum-derived-out`; `conv-meta-before` survived; `conv-cross-ann.annotation_texts` needle survived on disk. | Added `forgotten_event_hashes`, `touchedConversations`, `annotation_texts` scrub, pre-gate `isForgottenRange`, atomic `inWriteTransaction` + `requireWritable()`, and `min/max` timestamp normalization; `30/30` `MinniCoreTests` + `5/5` `T3StoreTests` passed. |
| 6. Concurrent capture hash bound & `RestoreCopy.apply` crash safety (`DesktopRangeForgetTests.swift`) | *Catches:* concurrent live capture inserted after `begin()` (`rowid > work.through["events"]`) being falsely hashed into `forgotten_event_hashes` and blocking a later summary; restore-copy crash between message deletion and conversation cleanup leaving orphaned conversations/annotations. *Misses:* power-loss tearing below SQLite WAL commit boundaries. | `2` assertions failed: kept concurrent event `ev-concurrent-after-begin` was hashed into `forgotten_event_hashes`, blocking `sum-ref-concurrent` (`count("summaries") == 0`, expected `1`). | Bounded `recordEventHashes` with `through: work.through["events"]` and moved `cleanTouchedConversationsBeforeMessageDelete` before `messages` deletion in `RestoreCopy.apply`; `24/24` (`DesktopRangeForgetTests`, `ForgetCleansTests`, `ForgetInterruptedTests`) passed and live E2E passed (`49/49`). |

## Before / after observations on real isolated `minni`

All live runs used disposable invented data, ephemeral loopback ports, bundled `CSQLite 3.55.0`, and isolated `HOME`, `TMPDIR`, and `MINNI_DATA_DIR` under `.styrir/runs/` (never port `7700`, port `39410`, live capture, or owner profiles):

| Control arm | Unchanged baseline (`eb55293`) | Candidate (submitted revision) |
| --- | --- | --- |
| Arm 1: Pre-Forget seed, authorization & controls (`unauth`, `localRaw`, `cloudRaw`, `cloudSum`) | Imported `events: 4`, `summaries: 5`, `conversations: 3`, `messages: 8`. | Authorized consumers `200` with seeded needle visible pre-Forget (`local-anchor-in`/`keep_withheld_outside` hidden from cloud); `unauth` `401`; `tools/list` exposes no Forget tool; unknown `forget` tool returns `-32602`; `cloudSum` denied `get_events` (`-32602`). |
| Arm 2: Owner `minni forget range` + live `minni serve` API & cursor invalidation | **FAIL** — printed `forgot`, retained ALL imported rows (`events: 4->4`, `summaries: 5->5`, `conversations: 3->3`, `messages: 8->8`, every `retained*` flag `true`). | **PASS** — removes all in-range captured/imported events (including `local-anchor-in`), overlapping & derived summaries, in-range messages, and emptied conversations (including non-overlapping-metadata `conv-meta-before`); scrubs `conv-cross.annotation_texts`; preserves strict outside boundaries (`start-1`, `end+1`) and `keep_withheld_outside`; pre-Forget `search`/`get_conversation` cursors return `0` forgotten text; `0` raw needle bytes on disk across DB, WAL, snapshots, and restore copies. |
| Arm 3: Restart, FTS5 rebuild, pre-Forget snapshot restore & re-import (`minni import`) | All forgotten imported rows still present; re-import had no forgotten-range tombstone protection. | **PASS** — after `minni serve` restart, `INSERT INTO *_fts(...) VALUES('rebuild')`, pre-Forget snapshot check, full re-import, partial derived-summary re-import, and post-exclusion re-import: `imported events=0 summaries=0 conversations=0 messages=0`, `0` forgotten needle hits on `localRaw`/`cloudRaw` search, `0` raw disk bytes. |
| Arm 4: Live in-flight HTTP refusal & fresh-process crash/retry (`store-helper` SIGKILL + `snapshot.lock` + `minni serve` + `minni forget range`) | No imported-evidence retraction during Forget or crash recovery. | **PASS** — while interrupted Forget holds `pending_forget` and `snapshot.lock` prevents completion, live `minni serve` fails closed (`-32602`, `"finishing a Forget"`) across `search`, `timeline`, `get_events`, and `get_conversation` with `0` leaked needle/outside data; releasing lock and running fresh-process `minni forget range` completes (`forgot`), leaves `0` raw needle bytes on disk, and blocks subsequent re-import (`0/0/0/0`). |
| Arm 5: Rollback / live consumer revocation & unaffected consumer | N/A | **PASS** — revoking `cloudRaw` via `minni consumers revoke` immediately returns `401` while unaffected `localRaw` remains `200` with preserved outside-range records. |
| Arm 6: Independent read-only SQLite integrity & binary boundary checks | `check-sqlite.sh --smoke` OK (`CSQLite 3.55.0`). | `PRAGMA integrity_check == "ok"` on both main (`events: 9, summaries: 3, conversations: 2, messages: 3, forgottenRanges: 1, forgottenEventHashes: 4`) and crash-retry (`events: 3, summaries: 3, conversations: 2, messages: 3, forgottenRanges: 1, forgottenEventHashes: 2`) stores; `check-sqlite.sh` OK on `minni`, `runir-reader`, `runir-session-searchd`, `store-helper`, and `helper`; `check-reader-dependencies.sh` OK on `runir-reader`. |

## Review record (Standards and Spec)

- **Reviewed base:** `eb5529317c2d727a811f71fecf8784e7bf85a9b5` (covering all 8 implementation, test, and verification files).
- **Spec Review (pass 1 -> re-review):**
  - Pass 1 identified `3` blocking (partial/post-exclusion/direct `insertSummary` resurrection of derived summaries, non-overlapping-metadata conversations surviving after all messages deleted, surviving cross-range `annotation_texts` leaks), `3` important (live HTTP in-flight MCP refusal, read-only store mutation check, `min/max` timestamp normalization), and `1` nit (`json_valid(event_ids)` short-circuiting).
  - All 7 items were fixed with TDD Slice 5 RED->GREEN proof (`8` failing assertions -> `30/30` `MinniCoreTests` + `5/5` `T3StoreTests` + `49/49` E2E).
  - Fresh read-only Spec Re-Review returned **PASS** (`0` blocking, `0` important, `2` optional nits).
- **Standards Review (pass 1 -> re-review -> final re-review):**
  - Pass 1 identified `1` blocking (`requireWritable()` ordering in `Store.swift` inserts), `2` important (snapshot-pinned checks + atomic `inWriteTransaction` + `CHECK(start_ms <= end_ms)` + chunked conversation importBatch; zero-match fast path noted below), and `3` nits (process timeouts, FD/db cleanup, `StoreHelper` validation). All targeted fixes were applied and re-tested.
  - Pass 2 Standards Re-Review verified all Pass 1 resolutions and surfaced `2` new important findings (crash-recovery ordering for `touchedConversations` in `RestoreCopy.apply`, and `work.through["events"]` upper bound in `recordEventHashes`) plus `3` nits (shared SQL constants, `defer` on `lockFD`, `lockHolder` exit guard). All 5 items were fixed with TDD Slice 6 RED->GREEN proof (`2` failing assertions -> `24/24` Forget/Range-Forget tests + `49/49` E2E).
  - Fresh read-only Standards Final Re-Review returned **PASS** (`0` blocking, `0` important, `0` nit).

## Evidence paths and verification commands

- **Baseline evidence (redacted scratch, ignored):** `.styrir/runs/desktop-range-forget/baseline/baseline-report.json` and `.styrir/runs/desktop-range-forget/baseline/sqlite-smoke.txt` (at `eb5529317c2d727a811f71fecf8784e7bf85a9b5`).
- **Candidate E2E evidence (redacted scratch, ignored):** `.styrir/runs/desktop-range-forget/<timestamp>/report.json` (`49/49` checks passed, per-arm/consumer/endpoint response counts recorded, `check-sqlite.sh` and `check-reader-dependencies.sh` OK).
- **Full repository gates (run on submitted revision):**
  - `node scripts/verify-desktop-range-forget.mjs` (`49/49` passed)
  - `cd apps/mac && swift build --disable-sandbox && swift test --disable-sandbox` (run serially without competing Vitest workers)
  - `npm run typecheck`, `npm run lint` (`eslint --max-warnings=0` + `test:guard`: `+0` new Vitest IDs), `npm run test`, and `src/__tests__/repository-artifact-boundary.test.ts`.

## Rollback, limitations, and drift check

- **Rollback:** Code rollback is a clean revert of this single commit; runtime rollback of live consumer revocation (`minni consumers revoke`) while preserving unaffected consumers and outside-range records is exercised in Arm 5 (`scripts/verify-desktop-range-forget.mjs`).
- **Limitations:**
  - **Preemptive empty-range no-op fast path:** Calling `forgetRange` when no matching rows exist in the live store, snapshots, or restore copies takes the existing zero-match fast path (`StoreUpkeep.forgetNow`) and leaves directory files untouched without writing `forgotten_ranges`, intentionally preserving admitted `ForgetCleansTests.testNothingIsTouchedWhenNothingMatches`. Range and event-hash tombstones are persisted whenever range Forget removes or cleans matching data in the store, snapshots, or restore copies.
  - **Scope of evidence:** Verification exercises integrated `apps/mac/` in isolated `.styrir/runs/` scratch with disposable invented data and bundled `CSQLite 3.55.0`. It does not prove signed installed macOS app bundles, live Accessibility/OCR capture, or live `:39410`/`:7700` endpoints.
  - **Parallel suite contention:** Running `swift test` concurrently with `vitest run` can cause timing-sensitive `RunirSourcesTests` (`TurnWaitTests`/`CoverageTests`) timeouts; run `apps/mac` Swift tests serially without competing test runners.
- **No recall changes or policy drift:** `src/app/`, `src/recall/`, `src/capture/`, and `src/storage/` are untouched (turn-by-turn recall replay not triggered); Project, Session, and Desktop delivery remain held **OFF**; no drift against `STRATEGY.md` or `IDEAL_STATE.md`.

## Reproduce deterministically

```bash
set -euo pipefail
node scripts/verify-desktop-range-forget.mjs
npm run typecheck
npm run lint
npm run test
```
