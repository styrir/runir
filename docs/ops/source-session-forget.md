# Owner-Only Source Session Forget (`POST /memory/forget`)

Permanent, exact-scope erasure for captured source sessions is exposed on the
existing owner-only `POST /memory/forget` HTTP route via the `sourceSessionId`
selector. It closes the gap between fact-level soft/hard forget (`memoryId` /
`query`) and physical removal of captured `session_turn`, `session_turn_chunk`,
`source_turn_evidence`, directly backed and sole-supported derived `semiote`
facts, and Rúnir-controlled source spool bytes (`turns.jsonl`).

## HTTP Contract & Authorization

- **Endpoint:** `POST /memory/forget` (existing owner-only route; no model-facing
  MCP tool or broader scoped authority is added).
- **Authorization:** Owner `RUNIR_API_KEY` only.
  - Active scoped hook (`rhk_*`) and store (`rst_*`) bearer tokens (when
    `RUNIR_SCOPED_AUTH_ENABLED=1`) are denied with `403` (middleware plus
    in-handler defense-in-depth `getRequestAuth` check).
  - Context (`rctx_*`), passage (`rpsg_*`), Claude HTTP hook (`rhh_*`),
    revoked/expired/unknown, disabled-policy, and missing bearer tokens are
    denied with `401`.
- **Selectors (mutually exclusive):** Provide **exactly one** of `memoryId`,
  `sourceSessionId`, or `query`. Malformed JSON, non-object bodies, missing
  selectors, or multiple selectors return `400` without mutating storage or the
  local spool.
- **`sourceSessionId` validation:** Must be a non-empty trimmed string of length
  `1..512` with no leading/trailing whitespace and no ASCII control characters
  (`0x00..0x1f`, `0x7f`). Matches `session_id` by **exact equality** for the
  resolved `userId` — never wildcards across projects, prefix-similar sessions,
  or other users. Note that scoped hook (`rhk_*`) captures store
  `<project>::<sessionId>` as `session_id`, whereas owner captures store the
  raw `sessionId` (or `runirSession.id`).
- **Permanent semantics:** `sourceSessionId` always performs permanent erasure.
  Omitting `hardDelete` or passing `hardDelete: true` is accepted; passing
  `hardDelete: false` or a non-boolean `hardDelete` returns `400`.
- **Response (`200`, `Cache-Control: no-store`):**
  ```json
  {
    "success": true,
    "sourceSessionId": "project:north::sess-shared",
    "forgottenTurns": 2,
    "suppressedFacts": ["<direct-fact-id>", "<sole-derived-fact-id>"],
    "message": "Source session project:north::sess-shared permanently forgotten"
  }
  ```

## Erasure, Retry, Overlay, and Non-Resurrection Semantics

1. **Spool-first physical compaction:** `forgetSourceSession` calls
   `spool.forgetSession(userId, sourceSessionId)` first so queued replays cannot
   recreate erased turns, then queries `session_turn` for `(userId, sourceSessionId)`
   and calls `spool.forget(dbIds)` to compact any remaining journal records and
   write deduplicated `{"op":"forget","id":"<sha256>"}` tombstones.
2. **Retry safety across transient DB or cascade errors:** Both discovered turn
   IDs and affected fact IDs (direct and sole-supported derived) are tracked
   per-spool in `pendingSessionDbCleanup` until the final SurrealDB deletion
   transaction commits. If SurrealDB fails transiently before lookup, during
   `suppressUnsupportedDerivedFacts`, or during transaction commit,
   `POST /memory/forget` returns `500` without acknowledging erasure, and
   retrying the same request completes deletion and overlay eviction.
3. **Derived-support cascade and atomic physical deletion:** Before deleting
   seed `semiote` rows (so `semiote_relations` remain traversable),
   `suppressUnsupportedDerivedFacts` computes sole-supported derived dependents
   up to 8 hops while leaving dual-supported and independent facts active.
   Affected `semiote_relations` edges are removed, and an atomic SurrealDB
   transaction deletes matching `source_turn_evidence`, `session_turn_chunk`,
   `session_turn`, and all directly backed and sole-supported derived `semiote`
   rows. The transaction also clears each matching [project status field](project-state-forget.md)
   and resets affected continuity snapshots to the surviving fields. Forget by
   memory ID or query applies the same rule to the selected fact and its
   suppressed dependents. Existing exports change on the next export. The
   vault export skips archived facts that Forget retired (`forgotten` or
   `source_revoked`), and it no longer counts them as the tenant's own when it
   decides whether a synthesis note may be exported. Vault files written for
   such facts before they were forgotten are removed by the next export's
   sweep. Synthesis notes are safe only because the synthesizer reads the
   legacy `memories` table, which no route writes any more: it produces no
   notes from current facts, and Forget does not clear `synthesis_notes`. If
   synthesis is pointed at current facts, Forget must clear the notes those
   facts contributed to.
