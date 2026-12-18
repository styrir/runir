# Verified project passages

Rúnir separates exact-project source passage retrieval (`POST /context/passage`) from project context lookup (`POST /context`), automatic lifecycle hooks (`rhk_*`), explicit user-scope writes (`rst_*`), and owner administration (`RUNIR_API_KEY`). A `/context` fact ID acts strictly as a locator and confers no right to read original turn text.

## Configuration and rollback

Project passage delivery is **disabled by default**. To enable it on a loopback-bound service (`RUNIR_HOST` = `127.0.0.1` or `::1`) with a configured `RUNIR_API_KEY`:

- `RUNIR_PASSAGE_ENABLED=1`
- `RUNIR_PASSAGE_GRANTS` — JSON array of grant objects with exact 6 keys:

| Field | Requirement |
| --- | --- |
| `tokenSha256` | 64-char lowercase hex SHA-256 of the full `rpsg_<64-hex>` bearer token. |
| `userId` | Non-empty trimmed string (`<= 256` chars); server-bound user identity. |
| `client` | Non-empty trimmed string (`<= 256` chars); recipient client identity. |
| `provider` | Non-empty trimmed string (`<= 256` chars); downstream model provider. |
| `project` | Exact canonical project key (e.g. `project:north`). |
| `expiresAtMs` | Positive safe integer epoch timestamp in milliseconds. |

Startup validation is **fail-closed**: malformed JSON, empty lists, unknown keys, empty/untrimmed identifiers, duplicate `tokenSha256`, non-positive expiry, non-loopback `RUNIR_HOST`, unset `RUNIR_API_KEY`, or any digest collision with `RUNIR_API_KEY`, `MAINTENANCE_SECRET`, `RUNIR_EVIDENCE_SECRET`, `RUNIR_CONTEXT_GRANTS`, or `RUNIR_SCOPED_GRANTS` rejects the entire snapshot without loading a partial map or logging secrets. `/context` and scoped auth loaders symmetrically reject collisions with `RUNIR_PASSAGE_GRANTS`.

