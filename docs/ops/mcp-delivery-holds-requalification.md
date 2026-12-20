# MCP delivery holds: requalification on integrated sources

**Baseline:** the earlier cross-source record at commit `1c2681ea` (docs/ops, MCP 13
qualification), on the coordination branch, not on `main`.

That earlier qualification ran 20 controls on pinned older revisions: the
service at `b76e85d` and a Mac prototype at `1ecff63` with an overlay. Sixteen
passed. Four failed (C3D, C7B, C8B, C9B) and the record left ten delivery holds
blocking. That record stays as it was.

This record reruns the same 20 controls against one checkout of `main`, with the
repairs merged since then. All 20 pass and all ten holds are resolved by checks
that ran in this run. Delivery stays off: every project, session and desktop
delivery switch keeps its default, and nothing outside the run's own disposable
processes was enabled.

## Bound result

| Field | Value |
| --- | --- |
| Branch `HEAD` the run used | `073cff8e` (product code identical to `9fde3e8e`, `origin/main`) |
| Run finished (UTC) | 2026-12-20T08:50:53Z |
| Result | 20 of 20 controls pass, 10 of 10 holds resolved, exit 0 |
| `qualification.json` SHA-256 | `0f8eabd527477b70f5907ff027a659dd760f38b58885ad77f86c4c845de07ff3` |

This run is on the driver after the review fixes below. The earlier green run at `161c5e6e`
(finished 08:41:51Z, SHA-256 `e32e9ec9f0003f046ef1aad104386ace7b87b80bc0d6c1dc5bcc4f519872e30b`)
also passed 20 of 20; it is superseded, not rewritten.

Sanitized observations from these runs:

- C7B: all four in-flight withdrawals fired. Between and during calls returned 403,
  and a re-added grant stayed at 403.
- C8B: 4 turns and 4 chunks before Forget, 0 and 0 after it, and still 0 after a
  cold restart. The unrelated session kept 2 and 2. The resent turn got 200 and
  created no fact. The spool reported 0 pending before each readback.
- C9A/C9B: `--control-file` exited 2 and a clock key in the config exited 1. Held
  calls with a withdrawal returned 403; the same held call without one returned 200.
  A re-added grant stayed at 403. A live read rollback returned 404 while search
  stayed 200.
- C3D: visible order was `ev-fts-b, ev-fts-a` before and after 40 hidden rows.
- C12: the slow search took 1,219 ms, and the revoke finished at 265 ms; the call
  returned 401. `get_events` returned 16,382 bytes at the default budget and
  509 bytes at `token_budget: 512`.

## Revision

- Product code: `9fde3e8e` (`origin/main` when the work started). The driver
  commits on top of it change only `scripts/`.
- `apps/mac` tree `1a4bb752`, identical at the run's `HEAD` and at `origin/main`;
  no local changes under `src/`, `plugins/`, `apps/`, `index.ts` or the package
  files.
- The three stdio MCP bundles (`plugins/runir-claudecode`, `runir-codex`,
  `runir-pi`, `mcp/runir-mcp.mjs`) are byte-identical, SHA-256 `bf7032d9…2433232`.
- `minni`, `runir-session-searchd` and `runir-reader` were built from this tree's
  `apps/mac` with `swift build`. The two seeding helpers are compiled with `swiftc`
  against that build's library products. No package file or source is overlaid.
  `check-sqlite.sh --smoke`, `check-sqlite.sh` and `check-reader-dependencies.sh`
  all exit 0 on the built binaries and helpers.
- Node `v26.15.1`, SurrealDB CLI `3.1.4` (in-memory), Apple Swift `6.4`, local
  Ollama `nomic-embed-text:v1.5` for embeddings.

## Reproduce

```bash
node scripts/qualify-mcp-delivery-holds.mjs
```

It needs macOS on Apple silicon, the tools above, and the root `node_modules`. Exit
0 means all 20 controls passed; 2 means the run finished with a failed control; 1
means the harness broke. Evidence is written to
`.styrir/runs/mcp-delivery-holds/<time>/evidence/qualification.json` (ignored by
Git). The run recorded here took under two minutes with a warm Swift build.

The decision seams (how checks become a control verdict, and how verdicts decide a
hold) have their own test, run with:

```bash
node --test scripts/qualify-mcp-delivery-holds.test.mjs
```