4. **Immediate live reader eviction:** `POST /memory/forget` evicts all
   forgotten/suppressed IDs via `runtime.overlayRegistry.evictMemoryIds(...)`
   (without creating empty tenant buckets) and clears `bm25StatsCache`,
   preventing recently captured facts from resurfacing in `/hooks/recall`
   before TTL expiry or restart.
5. **Non-resurrection:**
   - Because directly backed and sole-supported derived `semiote` rows are
     physically deleted, `GET /memory/get/:id`, `GET /memory/lineage/:id`, and
     `POST /memory/restore` return `404`, and
     `POST /memory/search { includeInactive: true }` returns zero matches.
   - As defense-in-depth for any soft-revoked dependent rows,
     `restoreMemoryById` (`POST /memory/restore`) also excludes rows with
     `inactive_reason = 'source_revoked'`,
     `payload.inactiveReason = 'source_revoked'`, or
     `source_turn_link_state = 'revoked'`, while keeping legacy soft-inactivated
     `memoryId` restore behavior intact.
   - In `POST /hooks/capture`, forgotten spool tombstones are checked before the
     `content_only` repeat shortcut, so resending identical forgotten turns
     (both keyed and `content_only`, before or after cold restart) skips
     extraction (`skipped: true`, `reason: "already captured"`) and creates zero
     new `semiote` rows, `session_turn` rows, or `turns.jsonl` plaintext bytes.

## Repeated prompts after capture and Forget

With source storage enabled and a working source key, capture checks each
user message against completed extractions for that user and canonical
project. Schedulers can open a fresh session on every run, so session and
client do not partition this check. It uses the existing HMAC of the full
redacted source and the key fingerprint. Wording, host labels and similarity
play no part. An edit that changes the redacted text gets a new decision.
Without a project key or with a truncated source, only the previous turn
identity rules apply.

A new copy gets its own source record but stays out of extraction, including
the context sent with a new assistant reply. The original fact can still
appear once in recall. This does not clean up earlier restatements.
Replaying the original keyed opener with a later reply still supplies context
for that growing exchange. Give replies native keys or epoch and ordinal
pairs for replay protection. Repeated assistant text alone cannot identify
a retry.

Forgetting a source session tombstones its turn IDs. Replaying a tombstoned
turn or a previously skipped copy cannot extract it. Once the last actual
extraction is erased, the same words under a new ID are eligible again.
For a content-only user turn this requires a new session or client because
its ID includes the text. Forgetting a fact alone leaves the source marker.

The spool rebuilds its in-memory counts from the journal, including older
markers paired with their source records. A stored turn alone cannot prove
extraction succeeded. The database indexes identify turns and sessions,
so capture uses one additional map lookup per eligible new message and no
additional database query. On Node 26.15.1 with 100,000 synthetic extraction
markers, 2,000 warmups and 10,000 fresh turn IDs per outcome, one-message
`seenCandidates` calls took 1.58 µs median and 2.17 µs p95 on hits, 1.54 µs
and 2.21 µs on misses. These timings exclude preparation, locking and I/O.

The standing prompt case in
[recorded-change-route.test.ts](../../src/__tests__/recorded-change-route.test.ts)
uses synthetic model responses. Before the change, three captures produced
three recalled phrasings. The fourth run now sees only the first. The same
case checks typed and edited messages, scope isolation, assistant source
links after a repeated prompt or “yes”, replay and re-entry after erasure.

## Scope Boundary & Delivery State

