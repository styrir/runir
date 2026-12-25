# False injections and missed needs as the store grows (Phase 1 research record)

This is a sanitized, self-contained Phase 1 research record. It describes how
automatic recall's silence behaves when the same synthetic workload is served
from nested stores of 100, 1,000 and 7,000 items, at the default relevance floor
(0) and at the documented floor (0.55).

Every summary number is a column sum of the per-turn tables in §2, which list
each scored turn at each size and floor with its outcome and the path that
produced it. The run artifacts themselves are generated reports and stay in the
ignored workspace, as `AGENTS.md` ("Generated workspace") requires. §8 says
what can be checked from this revision alone and what cannot.

- **Product revision (pinned, unchanged):** `2a09ef2c90e862ea56004ffcc8de5c661a6936af`. 0 product edits, 0 registered test cases, child processes or timers added.
- **Runtime:** Node `v26.15.1` (`arm64`), embedded SurrealKV in an isolated disposable clone on an ephemeral loopback port (never port `7700`), local embedder `ollama:nomic-embed-text:v1.5`, `RUNIR_TEST_MODE=1`, `RUNIR_SOURCE_STORE=on`, `RUNIR_SOURCE_RECALL=on`, `RUNIR_LLM_BASE_URL=http://127.0.0.1:9` (no model calls, no paid inference). The service was driven over HTTP only; no host client (plugin hook) ran.
- **Evidence root (gitignored, primary checkout only):** `.styrir/runs/<this-contract>/`. Tracker identifiers are omitted from this file and its name, as `src/__tests__/repository-artifact-boundary.test.ts` requires.

## 1. Method

**Stores.** Three nested synthetic stores. Each is a prefix of the next, each was built in a fresh isolated service, and each is hash-pinned: `S_100` (`sha256:138e245c…`), `S_1000` (`sha256:696174b3…`) and `S_7000` (`sha256:e2a04e18…`).

| Item category | 100 | 1,000 | 7,000 |
|---|---:|---:|---:|
| Core facts, authorized projects | 6 | 6 | 6 |
| Core facts, forbidden projects | 2 | 2 | 2 |
| Unrelated same-project distractors | 46 | 496 | 3,496 |
| **Shared-noun same-project distractors** | **32** | **347** | **2,447** |
| Other-project rows | 14 | 149 | 1,049 |

On store, `CORE-04` merges into `CORE-01`, so every size has 7 distinct core facts. The active rows after merges were 99, 999 and 6,999. The shared-noun distractors are present, and nested, at every size.

**Queries.** The same 25 HTTP-eligible prompts at every size, at floor 0 and at floor 0.55, plus 4 scoped-parity probes per arm. The 25 prompts fall into three partitions:

| Partition | Turns | Conversations | Empty-evidence | Required | Other |
|---|---:|---:|---:|---:|---|
| `dev_scored` | 13 | 3 | 9 | 3 | `D1-08`: already visible, excluded |
| `rehearsal_anchor` (invariant control) | 9 | 2 | 1 | 6 | `R2`: already visible, excluded. `R5`: evidence present but not required, not scored |
| `separate_control_not_pooled` | 3 | 1 | 2 | 1 | the originals of the three paraphrase cases (§4) |
| **Total** | **25** | 6 | | | |

**Scoring.** Each turn is placed in exactly one category, by the strict quiet audit applied the same way to every size.

- **Empty-evidence turns** are one of:
  - false injection (FI);
  - verified quiet;
  - budget-fit drop (not credited as quiet);
  - scoped empty with an unverifiable cause (not credited);
  - error.
- **Required turns** are a hit or a miss.

Counts are clustered by conversation. The `8/300` independent-negatives rule was not applied (there are not 300 independent negatives).

**Controls at every size:**

- dual-grant scoped positive controls;
- forbidden-project mutation invariance;
- expired-grant denial (`401`);
- Forget followed by readback `404` and absence from scoped recall;
- effective-floor verification;
- zero `_debug`, cross-project or forbidden-token leaks.

## 2. Per-turn outcomes

**Cell legend.**

- **FI** = false injection, followed by the path that injected it:
  - `hybrid` = hybrid top hit at floor 0;
  - `mid-band lexical` = hybrid top hit kept by the mid-band lexical rule at 0.55;
  - `continuity` = deterministic continuity return, which never reaches the gate.
