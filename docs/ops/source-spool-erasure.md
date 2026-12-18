# Source Spool Permanent Erasure

`SourceTurnSpool` (`src/capture/source-turn-spool.ts`) durably buffers captured source turns in an append-only JSONL journal (`turns.jsonl`) before background persistence to SurrealDB.

## Behavior

- **Permanent byte removal on forget:** `forget(ids)`, `forgetSession(userId, sessionId)`, and `forgetUser(userId)` stream-compact `turns.jsonl` into an exclusive mode-`0600` temp file (`turns.jsonl.compact.*`), dropping all `put` (including duplicate/superseded `put` lines), `done`, and `extracted` records for forgotten IDs while preserving all unrelated records and emitting deduplicated `{"op":"forget","id":"<sha256>"}` tombstones.
- **Exact scope discovery:** `forgetSession(userId, sessionId)` and `forgetUser(userId)` match exact `userId` / `sessionId` equality across in-memory pending/extracted maps and on-disk `turns.jsonl` records (including turns already drained via `op: "done"`). Prefix-similar sessions and users are never matched.
- **Crash, concurrency, and failure safety:**
  - Active in-flight `drain()` writes for targeted IDs and active `readTurn()` reads are quiesced before compaction renames `turns.jsonl`. While quiescing, targeted IDs are treated as forgotten by `seenCandidates`, `extractedBatch`, `reserveCapture`, `commitCapture`, `markExtracted`, `append`, and `drain`.
  - Compaction fsyncs the temp file, atomically renames it over `turns.jsonl`, updates surviving `pending` offsets and `forgotten`/`extracted` state atomically, removes any stale `turns.jsonl.compact.*` recovery copies, and fsyncs the spool directory.
  - Failures during temp write, file sync, rename, temp cleanup, or directory sync reject without acknowledging erasure. Unacknowledged scope IDs remain tracked in memory across post-rename directory-sync failures so scope retries still return them, and subsequent appends flush any pending directory sync before acknowledging capture durability.
  - Cold startup (`initialize()`) deletes leftover `turns.jsonl.compact.*` files, truncates unacknowledged torn trailing lines, and scrubs any legacy tombstone-only `turns.jsonl` that still contains `put`/`done`/`extracted` records for forgotten IDs.
- **Rollback safety:** Compacted journals use only existing JSONL record operations (`put`, `done`, `extracted`, `forget`). Rolling back to an earlier service revision reads surviving records and tombstones normally and cannot restore erased source text.

## Scope Boundary

This change is limited to `SourceTurnSpool` storage compaction and recovery. HTTP forget routes, recall ranking/excerpts, plugin behavior, and project grant wiring remain unchanged.

## Verification Summary (Isolated Disposable Storage)

- **Baseline (pre-change `b76e85d`):** `forgetSession` missed already-drained turns (returned 1 of 2 target IDs) and left plaintext for both pending and drained targets in `turns.jsonl`.
- **Post-change independent disk check:** `forgetSession` erased both pending (including superseded `put`) and drained targets (`0` target marker bytes on disk, `turns.jsonl` only), preserved neighboring and prefix-similar sessions/users, rejected resends after cold restart, and scrubbed legacy tombstone spools and leftover `.compact.*` temp files on startup.
- **Isolated live service check:** Verified startup, Doctor (`6/6`), paused-work capture/recall journey and matched control, and permanent session erasure on a copy of the live HTTP-captured `turns.jsonl` (`3547` -> `1902` bytes, session-1 plaintext removed, session-2 preserved).
- **Repository gates:** `npm run typecheck`, `npm run lint` (`eslint` + `test:guard`), `npm run test`, and `repository-artifact-boundary.test.ts` pass at the submitted revision.