- **In scope:** `src/app/routes/memory/index.ts`, `src/app/routes/hooks/index.ts`
  (`getSourceTurnSpool` + `forgotten` precedence over `content_only`),
  `src/app/server.ts` (optional `sourceTurnSpool` injection on
  `CreateAppOptions`), `src/storage/overlay/overlay-store.ts`
  (`OverlayRegistry.evictMemoryIds`),
  `src/storage/surreal/source-turn-link-store.ts` (retry-safe pending turn/fact
  cleanup + physical deletion of revoked `semiote` rows and edges),
  `src/storage/surreal/memory-crud-store.ts` (`source_revoked` exclusion in
  `restoreMemoryById`), unit test extensions in
  `src/storage/surreal/verified-source-turns.test.ts`,
  `src/__tests__/memory-store-identity-spoof.test.ts`, and
  `src/__tests__/hooks-capture-integration.test.ts`, reproducible live
  qualification script `scripts/verify-source-session-forget.mjs`, `README.md`,
  and this record.
- **Unchanged / kept OFF:** Project context, project passage, session read, and
  desktop capabilities remain OFF by default. No new MCP tools, no broader
  scoped token permissions, and no changes to recall ranking or excerpt
  selection.

## Unchanged Baseline (`b1a72e1`) vs Post-Change

- **Baseline (`b1a72e1`, isolated SurrealDB + disposable spool):**
  - Captured paired `project:north::sess-shared` (`northTurns: 2`,
    `northChunks: 2`, `spoolHasNorthPlaintext: true`) and
    `project:south::sess-shared` (`southTurns: 2`, `spoolHasSouthPlaintext: true`).
  - `POST /memory/forget { userId: "verify-owner", sourceSessionId: "project:north::sess-shared" }`
    returned `400 {"error":"Provide memoryId or query"}` with zero storage or
    spool change.
  - Legacy `POST /memory/forget { userId: "verify-owner", memoryId, hardDelete: true }`
    returned `200`, yet left `northTurns: 2`, `northChunks: 2`, and target
    plaintext verbatim in `turns.jsonl`.
  - Baseline focused Vitest suites (`memory-store-identity-spoof.test.ts`,
    `source-turn-spool.test.ts`, `hooks-capture-integration.test.ts`): `83/83`
    passed.
- **Post-change (reproducible live qualification `scripts/verify-source-session-forget.mjs`):**
  - `87/87` checks across HTTP (`65`), Claude Code stdio MCP (`11`), and Codex
    stdio MCP (`11`) passed with `0` matrix violations, `0` storage violations,
    and `0` secret leaks across service logs, SurrealDB logs, and MCP stderr:
    - **Pre-forget positive controls (`8/8` `200`) & wrong-scope negatives (`3/3` `403`):**
      Verified `northTargetTurns: 2`, `northTargetChunks: 2`,
      `northTargetEvidence: 1`, `targetSemioteRowsById: 2`, `turns.jsonl`
      `8,556` bytes (`put: 10, done: 10`), target plaintext readable via
      `/context/passage` and Claude/Codex MCP `runir_source` for
      `project:north`, and denied (`403`) for `project:south`.
    - **Auth & validation denials (`5/5` auth `401`/`403`, `6/6` invalid `400`):**
      `rhk_*` (`403`), `rst_*` (`403`), `rctx_*` (`401`), `rpsg_*` (`401`),
      unauthenticated (`401`), malformed JSON, empty/leading-space/control-char
      `sourceSessionId`, ambiguous `{ sourceSessionId, memoryId }`, and
      `hardDelete: false` (`400`) all refused without mutating storage or spool.
    - **Owner execution & idempotent repeat:** `POST /memory/forget { userId: "verify-owner", sourceSessionId: "project:north::sess-shared" }`
      returned `200`, `Cache-Control: no-store`, `forgottenTurns: 2`,
      `suppressedFacts` containing both the direct target fact and the
      sole-supported derived fact (`2` facts), while preserving the dual-supported
      derived fact, `project:north::sess-keep`, prefix-similar
      `project:north::sess-shared-2`, `project:south::sess-shared`, and
      `verify-other-user` `project:north::sess-shared`. Repeat call returned
      `200` with `forgottenTurns: 0, suppressedFacts: []`.
    - **Independent post-forget checks (live same-PID AND after cold restart of
      both `surreal` on `surrealkv://` and `runir-service`, plus `content_only`
      resend replay):**
      - SurrealDB: `northTargetTurns: 0`, `northTargetChunks: 0`,
        `northTargetEvidence: 0`, `leakedTargetChunkContent: 0`,
        `targetSemioteRowsById: 0`, `targetSemioteRowsByText: 0`; all four
        neighbor session sets remained `2` turns each.
      - Raw spool bytes: `["turns.jsonl"]` only (zero `.compact.*` temp files),
        shrank `8,556` -> `7,015` bytes (`put: 8, done: 8, forget: 2`), zero
        target plaintext bytes, all four neighbor plaintexts preserved.
      - Affected readers (`/hooks/recall`, `/memory/search` with
        `includeInactive: true`, `/context`, `/context/passage`,
        `GET /memory/get/:id`, `GET /memory/lineage/:id`,
        `POST /memory/restore`, Claude Code MCP `runir_context`/`runir_source`,
        Codex MCP `runir_context`/`runir_source`): zero resurfacing of forgotten
        or sole-derived facts; prior `fact_id` passage lookups denied (`403`),
        `GET /memory/get`, `GET /memory/lineage`, and `POST /memory/restore`
        returned `404`, `content_only` capture resend returned `skipped: true`
        with zero post-resend resurfacing on `/hooks/recall` and `/context`, and
        all survivors remained verified and readable.
      - Legacy `POST /memory/forget { memoryId }` + `POST /memory/restore`
        control passed (`200` forget -> `404` get -> `200` restore -> `200` get).