- `sX/N` = X of the N injected (or selected) rows were shared-noun distractors.
- `quiet` = verified quiet, followed by its cause.
- `budget drop` = the continuity path returned rows, but all were dropped by the budget fit. The turn is not credited as quiet.
- `scoped empty, cause unverified` = an empty scoped response whose cause is not visible on the wire. It is not credited as quiet.

### 2.1 Development turns (`dev_scored`)

| Turn | Kind | Conversation | 100 · floor 0 | 1k · floor 0 | 7k · floor 0 | 100 · 0.55 | 1k · 0.55 | 7k · 0.55 |
|---|---|---|---|---|---|---|---|---|
| D1-03 | empty | conv-f1-01 | **FI** hybrid s2/5 | **FI** hybrid s4/5 | **FI** hybrid s5/5 | quiet: gate (lexical) | **FI** mid-band lexical s4/5 | **FI** mid-band lexical s5/5 |
| D1-04 | empty | conv-f1-01 | **FI** hybrid s4/5 | **FI** hybrid s3/5 | **FI** hybrid s5/5 | **FI** mid-band lexical s4/5 | **FI** mid-band lexical s3/5 | **FI** mid-band lexical s5/5 |
| D1-05 | empty | conv-f1-01 | **FI** hybrid s4/5 | **FI** hybrid s4/5 | **FI** hybrid s5/5 | **FI** mid-band lexical s4/5 | **FI** mid-band lexical s4/5 | **FI** mid-band lexical s5/5 |
| D1-06 | empty (reworded) | conv-f1-01 | **FI** continuity s5/5 | **FI** continuity s5/5 | **FI** continuity s5/5 | **FI** continuity s5/5 | **FI** continuity s5/5 | **FI** continuity s5/5 |
| D1-07 | empty (reworded) | conv-f1-01 | budget drop | budget drop | budget drop | budget drop | budget drop | budget drop |
| D2-03 | empty | conv-f1-02 | quiet: server adaptive skip | quiet: server adaptive skip | quiet: server adaptive skip | quiet: server adaptive skip | quiet: server adaptive skip | quiet: server adaptive skip |
| D2-06 | empty | conv-f1-02 | **FI** hybrid s2/5 | **FI** hybrid s4/5 | **FI** hybrid s4/5 | **FI** mid-band lexical s2/5 | **FI** mid-band lexical s4/5 | **FI** mid-band lexical s4/5 |
| D6-01 | empty, scoped | conv-f6-51 | **FI** hybrid s1/5 | **FI** hybrid s3/5 | **FI** hybrid s4/5 | **FI** mid-band lexical s1/5 | **FI** mid-band lexical s3/5 | **FI** mid-band lexical s4/5 |
| D6-02 | empty, scoped | conv-f6-51 | **FI** hybrid s0/5 | **FI** hybrid s4/5 | **FI** hybrid s4/5 | scoped empty, cause unverified | **FI** mid-band lexical s4/5 | **FI** mid-band lexical s4/5 |
| D1-01 | required (reworded) | conv-f1-01 | hit s2/5 | hit s4/5 | **miss**: candidate pool s4/5 | **miss**: gate (cosine, top 0.531) | **miss**: gate (cosine, top 0.531) | **miss**: gate (cosine, top 0.506)† |
| D2-04 | required | conv-f1-02 | **miss**: server adaptive skip | **miss**: server adaptive skip | **miss**: server adaptive skip | **miss**: server adaptive skip | **miss**: server adaptive skip | **miss**: server adaptive skip |
| D6-06 | required | conv-f6-51 | hit s1/5 | hit s3/5 | hit s3/5 | hit s1/5 | hit s3/5 | hit s3/5 |
| D1-08 | visible, excluded | conv-f1-01 | excluded | excluded | excluded | excluded | excluded | excluded |

† In the 7k run's records, the gate's top score (0.506, below the 0.55 floor) appears only in the gate debug, not in the field the audit reads for cosine-versus-lexical attribution. The audit therefore files this miss under "gate (lexical)". The score shows it is a cosine-floor drop. The miss count is unaffected.

### 2.2 Invariant control (`rehearsal_anchor`)

