# Source Spool Permanent Erasure

`SourceTurnSpool` (`src/capture/source-turn-spool.ts`) durably buffers captured source turns in an append-only JSONL journal (`turns.jsonl`) before background persistence to SurrealDB.

## Behavior

- **Permanent byte removal on forget:** `forget(ids)`, `forgetSession(userId, sessionId)`, and `forgetUser(userId)` stream-compact `turns.jsonl` into an exclusive mode-`0600` temp file (`turns.jsonl.compact.*`), dropping all `put` (including duplicate/superseded `put` lines), `done`, and `extracted` records for forgotten IDs while preserving all unrelated records and emitting deduplicated `{"op":"forget","id":"<sha256>"}` tombstones.
- **Exact scope discovery:** `forgetSession(userId, sessionId)` and `forgetUser(userId)` match exact `userId` / `sessionId` equality across in-memory pending/extracted maps and on-disk `turns.jsonl` records (including turns already drained via `op: "done"`). Prefix-similar sessions (`sess-1` vs `sess-10`) and prefix-similar users (`u-north` vs `u-north-2`) are never matched.
- **Crash, concurrency, and failure safety:**
  - Active in-flight `drain()` writes for targeted IDs and active `readTurn()` reads are quiesced before compaction renames `turns.jsonl`. While quiescing, targeted IDs are treated as forgotten by `seenCandidates`, `extractedBatch`, `reserveCapture`, `commitCapture`, `markExtracted`, `append`, and `drain`.
  - Compaction fsyncs the temp file, atomically renames it over `turns.jsonl`, updates surviving `pending` offsets and `forgotten`/`extracted` state atomically, removes any stale `turns.jsonl.compact.*` recovery copies, and fsyncs the spool directory.
  - Failures during temp write, file sync, rename, temp cleanup, or directory sync reject without acknowledging erasure. Unacknowledged scope IDs remain tracked in memory across post-rename directory-sync failures so scope retries still return them, and subsequent appends flush any pending directory sync before acknowledging capture durability.
  - Cold startup (`initialize()`) deletes leftover `turns.jsonl.compact.*` files, truncates unacknowledged torn trailing lines, and scrubs any legacy tombstone-only `turns.jsonl` that still contains `put`/`done`/`extracted` records for forgotten IDs.
- **Rollback safety:** Compacted journals use only existing JSONL record operations (`put`, `done`, `extracted`, `forget`). Rolling back to an earlier service revision reads surviving records and tombstones normally and cannot restore erased source text.

## Scope Boundary

This change is strictly scoped to `SourceTurnSpool` storage compaction and recovery (`src/capture/source-turn-spool.ts`, `src/__tests__/source-turn-spool.test.ts`, and this document). HTTP forget routes, recall ranking/excerpts, plugin behavior, and project grant wiring remain unchanged.

## Baseline vs Post-Change (Disposable Filesystem)

- **Unchanged base (`b76e85d`):** Reproducing with one pending turn (`MARKER_FORGET_NORTH_9911`), one already-drained turn (`MARKER_DRAINED_FORGET_7733`) in `(u-north, sess-forget)`, and one neighbor (`MARKER_KEEP_NEIGHBOR_4422`) in `(u-north, sess-keep)`:
  - `forgetSession("u-north", "sess-forget")` returned only 1 of 2 target IDs (missed the drained turn).
  - Raw byte scan of `turns.jsonl` (2,152 bytes) found both forgotten markers still present verbatim (`hasPendingForget: true`, `hasDrainedForget: true`, `hasNeighbor: true`).
- **Post-change (independent real-disk check):** Running the matched scenario plus superseded `put` (`MARKER_FORGET_INITIAL_9910`), prefix-similar session (`sess-forget-sibling`), and prefix-similar user (`u-north-2`):
  - `forgetSession("u-north", "sess-forget")` returned both target IDs (`2/2`); directory contained only `["turns.jsonl"]`; raw scan found zero bytes of pending, superseded, or drained target markers while preserving neighbor, prefix-session, and prefix-user markers.
  - Cold restart (`new SourceTurnSpool(dir)`) rejected resending both forgotten turns.
  - `forgetUser("u-north")` erased remaining `u-north` sessions (`2` IDs) while preserving `u-north-2` across cold restart.