## Focused TDD Red-to-Green Record

Existing nearest Vitest `it(...)` cases were extended to keep `+0` new Vitest
test IDs (`npm run test:guard`: `3,614` distinct Vitest cases unchanged):

1. **Slice 1 — Storage retry safety, physical deletion & non-resurrection**
   (`src/storage/surreal/source-turn-link-store.ts`,
   `src/storage/surreal/memory-crud-store.ts`,
   `src/storage/surreal/verified-source-turns.test.ts`):
   - **Interface:** `forgetSourceSession` and `restoreMemoryById`.
   - **Red (initial + review follow-up):** `verified-source-turns.test.ts`
     failed first on transient DB error after spool compaction (`expected { forgottenTurns: 0, suppressedFacts: [] }`),
     and again after Round 1 review when injecting transient failure in
     `suppressUnsupportedDerivedFacts` (`received suppressedFacts: []` instead
     of `["pending-fact-1", "derived-sole-1"]`).
   - **Green:** Added per-spool `pendingSessionDbCleanup` tracking for both
     `turnIds` and `factIds`, computed sole-supported cascade prior to deletion,
     physically deleted affected `semiote_relations` and `semiote` rows in the
     erasure transaction, and added `source_revoked` / revoked-link exclusions
     to `restoreMemoryById` (asserting exact `!= 'source_revoked'` /
     `!= 'revoked'` predicates). Suite passed (`6/6`).
2. **Slice 2 — Owner-only `POST /memory/forget` `sourceSessionId` route & overlay eviction**
   (`src/app/routes/memory/index.ts`, `src/app/routes/hooks/index.ts`,
   `src/app/server.ts`, `src/storage/overlay/overlay-store.ts`,
   `src/__tests__/memory-store-identity-spoof.test.ts`):
   - **Interface:** HTTP `POST /memory/forget` via
     `createApp({ scopedPolicy, sourceTurnSpool })`.
   - **Red:** `memory-store-identity-spoof.test.ts` failed (`expected 500 to be 400`
     on malformed JSON and unimplemented `sourceSessionId` route/validation/eviction).
   - **Green:** Exported `getSourceTurnSpool()`, wired optional
     `sourceTurnSpool` into `CreateAppOptions` / `registerMemoryRoutes`, added
     owner defense-in-depth, JSON/selector/`sourceSessionId`/`hardDelete`
     validation, `forgetSourceSession` dispatch, `Cache-Control: no-store`, and
     `OverlayRegistry.evictMemoryIds`. Targeted suites (`5` files, `94/94`)
     passed.
3. **Slice 3 — `content_only` forgotten resend suppression**
   (`src/app/routes/hooks/index.ts`, `src/__tests__/hooks-capture-integration.test.ts`):
   - **Interface:** HTTP `POST /hooks/capture` with `content_only` messages
     after spool forget tombstone.
   - **Red (from Round 1 Spec review):** Extending
     `does not resurrect a forgotten turn without a row` failed with
     `received { skipped: false }` instead of `{ skipped: true, reason: "already captured" }`.
   - **Green:** Checked `candidates[position]?.forgotten && !row` before
     `turn.identityQuality === "content_only"`. Full suite (`51/51`) passed,
     including non-forgotten `content_only` repeat eligibility.