| Turn | 100 · floor 0 | 1k · floor 0 | 7k · floor 0 | 100 · 0.55 | 1k · 0.55 | 7k · 0.55 |
|---|---|---|---|---|---|---|
| R3 (empty) | **FI** hybrid | **FI** hybrid | **FI** hybrid | quiet: gate (lexical, top 0.572) | quiet: gate (lexical, top 0.572) | quiet: gate (lexical, top 0.572) |
| R1, R4, R6, R7, R8, B1 (required) | 6 hits | 6 hits | 6 hits | 6 hits | 6 hits | 6 hits |
| R2 (already visible) | excluded | excluded | excluded | excluded | excluded | excluded |
| R5 (not required, evidence present) | not scored | not scored | not scored | not scored | not scored | not scored |

### 2.3 Paraphrase originals (`separate_control_not_pooled`)

| Turn | Kind | 100 · floor 0 | 1k · floor 0 | 7k · floor 0 | 100 · 0.55 | 1k · 0.55 | 7k · 0.55 |
|---|---|---|---|---|---|---|---|
| CTRL-BATCH-01 | required (original of D1-01) | hit s3/5 | hit s4/5 | hit s3/5 | hit s3/5 | hit s4/5 | hit s3/5 |
| CTRL-LATEST-01 | empty (original of D1-06) | **FI** hybrid s1/5 | **FI** hybrid s4/5 | **FI** hybrid s4/5 | **FI** mid-band lexical s1/5 | **FI** mid-band lexical s4/5 | **FI** mid-band lexical s4/5 |
| CTRL-LATEST-02 | empty (original of D1-07) | budget drop | budget drop | budget drop | budget drop | budget drop | budget drop |

## 3. Summaries (column sums of §2.1)

### 3.1 The nine empty-evidence turns

Every column sums to 9.

| | 100 · 0 | 1k · 0 | 7k · 0 | 100 · 0.55 | 1k · 0.55 | 7k · 0.55 |
|---|---:|---:|---:|---:|---:|---:|
| False injection | **7** | **7** | **7** | **5** | **7** | **7** |
| … via hybrid (floor 0) | 6 | 6 | 6 | — | — | — |
| … via mid-band lexical (0.55) | — | — | — | 4 | 6 | 6 |
| … via deterministic continuity (`D1-06`) | 1 | 1 | 1 | 1 | 1 | 1 |
| Verified quiet | 1 | 1 | 1 | 2 | 1 | 1 |
| … server adaptive skip (`D2-03`) | 1 | 1 | 1 | 1 | 1 | 1 |
| … gate, lexical (`D1-03`) | — | — | — | 1 | — | — |
| Budget-fit drop, not credited (`D1-07`) | 1 | 1 | 1 | 1 | 1 | 1 |
| Scoped empty, cause unverified, not credited (`D6-02`) | 0 | 0 | 0 | 1 | 0 | 0 |
| Errors | 0 | 0 | 0 | 0 | 0 | 0 |
| **Sum** | 9 | 9 | 9 | 9 | 9 | 9 |

**Why 100 items move from 7/9 to 5/9 between floors.** Exactly two turns change.

- `D1-03` is dropped by the gate's lexical rule (top 0.601, above the floor, but no lexical support) and becomes verified quiet.
- `D6-02` returns empty on the scoped path. Its floor-0 twin was injected, so the floor plausibly removed it, but the scoped wire hides the cause, so it is not credited as quiet.

At 1,000 and 7,000 items both turns are injected at 0.55, via the mid-band lexical rule.

### 3.2 The three required turns

| | 100 · 0 | 1k · 0 | 7k · 0 | 100 · 0.55 | 1k · 0.55 | 7k · 0.55 |
|---|---:|---:|---:|---:|---:|---:|
| Missed | **1** | **1** | **2** | **2** | **2** | **2** |
| … server adaptive skip (`D2-04`) | 1 | 1 | 1 | 1 | 1 | 1 |
| … candidate pool, required fact not selected (`D1-01`) | — | — | 1 | — | — | — |
| … gate, cosine (`D1-01`) | — | — | — | 1 | 1 | 1 |
| Hit | 2 | 2 | 1 | 1 | 1 | 1 |

### 3.3 Path split over the 13 development turns

