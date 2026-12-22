# Initial Mac session and desktop backend integration (`apps/mac/`)

This record covers the original backend port. The package now also includes the companion, capture agent, installer and synthetic test tools. See the [Mac package guide](../../apps/mac/AGENTS.md) for its current scope.

Rúnir integrated the minimal, separately reviewable Mac session and desktop backend Swift targets, reader dependencies, bundled `CSQLite`, and unit/boundary tests directly under `apps/mac/`, removing the duplicate shipped Swift sources previously held under `scripts/mac-session-search/`. The repository `mac` check (`cd apps/mac && swift build --disable-sandbox && swift test --disable-sandbox`) now runs directly on `apps/mac/`.

Delivery stayed off during the port. The [follow-up checks](mcp-delivery-holds-requalification.md) cover revocation, ranking and Forget. Source inclusion does not enable delivery.

## Provenance and strict scope boundary

- **Pinned pre-change integrated base (`refs/remotes/origin/main`):** `b76e85d1428d574d3c843b563a3eaa9f2642ca82` (`b76e85d`, includes authorized session search `a5af64f`, authorized session passage read `1be09d8`, and service reference `4a228ed`). On `b76e85d`, `apps/mac/` did not exist and shipped Swift lived under `scripts/mac-session-search/overlay/`.
- **Read-only Mac backend reference (`companion-proto`):** `1ecff636b5020239bb2dc3ccf6aa2c8d67f55edf` (`1ecff63`). Only minimal backend targets and their tests were ported; `companion-proto` was never merged or modified.
- **Included targets in `apps/mac/Package.swift`:**
  - Bundled SQLite & C helpers: `CSQLite` (with recorded `Sources/CSQLite/BUILD.txt` and `README.md`), `CPageLayout`.
  - Session store & owner reader: `RunirSources` (including integrated `ActivityStore+AuthorizedSessionSearch.swift` from `b76e85d`), `RunirReaderLink`, `RunirReader`, `runir-reader`.
  - Opt-in session search/read backend: `RunirSessionSearch`, `runir-session-searchd` (strictly zero `MinniCore` or `RunirCaptureSource` linkage).
  - Separate desktop backend: `MinniCore`, `MinniCLI` (`minni`).
  - Verification scripts & test targets: `scripts/check-sqlite.sh`, `scripts/check-reader-dependencies.sh`, `TestSupport`, `TestSupportLoad`, `FileLayerSupport`, `store-helper`, `system-sqlite`, `RunirSessionSearchTests`, `RunirSourcesTests`, `RunirReaderLinkTests` (`ReaderHealthTests.swift`), and `MinniCoreTests`.
- **Excluded from the initial port:** `MinniApp`, `MinniAppTests`, `RunirCompanion`, `RunirCompanionTests`, `RunirCaptureSource`, `RunirCaptureSourceTests`, `RunirTestRun`, `runir-test-data`, `runir-reader-testrun`, `runir-reader-status`, `RunirReaderTests` (depends on `RunirTestRun`), `RunirHarness`, `runir-harness`, `HarnessTests`, `SourceAcceptanceTests`, `Corpora/`, `Resources/`, `OCR_OBSERVATION.md`, and all 18 prototype/GUI/installer scripts.
- **Consumer migration & zero duplication:** Removed `scripts/mac-session-search/overlay/**` and `scripts/mac-session-search/apply-overlay.mjs`. Updated `scripts/verify-mcp-session-search.mjs` and `scripts/verify-mcp-session-read.mjs` to stage directly from integrated `apps/mac/` into disposable `.styrir/` scratch (never mutating `apps/mac/` and never relying on `git archive 1ecff63`). Added `apps/mac/Sources/CSQLite/BUILD.txt` to `ALLOWED_DOCUMENTS` in `src/__tests__/repository-artifact-boundary.test.ts` because `check-sqlite.sh` and `BundledSQLiteTests` read it directly.

## Recorded TDD red → green progression