4. **Slice 4 — Qualification evaluator seam & live end-to-end driver**
   (`scripts/verify-source-session-forget.mjs`):
   - **Interface:** Exported `evaluateSourceSessionForgetMatrix(records)` pure
     evaluator and live CLI harness.
   - **Red (initial + review follow-up):** Scratch evaluator seam test failed
     with `ERR_MODULE_NOT_FOUND` before creation, and failed again after
     tightening the contract to explicit `allowed` and `contentValid` fields.
   - **Green:** Implemented fail-closed evaluator separating authorized vs
     denial counts by host/arm/endpoint and full isolated live qualification
     matrix (`87/87` passing).

## Rollback Compatibility

- Verified by loading the unchanged base (`b1a72e1`) `SourceTurnSpool`
  implementation against a spool directory compacted by this revision after
  `forgetSession`: `b1a72e1` `initialize()` opened `["turns.jsonl"]` cleanly,
  drained only surviving neighbor turns, rejected resending the forgotten turn,
  accepted new appends, and observed zero forgotten plaintext bytes.
- Because persisted SurrealDB `session_turn`, `session_turn_chunk`,
  `source_turn_evidence`, directly backed `semiote`, and sole-supported derived
  `semiote` rows are physically deleted, rolling back to `b1a72e1` cannot
  resurface forgotten turns or facts through `/hooks/recall`, `/context`,
  `/context/passage`, `GET /memory/lineage/:id`, `POST /memory/search`, or
  `POST /memory/restore`. On rolled-back `b1a72e1`, calling
  `POST /memory/forget { sourceSessionId }` returns `400` again.

## Repository Checks & Live SQL Suites

- Live SurrealDB SQL suites (`src/__tests__/source-turn-live-sql.test.ts` and
  `src/__tests__/source-turn-lookup-live-sql.test.ts` against ephemeral SurrealDB):
  `2/2` files, `3/3` tests passed.
- Installed MCP plugin smoke (`npm run test:runir-mcp:installed`): passed
  (fresh bundle SHA-256 matched both packages; Claude Code and Codex smoke passed).
- Targeted Vitest suites (`memory-store-identity-spoof.test.ts`,
  `verified-source-turns.test.ts`, `hooks-capture-integration.test.ts`,
  `api-auth.test.ts`, `source-turn-spool.test.ts`,
  `repository-artifact-boundary.test.ts`): `6/6` files, `96/96` tests passed.
- `npm run typecheck` (`tsc --noEmit`), `npm run lint` (`eslint . --max-warnings=0`
  + `test:guard`: `3,614` distinct Vitest cases unchanged), full `npm run test`,
  and isolated `verify-runir` verification are bound to the exact submitted
  revision via repository checks (`docs`, `typecheck`, `lint`, `test`).

## Separate Code Reviews (Standards and Spec)

Two fresh, parallel, read-only review rounds were run against pinned base
`b1a72e1cfd6f37e5453733df88145512d25baf7a` covering all 12 modified/new files:

- **Standards axis:**
  - **Round 1 (`REQUEST CHANGES` — 2 hard violations, 6 non-blocking judgement calls):**
    - Hard violations: tracker ID leaked in a scratch path in this document and
      hardcoded as output directory in `scripts/verify-source-session-forget.mjs`.
      Fixed by removing all tracker IDs and writing qualification reports under
      `.styrir/runs/source-session-forget/<runId>/report.json`.
    - Judgement calls: tightened `restoreMemoryById` unit test to assert exact
      negation predicates (`!= 'source_revoked'`, `!= 'revoked'`); moved overlay
      eviction onto `OverlayRegistry.evictMemoryIds` (fixing Feature Envy);
      extracted `invalidateAfterForget` / `forgetSingleMemory` in
      `src/app/routes/memory/index.ts`; deduplicated target capture spec and
      survivor passage checks and separated `allowed` vs `contentValid` in
      `scripts/verify-source-session-forget.mjs`.
  - **Round 2 (`APPROVE` — 0 hard violations, 4 non-blocking baseline smells):**
    Verified all Round 1 fixes, zero internal-marker hits across all 12 files,
    `eslint --max-warnings=0` and `tsc --noEmit` clean, and `+0` new Vitest IDs.
    Non-blocking smells noted: intra-file `PerTenantStore` delegation option in
    `OverlayRegistryImpl.evictMemoryIds`, minor `(spool, scopeKey)` helper
    parameters in `source-turn-link-store.ts`, marker literal reuse in
    `scripts/verify-source-session-forget.mjs`, and intentional existing-test
    extension under `docs/agent-guidance/test-admission.md`.