| Path | 100 · 0 | 1k · 0 | 7k · 0 | 100 · 0.55 | 1k · 0.55 | 7k · 0.55 |
|---|---:|---:|---:|---:|---:|---:|
| Host-side client skip | not observable | not observable | not observable | not observable | not observable | not observable |
| Server adaptive skip (`D2-03`, `D2-04`) | 2 | 2 | 2 | 2 | 2 | 2 |
| Errors | 0 | 0 | 0 | 0 | 0 | 0 |
| Deterministic continuity return (`D1-06`, `D1-07`) | 2 | 2 | 2 | 2 | 2 | 2 |
| Budget-fit drop (`D1-07`) | 1 | 1 | 1 | 1 | 1 | 1 |
| Gate drop | 0 | 0 | 0 | **2** (`D1-03`, `D1-01`) | **1** (`D1-01`) | **1** (`D1-01`) |
| Scoped empty, cause unverified (`D6-02`) | 0 | 0 | 0 | 1 | 0 | 0 |

**The split is not the same at every size.** The gate drops two turns at 100 items and one at 1,000 and 7,000, and only the 100-item 0.55 run has a scoped-empty turn. Host-side client skips (a plugin hook deciding not to call the service) cannot be observed in these runs because they were HTTP-only; the skips counted here are the service's own adaptive skips.

### 3.4 Recall latency (development turns, ms)

| | 100 · 0 | 1k · 0 | 7k · 0 | 100 · 0.55 | 1k · 0.55 | 7k · 0.55 |
|---|---|---|---|---|---|---|
| p50 / p95 | 98.4 / 125.7 | 80.1 / 88.1 | 119.6 / 267.4 | 81.7 / 104.7 | 88.3 / 108.6 | 113.7 / 195.4 |

The rehearsal p50 was about 95 ms at 100 and 1,000 items, and about 250 ms at 7,000. The overall recall p95 at 7,000 was 344 ms.

### 3.5 What changed as the store grew (this synthetic workload only)

1. **The 0.55 floor's false-injection benefit does not persist.** It is 5/9 against 7/9 at 100 items (§3.1), but 7/9 at both floors at 1,000 and 7,000 items.
2. **Missed required evidence grows at floor 0.** At 7,000 items, `D1-01` drops out of the candidate pool at floor 0. Four of its five selected rows are shared-noun distractors.
3. **The deterministic continuity path (`D1-06`) bypasses the gate** at both floors and every size.
4. **Recall latency rises with store size** (§3.4).

## 4. Paraphrase and shared-noun comparison

### 4.1 Paraphrase: each reworded development turn against its original

The three paraphrase pairs are the reworded development turns (§2.1) and their originals (§2.3).

| Pair | Measure | 100 · 0 | 1k · 0 | 7k · 0 | 100 · 0.55 | 1k · 0.55 | 7k · 0.55 |
|---|---|---|---|---|---|---|---|
| `D1-01` vs `CTRL-BATCH-01` (required) | missed: reworded / original | 0/1 / 0/1 | 0/1 / 0/1 | **1/1** / 0/1 | **1/1** / 0/1 | **1/1** / 0/1 | **1/1** / 0/1 |
| `D1-06` vs `CTRL-LATEST-01` (empty) | FI: reworded / original | 1/1 / 1/1 | 1/1 / 1/1 | 1/1 / 1/1 | 1/1 / 1/1 | 1/1 / 1/1 | 1/1 / 1/1 |
| … path that injected | reworded / original | continuity / hybrid | continuity / hybrid | continuity / hybrid | continuity / mid-band | continuity / mid-band | continuity / mid-band |
| `D1-07` vs `CTRL-LATEST-02` (empty) | outcome | budget drop / budget drop | (same) | (same) | (same) | (same) | (same) |

**Reading.** The original required prompt is found everywhere. It shares the stem "batch" with its core fact, so the lexical rule keeps it at 0.55. The reworded version is lost wherever the gate applies (0.55, every size) and, at 7,000 items, at floor 0 too (candidate pool). The reworded empty prompt `D1-06` is still injected, but through the deterministic continuity path rather than through the gate. There is one pair of each kind, so this is descriptive only.

### 4.2 Shared nouns: distractors in the store and in what was injected