## Focused TDD Red-to-Green Record

All behavioral changes followed red-then-green cycles on the public `SourceTurnSpool` interface against disposable temp directories, extending nearest existing Vitest cases in `src/__tests__/source-turn-spool.test.ts` to keep zero unapproved new Vitest IDs (`npm run test:guard`: 3,614 distinct cases unchanged):

1. **Byte erasure & duplicate/superseded `put` removal** (`retains a failed write for replay and honors a forget tombstone`):
   - **Red:** Failed with `AssertionError: expected '{"op":"put",...}' not to contain 'MARKER_SLICE1_INITIAL_FORGET_101'` (both initial and superseded `put` lines remained in `turns.jsonl` after `forget([id])`).
   - **Green:** Implemented streaming atomic compaction (`compactJournalLocked`, `writeBuffer`, `syncDirectory`), transient `forgetting` set, `activeReads` tracking, and offset refresh in `drain()`. Focused test and `source-turn-spool.test.ts` passed (`30/30`).
2. **Exact-scope discovery including already-drained (`done`) turns** (`marks extraction separately from persistence and clears it on session forget`):
   - **Red:** Failed asserting returned IDs from `forgetSession("u-north", "sess-1")` — returned 2 IDs instead of 3, missing the already-drained non-extracted turn.
   - **Green:** Added `forEachJournalLine`, `findScopeIdsLocked`, and scope compaction so `forgetSession` and `forgetUser` scan both in-memory maps and `turns.jsonl` with strict equality. Focused test and suite passed (`30/30`).
3. **Startup temp-file cleanup & legacy tombstone scrubbing** (`truncates an unacknowledged torn final line before the next append`):
   - **Red:** Failed with `AssertionError: expected [ 'turns.jsonl', 'turns.jsonl.compact.99999.1.deadbeef.tmp' ] to deeply equal [ 'turns.jsonl' ]` (leftover compaction temp file and legacy forgotten `put` remained after `initialize()`).
   - **Green:** Updated `initialize()` to delete `turns.jsonl.compact.*` files, sync the directory, truncate torn trailing lines, and compact away any `put`/`done`/`extracted` records whose ID is tombstoned. Suite passed (`30/30`).
4. **In-process stale temp cleanup, failure non-acknowledgment & retry** (`does not complete forget until its tombstone is synced`):
   - **Red (from Spec review):** After `initialize()`, injecting a stale `turns.jsonl.compact.88888.1.stale.tmp` before a subsequent `forgetSession` failed `expect(await readdir(failPath)).toEqual(["turns.jsonl"])` because stale temp files were only swept at startup.
   - **Green:** Added `cleanupCompactFilesLocked`, `flushDirSyncLocked`, `unacknowledgedForgotten` scope-retry retention, and `rollbackFailed` fail-closed checks inside `quiesceAndForget` and `appendLines`. Suite passed (`30/30`).
5. **Concurrent quiescing, neighbor offset remapping & rollback format** (`waits for an in-flight write before the forget tombstone and rejects replay`, `serializes forget after eligibility and before the body write`):
   - Verified concurrent neighbor append acceptance, concurrent target resend refusal, `seenCandidates`/`isExtracted` reporting forgotten while quiescing, mid-drain compaction of a middle turn with trailing neighbor offset remap (`persistFailures: 0`), and standard JSONL ops. Suite passed (`30/30`).

## Incremental & Submitted-Revision Checks