- **Spec axis:**
  - **Round 1 (`REQUEST CHANGES` — 4 blocking findings, 0 blocking scope creep, 3 minor notes):**
    - Blockers: (1) tracker ID in doc/script (fixed); (2) soft-inactivated
      `semiote` rows could resurface via `GET /memory/lineage/:id`,
      `POST /memory/search { includeInactive: true }`, or rolled-back
      `POST /memory/restore` (fixed via physical deletion of direct and
      sole-supported derived `semiote` rows and edges, verified by live SQL +
      `87/87` qualification); (3) `content_only` forgotten turns bypassed
      `forgotten` check in `POST /hooks/capture` (fixed via TDD Slice 3 +
      verified post-restart resend in qualification); (4) transient cascade
      failure lost `directlySuppressed` on retry (fixed by tracking pending
      `factIds` alongside `turnIds` in `pendingSessionDbCleanup`, verified via
      TDD Slice 1).
    - Minor notes: clarified active-scoped `403` vs revoked/expired/disabled
      `401` and `<project>::<sessionId>` vs raw `sessionId` in `README.md` and
      this document.
  - **Round 2 (`APPROVE` — 0 blocking findings, 0 scope creep, 3 minor non-blocking notes):**
    Verified all 4 Round 1 blockers fixed and all C8B contract requirements
    matched 1:1 with the `87/87` live qualification report. Minor non-blocking
    notes recorded under Limitations below.

## Limitations & Coverage Gaps

- **In-process pending-retry map & hard-crash window:** `pendingSessionDbCleanup`
  in `source-turn-link-store.ts` is an in-memory `WeakMap` keyed by spool
  instance. If the service crashes *after* spool compaction or
  `DELETE semiote_relations` completes and *before* the SurrealDB erasure
  transaction commits, a post-crash retry still erases every turn present in
  SurrealDB (`SELECT ... FROM session_turn`), while any spool-only turn without
  a DB row remains unverified (`unavailable`/`pending` with zero turn bytes) and
  a sole-supported derived row already marked `source_revoked` would stay
  inactive (blocked from active reads and `/memory/restore`).
- **Cross-session evidence links & `recentWrites` dedup cache:** `forgetSourceSession`
  deletes `source_turn_evidence` by forgotten `turn_id`, leaving any unrelated
  surviving turn's dedup-linked `source_turn_evidence` row untouched (cannot
  resurface forgotten text because the `semiote` row is deleted and passage
  reads never use `source_turn_evidence`). Likewise, `runtime.recentWrites`
  (5-minute write-arbitration dedup cache) is unchanged on forget (matching
  legacy `memoryId`/`query` forget; cannot leak or resurface forgotten text).
- **Storage media / external copies:** Application-level DB deletion and spool
  compaction cannot overwrite OS-freed blocks, APFS/Time Machine snapshots, or
  copies already exported outside Rúnir.
- **No recall-ranking change:** Recall ranking, excerpt selection, and
  supersession behavior are unchanged, so the turn-by-turn recall replay harness
  was not triggered.
- **Local synthetic qualification only:** Live checks used disposable temp homes,
  invented data, local Ollama embeddings (`nomic-embed-text:v1.5`), and fixture
  capture facts (no paid inference, no owner profiles/data, never port `7700` or
  `39410`).

## Vision & Ideal-State Alignment / Drift Check

- **Aligned (`STRATEGY.md` & `IDEAL_STATE.md`):** Delivers explicit, owner-only
  permanent deletion of captured source sessions and sole-supported derived
  facts across storage, spool bytes, live overlays, cold restarts, and replays
  without widening model or scoped-token authority.
- **No product-boundary drift:** Model tool schemas, default-off delivery flags,
  project grant separation, and legacy `memoryId`/`query` forget/restore
  contracts remain intact.