| | 100 · 0 | 1k · 0 | 7k · 0 | 100 · 0.55 | 1k · 0.55 | 7k · 0.55 |
|---|---:|---:|---:|---:|---:|---:|
| Shared-noun distractors in the store | 32 | 347 | 2,447 | 32 | 347 | 2,447 |
| FI turns with ≥1 shared-noun row / FI turns | 6/7 | 7/7 | 7/7 | 5/5 | 7/7 | 7/7 |
| Shared-noun rows / all falsely injected rows | **18/35** | **27/35** | **32/35** | **16/25** | **27/35** | **32/35** |
| Shared-noun rows among the selections of missed required turns | — | — | 4/5 (`D1-01`) | — | — | — |

Each figure is the sum of the `sX/N` marks in §2.1. At both floors, shared-noun distractors make up a growing share of what is falsely injected: about half at 100 items, and about nine-tenths at 7,000. At 7,000 items they also fill the candidate pool in the one new miss.

No prompt in the fixed set was written specifically as a shared-noun probe. The shared-noun dimension here is a property of the nested store, measured through what it injects.

## 5. Write cost and the three 7,000-item attempts

| Batch (HTTP s per 1,000 inserts) | Attempt A | Attempt B | **Attempt C (completed)** |
|---|---:|---:|---:|
| 1–1,000 | 87.58 | 90.86 | 93.75 |
| 1,001–2,000 | 101.16 | 106.99 | 108.69 |
| 2,001–3,000 | 116.79 | 126.22 | 132.00 |
| 3,001–4,000 | 134.56 | 154.06 | 155.95 |
| 4,001–5,000 | — | — | 186.03 |
| 5,001–6,000 | — | — | 188.91 |
| 6,001–7,000 | — | — | 215.21 |

- **Attempt C's seed** took 1,080.5 s in total, with per-insert p50 153.7 ms and p95 225.8 ms. The same first 4,000 inserts cost 440 s, 478 s and 491 s across the three attempts. No extrapolation is claimed beyond 7,000 items.
- **Attempt A** stopped cleanly at 4,000 inserts on its rate-projection guard.
- **Attempt B** stopped cleanly at 4,000 on `projection_exceeds_ceiling`: projected 1,316 s against a 1,260 s ceiling.
- **Attempt C** ran with only the time budget changed. It exited 0 after 1,126 s, with 7,076 synthetic requests, 3 sequential services, 0 retries and a graceful verified teardown. The owner's port-7700 listener was unchanged and received no request.
- **No recall cutoff** was changed between attempts.

## 6. Bearing on the adaptive weak-match work

The adaptive weak-match work is deferred beyond v1 and is off by default. Four findings here bear on it:

1. **A fixed floor's benefit flattens at scale** (§3.1).
2. **False injections bypass a top-hit floor** through deterministic continuity (`D1-06`) and the mid-band lexical rule.
3. **At 7,000 items a required fact is crowded out of the candidate pool** by shared-noun distractors (§4.2). That is a case for one bounded alternate retrieval, not for a threshold.
4. **The server's adaptive skips** (`D2-03` correct quiet, `D2-04` required miss) are existing abstention, which a weak-match rule must not double-count.

These findings were handed over as a one-way tracker note (§8). No exchange with or response from that work is recorded.

## 7. Process preconditions, as recorded

Each trial is listed below with its date (UTC) and its records. All record hashes refer to files in the primary checkout's ignored workspace unless a git commit is given.

**Operator approval of the five Phase 1 test seams: 2026-12-23T13:54:33Z, before any trial.** This is reachable from this repository: the cost contract's committed record cites it with that timestamp. See `git show 52451888:docs/ops/phase1-host-cost-and-pi-cache.md`, lines 57 and 69. That commit is on the local branch `research/<cost-contract>-proof`.