| Slice & public seam | Observed RED failure (before change) | Minimal GREEN change & retest |
| --- | --- | --- |
| 1. Integrated `apps/mac` build, SQLite/reader fences & `AuthorizedSessionSearchTests` (`cd apps/mac && swift build && swift test`) | At unchanged base `b76e85d`, `cd apps/mac` failed (`no such file or directory: apps/mac`); repository `mac` check was skipped (`no changed file under apps/mac`). | Ported minimal `1ecff63` backend targets + `b76e85d` session overlay into `apps/mac/`, added `Package.swift`, `AGENTS.md`, `check-sqlite.sh`, and `check-reader-dependencies.sh`; `swift build`, `check-sqlite.sh --smoke minni runir-reader`, `check-sqlite.sh runir-session-searchd`, `check-reader-dependencies.sh runir-reader`, zero `MinniCore` linkage, and `AuthorizedSessionSearchTests` (`7/7`, `0.335s`) passed. |
| 2. Full `mac` check across all 4 backend test suites (`BundledSQLiteTests`, `OwnerTurnTests`, `WriterGateTests`, full `swift test`) | Running unchanged `1ecff63` tests failed on 4 excluded-prototype assertions: `BundledSQLiteTests.swift:103,105,122` expected `> 5` executables/tests and `MinniApp`; `OwnerTurnTests.swift:519` expected `TestRunFolder.swift` from excluded `RunirTestRun`. | Scoped target assertions in `BundledSQLiteTests.swift` (`>= 5` executables, `>= 4` test targets, `--smoke` on `minni` and `runir-reader`), `OwnerTurnTests.swift`, and `WriterGateTests.swift` to the integrated targets (including `RunirSessionSearch` and `runir-session-searchd`); focused tests passed (`6/6` + `2/2`) and full `cd apps/mac && swift build --disable-sandbox && swift test --disable-sandbox` passed (`MinniCoreTests` `357` tests / `3` skipped / `0` failed, `RunirSourcesTests` `370/370`, `RunirSessionSearchTests` `7/7`, `RunirReaderLinkTests` `7/7`). |
| 3. Zero duplicate Swift sources under `scripts/`, consumer migration & artifact boundary (`verify-mcp-session-search.mjs`, `verify-mcp-session-read.mjs`, `repository-artifact-boundary.test.ts`) | After removing `scripts/mac-session-search/`, both verification scripts failed with `ERR_MODULE_NOT_FOUND` for `apply-overlay.mjs`, and `repository-artifact-boundary.test.ts` failed with `stray: ["apps/mac/Sources/CSQLite/BUILD.txt"]`. | Migrated both verification scripts to stage directly from integrated `apps/mac/`, allowed `apps/mac/Sources/CSQLite/BUILD.txt` in `ALLOWED_DOCUMENTS`; `repository-artifact-boundary.test.ts` (`2/2`), `verify-mcp-session-search.mjs` (`671/671`), and `verify-mcp-session-read.mjs` (`177/177`) passed. |

## Verification evidence summary

All checks ran in isolated `HOME`, `TMPDIR`, and disposable `MINNI_DATA_DIR` with invented data and ephemeral loopback ports (never port `7700`, port `39410`, real `~/Library/Application Support/`, owner profiles, or live capture):

- **Integrated Mac package (`cd apps/mac && swift build --disable-sandbox && swift test --disable-sandbox`):**
  - `MinniCoreTests`: `357` executed, `3` skipped, `0` failed (`BundledSQLiteTests` `6/6` verifies SHA-256 of `sqlite3.c`/`sqlite3.h`, `BUILD.txt` match, `PRAGMA secure_delete = 1`, zero system-SQLite imports, and `check-sqlite.sh` on all 5 executables + 4 test bundles including negative control).
  - `RunirSourcesTests`: `370` tests in `29` suites passed (`0` failed).
  - `RunirSessionSearchTests`: `7` tests in `1` suite passed (`0` failed).
  - `RunirReaderLinkTests`: `7` tests in `2` suites passed (`0` failed).
  - Binary fences: `check-sqlite.sh --smoke minni runir-reader` OK; `check-sqlite.sh runir-session-searchd` OK; `check-reader-dependencies.sh runir-reader` OK; `nm runir-session-searchd` contains zero `MinniCore`/`RunirCaptureSource` symbols; isolated `minni --build-smoke` matches `Sources/CSQLite/BUILD.txt`.