It is a plain `node:test` file beside the driver. Vitest collects only `src/` and
`test/`, and a new Vitest case would need separate admission approval. `npm run lint`
lints the file, but neither `npm test` nor lint runs it, so run it with the command
above. Its precondition case fails on the first driver revision (`2c4bb3d1`), which
did not require the control itself to pass.

Every process gets a fresh `HOME`, `TMPDIR` and `MINNI_DATA_DIR` under the run
directory. Ports are ephemeral loopback ports, never 7700, 8000 or 39410. Data is
invented. `RUNIR_LLM_BASE_URL` points at a closed port, so no model is called; only
local embeddings run. No owner data, installed app, live endpoint or paid inference
was touched. No product code changed.

## How the four failed controls are exercised now

- **C7B, project grants.** The service starts with its grants in an operator env
  file (`--env-file`). Grants are withdrawn by rewriting that file while the same
  process runs. Between calls: HTTP `/context` and `/context/passage` and the MCP
  tools `runir_context` and `runir_source` are refused (403). During calls: a
  loopback proxy in front of Ollama withdraws the context grant while the request's
  embedding is in flight, and a TCP proxy in front of SurrealDB withdraws the
  passage grant when the chunk text comes back from the store. All four in-flight
  calls (HTTP and MCP, context and passage) are refused, and none of the withheld
  words appear. Re-adding a withdrawn grant without a restart stays refused. A
  Codex/OpenAI grant, a Pi host on the North grant and the South grant keep working
  on the same process. After a cold restart, withdrawn grants stay withdrawn.
- **C8B, Forget through HTTP.** `POST /memory/forget` with `sourceSessionId` is
  called for the two captured sessions behind the forgotten fact and its
  derivative. Before the call, the store holds 4 turns and 4 chunks for those
  sessions and the replay spool holds their plaintext. Afterwards, an independent
  SurrealDB query finds 0 turns and 0 chunks, and a byte read of the spool finds
  none of the words. Both stay gone after a cold restart that replays the spool.
  Resending the identical turn creates no turn, no fact and no spool bytes. The
  unrelated session keeps its 2 turns and its source passage. A scoped hook token
  cannot call this Forget (403).
- **C9B, session grants.** `runir-session-searchd` runs from this tree with only
  its trusted `--config` file. It refuses `--control-file` (exit 2) and a clock key
  in the config (exit 1). Between calls, removing a grant from the config refuses
  search and a stale passage reference. During calls, a helper holds the store
  folder's opening lock, the same lock any reader takes, so a search or read is
  held inside the daemon after admission. The grant is withdrawn while the call
  waits, and the call is refused when it resumes. The same held call without a
  withdrawal returns 200. Unaffected North and Codex recipients keep working, and
  the daemon process never restarts.
- **C3D, desktop ranking.** Forty hidden local-only events that match the query
  are added. Visible cloud order, snippets, counts, `localOnlyWithheld` and the
  `access_log` rows stay identical. C3C shows that a restart alone changes nothing.

The desktop checks in C12 run on `minni serve` from this tree:

- Revocation between calls: 200, then 401.
- Revocation during a call: a search over 6,000 visible events takes about 1.2 s.
  The consumer is revoked about 0.27 s in, while the call is still pending. The
  call returns 401 and writes no `access_log` row.
- Cloud summary search masks the third-party email and phone and keeps the owner's
  address. A local consumer still sees the third-party address.
- `get_events` on a 16,492-character event returns at most 16,384 bytes at the
  default budget and at most 512 bytes with `token_budget: 512`. Short events
  come back whole.
- `minni forget range` removes the imported summary, OCR event, conversation
  message and captured events in the range, for both cloud and local consumers.
  A byte scan of the data folder, including the WAL and the snapshot, finds none
  of the forgotten words, while the surviving event's bytes remain. Running
  `minni import` on the same export afterwards restores nothing.

## The 20 controls