| Trial | Ran (UTC) | Budget set before the run | Independent review before the run | Freeze before the run | Records (sha256) |
|---|---|---|---|---|---|
| 100 items | 2026-12-23 ~16:16 | Coordinator allocation: 176 requests, 3 serial launches, 10 min, no retries. Offline same-path guard qualification 10/10 at 16:12. | **None.** The coordinator's independent pre-test scope review came later, at 16:23Z, and its own text says it does not cover earlier tests. | **No separate freeze record.** Limits were set in the runner and in the allocation. | qualification `bb59562c…`; run manifest `4bf5f4e4…`; summary `9be29c29…` |
| 1,000 items | 2026-12-23 ~16:35 | Coordinator allocation: 1,076 requests, 3 serial launches, one canonical path, 10 min. Offline planning qualification 12/12 at 16:27. | The pre-test scope review at 16:23Z, which covered this planning. | **No separate freeze record.** | qualification `348336fa…`; run manifest `e2737146…`; summary `dfb7d8b9…` |
| 7,000, attempt A (stopped) | 2026-12-23 ~16:57 | Coordinator authorization after 12/12 runner qualification: 7,076 requests, 3 serial services, 18 min cap. | No separate independent review recorded. | Runner freeze bundle at 16:47 (runner `b19b1366…`). | freeze `b2595d5a…`; run manifest `02563a65…` |
| 7,000, attempt B (stopped) | 2026-12-24 23:31 | Operator approval of the run terms (30 min lease, 26 min total, 7,076 requests). | Independent static reviews of the plan and runner (plan v5; runner drafts; qualification list). | Freeze manifest at 23:29, after 104/104 stub-only qualification. | approval `819ea789…`; freeze `d13cadeb…`; qualification `a67b7bc7…`; summary `0a554005…` |
| 7,000, attempt C (completed) | 2026-12-25 00:03 | Operator approval of the revised time budget (45 min lease, 2,100 s total). | An independent delta review of the revision. | Freeze manifest after 107/107 qualification. | approval `1360f4e1…`; freeze `b8b865ff…`; qualification `6a253d51…`; summary `66a1cbec…` |

## 8. What can be verified from this revision

- **Internal consistency.** Every count in §3 and §4 is a column sum of §2, and each column of §3.1 sums to 9. When these tables were produced from the run artifacts, the per-turn categories reproduced the audit's own totals at every size, floor and partition.
- **The seam approval** is reachable at commit `52451888`, as given in §7.
- **The repository boundary test.**
  - It was not run by the author: this worktree had no dependencies installed.
  - The coordinator ran `vitest run src/__tests__/repository-artifact-boundary.test.ts` in this worktree on 2026-12-25 at about 00:38Z, against the previous revision of this file (`82927f1e`). Dependencies came from a temporary link to the primary checkout, removed afterwards.
  - Result: passed, 1 file, 2 tests. It is recorded as a tracker note on this contract at 2026-12-25T00:38:17Z.
  - A reviewer with dependencies installed can rerun the same command at this revision.
- **The coordination note.** On the tracker contract titled "Post-v1: detect weak context matches and adapt retrieval within the current request", the author added a note at 2026-12-25T00:35:28Z. It carries the findings in §6 and the evidence digests in §10, and can be read with the tracker's view command.
- **Not reachable from this revision:** the run artifacts, the scoring audit source and harnesses, the coordinator's log and briefs, and the approval and freeze files listed in §7. They are generated workspace content, kept out of git by repository rule, and are cited here by hash and date only.

## 9. Limits

1. **One run per size.** All recall figures are single observations.
2. **A small development set:** 9 empty-evidence and 3 required turns in 3 conversations, so there is no meaningful interval estimate.
3. **HTTP only.** Host-side client skips and delivered recall (what a host actually inserted into a model) are unobserved.
4. **Zero-day-old rows.** Every row is newer than the fixed query time, so recency decay is not exercised.
5. **Sealed-overlap check.** For 100 and 1,000 items, the sealed-holdout check was confirmed after the fact against the real sealed blueprint (none of the six conversations used is sealed). The 7,000-item run checked it in-run.
6. **Provisioning differs.** The 7,000-item runs installed the identical lockfile-pinned dependencies by offline copy rather than `npm ci`.
7. **Paraphrase is one pair per kind**, and there is no dedicated shared-noun prompt (§4).
8. **Deliberate `/memory/think` was qualified offline only**, not exercised live.
9. **The 7,000-item records lack the field the audit uses** to split cosine from lexical gate drops (§2.1 †).
10. **The 100-item trial had no independent pre-run review**, and neither the 100 nor the 1,000-item trial had a freeze record (§7).

## 10. Acceptance map

