# Desktop search hidden-row ranking invariance

This record documents the fix and verification ensuring withheld desktop records (`local-only`, `audio`, `contains-excluded-source`, and messages in withheld conversations) never influence authorized cloud desktop search ranking, top-k selection, counts, metadata, snippet selection, or pagination in `apps/mac/` (`MinniCore` / `minni`).

Desktop recall remains separate from project and session recall, keeps all delivery switches held **OFF**, adds no consumer grants or permissions, and leaves mid-request authority rechecks and range Forget on imported rows to their separate repairs.

## Root cause and fix summary

- **Pre-change base (`refs/remotes/origin/main`):** `195b8aef630b9825f9b9a4c6d1f19a61d209901b`.
- **Unchanged defect:**
  1. `EventStore.search` (`apps/mac/Sources/MinniCore/Store.swift`) ranked `summaries_fts`, `events_fts`, and `messages_fts` with SQLite FTS5 `bm25(...)` before applying `LIMIT`, allowing withheld rows in the shared FTS5 tables to alter global IDF and `avgdl` and reverse visible cloud FTS ordering (adding 40 withheld `local-only` events reversed `["ev-fts-a", "ev-fts-b"]` to `["ev-fts-b", "ev-fts-a"]`).
  2. `MCPHandler.call("search", ...)` (`apps/mac/Sources/MinniCore/Recall.swift`) called `store.withheldSearch(...)` for cloud consumers, leaking exact forbidden query-match counts in `localOnlyWithheld` (`0 -> 40`) and `access_log.withheld_count` (`0 -> 40`).
  3. `EventStore.search` did not exclude messages whose parent `conversations` row was withheld, and cloud `search` could expose a withheld `local-only` keyframe ID in `anchorId`.
- **Changes implemented:**
  - `apps/mac/Sources/MinniCore/Store.swift`:
    - Pins multi-table search reads (`summaries`, `events`, `messages`) and `requireCompleteForget` inside one shared `readingSnapshot` (deduplicated with `query`), applying all eligibility predicates (`NOT withholdingPredicate` including parent `conversations.flags`, `includeRaw`, `start`/`end`, `apps`) in SQL **before** scoring, sorting, or slicing.
    - Replaces shared FTS5 `bm25(...)` with a corpus-independent per-document `SearchScorer` (BM25-style saturated term frequency normalized against a fixed reference document length, title coverage boost, and contiguous exact-phrase boost, with case- and diacritic-folded tokenization aligned across FTS5 `MATCH` and scoring) and a strict total deterministic tie-break `(scoreMicro DESC, tsMs DESC, id ASC, typeOrder ASC)`.
    - Defers `deltaAnchorID` resolution until after top-k pagination (`offset ..< offset + cap`), inspecting strictly the immediate preceding non-delta keyframe and returning `nil` for cloud search when that immediate keyframe is withheld (never falling back to an older unrelated visible keyframe, while preserving local access and `get_events` anchor semantics).
    - Aligns `withheldSearch` with `SearchScorer` and conversation-level withholding.
  - `apps/mac/Sources/MinniCore/Recall.swift`:
    - Keeps search eligibility ahead of counts and delivery metadata: cloud `search` never calls `withheldSearch`, keeping `localOnlyWithheld: 0` and `access_log.withheld_count: 0` invariant when forbidden data varies while preserving the existing `timeline`, `get_events`, and `get_conversation` wire contracts.
  - `apps/mac/Tests/MinniCoreTests/DesktopSearchHiddenRowInvarianceTests.swift`, `FixRound1Tests.swift`, `FixRound2Tests.swift`:
    - Adds focused Swift regression tests covering 40 partial-match and 120 full-match withheld perturbations, exact ties, multi-page pagination, filtered search (`apps` + `start`/`end`), truncated snippets and contact masking, withheld delta anchors with older visible keyframes, withheld parent conversations, NFD Unicode queries, read-only `EventStore.reading`, useful relevance ranking, visible positive additions, and preserved local-only access.
  - `scripts/verify-desktop-hidden-ranking.mjs`:
    - Standalone isolated end-to-end verification driver exercising the real built `apps/mac` `minni serve --port <ephemeral>` HTTP JSON-RPC `/mcp` endpoint with bundled `CSQLite 3.55.0` and isolated `HOME`, `TMPDIR`, and `MINNI_DATA_DIR` under `.styrir/runs/`.

## TDD red -> green record