- **Preserved MCP E2E consumers against integrated `apps/mac/`:**
  - `node scripts/verify-mcp-session-search.mjs`: **`671/671` passed** (`.styrir/runs/mcp-session-search-qualification/2026-12-18T20-24-39-211Z/report.json`, `macSource: "apps/mac"`).
  - `node scripts/verify-mcp-session-read.mjs`: **`177/177` passed** (`.styrir/runs/mcp-session-read-qualification/2026-12-18T20-23-16-987Z/report.json`, `macSource: "apps/mac"`, fully isolated `HOME`/`TMPDIR`/`MINNI_DATA_DIR`, `--smoke` on `runir-reader`, scratch cleaned on exit).
  - `npm run test:runir-mcp:installed -- --clients`: PASS across both staged manifests (Claude Code & Codex, bundle SHA-256 `0140fad78a14a43d3addb47325e43df691c5ceb7065c9d5baf598fc8564e78d4`), Pi `1.10.0`, `@modelcontextprotocol/client@2.5.0`, legacy `2024-11-05` + modern `2026-07-28`, and all 5 rollback modes.
- **Repo gates & hook contracts:** `npm run typecheck`, `npm run lint` (`eslint --max-warnings=0`, `test:guard`: `3,614` distinct Vitest cases, `0` new IDs), `npm run test`, `src/__tests__/repository-artifact-boundary.test.ts` (`2/2`), `npm run test:hooks:contract:local` (`6/6`), `npm run test:hooks:contract:codex:local` (`4/4`), and `npm run workspace:check` (`4/4`).

## Evidence separation, limits, and vision alignment

- **Evidence tiers kept separate:**
  - *Local branch / integrated `apps/mac/` checks:* Swift build, unit/boundary tests, `check-sqlite.sh`, `check-reader-dependencies.sh`, and isolated `minni` / `runir-session-searchd` / `runir-reader` runs.
  - *Staged plugin evidence:* Staged Claude Code & Codex `.mcp.json` bundles driven via Pi `1.10.0`, `@modelcontextprotocol/client@2.5.0`, and `verify-mcp-session-{search,read}.mjs`.
  - *Installed host / signed Mac app:* **Not claimed and not tested** (no signed `.app` bundle, LaunchAgent, Accessibility/Screen Recording permission, live `:7700`/`:39410`, or owner data).
- **Capabilities remain held OFF:** Integrating these backend targets into `apps/mac/` unlocks the `mac` check and provides the clean base for downstream session-revocation and desktop ranking/re-auth/Forget repairs; it does not enable any delivery surface or expand desktop permissions.
- **No recall changes:** `src/app/`, `src/recall/`, `src/capture/`, and `src/storage/` are untouched; turn-by-turn recall replay is not triggered.
- **No drift against `STRATEGY.md` or `IDEAL_STATE.md`:** Preserves single-source-of-truth code placement, bundled-SQLite deletion guarantees, reader/capture dependency isolation, and fail-closed default-off posture.

## Reproduce deterministically from a clean checkout

```bash
set -euo pipefail
mkdir -p .styrir/tmp/mac-iso/{home,tmp,minni}
env HOME="$PWD/.styrir/tmp/mac-iso/home" \
    TMPDIR="$PWD/.styrir/tmp/mac-iso/tmp" \
    MINNI_DATA_DIR="$PWD/.styrir/tmp/mac-iso/minni" \
    zsh -euo pipefail -c '
      cd apps/mac
      swift build --disable-sandbox
      swift test --disable-sandbox
      BIN=$(swift build --disable-sandbox --show-bin-path)
      ./scripts/check-sqlite.sh --smoke "$BIN/minni" "$BIN/runir-reader"
      ./scripts/check-sqlite.sh "$BIN/runir-session-searchd"
      ./scripts/check-reader-dependencies.sh "$BIN/runir-reader"
    '
npm run typecheck
npm run lint
npm run test
npm run test:runir-mcp:installed -- --clients
node scripts/verify-mcp-session-search.mjs
node scripts/verify-mcp-session-read.mjs
```
