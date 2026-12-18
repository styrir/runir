# Live trusted-config session grant withdrawal

Rúnir's Mac session search and passage-read daemon (`runir-session-searchd` in integrated `apps/mac/`) now enforces session grant withdrawal **before access**, **before Stage-2 passage text loading**, and **immediately before delivery** directly through its existing trusted `--config <config.json>` file — without restarting the daemon and without any qualification `--control-file` or simulated clock.

All capabilities remain **disabled by default (held OFF)** on the host/delivery side; no model-facing grant lifecycle tool is exposed, desktop capture (`MinniCore`, `127.0.0.1:39410/mcp`) remains completely separate, and no new grant classes are introduced.

## Scope and trust invariants

- **Pinned pre-change integrated base (`refs/remotes/origin/main`):** `195b8aef630b9825f9b9a4c6d1f19a61d209901b` (`195b8ae`, integrated `apps/mac/` backend).
- **Live trusted-config reload (`TrustedSessionConfigLoader`):**
  - Pins the validated parent directory fd at startup (`O_DIRECTORY | O_CLOEXEC`, owned by `geteuid()`, non-group/world-writable) and opens `--config <config.json>` via `openat(..., O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)` on every reload, verifying `fstat` regular file (`S_IFREG`), effective-user ownership (`st_uid == geteuid()`), owner-only `0600`-compatible permissions (`(st_mode & 0o077) == 0`), and bounded size (`<= 256 KiB`), rejecting symlinks, FIFOs, and group/world-accessible files without blocking.
  - Enforces strict JSON key allowlists at both root and per-grant levels: unknown, simulated-clock, or test-control keys (`nowMs`, `beforeDeliveryNowMs`, `revokeBeforeDeliveryGrantIDs`, `controlFile`, etc.) are rejected at startup (`exit 1`) and cause live reload to fail closed (`403`).
  - Reloads unconditionally on every request before route/enable checks, before Stage-2 passage text load (`verifyPreLoad`), and immediately before delivery (after any in-process test barrier, before returning `200` or `400` on both `search` and `read`, closing any `400`-vs-`403` metadata oracle).
  - Never allows a config flag (`checksAllowed: true`) to override a missing filesystem `background-checks-allowed` file (`checksAllowed` in config can only narrow).
  - Fails closed (`SessionGrantPolicy.failClosed()`) whenever `config.json` becomes unreadable, deleted, symlinked, malformed, or alters immutable startup invariants (`storeDirectory`, `refSecretHex`) — never falling back to cached grants and never erasing persistent monotonic narrowing ceilings (`monotonicBoundsByID`).
- **Separate search/read grants and non-widening monotonic reload (`SessionGrantPolicy`):**
  - Adds per-grant `allowSearch` (default `true`) and `allowRead` (fail-closed default **`false`** when omitted in JSON or Swift) capability flags while daemon-level `readEnabled` remains `false` by default and MCP adapter flags `RUNIR_MCP_SESSION_SEARCH_ENABLED` / `RUNIR_MCP_SESSION_READ_ENABLED` remain independently opt-in.
  - Withdrawing `allowRead` (`true -> false`) immediately denies `POST /session/read` — including previously minted valid `sref_*` references — while `POST /session/search` stays governed by `allowSearch` and `enabled`; symmetrically, withdrawing `allowSearch` (`true -> false`) denies `POST /session/search` while `POST /session/read` stays governed by `allowRead` and `readEnabled`.
  - Withdrawing a grant (removing it from `grants`, including down to `grants: []`, or adding its `grantID` to `revokedGrantIDs`) immediately denies both `POST /session/search` and `POST /session/read` (and all stale references) with uniform `403` and zero content or hints.
  - **Monotonic non-widening enforcement:** Unknown grant IDs added after startup are never admitted; previously withdrawn grants cannot be revived by re-adding them without a daemon restart; attempts to widen `expiresAtMs`, `allowedSources`, `allowSearch`, `allowRead`, `locality` (`cloud -> same_device`), `ownerEmails`, or mutate identity/project/token fields fail closed (including across transient `failClosed()` recovery); startup `enabled`/`readEnabled` act as ceilings (`false` at startup cannot be flipped to `true` on reload, and omitting `"enabled"` after a live `enabled: false` rollback never silently re-enables search).
  - Mid-call narrowing of `allowedSources`, `locality`, or `ownerEmails` also blocks delivery at the pre-delivery re-check.
- **Production daemon hardening (`apps/mac/Sources/runir-session-searchd/main.swift`):**
  - Removes `--control-file`, `ControlOverlay`, and all simulated-clock overrides from the production binary.
  - Actively rejects `--control-file` and any unknown/duplicate/malformed CLI flags with exit code `2` before binding a socket.
  - Always uses the real system wall clock (`Date()`) for expiry checks.