- **Incremental checks:** Ran `npx vitest run src/__tests__/source-turn-spool.test.ts` (`30/30`) after every TDD slice and every review-fix round; ran `npm run typecheck` and `npm run lint` (`eslint . --max-warnings=0` + `node scripts/test-guard.mjs`, 3,614 cases unchanged) after Slice 4 and after Round 1, Round 2, and Round 3 review fixes.
- **Isolated live service & matched control (`verify-runir`):** Launched two disposable isolated service instances on dynamic local ports with fresh temp homes and synthetic fixture inputs (no owner profiles/data, no paid inference, never port `7700`):
  - Doctor passed `6/6` (`port`, `dataDir`, `revision`, `ready`, `authRequired`, `authAccepted`).
  - Journey run (`session-1-paused.json` + `session-2-upgraded.json` -> `session-3-question.json`, plus second-route `GET /memory/get` and `GET /memory/lineage`): recalled `count: 2` with both `sourceExcerpts` and the pause currency note.
  - Matched control run (`session-1-paused.json` -> `session-3-question.json`, skipping session 2): recalled `count: 1` with plain pause line and no upgrade mention.
  - Erasure check on a copy of the `turns.jsonl` file written by the isolated disposable journey instance: `forgetSession("verify-owner", "session-1")` erased both `session-1` turn IDs, shrank `turns.jsonl` from `3,547` bytes to `1,902` bytes, removed all `session-1` plaintext, preserved `session-2` plaintext, and yielded `pending: 0` on cold restart.
  - Both isolated instances were stopped and `scripts/verify-runir.mjs cleanup` removed `src/node_modules` before running the full test suite.
- **Submitted-revision checks:** `docs` (`git diff --check` + `repository-artifact-boundary.test.ts`), `typecheck` (`tsc --noEmit`), `lint` (`eslint --max-warnings=0` + `test:guard`), and full `test` (`vitest run`: 315 test files passed, 3,470 tests passed, 0 failures) all pass at the submitted revision.

## Observed Rollback Verification

Executed the unchanged base-revision (`b76e85d`) `SourceTurnSpool` implementation directly against a disposable directory compacted by this revision after `forgetSession("u-rb", "sess-forget")` erased one drained turn (`MARKER_ROLLBACK_DRAINED_902`) and one pending turn (`MARKER_ROLLBACK_FORGET_901`) while retaining one neighbor (`MARKER_ROLLBACK_KEEP_903`):

- Base `b76e85d` `initialize()` succeeded cleanly with `pending: 1` and `files: ["turns.jsonl"]`.
- Base `b76e85d` `drain()` yielded only `["MARKER_ROLLBACK_KEEP_903"]`.
- Base `b76e85d` `append()` rejected resending both forgotten turns (`baseRejectPendingResend: true`, `baseRejectDrainedResend: true`) and accepted a new post-rollback append (`MARKER_ROLLBACK_POST_APPEND_904`).
- Raw byte inspection of `turns.jsonl` confirmed zero bytes of either forgotten marker (`hasForgottenPendingBytes: false`, `hasForgottenDrainedBytes: false`).

## Separate Code Reviews (Standards and Spec)

Three fresh, parallel, read-only review rounds were run against pinned base `b76e85d` (`src/capture/source-turn-spool.ts` and `src/__tests__/source-turn-spool.test.ts`):

- **Standards axis:**
  - **Round 1:** 0 hard violations, 6 judgement calls (post-rename state split across `syncDirectory`, duplicated quiesce loop in `forget`/`forgetScope`, duplicate offset counter in `initialize`, extending existing `it(...)` cases vs new IDs, repeated `prepareSourceTurn` blocks, slice-numbered marker names). Fixed state split, extracted `quiesceAndForget`, passed `offset` from `forEachJournalLine`, parameterized `turn(overrides?)`, and renamed markers to behavior-descriptive names; retained existing `it(...)` IDs to comply with `test:guard`.
  - **Round 2:** 0 hard violations, 3 judgement calls (unused `excludePath`/return in `cleanupCompactFilesLocked`, unbounded `keptPendingOffsets` storing drained IDs, interleaved `failPath`/`rollbackPath` test blocks). Fixed all three.
  - **Round 3:** 0 hard violations, 5 non-blocking judgement calls (length/flag on `compactJournalLocked`, class size, extended `it(...)` test cases under `test:guard`, bracket-patched `syncDirectory` in test, minor local duplication/naming). Added invariant comment on `unacknowledgedForgotten`; no hard violations remain.