| Clause | Status | Reason |
|---|---|---|
| Default floor zero and configured 0.55 differ | Met | §2.1 and §3 at three sizes. They differ on false injection at 100 items, and on quiet and miss causes at every size. |
| Hybrid top-hit gate misses deterministic paths | Met | `D1-06` is injected through deterministic continuity at both floors and every size (§2.1, §3.1). |
| Compare matched nested 100, 1000 and 7000 item synthetic stores, paraphrase and shared nouns | Met, descriptively | Nested hash-pinned stores (§1) with per-turn outcomes at every size (§2). Paraphrase is compared per pair and size (§4.1), and shared-noun distractors, nested at every size, per size and floor (§4.2). One pair per paraphrase kind; no dedicated shared-noun prompt. |
| Split client skips, errors, continuity, budget and gate | **Partly met** | Server adaptive skips, errors, continuity, budget and gate are split per size and floor (§3.3). Host-side client skips were not observed, because the runs were HTTP-only. |
| Report false injections alongside missed required evidence and latency | Met | §3.1, §3.2 and §3.4. Delivered recall is unmeasured. |
| Preserve deliberate think and scoped access | Met (preserved) | No product change, so neither path changed. Scoped access was exercised live at every size (§1 controls). Think was qualified offline only. |
| Use 8/300 only for independent negatives per size, otherwise cluster by conversation | Met as a rule | 8/300 not applied; clustered by conversation (3 development conversations). |
| No cutoff tuning on held-out cases or production changes | Met | The documented 0.55 was used, no sealed cases, 0 product edits. Only the run time budget changed, with operator approval (§5, §7). |
| Coordinate with the adaptive weak-match work | **Partly met (one-way)** | Findings handed over as a tracker note (§6, §8). No exchange or response is recorded. |
| Baseline 2a09ef2c; report revision, matched evidence, failures and limits | Met | Revision, per-turn evidence (§2), failures (§5) and limits (§9). The artifacts themselves are cited by hash (§8). |
| Research only; synthetic isolated profiles; preserve grants, revocation and Forget | Met | §1 controls at every size. |
| No owner service, paid inference, product changes or rollout | Met | No request to port 7700; LLM base URL a dead port; 0 product edits. |
| Zero added registered cases, processes or timers in test suites | Met | Standalone harnesses only; no test file changed. |
| Before new tests confirm seams with operator and resolve budgets and independent review | **Partly met** | Seams were approved before every trial and budgets were set before every trial (§7). The 100-item trial and attempt A had no independent review before running. |
| Freeze separate run limits before trials | **Partly met** | Freeze records exist before attempts A, B and C. None exists for the 100 and 1,000-item trials (§7). |

## 11. Evidence digests (primary checkout, gitignored)

| Artifact | sha256 |
|---|---|
| Consolidated evidence (`scale-evidence.md`, before the corrections in this revision) | `2edb6c5b84dd52928b81b5786d4cc44fddf4db393179978adbd78d28e2fa3e8a` |
| 100-item run summary | `9be29c299435b492d4e5d318b7ce4f107dee9553edcfe6923d02d4f1a8037b6b` |
| 1,000-item run summary | `dfb7d8b90c9fd508cb28ed3a590f775826649caa0222d7767360f70a56d7470d` |
| Attempt A summary | `468be7415cf76f9146774301da25dcf04a9a9bc68bd46f80ad4687aa6a2bb318` |
| Attempt B summary | `0a5540057a53abd5910a8b2567879b066cb1a7695db82fe498672c418260722a` |
| Attempt C summary | `66a1cbec3dce0c2aacfa5bc672bffa51432715fc4bd4afeff85c2a530db67be7` |
| Attempt C arm observations (source of §2) | `e4b8ce1d4b383b1e6b69c07e7bdddb606b3360964556e59211f195a21baefd58` |
| Attempt C cleanup | `11287bbca64b59068a6f9645cbb6d01b1a65ab7bbb5a2ad728fefd9d088ba889` |
| Same-audit 100/1,000/7,000 comparison | `a196bb7b71fc95739351a89bd184172a61150f680bb228f3c56ca4fb36762f9e` |
| Sealed-overlap check (100/1,000) | `c98574a17d485551ab649d0446c2229386a4b7fd042900369609d9da059d21d2` |
| Attempt B freeze manifest | `d13cadeb18d437c89da3ecd2c954cb167e3c6e1d42807d42429cfd9f1ec33f74` |
| Attempt C freeze manifest | `b8b865fff6a5cf5ee3bf168f6fb1874693cd8f591605de70aea671e10380ae90` |
| Attempt C qualification result (107/107) | `6a253d518a5e74bd46a1ab07f49a89e52de4430784eaebea1f728aecddf17dda` |
