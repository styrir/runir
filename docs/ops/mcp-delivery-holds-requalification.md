# MCP delivery holds: requalification on integrated sources

The earlier cross-source qualification (record at commit `1c2681ea`, on the
coordination branch, not on `main`) ran 20 controls on pinned older revisions: the
service at `b76e85d` and a Mac prototype at `1ecff63` with an overlay. Sixteen
passed. Four failed (C3D, C7B, C8B, C9B) and the record left ten delivery holds
blocking. That record stays as it was.

This record reruns the same 20 controls against one checkout of `main`, with the
repairs merged since then. All 20 pass and all ten holds are resolved by checks
that ran in this run. Delivery stays off: every project, session and desktop
delivery switch keeps its default, and nothing outside the run's own disposable
processes was enabled.

## Revision

- Product code: `9fde3e8e` (`origin/main` when the run started). The driver commit
  `2c4bb3d1` sits on top of it and changes only `scripts/`.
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
- The two in-flight project withdrawals stop at fixed points: the embedding call
  and the chunk read. The held session call stops while the store opens. Other
  interleavings are covered by the Swift and Vitest suites, not here.
- Not covered: installed host apps, signed bundles, the live `:7700` and `:39410`
  endpoints, cloud inference, the extraction model, and an agent's actual answer.
  The MCP hosts here are fresh bundle processes driven over stdio, not Claude
  Code, Codex or Pi themselves.
- Each surface's delivery decision stays separate. Resolving these holds turns
  nothing on.