| Slice & public seam | What it catches / misses | Observed RED failure | Minimal GREEN result |
| --- | --- | --- | --- |
| 1. `EventStore.search` (`DesktopSearchHiddenRowInvarianceTests.swift`) | *Catches:* shared FTS5 ranking reversal on 40 partial and 120 full-match withheld rows, tie/pagination drift, loss of useful relevance ranking, visible positive control, local-only access. *Misses:* MCP HTTP serialization, `localOnlyWithheld`, live `minni serve`. | `XCTAssertEqual failed: ("["ev-fts-b", "ev-fts-a"]") is not equal to ("["ev-fts-a", "ev-fts-b"]")` after adding 40 `local-only` events (`3` failures). | Replaced shared FTS5 `bm25()` with pre-eligibility SQL filtering and corpus-independent scoring in `Store.swift`; `DesktopSearchHiddenRowInvarianceTests` passed (`1/1`, `0.137s`). |
| 2. `MCPHandler.handle` `POST /mcp` `search` (`DesktopSearchHiddenRowInvarianceTests.swift`) | *Catches:* cloud wire JSON drift (`localOnlyWithheld: 0 -> 120` raw / `0 -> 40` summary), `access_log` `withheldCount` drift, multi-page cursor drift, snippet truncation & masking, local access. *Misses:* live process restart/revocation. | `localOnlyWithheld` drifted `0 -> 120` (raw) and `0 -> 40` (summary); `access_log` drifted `search:*:0` -> `search:*:120` / `search:*:40`. | Stopped calling `withheldSearch` in `MCPHandler.call("search", ...)` (`Recall.swift`) and aligned `FixRound1Tests`/`FixRound2Tests` `search["localOnlyWithheld"]` expectations to `0`; `29/29` passed (`4.67s`). |
| 2b. Withheld parent conversation & immediate delta anchor (`DesktopSearchHiddenRowInvarianceTests.swift`) | *Catches:* messages inside a `local-only` conversation leaking into cloud search; cloud search falling back to an older unrelated visible keyframe when the immediate keyframe is `local-only`; NFD query mismatch; read-only search & bounds. *Misses:* live `minni serve` I/O. | First RED: `["msg-in-withheld-conv"] != []`. Review RED: `XCTAssertNil failed: "older-visible-anchor"` when an older visible keyframe preceded the withheld keyframe. | Added `NOT withholdingPredicate(alias:"c")` on `messages` join, `deltaAnchorID` immediate-keyframe check deferred post-slice, and `SearchScorer` folded NFD tokenization; `30/30` `MinniCoreTests` + `5/5` `T3StoreTests` passed (`2.90s`). |
| 3. `evaluateDesktopSearchInvariance` & real isolated `minni serve` driver (`scripts/verify-desktop-hidden-ranking.mjs`) | *Catches:* live `minni serve` restart-only stability, 40 partial + 120 full-match forbidden perturbations across raw, filtered, long-snippet, paginated, and summary-only calls, denials (`401`, `-32602`), `access_log`, consumer revocation rollback, and `PRAGMA integrity_check`. *Misses:* installed app bundle / live `:39410`. | Initial RED: `ERR_MODULE_NOT_FOUND` on `scripts/verify-desktop-hidden-ranking.mjs`; review RED: `filteredDrift.ok === true !== false` before `cloudFilteredText`/`cloudLongText` checks were added. | Implemented `evaluateDesktopSearchInvariance` and live isolated driver; `node:test` scratch harness passed (`2/2`, `91.7ms`) and live driver passed (`15/15`, `0` diffs). |

## Before / after observations on real isolated `minni serve`

All runs used disposable invented data, ephemeral loopback ports, and isolated `HOME`, `TMPDIR`, and `MINNI_DATA_DIR` under `.styrir/runs/` (never port `7700`, port `39410`, live capture, or owner profiles):