- **Spec axis:**
  - **Round 1:** 0 scope creep, 3 findings (in-process stale `.compact.*` temp files not swept after `initialize()`, split-brain in-memory state if `syncDirectory()` fails after `rename()`, `forget`/`forgetScope` returning early when `rollbackFailed` is true). Fixed all three and retested (`30/30`).
  - **Round 2:** 0 scope creep, 6 findings (`appendLines()` not flushing `pendingDirSync`, scope retry returning `[]` after post-rename `syncDirectory()` failure, `seenCandidates`/`extractedBatch` not checking `forgetting`, `syncDirectory()` ignoring POSIX `EPERM`, `pendingDirSync` set after loop instead of per unlink, missing same-prefix `userId` test). Fixed all six and retested (`30/30`).
  - **Round 3:** 0 missing requirements, 0 scope creep, 0 blocking findings, 1 low nit (`unacknowledgedForgotten.delete` running when `trackUnacknowledged` is `false`). Guarded deletion by `if (trackUnacknowledged)` and retested (`30/30`, `typecheck`, `eslint`, full suite).

## Limitations & Coverage Gaps

- **Storage media and filesystem snapshots:** Application-level file compaction removes bytes from controlled spool files (`turns.jsonl` and `turns.jsonl.compact.*`), but cannot overwrite previously freed filesystem blocks, journaled filesystem metadata, or OS-level APFS / Time Machine snapshots.
- **Copies outside the spool:** Copies held outside the controlled spool directory (external backups, downstream databases, host logs, or third-party caches) are outside `SourceTurnSpool` scope.
- **Synchronous whole-journal compaction and drained-turn retention:** Compaction rewrites the full `turns.jsonl` file while holding the spool sequence lock, blocking concurrent captures until compaction completes; `forgetSourceSession` / `forgetSourceUser` can also invoke two compactions when database IDs extend spooled IDs, and `put` lines for drained non-forgotten turns remain in `turns.jsonl` until a forget compaction or future bounded retention cleanup.
- **Fail-closed startup scrub:** If `initialize()` encounters a legacy tombstone-only spool and compaction/scrubbing fails (e.g., disk full or permission error), `initialize()` rejects rather than silently serving an unscrubbed spool, which keeps capture unavailable until storage recovers.
- **Test and environment limits:** Interrupted compaction was verified via simulated leftover temp files, file-sync failures, and directory-sync failures rather than an OS `SIGKILL` mid-rename; temp-write, `rename()`, temp-cleanup failure branches, and live end-to-end SurrealDB `forgetSourceSession`/`forgetSourceUser` calls were not separately fault-injected; capture latency under large-journal compaction was not benchmarked; no paid inference was used; existing Vitest `it(...)` blocks were extended rather than adding new test IDs due to `test:guard`; recall output was unchanged so the turn-by-turn recall replay harness was not triggered.

## Vision & Ideal-State Alignment / Drift Check

- **Aligned (`STRATEGY.md` — permanent deletion):** Physically compacting forgotten turn bodies and markers out of `turns.jsonl` and recovery copies while keeping tombstones aligns directly with the product commitment to distinguish permanent deletion from archiving across restarts and replays.
- **No product-boundary drift:** Least privilege, startup, capture, recall, plugin behavior, project grants, and HTTP routes remain unchanged; delivery remains off.
- **Noted follow-up tensions (`IDEAL_STATE.md`):** `IDEAL_STATE.md` expects cleanup to run in the background without blocking work; fail-closed legacy startup scrubbing and synchronous whole-journal compaction while capture waits are intentional safety trade-offs for this repair and should be followed up with bounded drained-turn retention and single-pass session erasure.