**Independent rollback:** Unset `RUNIR_PASSAGE_ENABLED` (or set it to `0`) and restart. `POST /context/passage` immediately returns `404 passage_unavailable`, while `POST /context` (`rctx_*`), scoped hooks/store (`rhk_*`/`rst_*`), and owner `RUNIR_API_KEY` workflows remain intact. For stdio MCP client opt-in (`runir_source`) and independent adapter rollback, see [installed MCP compatibility](mcp-compatibility.md) and [local setup](../../README.md#local-project-context-opt-in).

## Request, authorization, and delivery contract

- **Route:** `POST /context/passage` (terminal loopback route registered before the URL logger and general bearer middleware; sets `Cache-Control: no-store`, rejects non-loopback peers, rejects `Forwarded` / `X-Forwarded-For`, requires `Content-Type: application/json`).
- **Request body:** Plain object with exact 3 own keys (`{ project, fact_id, token_budget }`). `fact_id` matches `/^[A-Za-z0-9_-]{1,256}$/` (the exact locator grammar emitted by `/context`; arbitrary paths are rejected `400 passage_invalid`). `token_budget` is a safe integer capped at `16384` in exact `cl100k_base` tokens over the complete serialized `{ ok: true, value }` JSON envelope.
- **Pre-hydration gate (zero chunk reads on denied paths):** Before querying `session_turn_chunk`, the server enforces operation `"passage"` (`withPassage`), recipient `(userId, client, provider, project)`, active/unarchived/uninvalidated/unsuperseded/unstale/unprotected `semiote` eligibility (`payload.source == 'memory-hybrid'`), transitive `derived_from` support (cycle-safe, fail-closed), primary link state (`linked` or verified `legacy`, never `pending`, `revoked`, or `source_turn_evidence`), latched key fingerprint, `source_turn_hmac == content_hmac`, strict matching `redaction_version >= 1` on both fact and turn, and valid `chunk_count` (`1..64`).
- **Delivery revalidation:** After chunk reassembly, HMAC verification, and `assertNoSecrets` defense-in-depth, the server re-reads the fact, turn, and derived support chain (checking `updated_at`, `payload.updatedAt`, fact text, `source_turn_id`, `content_hmac`, `key_fingerprint`, `redaction_version`, `role`, `client`, `occurred_at`, `identity_quality`, `truncated`, `chunk_count`) and revalidates `WeakMap` session/grant identity and expiry before releasing any words.
- **Responses:**
  - `200` `{ ok: true, value: { status: "verified", fact_id, text, untrusted: true, masked: true, speaker, client, occurred_at?, truncated } }` — multibyte-safe trimmed to fit the complete serialized JSON envelope within `token_budget`; refuses empty verified quotes (`400 passage_invalid`).
  - `200` `{ ok: true, value: { status: "missing_link", fact_id } }` — returned **only** when the authorized active fact under exact `(userId, project)` legitimately has no primary link (verified again on re-read).
  - `403` `{ ok: false, code: "passage_denied" }` — uniform denial with no existence oracle for wrong/expired/revoked/cross-op tokens, South/foreign projects, guessed IDs, stale/superseded/archived/deleted/revoked facts, broken links, tampered chunks, or in-flight mutations.

## Sole-support withdrawal, Forget, and rebuild

- `forgetSourceSession` and `forgetSourceUser` (`src/storage/surreal/source-turn-link-store.ts`) tombstone the local `SourceTurnSpool` first, match only the exact `session_id` (preventing cross-project erasure when multi-project hosts reuse native session IDs), union pending spool-only turn IDs with persisted `session_turn` IDs, delete turns/chunks/evidence, mark directly backed `semiote` facts `active = false, source_turn_link_state = 'revoked', inactive_reason = 'source_revoked'`, and cascade `suppressUnsupportedDerivedFacts` up to 8 hops.
- Owner `POST /memory/forget` runs `suppressUnsupportedDerivedFacts` **before** `deleteMemoryById` so both soft-inactivation and `hardDelete: true` suppress sole-supported derived claims before record deletion can cascade edges.
- Both `createRankedProjectReader` (`/context`) and `readVerifiedProjectPassage` (`/context/passage`) also enforce transitive multi-hop `derived_from` support at read time (cycle-safe, fail-closed), while preserving independent facts and dual-supported claims that retain at least one surviving eligible supporter.

## Sanitized qualification summary

Verified in isolated disposable homes on ephemeral loopback ports (never port `7700`, owner profiles, or paid inference) with Node `v26.13.1`, embedded SurrealDB (for isolated service runs), an ephemeral in-memory SurrealDB (for live-SQL and replay runs), and local Ollama `nomic-embed-text:v1.5`.

### Reproducible driver and revision progression

- **Committed replay driver:** [`scripts/verify-project-passage.mjs`](../../scripts/verify-project-passage.mjs) exercises real scoped `rhk_*` captures, paired North/South passage retrieval, cross-token/mismatched-user/expiry/proxy controls, tight `cl100k_base` truncation, `missing_link`, `replaces` correction, soft-forget and hard-forget + restart/rebuild non-resurrection, and independent rollback, writing redacted JSON evidence under `.styrir/runs/project-passage-qualification/`.
- **Revision progression:**
  - **Original service reference:** `4a228ed` (isolated Vitest baseline).
  - **Unchanged integrated prerequisite baseline:** `d9aa7b83c2b4b31206f52221cdc59df3663aadec` — `verify-runir` Doctor 6/6 (`uncommitted: null`), paused-work Journey (`count: 2`, `excerpts: 2`, currency mark `true`), `POST /context/passage` returned `404` (`.styrir/runs/verify-runir-2026-12-18T10-20-33-143Z/`).
  - **Increment 1:** `7e70e8670b9b9d1ea3cb0cd750b560bde205ce5d` — implemented operation-separated authority, pre-hydration project gate, delivery revalidation, `POST /context/passage`, and sole-support suppression; independent review identified missing committed qualification/TDD records, over-broad cross-project suffix matching in `forgetSourceSession`, an unrequested `sourceSessionId` HTTP path on `/memory/forget`, hard-delete cascade ordering, and identifier validation nits.
  - **Final submission increment (on top of `7e70e867`):** resolves every review finding — restores exact `session_id` matching in `forgetSourceSession`/`SourceTurnSpool.forgetSession` with live-SQL same-named cross-project isolation proof, removes the unrequested `sourceSessionId` HTTP path, moves `suppressUnsupportedDerivedFacts` before `deleteMemoryById` with live-SQL hard-delete proof, adds explicit identifier validation in `routes/passage.ts`, adds live-SQL zero-chunk-read/correction/broken-link/stale/superseded/redaction-mismatch assertions, and commits `scripts/verify-project-passage.mjs` and this sanitized qualification record.

### Recorded TDD red → green progression

Each behavior was driven test-first through its public seam before minimal implementation:

| Behavior & public seam | Observed RED failure (unchanged behavior) | Minimal GREEN change & retest |
| --- | --- | --- |
| 1. Operation-separated authority (`createContextAuthority` in `src/app/context-authority.ts`) | `src/app/context-authority.test.ts` failed with `TypeError: auth.withPassage is not a function` when asserting context grants are denied by `withPassage` and in-flight revocation/expiry on passage reads. | Added `operation: "context" \| "passage"` into `grantKey` and exposed `withPassage`; `context-authority.test.ts` passed (`2/2`). |
| 2. Strict pre-hydration project gate & delivery revalidation (`verifiedSourceEligible` / `readVerifiedProjectPassage` in `src/storage/surreal/verified-source-turns.ts`) | `src/storage/surreal/verified-source-turns.test.ts` failed (`expected true to be false` for null `fact.project_key` under `projectBoundary`; `TypeError: readVerifiedProjectPassage is not a function`). | Added `isProjectFactEligible`, pre-hydration `verifiedSourceMetadataEligible` (strict exact project + matching `redaction_version >= 1`), and `readVerifiedProjectPassage` with post-hydration re-read; `verified-source-turns.test.ts` (`6/6`) and `source-turn-lookup-live-sql.test.ts` (`2/2`, `SourceExpr` point-gets, zero `TableScan`) passed. |
| 3. Archive exclusion, sole-support withdrawal, and rebuild (`createRankedProjectReader`, `forgetSourceSession`, `suppressUnsupportedDerivedFacts`) | `src/__tests__/source-turn-lookup-live-sql.test.ts` failed (`expected true to be false` for `north_archived` in `createRankedProjectReader`, and `forgetSourceSession` left derived facts active). | Tightened `ranked-project-reader.ts` eligibility + transitive `findUnsupportedDerivedIds`; updated `forgetSourceSession`/`forgetSourceUser` to revoke backed facts and cascade `suppressUnsupportedDerivedFacts`; live-SQL passed (`2/2`). |
| 4. Loopback `POST /context/passage`, `cl100k_base` budget, collision isolation & rollback (`createProjectPassageService`, `registerPassageRoute`, `collectForbiddenGrantHashes`) | `src/__tests__/project-context.test.ts` failed (`expected 403/404`, received `401` because route was absent) and `src/__tests__/api-auth.test.ts` failed on bidirectional `RUNIR_PASSAGE_GRANTS` collision. | Added `src/app/project-passage.ts`, `src/app/routes/passage.ts`, mounted in `src/app/server.ts`, and unified `collectForbiddenGrantHashes`; `project-context.test.ts` (`5/5`) and `api-auth.test.ts` (`5/5`) passed. |
| 5. Exact cross-project session isolation & hard-delete ordering (`forgetSourceSession`, `SourceTurnSpool.forgetSession`, `suppressUnsupportedDerivedFacts`) | `src/__tests__/source-turn-lookup-live-sql.test.ts` failed (`expected 2 to be 0`) showing unscoped native `"north-sess-1"` erased both `project:north::north-sess-1` and `project:south::north-sess-1`. | Restored exact `session_id` match in spool and link store, excluded target IDs before hard-delete in `suppressUnsupportedDerivedFacts`, and added live-SQL zero-chunk/correction/hard-delete assertions; all `6` targeted suites (`22/22` tests) passed. |

### Before/after control observations

| Synthetic control | Baseline (`d9aa7b83`, unchanged) | Final candidate (post-change) |
| --- | --- | --- |
| Paired North/South pre-hydration gate | `POST /context/passage` absent (`404`); `readVerifiedSourceTurns` queried `session_turn_chunk` before project/scope/link checks. | North `rpsg_*` returns verified North owner quote (`speaker: "user"`, `client: "claudecode"`, `untrusted: true`, `masked: true`, `occurred_at`, `Cache-Control: no-store`); South, guessed, archived, stale, superseded, broken-link, chunk-mismatch, redaction-mismatch, and revoked IDs return uniform `403 passage_denied` with **`0` `session_turn_chunk` queries** proven in both HTTP and live SurrealDB tests. |
| Operation, recipient, expiry, and proxy isolation | No passage operation or grant family. | `rctx_*`, `rhk_*`, `rst_*`, `RUNIR_API_KEY`, expired `rpsg_*`, mismatched user/client/provider on `project:north`, non-loopback peer, and `Forwarded`/`X-Forwarded-For` all return `403`; `rpsg_*` denied on `/context` (`403`) and `/hooks/*`, `/memory/*` (`401`); bidirectional startup hash collisions fail closed (`404`). |
| Exact `cl100k_base` budget & missing-link honesty | Not supported. | Tight budget truncates safely at multibyte/word boundaries (`tokens <= token_budget`, `truncated: true`); budget unable to fit any non-whitespace quote text returns `400 passage_invalid`; unlinked active authorized North fact returns `200 missing_link` while restricted/nonexistent IDs return uniform `403 passage_denied`. |
| Correction, sole-source withdrawal, hard-delete, Forget & rebuild | Archived facts leaked into `/context`; `forgetSourceSession` left derived facts active; hard-delete ran before dependent suppression. | `replaces` supersession denies old fact ID (`403`, `0` chunk reads) and new fact resolves only its own link; exact-session `forgetSourceSession` suppresses directly backed, pending spool-only, and 2-hop `derived_from` facts while leaving same-named sessions in South, independent North facts, and dual-supported facts intact; hard-delete suppresses derived dependents before record removal; restart/rebuild against the same store & tombstoned spool prevents resurrection; `RUNIR_PASSAGE_ENABLED=0` rolls back passage (`404`) while `/context` and owner routes stay `200`. |

### Suite, live-SQL, `verify-runir`, and replay verification

- **Live HTTP qualification (`node scripts/verify-project-passage.mjs`):** `43/43` passed (redacted JSON under `.styrir/runs/project-passage-qualification/`).
- **Live SurrealDB SQL (`SURREAL_URL=http://127.0.0.1:<ephemeral> npx vitest run src/__tests__/source-turn-lookup-live-sql.test.ts src/__tests__/source-turn-live-sql.test.ts`):** `2` files / `3` tests passed (`0` skipped; confirms `SourceExpr` point-gets, zero `TableScan`, zero chunk reads on denied paths, exact cross-project session forget, 2-hop read-time suppression + cycle fail-closed, correction, and hard-delete cascade).
- **Isolated `verify-runir` Doctor + paused-work Journey vs Control + `cleanup`:** Doctor `6/6` passed (`uncommitted: null` on submitted commit); Journey `count=2`, `excerpts=2`, currency mark `true`, `GET /memory/get/:id` + `GET /memory/lineage/:id` confirmed; Control `count=1`, `excerpts=1`, currency mark `false`; `src/node_modules` removed cleanly via `scripts/verify-runir.mjs cleanup`.
- **Turn-by-turn recall replay (`npx tsx scripts/turn-by-turn-replay-harness.ts --source-recall=all` against ephemeral in-memory SurrealDB):** `16/16` scenarios passed (`0` failed across `off`, `shadow`, `on`, and `on-repeat`; `.styrir/analysis/replay-harness/`).
- **Repo gates:** `npm run typecheck`, `npm run lint` (`eslint --max-warnings=0` and `test:guard`: `3,614` distinct Vitest cases, `0` new IDs), `npm run test` (`315` passed / `10` skipped, `3,470` tests passed / `0` failed), and `repository-artifact-boundary.test.ts` (`2/2`).

### Scope, limits, and vision alignment

- **No drift against `STRATEGY.md` or `IDEAL_STATE.md`:** Preserves inspectable original evidence where authorized, honest missing-link reporting, archive vs permanent deletion surviving rebuild, and sole-source withdrawal suppressing derived conclusions without hints.
- **Limits:** Proves isolated local loopback HTTP and live SurrealDB service behavior using synthetic `captureFixtureFacts` and ephemeral credentials (never port `7700`, owner storage, or paid inference). The MCP `runir_source` adapter, installed host plugins, Mac session store, and fresh-agent decision evaluations remain separate work; restricted passage delivery stays off by default where host same-user isolation is unavailable.