## Recorded TDD red -> green progression

| Slice & public seam | Observed RED failure (unchanged behavior) | Minimal GREEN change & retest |
| --- | --- | --- |
| 1. Per-grant `allowSearch`/`allowRead` separation & non-widening `SessionGrantPolicy.applyReload` (`SessionSearchAuthority.swift`, `SessionSearchService.swift` via `AuthorizedSessionSearchTests.swift`) | `separateSearchReadCapabilitiesAndNonWideningPolicyReload` failed to compile: `SessionSearchGrant` lacked `allowSearch`/`allowRead` and `SessionGrantPolicy` lacked `applyReload`. | Added `SessionOperation`, `allowSearch`/`allowRead`, `activeGrant(grantID:for:nowMs:)`, `applyReload`, `failClosed`, and `SessionSearchService` `refreshPolicy` + pre-delivery scope/masking invariance checks; focused test passed (`1/1`, `0.103s`). |
| 2. `TrustedSessionConfigLoader` live reload, mid-call withdrawal & fail-closed guards (`TrustedSessionConfig.swift` over loopback `SessionSearchHTTPServer` in `AuthorizedSessionSearchTests.swift`) | `trustedConfigLiveWithdrawalMidCallAndNonWideningHTTP` failed to compile: `TrustedSessionConfigLoader` and `TrustedSessionConfigError` did not exist. | Implemented `TrustedSessionConfig.swift` (`O_NOFOLLOW`/stat checks, strict key allowlists, startup ceilings, atomic live reload before access/Stage-2/delivery); focused test passed (`1/1`, `0.113s`). |
| 3. Production `runir-session-searchd` CLI refusal & real wall-clock expiry (`runir-session-searchd/main.swift` subprocess test in `AuthorizedSessionSearchTests.swift`) | `productionDaemonRejectsControlFileAndHonorsLiveConfigWithdrawal` failed (`4` issues): unchanged `runir-session-searchd` accepted `--control-file` (`ctrlStatus: nil`) and accepted `nowMs` inside `--config` (`clockStatus: nil`). | Replaced `main.swift` with strict CLI parser refusing `--control-file`/unknown flags (`exit 2`) wired directly to `TrustedSessionConfigLoader` with real `Date()` clock; focused test passed (`1/1`, `1.945s`) and all `RunirSessionSearchTests` passed (`10/10`, `1.545s`). |
| 4. Real plugin E2E qualification drivers without `--control-file` (`scripts/verify-mcp-session-search.mjs`, `scripts/verify-mcp-session-read.mjs`) | Existing drivers passed `--control-file` (now rejected with exit `2`) and relied on `beforeDeliveryNowMs`/`revokeBeforeDeliveryGrantIDs`. | Updated both drivers to reload the live trusted `--config` atomically, added `--control-file` (`exit 2`) and `nowMs`-in-config (`exit 1`) refusal controls, real wall-clock short-TTL expiry, separate search-only grant denial, independent `allowRead` withdrawal, and non-widening revive refusal; `verify-mcp-session-read.mjs` passed `192/192` and `verify-mcp-session-search.mjs` passed `675/675`. |

## Before/after matched control observations

Measured in isolated `HOME`, `TMPDIR`, and `MINNI_DATA_DIR` against disposable bundled-CSQLite synthetic North/South corpora using real staged Claude Code and Codex MCP plugin bundles (`sha256: 0140fad78a14a43d3addb47325e43df691c5ceb7065c9d5baf598fc8564e78d4`) and live `runir-session-searchd`:

| Control | Unchanged baseline (`195b8ae`) | Candidate |
| --- | --- | --- |
| Authorized `project:north` search & read | `200` search + `200` read (`QUALIFICATION` recovered) | `200` search + `200` read across both Claude Code and Codex staged bundles |
| Wrong scope (`project:south`) & real expired grant | `403 session_search_denied` | `403 session_search_denied` across both hosts |
| Live withdrawal via trusted `config.json` (no restart, no `--control-file`) | **FAIL**: both `runir_session_search` (`200`) and stale `runir_session_read(ref)` (`200`) remained allowed | **PASS**: both `runir_session_search` (`403`) and stale `runir_session_read(ref)` (`403`, zero hints) denied immediately |
| Mid-call withdrawal before delivery (atomic `config.json` rewrite in `beforeDeliveryHook`) | Depended on `--control-file` (`revokeBeforeDeliveryGrantIDs`) | **PASS**: both `POST /session/search` (`403`) and `POST /session/read` (`403`) blocked before delivery via real `TrustedSessionConfigLoader` |
| Separate search/read withdrawal & non-widening reload | No per-grant `allowSearch`/`allowRead`; no live reload | **PASS**: `allowRead: false` denies read (`403`) while search stays `200`; re-adding withdrawn grant or adding new grant stays `403`; `readEnabled: false` startup ceiling cannot be widened |
| `--control-file` & simulated-clock `nowMs` bypass | **FAIL**: `--control-file` with `nowMs: 100` revived expired grant (`200 OK`) | **PASS**: `--control-file` exits `2`; `nowMs` in `--config` exits `1` at startup and fails closed (`403`) on live reload |
| Rollback controls (adapter & server) | Server rollback required `--control-file` | **PASS**: `RUNIR_MCP_SESSION_READ_ENABLED=0` omits/refuses read pre-HTTP (`0` daemon hits); live `config.json` `readEnabled: false` / `enabled: false` returns `404` and recovers within startup ceiling |