| Control | What it checks | Earlier record | This run |
| --- | --- | --- | --- |
| C-REAL-CLOCK-EXPIRY | Short grants on all three sources work, then expire on the real clock | PASS | PASS |
| C1 | Positives on all three sources and all three MCP hosts; cloud never sees local-only data | PASS | PASS |
| C2 | Session read honors tight token budgets or refuses with 400 | PASS | PASS |
| C3A | Hidden project rows do not change visible results | PASS | PASS |
| C3B | Hidden session rows do not change visible results | PASS | PASS |
| C3C | Desktop restart alone changes nothing | PASS | PASS |
| C3D | Hidden desktop rows do not change visible ranking or content | **FAIL** | PASS |
| C4 | Capture-route correction and `runir_store` `replaces` retire the old fact | PASS | PASS |
| C5 | Archived fact leaves context, recall and passages | PASS | PASS |
| C6 | Tampered source text is refused | PASS | PASS |
| C7A | Component authority refuses an in-flight revoked grant | PASS | PASS |
| C7B | Live project grant withdrawal, during and between calls, without restart | **FAIL** | PASS |
| C8A | Fact Forget suppresses its sole-supported derivative; words stay gone after restart | PASS | PASS |
| C8B | Forget through HTTP erases turns, chunks and spool plaintext; replay does not restore them | **FAIL** | PASS |
| C9A | Session withdrawal before selection and before delivery | PASS (control file only) | PASS (trusted config, real daemon) |
| C9B | Production session revocation path and integrated `apps/mac` | **FAIL** | PASS |
| C10 | Session source revision change and project reassignment invalidate old references | PASS | PASS |
| C11 | Session Forget, rebuild and re-ingest from the unchanged file | PASS | PASS |
| C12 | Desktop revocation, contact masking, provider limits, range Forget and rebuild | PASS with 4 blocking limits | PASS |
| C13 | Wrong identities, aliases, cross-source references and tokens; forged text stays inert; no secrets in logs | PASS | PASS |

C9A means something different now. The earlier record passed it only through the
qualification `--control-file`, which the daemon now refuses. Here it covers the
same two timings through the trusted config on the production daemon.

## The ten holds

| Earlier hold | Decided by | This run |
| --- | --- | --- |
| `L-PROJECT-HTTP-RUNTIME-REVOKE-MISSING` | C7B | Resolved |
| `L-PROJECT-FORGET-SESSION-TURN-ROUTE-GAP` | C8B | Resolved |
| `L-PROJECT-SPOOL-TOMBSTONE-ONLY` | C8B | Resolved |
| `L-SESSION-CONTROL-FILE-REVOKE-AND-CLOCK` | C9B (with C9A) | Resolved |
| `L-MAC-BRANCH-NOT-ON-MAIN` | C9B: built from this tree, `apps/mac` tree equal to `main`, binary checks pass | Resolved |
| `L-DESKTOP-SHARED-FTS5-RANKING` | C3D | Resolved |
| `L-DESKTOP-NO-MIDREQUEST-REAUTH` | C12: revocation during and between calls | Resolved |
| `L-DESKTOP-RANGE-FORGET-RETAINS-IMPORTS` | C12: imports removed, bytes gone, re-import restores nothing | Resolved |
| `L-DESKTOP-CLOUD-SUMMARY-CONTACTS-UNMASKED` | C12: cloud masked, local kept | Resolved |
| `L-DESKTOP-UNBOUNDED-GET-EVENTS` | C12: default and tight budgets | Resolved |

The driver ties each hold to named checks on its control. A hold counts as resolved
only when all of those checks were observed true in the same run.

## Red run

To show that the controls fail when the repairs are missing, the same driver ran
once in a throwaway worktree, detached from `161c5e6e`, with the repairs reverted.
That tree was removed afterwards. Nothing from it was pushed or merged.

- Reverted with `git revert --no-edit`, newest first. Every revert applied without
  conflicts:
  - live project-grant withdrawal: `85a8d301`, `57400806`
  - HTTP source-session Forget: `f6555cbf`
  - spool byte removal: `99a4d734`, `5ce5e38d`
  - session grant withdrawal in the Mac daemon: `da1d4175`
  - hidden desktop rows vs ranking: `90ab9d27`
- One local edit was needed to compile. Reverting `90ab9d27` removes a private
  `readingSnapshot` helper that the later range-Forget repair still calls. The red
  tree added a pass-through `readingSnapshot` (it just runs its closure) to
  `MinniCore/Store.swift`. The ranking code stayed fully reverted.
- Red `HEAD`: `6a2e0a34`. The run started at 2026-12-20T08:37:26Z and finished at
  2026-12-20T08:39:09Z. Exit 2.
- `qualification.json` SHA-256:
  `398d546c8c2b5ef586cbf26ce6cc86081c5984a20249bd071c88b8893fa6eaf3`.