| Control arm | Unchanged baseline (`195b8aef`) | Candidate (submitted revision) |
| --- | --- | --- |
| Restart-only control (no data change across `minni serve` restart) | `cloudRawIds: ["ev-fts-a", "ev-fts-b"]` unchanged; `localOnlyWithheld: 0`; `401` unauth; `-32602` tier-1 `get_events`. | `cloudRawIds: ["ev-fts-b", "sum-vis-1", "ev-fts-a"]` unchanged; `0` diffs across raw, filtered, long-snippet, 3 tie-pagination pages, summary-only, `access_log`, and denial controls. |
| +40 partial-match withheld `local-only` events (`ev-hidden-fts-1..40`) | **FAIL — rank reversed** (`["ev-fts-a", "ev-fts-b"]` -> `["ev-fts-b", "ev-fts-a"]`). | **PASS — byte-identical** (`["ev-fts-b", "sum-vis-1", "ev-fts-a"]`, `localOnlyWithheld: 0`, `0` diffs, `0` forbidden sentinels). |
| +120 full-match withheld rows (40 events, 40 summaries, 40 messages in a withheld conversation; strictly forbidden data only) | **FAIL — rank flipped back AND leaked metadata/logs** (`localOnlyWithheld: 0 -> 40`, `access_log.withheldCount: 0 -> 40`). | **PASS — byte-identical** (`localOnlyWithheld: 0`, `access_log.withheldCount: 0`, filtered, truncated 2,000-char snippet, 3 tie pages, and summary-only payloads unchanged). |
| Visible positive change, useful ranking, limits, local-only access, rollback & integrity | Not verified in unchanged baseline. | Adding authorized `ev-fts-top` immediately moves it to rank `#1`; older focused exact-phrase `ev-rank-strong` outranks newer noisy `ev-rank-noisy`; `ev-long-trunc` enforces 2,000-char snippet + `truncated: true` + contact masking; cursor `offset = 100001` fails `-32602`; cloud delta search returns `anchorId: nil` (no fallback to `older-visible-anchor`); local `hermes` accesses all `124` matching rows including `local-only` with credentials masked and retains `local-anchor`; revoking cloud consumer immediately returns `401` while local stays `200`; `EventStore.reading` + `ReadOnlyStore.withConnection` confirm `PRAGMA integrity_check == "ok"` on bundled `CSQLite 3.55.0`. |

## Evidence paths and verification commands

- **Baseline evidence (redacted scratch, ignored):** `.styrir/runs/desktop-hidden-ranking/baseline/baseline-report.json` and `.styrir/runs/desktop-hidden-ranking/baseline/sqlite-smoke.txt` (at `195b8aef630b9825f9b9a4c6d1f19a61d209901b`).
- **Candidate E2E evidence (redacted scratch, ignored):** `.styrir/runs/desktop-hidden-ranking/<timestamp>/report.json` (`15/15` checks passed, per-arm/consumer/endpoint response counts recorded, bundled `CSQLite 3.55.0`, `check-sqlite.sh` OK on `minni`, `runir-reader`, `runir-session-searchd`, and `helper`, `check-reader-dependencies.sh` OK on `runir-reader`).
- **Full repository gates:**
  - `cd apps/mac && swift build --disable-sandbox && swift test --disable-sandbox` (`MinniCoreTests` `360` executed / `3` skipped / `0` failures, `RunirSourcesTests` `370/370`, `RunirSessionSearchTests` `7/7`, `RunirReaderLinkTests` `7/7`)
  - `node scripts/verify-desktop-hidden-ranking.mjs` (`15/15` passed)
  - `npm run typecheck`, `npm run lint` (`eslint --max-warnings=0` + `test:guard`: `3,614 -> 3,614` distinct Vitest cases, `+0` new IDs), `npm run test` (`315 passed | 10 skipped`, `3,470` passed / `0` failed), `npm run workspace:check` (`4/4`), and `src/__tests__/repository-artifact-boundary.test.ts` (`2/2`).

## Limitations and drift check

- **Scoring trade-off:** Corpus-independent per-document scoring intentionally omits corpus-wide IDF weighting so no forbidden or unrelated row can shift relative scores; TF saturation, length normalization against a fixed reference length, title coverage, contiguous phrase boost, and recency tie-breaking preserve useful relevance ranking.
- **Eligible-set scan scope:** `EventStore.search` scores all eligible FTS5-matching rows in memory before slicing `offset ..< offset + cap` to preserve exact eligibility-first global ranking and pagination, deferring `deltaAnchorID` lookups until after slicing (`<= cap` rows).
- **Evidence scope:** Verification exercises integrated `apps/mac/` in isolated `.styrir/runs/` scratch with synthetic data. It proves neither signed installed macOS app bundles, live Accessibility/OCR capture, live `:39410`/`:7700` endpoints, nor unscripted model answers.
- **No recall changes or policy drift:** `src/app/`, `src/recall/`, `src/capture/`, and `src/storage/` are untouched (turn-by-turn recall replay not triggered); Project, Session, and Desktop delivery remain held **OFF**; no drift against `STRATEGY.md` or `IDEAL_STATE.md`.

## Reproduce deterministically

```bash
set -euo pipefail
node scripts/verify-desktop-hidden-ranking.mjs
npm run typecheck
npm run lint
npm run test
npm run workspace:check
```