**Candidate matched-matrix daemon response tallies** (`.styrir/runs/mcp-session-grant-withdrawal/candidate-controls.json`):
- **Claude Code staged bundle:** `/session/search` `200`: `1` (authorized), `403`: `4` (wrong scope, real expired, post-withdrawal, revive attempt); `/session/read` `200`: `1` (authorized), `403`: `1` (stale ref post-withdrawal); adapter read rollback rejected pre-HTTP (`0` daemon requests).
- **Codex staged bundle:** identical (`search 200: 1`, `search 403: 4`, `read 200: 1`, `read 403: 1`, adapter rollback pre-HTTP).

## Verification evidence summary (redacted paths)

- **Baseline evidence (`195b8ae`):** `.styrir/runs/mcp-session-grant-withdrawal/baseline-195b8ae.json`
- **Matched candidate controls:** `.styrir/runs/mcp-session-grant-withdrawal/candidate-controls.json`
- **4-harness session read E2E (`node scripts/verify-mcp-session-read.mjs`):** `192/192` passed (`.styrir/runs/mcp-session-read-qualification/`)
- **Session search E2E (`node scripts/verify-mcp-session-search.mjs`):** `675/675` passed (`.styrir/runs/mcp-session-search-qualification/`)
- **Independent MCP client smoke (`npm run test:runir-mcp:installed -- --clients`):** PASS across both staged manifests, Pi `1.10.0`, `@modelcontextprotocol/client`, legacy `2024-11-05` + modern `2026-07-28`, and all 5 rollback modes.
- **Integrated `apps/mac/` build, full Swift tests, and binary fences:** `swift build --disable-sandbox`, `swift test --disable-sandbox` (all 4 suites: `RunirSessionSearchTests` `10/10`, `RunirSourcesTests`, `RunirReaderLinkTests`, `MinniCoreTests`), `check-sqlite.sh --smoke minni runir-reader`, `check-sqlite.sh runir-session-searchd`, `check-reader-dependencies.sh runir-reader`, zero `MinniCore`/`RunirCaptureSource` linkage.
- **Repository gates:** `npm run typecheck`, `npm run lint` (`eslint --max-warnings=0`, `test:guard`: `3,614` distinct Vitest cases, `0` new IDs), `npm run test`, and `src/__tests__/repository-artifact-boundary.test.ts`.

## Limits, state separation, and vision alignment

- **Evidence tiers kept strictly separate:**
  - *Local branch / integrated `apps/mac/`*: Swift build, unit/HTTP/subprocess tests, SQLite/reader binary fences, and isolated `runir-session-searchd` runs.
  - *Staged plugins*: Rebuilt Claude Code and Codex `.mcp.json` bundles (`sha256: 0140fad7…`) verified in disposable homes.
  - *Landed / installed / deployed*: Installed host apps, signed macOS bundles, LaunchAgents, live `:7700`/`:39410` endpoints, and live owner profiles are **not touched and not claimed**.
- **Scope limits:** Desktop ranking (`MinniCore`), fresh-agent qualification, and delivery enablement remain separate; Project, Session, and Desktop delivery surfaces stay held OFF. `src/app/`, `src/recall/`, `src/capture/`, and `src/storage/` are untouched, so turn-by-turn recall replay is not triggered. Deterministic **mid-call** withdrawal right before delivery is verified over real loopback TCP against the exact `TrustedSessionConfigLoader` + `SessionSearchService` + `SessionSearchHTTPServer` stack (using `beforeDeliveryHook` in Swift tests), because the production `runir-session-searchd` binary intentionally refuses pause/control hooks; real staged Claude Code & Codex plugin paths verify live `runir-session-searchd` subprocess between-call withdrawal, separate `allowRead` withdrawal, real wall-clock expiry, non-widening reload, rollback, and `--control-file`/clock-key refusal.
- **Vision alignment (`STRATEGY.md` & `IDEAL_STATE.md`):** Closes the production revocation gap so withdrawing a grant immediately stops access and stale-reference delivery without restarts, test control files, or clock-bypass surfaces, preserving least privilege and honest readiness gaps.