| Control | Red result |
| --- | --- |
| C-REAL-CLOCK-EXPIRY, C1, C2, C3A, C3B, C3C, C4, C5, C6, C7A, C8A, C10, C11, C13 | PASS |
| C3D | FAIL: visible order flipped from `ev-fts-a, ev-fts-b` to `ev-fts-b, ev-fts-a` |
| C7B | FAIL: between-call, in-flight and re-added grants all returned 200 |
| C8B | FAIL: the `sourceSessionId` Forget returned 400; 4 turns and 4 chunks remained through the restart; the spool kept the plaintext; the resent turn created a new fact; live passage rollback did not close the route |
| C9A | FAIL: between-call and in-flight withdrawals were not enforced |
| C9B | FAIL: `--control-file` and a clock key were accepted; withdrawals and the re-added grant were not enforced; read rollback was not enforced; `apps/mac` tree differs from `main` |
| C12 | FAIL on a precondition only: with the old ranking the slow search took 50 ms, too short to revoke during the call. Every desktop repair check still passed, because those repairs were not reverted. |

All ten holds stayed open. Six were open because their own checks failed. The four
holds decided by C12 were open only because the control failed its precondition.
That outcome comes from the rule that a hold needs its whole control to pass. It is
not evidence about those four repairs.

## Red/green history of the earlier host-access and capture-survival tasks

Git keeps their records only on the unmerged coordination branch (commits
`37dbdb64` and `a22256db` for host access; `9ecf0c26`, `f1b3f12a` and `d3d5a5b7`
for capture survival). Those records compare an unchanged baseline with a candidate
revision. For example, cross-project turns were lost on the baseline and kept on the
candidate. They do not record test-first red/green cycles, and nothing on `main`
does. This record makes no claim about that history.

## Gaps and limits

- The project archive is still applied with a store update, because the service has
  no archive route (C5).
- The session read still sends `occurred_at_ms: 0` for a record with no known
  time. The earlier record listed this as a non-blocking caution. It is recorded
  here and not scored.
- Desktop snapshot restore needs device-owner authentication and was not run.
  Desktop "rebuild" here means a restart plus re-import.
- Desktop revocation during a call depends on timing: the search took 1.2 s and the
  revoke finished 0.27 s in. The control fails rather than passes if the search is
  too short, and it does not prove the exact point at which the recheck runs.
- After the cold restart the spool had no undrained turns (`replayed: 0`), so the
  replay check rests on the journal the restart re-reads holding none of the words,
  and on the resent turn being refused.
- The two in-flight project withdrawals stop at fixed points: the embedding call
  and the chunk read. The held session call stops while the store opens. Other
  interleavings are covered by the Swift and Vitest suites, not here.
- Not covered: installed host apps, signed bundles, the live `:7700` and `:39410`
  endpoints, cloud inference, the extraction model, and an agent's actual answer.
  The MCP hosts here are fresh bundle processes driven over stdio, not Claude
  Code, Codex or Pi themselves.
- Each surface's delivery decision stays separate. Resolving these holds turns
  nothing on.

## Review

One independent reviewer (no part in writing the driver) reviewed `c8956f1c` in two
separate passes, judged only against the acceptance.

- **Standards: pass.** Seam test 4 of 4 and lint clean; every spawned process isolated
  (fresh `HOME`, `TMPDIR`, data directories), loopback ephemeral ports with 7700, 8000 and
  39410 refused, no model calls, no home paths or secrets in evidence; every verdict computed
  from observations; spawned services stopped on exit.
- **Spec: fail on one point, now fixed.** C12's in-call desktop revocation accepted any
  failed call as a revocation, so a 500 or a busy store could have closed the desktop
  re-authorization hold. It now requires `401` with an `unauthorized` body, as the between-call
  check already did. The reviewer confirmed C7B, C9B, C8B and C3D test what this record
  claims, and that every hold is tied to named checks.
- **Also fixed from the reviewer's notes:** an unreadable spool used to read as empty, which
  could let the "spool plaintext gone" checks pass on a read error. It now fails them.
- **Noted, not changed:** C3D's two visible rows tie under the repaired scoring, so this
  fixture catches top-k and count leaks but would not catch an IDF-style ordering leak coming
  back; C8B's cold restart restarts the service while the in-memory store stays up, so no
  store files on disk are scanned; `macBuiltFromThisTree` only meaningfully checks the clean
  tree; C9B's refusal checks read exit codes, not stderr.

The bound result above is the rerun after these fixes.
