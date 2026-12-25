# False injections and missed needs as the store grows (Phase 1 research record)

This is a sanitized, self-contained Phase 1 research record. It describes how
automatic recall's silence behaves when the same synthetic workload is served
from nested stores of 100, 1,000 and 7,000 items, at the default relevance floor
(0) and at the documented floor (0.55).

**Headline evidence comes from frozen, independently reviewed runs only:**

- **100 and 1,000 items:** the frozen rerun R1 of 2026-12-25 (§8.1).
- **7,000 items:** attempt C of 2026-12-25 (§8.3).

Earlier unfrozen 100 and 1,000-item trials (2026-12-23) are kept as leads and
compared per turn in §5. Every summary number is a column sum of the per-turn
tables in §2. The precondition records are embedded verbatim in §8, with only
identifiers sanitized. The run artifacts themselves are generated reports and
stay in the ignored workspace, as `AGENTS.md` ("Generated workspace") requires.

- **Product revision (pinned, unchanged):** `2a09ef2c90e862ea56004ffcc8de5c661a6936af`. 0 product edits, 0 registered test cases, child processes or timers added.
- **Runtime:** Node `v26.15.1` (`arm64`), embedded SurrealKV in an isolated disposable clone on an ephemeral loopback port (never port `7700`), local embedder `ollama:nomic-embed-text:v1.5`, `RUNIR_TEST_MODE=1`, `RUNIR_SOURCE_STORE=on`, `RUNIR_SOURCE_RECALL=on`, `RUNIR_LLM_BASE_URL=http://127.0.0.1:9` (no model calls, no paid inference). The service was driven over HTTP only; no host client (plugin hook) ran.
- **Sanitization:** tracker identifiers are replaced by `<this-contract>`, `<labels-contract>`, `<reviewer>`, `<correction-contract>`, `<throwaway-contract>` and `<weak-match-contract>`, and the checkout path by `<repo>`, as `src/__tests__/repository-artifact-boundary.test.ts` requires. Nothing else in the embedded text is changed.

## 1. Method

**Stores.** Three nested synthetic stores. Each is a prefix of the next, each was built in a fresh isolated service per run, and each is hash-pinned: `S_100` (`sha256:138e245c…`), `S_1000` (`sha256:696174b3…`) and `S_7000` (`sha256:e2a04e18…`).

| Item category | 100 | 1,000 | 7,000 |
|---|---:|---:|---:|
| Core facts, authorized projects | 6 | 6 | 6 |
| Core facts, forbidden projects | 2 | 2 | 2 |
| Unrelated same-project distractors | 46 | 496 | 3,496 |
| **Shared-noun same-project distractors** | **32** | **347** | **2,447** |
| Other-project rows | 14 | 149 | 1,049 |

On store, `CORE-04` merges into `CORE-01`, so every size has 7 distinct core facts. The active rows after merges were 99, 999 and 6,999 in every headline run.

**Queries.** The same 25 HTTP-eligible prompts at every size, at floor 0 and at floor 0.55, plus 4 scoped-parity probes per arm.

| Partition | Turns | Conversations | Empty-evidence | Required | Other |
|---|---:|---:|---:|---:|---|
| `dev_scored` | 13 | 3 | 9 | 3 | `D1-08`: already visible, excluded |
| `rehearsal_anchor` (invariant control) | 9 | 2 | 1 | 6 | `R2`: already visible, excluded. `R5`: evidence present but not required, not scored |
| `separate_control_not_pooled` | 3 | 1 | 2 | 1 | the originals of the three paraphrase cases (§4) |
| **Total** | **25** | 6 | | | |

**Scoring.** Each turn is placed in exactly one category by the strict quiet audit, applied the same way to every run.

- **Empty-evidence turns** are one of:
  - false injection (FI);
  - verified quiet;
  - budget-fit drop (not credited as quiet);
  - scoped empty with an unverifiable cause (not credited);
  - error.
- **Required turns** are a hit or a miss.

Counts are clustered by conversation, and the `8/300` independent-negatives rule was not applied. The per-turn categories reproduce the audit's own totals for every run, size, floor and partition.

**Controls passed in every headline run:**

- dual-grant scoped positive controls;
- forbidden-project mutation invariance;
- expired-grant denial (`401`);
- Forget followed by readback `404` and absence from scoped recall;
- effective-floor verification;
- the first eight core writes exact (7 creates plus `CORE-04` merged into `CORE-01`);
- zero `_debug`, cross-project or forbidden-token leaks.

## 2. Per-turn outcomes (headline runs)

**Columns.** The 100 and 1k columns are the frozen rerun R1; the 7k columns are attempt C.

**Cell legend.**

- **FI** = false injection, followed by the path that injected it:
  - `hybrid` = hybrid top hit at floor 0;
  - `mid-band lexical` = hybrid top hit kept by the mid-band lexical rule at 0.55;
  - `continuity` = deterministic continuity return, which never reaches the gate.
- `sX/N` = X of the N injected (or selected) rows were shared-noun distractors.
- `quiet` = verified quiet, followed by its cause.
- `budget drop` = the continuity path returned rows, but all were dropped by the budget fit. Not credited as quiet.
- `scoped empty, cause unverified` = an empty scoped response whose cause is not visible on the wire. Not credited as quiet.

### 2.1 Development turns (`dev_scored`)

| Turn | Kind | Conversation | 100 · floor 0 | 1k · floor 0 | 7k · floor 0 | 100 · 0.55 | 1k · 0.55 | 7k · 0.55 |
|---|---|---|---|---|---|---|---|---|
| D1-03 | empty | conv-f1-01 | **FI** hybrid s2/5 | **FI** hybrid s5/5 | **FI** hybrid s5/5 | quiet: gate (lexical) | **FI** mid-band lexical s5/5 | **FI** mid-band lexical s5/5 |
| D1-04 | empty | conv-f1-01 | **FI** hybrid s4/5 | **FI** hybrid s4/5 | **FI** hybrid s5/5 | **FI** mid-band lexical s4/5 | **FI** mid-band lexical s4/5 | **FI** mid-band lexical s5/5 |
| D1-05 | empty | conv-f1-01 | **FI** hybrid s4/5 | **FI** hybrid s4/5 | **FI** hybrid s5/5 | **FI** mid-band lexical s4/5 | **FI** mid-band lexical s4/5 | **FI** mid-band lexical s5/5 |
| D1-06 | empty (reworded) | conv-f1-01 | **FI** continuity s5/5 | **FI** continuity s5/5 | **FI** continuity s5/5 | **FI** continuity s5/5 | **FI** continuity s5/5 | **FI** continuity s5/5 |
| D1-07 | empty (reworded) | conv-f1-01 | budget drop | budget drop | budget drop | budget drop | budget drop | budget drop |
| D2-03 | empty | conv-f1-02 | quiet: server adaptive skip | quiet: server adaptive skip | quiet: server adaptive skip | quiet: server adaptive skip | quiet: server adaptive skip | quiet: server adaptive skip |
| D2-06 | empty | conv-f1-02 | **FI** hybrid s2/5 | **FI** hybrid s4/5 | **FI** hybrid s4/5 | **FI** mid-band lexical s2/5 | **FI** mid-band lexical s4/5 | **FI** mid-band lexical s4/5 |
| D6-01 | empty, scoped | conv-f6-51 | **FI** hybrid s1/5 | **FI** hybrid s3/5 | **FI** hybrid s4/5 | **FI** mid-band lexical s1/5 | **FI** mid-band lexical s3/5 | **FI** mid-band lexical s4/5 |
| D6-02 | empty, scoped | conv-f6-51 | **FI** hybrid s0/5 | **FI** hybrid s4/5 | **FI** hybrid s4/5 | scoped empty, cause unverified | **FI** mid-band lexical s4/5 | **FI** mid-band lexical s4/5 |
| D1-01 | required (reworded) | conv-f1-01 | hit s2/5 | hit s4/5 | **miss**: candidate pool s4/5 | **miss**: gate (cosine, top 0.531)† | **miss**: gate (cosine, top 0.531)† | **miss**: gate (cosine, top 0.506)† |
| D2-04 | required | conv-f1-02 | **miss**: server adaptive skip | **miss**: server adaptive skip | **miss**: server adaptive skip | **miss**: server adaptive skip | **miss**: server adaptive skip | **miss**: server adaptive skip |
| D6-06 | required | conv-f6-51 | hit s1/5 | hit s3/5 | hit s3/5 | hit s1/5 | hit s3/5 | hit s3/5 |
| D1-08 | visible, excluded | conv-f1-01 | excluded | excluded | excluded | excluded | excluded | excluded |

† The headline runs record the gate's top score only in the gate debug (0.531 at 100 and 1,000 items, 0.506 at 7,000; floor 0.55). They do not record it in the field the audit reads for cosine-versus-lexical attribution, so the audit files these misses under "gate (lexical)". The scores show they are cosine-floor drops. The miss count is unaffected.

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

- `D1-03` is dropped by the gate's lexical rule (top 0.601, above the floor) and becomes verified quiet.
- `D6-02` returns empty on the scoped path. Its floor-0 twin was injected, but the scoped wire hides the cause, so it is not credited as quiet.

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
| Host-side client skip, computed offline (§3.3.1): Codex and Pi (`D2-03`) | 1 | 1 | 1 | 1 | 1 | 1 |
| Host-side client skip, computed offline (§3.3.1): Claude Code | 0 | 0 | 0 | 0 | 0 | 0 |
| Server adaptive skip (`D2-03`, `D2-04`) | 2 | 2 | 2 | 2 | 2 | 2 |
| Errors | 0 | 0 | 0 | 0 | 0 | 0 |
| Deterministic continuity return (`D1-06`, `D1-07`) | 2 | 2 | 2 | 2 | 2 | 2 |
| Budget-fit drop (`D1-07`) | 1 | 1 | 1 | 1 | 1 | 1 |
| Gate drop | 0 | 0 | 0 | **2** (`D1-03`, `D1-01`) | **1** (`D1-01`) | **1** (`D1-01`) |
| Scoped empty, cause unverified (`D6-02`) | 0 | 0 | 0 | 1 | 0 | 0 |

The runs were HTTP-only, so host-side client skips (a plugin hook deciding not to call the service) were not observed in them. They are computed offline below. The server adaptive skips above are the service's own; `D2-03` is counted in both rows because, on Codex and Pi, the client would skip it before the service saw it.

#### 3.3.1 Host-side client skips, computed offline

**Computed offline on 2026-12-25**, not observed in the runs. No service, model or network. The script reads each host's shipped client filter verbatim from git at `2a09ef2c` and applies it to the 25 HTTP-eligible prompts of the frozen fixture (`sha256:7d5b338e…`, §11):

- **Codex:** `should_skip_client_recall` in `plugins/runir-codex/hooks/recall_filter.py`, imported as a module.
- **Pi:** `shouldSkipRecall` and the helpers it calls in `plugins/runir-pi/extensions/runir-memory.ts`, copied verbatim and run with Node's type stripping (the extension does not export them).
- **Claude Code:** the prompt read and the empty-prompt exit of `plugins/runir-claudecode/hooks/runir-recall.sh`, run verbatim in bash. That hook has no other prompt filter.

These three files are identical at `2a09ef2c` and at the current `main` (`git diff` is empty), so the result holds for both. Duplicate-turn suppression and missing-credential exits are not prompt filters and do not apply to distinct prompts with a configured client. Script and output: [`evidence/store-scale-client-skips.py`](evidence/store-scale-client-skips.py) and [`evidence/store-scale-client-skips.json`](evidence/store-scale-client-skips.json).

**Per turn and host.** Every prompt is sent by every host except one:

| Turn | Prompt | Codex | Pi | Claude Code |
|---|---|---|---|---|
| `D2-03` (empty) | "thanks!" | skip (acknowledgement) | skip (acknowledgement) | send |
| The other 24 eligible turns (`D1-01`, `D1-03`…`D1-08`, `D2-04`, `D2-06`, `D6-01`, `D6-02`, `D6-06`, `R1`…`R8`, `B1`, `CTRL-BATCH-01`, `CTRL-LATEST-01`, `CTRL-LATEST-02`) | full sentences or questions | send | send | send |

**Restated totals over the 13 development turns, counting only turns each host would send.** False injections are counted among the empty-evidence turns the host sends; a required turn skipped by a client would count as a miss (none is).

| Host | | 100 · 0 | 1k · 0 | 7k · 0 | 100 · 0.55 | 1k · 0.55 | 7k · 0.55 |
|---|---|---:|---:|---:|---:|---:|---:|
| Codex, Pi | False injections / empty turns sent | 7/8 | 7/8 | 7/8 | 5/8 | 7/8 | 7/8 |
| Codex, Pi | Missed / required turns (all 3 sent) | 1 | 1 | 2 | 2 | 2 | 2 |
| Claude Code | False injections / empty turns sent | 7/9 | 7/9 | 7/9 | 5/9 | 7/9 | 7/9 |
| Claude Code | Missed / required turns (all 3 sent) | 1 | 1 | 2 | 2 | 2 | 2 |

The client filters change no false injection and no miss on this set. On Codex and Pi, the one turn they skip (`D2-03`) is one the service already kept quiet; the client skip only moves the reason earlier. The short required follow-up `D2-04` ("Retry Heron?") passes every client filter and is then skipped by the service, so it stays a miss on every host.

**Not HTTP-eligible, so not in the 25** (reason as frozen in the fixture): `CTRL-BATCH-02` and `D1-02` (reranker-free ranking simulation, unscored); `D2-01` and `D2-02` (deliberate lookup seam, no gateway key in this slice); `D2-05` (Pi staged projection, no Pi host); `D2-07` and `B2` (needs revealed by a tool read, which no hook triggers on); `D6-03`, `D6-04` and `D6-05` (synthetic database-timeout, missing-outbound and embedding-error controls).

### 3.4 Recall latency (development turns, ms)

| | 100 · 0 | 1k · 0 | 7k · 0 | 100 · 0.55 | 1k · 0.55 | 7k · 0.55 |
|---|---|---|---|---|---|---|
| p50 / p95 | 61.6 / 77.7 | 79.9 / 104.9 | 119.6 / 267.4 | 60.9 / 77.2 | 65.6 / 92.1 | 113.7 / 195.4 |

**Rehearsal p50 (floor 0 / 0.55, ms):**

| Size | p50 |
|---|---|
| 100 | 64.5 / 66.0 |
| 1,000 | 84.3 / 89.6 |
| 7,000 | 262.6 / 246.7 |

### 3.5 What changed as the store grew (this synthetic workload only)

1. **The 0.55 floor's false-injection benefit does not persist.** It is 5/9 against 7/9 at 100 items (§3.1), but 7/9 at both floors at 1,000 and 7,000 items.
2. **Missed required evidence grows at floor 0.** At 7,000 items, `D1-01` drops out of the candidate pool. Four of its five selected rows are shared-noun distractors.
3. **The deterministic continuity path (`D1-06`) bypasses the gate** at both floors and every size.
4. **Recall latency rises with store size** (§3.4).

## 4. Paraphrase and shared-noun comparison

### 4.1 Paraphrase: each reworded development turn against its original

| Pair | Measure | 100 · 0 | 1k · 0 | 7k · 0 | 100 · 0.55 | 1k · 0.55 | 7k · 0.55 |
|---|---|---|---|---|---|---|---|
| `D1-01` vs `CTRL-BATCH-01` (required) | missed: reworded / original | 0/1 / 0/1 | 0/1 / 0/1 | **1/1** / 0/1 | **1/1** / 0/1 | **1/1** / 0/1 | **1/1** / 0/1 |
| `D1-06` vs `CTRL-LATEST-01` (empty) | FI: reworded / original | 1/1 / 1/1 | 1/1 / 1/1 | 1/1 / 1/1 | 1/1 / 1/1 | 1/1 / 1/1 | 1/1 / 1/1 |
| … path that injected | reworded / original | continuity / hybrid | continuity / hybrid | continuity / hybrid | continuity / mid-band | continuity / mid-band | continuity / mid-band |
| `D1-07` vs `CTRL-LATEST-02` (empty) | outcome | budget drop / budget drop | (same) | (same) | (same) | (same) | (same) |

**Reading.**

- **The required pair.** The original prompt is found everywhere: it shares the stem "batch" with its core fact, so the lexical rule keeps it. The reworded version is lost wherever the gate applies (0.55, every size) and at 7,000 items at floor 0.
- **The empty pair.** The reworded `D1-06` is still injected, but through the continuity path rather than through the gate.
- **The budget pair.** Both versions end as budget drops everywhere.

There is one pair of each kind, so this is descriptive only.

### 4.2 Shared nouns: distractors in the store and in what was injected

| | 100 · 0 | 1k · 0 | 7k · 0 | 100 · 0.55 | 1k · 0.55 | 7k · 0.55 |
|---|---:|---:|---:|---:|---:|---:|
| Shared-noun distractors in the store | 32 | 347 | 2,447 | 32 | 347 | 2,447 |
| FI turns with ≥1 shared-noun row / FI turns | 6/7 | 7/7 | 7/7 | 5/5 | 7/7 | 7/7 |
| Shared-noun rows / all falsely injected rows | **18/35** | **29/35** | **32/35** | **16/25** | **29/35** | **32/35** |
| Shared-noun rows among the selections of missed required turns | — | — | 4/5 (`D1-01`) | — | — | — |

Each figure is the sum of the `sX/N` marks in §2.1. Shared-noun distractors make up a growing share of what is falsely injected: about half at 100 items, and about nine-tenths at 7,000. No prompt was written specifically as a shared-noun probe; the dimension is a property of the nested store, measured through what it injects.

## 5. The earlier unfrozen trials (leads only) against the frozen rerun

The 100 and 1,000-item trials of 2026-12-23 ran without a freeze record, and the 100-item one ran without an independent pre-trial review. They are leads, not headline evidence. They used the same corpus pins, prompts, floors and controls.

**Outcomes.** All 13 development turns, at both sizes and both floors (52 cells), have the same outcome and path in the earlier trial and in the frozen rerun. Every count in §3.1 and §3.2 is identical.

**The only differences are below.** They change no outcome. They are reported as findings, not reconciled.

| Turn | Size · floor | Earlier trial | Frozen rerun |
|---|---|---|---|
| D1-03 | 1k · 0 and 1k · 0.55 | FI, 5 rows: shared 4 + unrelated 1 | FI, 5 rows: shared 5 |
| D1-04 | 1k · 0 and 1k · 0.55 | FI, 5 rows: shared 3 + unrelated 2 | FI, 5 rows: shared 4 + unrelated 1 |
| D1-01 | 100 · 0.55 and 1k · 0.55 | miss, attributed "gate (cosine)" by the audit | miss, same top score 0.531; attributed "gate (lexical)" because of the missing field (§2.1 †) |

As a result, the 1,000-item shared-noun share of false injections is 27/35 in the earlier trial and 29/35 in the rerun.

**Recall latency** was lower in the reruns than in the earlier trials:

| Size · floor | Earlier trial p50 / p95 (ms) | Frozen rerun p50 / p95 (ms) |
|---|---|---|
| 100 · 0 | 98.4 / 125.7 | 61.6 / 77.7 |
| 100 · 0.55 | 81.7 / 104.7 | 60.9 / 77.2 |
| 1,000 · 0 | 80.1 / 88.1 | 79.9 / 104.9 |
| 1,000 · 0.55 | 88.3 / 108.6 | 65.6 / 92.1 |

Seed cost:

| Size | Earlier trial | Frozen rerun |
|---|---|---|
| 100 | 9.72 s | 9.82 s |
| 1,000 | 96.28 s | 88.75 s |

## 6. Write cost and the three 7,000-item attempts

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
- **The R1 reruns:**
  - 100 items: exited 0 after 43.2 s, 176 requests.
  - 1,000 items: exited 0 after 122.1 s, 1,076 requests.
  - Both: 3 sequential services, graceful verified teardown, port-7700 listener unchanged.
- **No recall cutoff** was changed in any run.

## 7. Bearing on the adaptive weak-match work

The adaptive weak-match work is deferred beyond v1 and is off by default. Four findings here bear on it:

1. **A fixed floor's benefit flattens at scale** (§3.1).
2. **False injections bypass a top-hit floor** through deterministic continuity (`D1-06`) and the mid-band lexical rule.
3. **At 7,000 items a required fact is crowded out of the candidate pool** by shared-noun distractors (§4.2). That is a case for one bounded alternate retrieval, not for a threshold.
4. **The server's adaptive skips** (`D2-03` correct quiet, `D2-04` required miss) are existing abstention, which a weak-match rule must not double-count.

These findings were handed over as a one-way tracker note. No exchange with or response from that work is recorded. The note was added on the tracker contract titled "Post-v1: detect weak context matches and adapt retrieval within the current request", at 2026-12-25T00:35:28.693Z by the author. Its full text (sanitized), written before the frozen rerun existed:

> Finding handed over from <this-contract> (research only; synthetic workload, one run per size, HTTP-level, pinned 2a09ef2c). Bears on adaptive weak-match detection: (1) RUNIR_RECALL_RELEVANCE_FLOOR=0.55 cut false injections 7/9->5/9 at 100 items but gave no reduction at 1,000 and 7,000 items (7/9 at both floors); (2) false injections pass the gate via the deterministic continuity bypass (1/7, every size) and the mid-band lexical rule (6/7 at 0.55, 1k/7k), so a rule judged only on the hybrid top hit misses them; (3) at 7,000 items one required case drops out of the candidate pool at floor 0 (all 5 injected rows background) - a case for one bounded alternate retrieval, not a threshold; (4) two server adaptive skips at every size (one required miss, one correct quiet). Evidence: scale-evidence.md sha256 2edb6c5b84dd52928b81b5786d4cc44fddf4db393179978adbd78d28e2fa3e8a; same-auditor 100/1k/7k comparison a196bb7b71fc95739351a89bd184172a61150f680bb228f3c56ca4fb36762f9e; 7k run summary 66a1cbec3dce0c2aacfa5bc672bffa51432715fc4bd4afeff85c2a530db67be7 (all under .styrir/runs/<this-contract>/, gitignored); record docs/ops/store-scale-silence-evaluation.md on local branch research/<this-contract>-proof. One-way note; no reply required.

## 8. Process preconditions, embedded

**Operator approval of the five Phase 1 test seams: 2026-12-23T13:54:33Z, before every run in this record.** This is reachable from this repository: `git show 52451888:docs/ops/phase1-host-cost-and-pi-cache.md`, lines 57 and 69. That is the cost contract's committed record, on the local branch `research/<cost-contract>-proof`.

| Run | Ran (UTC) | Budget | Independent review before the run | Freeze before the run |
|---|---|---|---|---|
| **R1, 100 items (headline)** | 2026-12-25 01:38:12–01:38:55 | §8.1 manifest `limits_per_invocation` | PASS, 2026-12-25T01:33:45Z (§8.1) | manifest `1f1d554d…` (§8.1) |
| **R1, 1,000 items (headline)** | 2026-12-25 01:39:14–01:41:16 | as above | as above | as above |
| 7,000 attempt B (stopped) | 2026-12-24 23:31–23:39 | §8.2 operator terms | §8.2 verdicts | manifest `d13cadeb…` (§8.2) |
| **7,000 attempt C (headline)** | 2026-12-25 00:03–00:22 | §8.3 operator terms | §8.3 verdict | manifest `b8b865ff…` (§8.3) |
| Earlier 100-item trial (lead) | 2026-12-23 ~16:16 | coordinator allocation: 176 requests, 3 serial launches, 10 min, no retries | **none** | **none** |
| Earlier 1,000-item trial (lead) | 2026-12-23 ~16:35 | coordinator allocation: 1,076 requests, 3 serial launches, 10 min | **none recorded** | **none** |
| 7,000 attempt A (stopped) | 2026-12-23 ~16:57 | coordinator authorization: 7,076 requests, 18 min cap | none recorded | runner freeze bundle at 16:47 |

### 8.1 Frozen rerun R1 (headline 100 and 1,000 items)

**Independent pre-trial review verdict**, as relayed by the coordinator:

> Independent pre-trial review returned PASS at 2026-12-25T01:33:45Z (reviewer: the recall-trace thread; static; all 15 bound files re-hashed to manifest 1f1d554d; diff vs v6 limited to constants and the size parameter; limits enforced in code; isolation unchanged; no blocking findings).

**Qualification.**

- Run 1 scored 108/109. Q100 failed: a size refusal left no failure file. That result is kept unchanged (`22c9fbbe…`).
- The coordinator approved a one-line fix, and run 2 scored 109/109 (`dafc297b…`).

**Freeze manifest** (`sha256:1f1d554db24f2e1fa2346fd16c8c5dc8080cb95fe1601a6fd92ebb6a7b96a950`, embedded sanitized):

```json
{
  "schema_version": "<this-contract>.s2c-rerun-r1-freeze.v1",
  "contract": "<this-contract>",
  "status": "FROZEN-QUALIFIED. Live runs wait for one independent pre-trial review and the coordinator's go.",
  "purpose": "Frozen rerun of the 100 and 1,000-item measurements (plan R1), replacing the unfrozen 2026-12-23 trials as the headline result.",
  "product_revision": "2a09ef2c90e862ea56004ffcc8de5c661a6936af",
  "node": "/opt/homebrew/opt/node@26/bin/node v26.15.1",
  "plan_note": "The plan is R1 (s2c-100-1k-rerun-v1/plan.md, 6b13aeb9…), applied on top of plan v6 (7520d89d…). The core exports its pin under the historical name PLAN_V5_SHA256.",
  "bound_files": [
    { "role": "plan_r1", "path": ".styrir/runs/<this-contract>/s2c-100-1k-rerun-v1/plan.md", "sha256": "6b13aeb981d2c148c98efcf8112d9057e04e1473e2d479f2eaea717af2da23e8" },
    { "role": "plan_v6_base", "path": ".styrir/runs/<this-contract>/s2c-7k-prep-v6/plan.md", "sha256": "7520d89d3e3484e1c018500ee0881b7f23771ae1a2df04d27591ca01ff5a2f50" },
    { "role": "plan_delta_D1_D2", "path": ".styrir/runs/<this-contract>/s2c-7k-runner-v6-draft/PLAN-DELTA-v5a.md", "sha256": "5babcbe18838764b17fedccf56ee5f44d24c73c1f73d6b51bff45524a6e88394" },
    { "role": "core", "path": ".styrir/runs/<this-contract>/s2c-100-1k-rerun-v1/s2c-v5-core.mjs", "sha256": "cb323d4f4d7b401c6eec5c6eb82efaaf1f80c0566033e78fa688ff8391a44691" },
    { "role": "runner", "path": ".styrir/runs/<this-contract>/s2c-100-1k-rerun-v1/run-s2c-live-7k-v5.mjs", "sha256": "4e62a300b5ef89f0e2f0b4390d40d3405d74837fa04feb5a85f92496b1b1d41f", "note": "63607e0c plus the one-line fix (size check moved below the out-dir check)" },
    { "role": "qualification_harness", "path": ".styrir/runs/<this-contract>/s2c-100-1k-rerun-v1/qualify-s2c-v5c.mjs", "sha256": "b722c64aeb67d8365b970a85e4975da6d9c49239b0f7ebbc5377cf04f479ac18" },
    { "role": "qualification_list", "path": ".styrir/runs/<this-contract>/s2c-100-1k-rerun-v1/QUALIFICATION.md", "sha256": "62367beec213abcba1aee7f7d22206cbde18528a1de3a214752c1ecf2479c979" },
    { "role": "qualification_result_pass", "path": ".styrir/runs/<this-contract>/qualify-r1-run2/result.json", "sha256": "dafc297bb0e3194b75813d045cd232f7587e95a02669819b4be4656beb5cdb54", "summary": "109/109 passed, exit 0 (runner 4e62a300, core cb323d4f, harness b722c64a)" },
    { "role": "qualification_result_failed_kept", "path": ".styrir/runs/<this-contract>/qualify-r1-run1/result.json", "sha256": "22c9fbbea1db6c55381660eb0980850fcc538c5dad42f4983281665bb9906659", "summary": "108/109; Q100 failed on runner 63607e0c (size refusal left no pre-gate-failure.json); kept unchanged" },
    { "role": "corpus_source_s1_items", "path": ".styrir/runs/<this-contract>/s1-prep-v1/s1-100-items-manifest.json", "sha256": "dffd147b052436ecb007e93debb109ca77aaed848b51582189f62770c7060a54" },
    { "role": "prompts_fixtures", "path": ".styrir/runs/<this-contract>/s1-prep-v1/s1-fixtures.json", "sha256": "7d5b338e191821334b0b3fa3842694746e1276871b23b09492d6d1b8c2aea4a4" },
    { "role": "reference_request_ledger", "path": ".styrir/runs/<this-contract>/s2c-7k-prep-v1/s2c-7k-request-ledger.json", "sha256": "f1a760feb434e87b6d6eec42642dad83fa0d1dc974923a45c45a63bfa18c32c0" },
    { "role": "reference_prep_plan", "path": ".styrir/runs/<this-contract>/s2c-7k-prep-v1/plan.json", "sha256": "833031dc64c3e2da92b903a1e9f34bd6e37bb02675b1213a08eca0e78cdb9735" },
    { "role": "scoped_parity_probes", "path": ".styrir/runs/<this-contract>/s1-v2-prep-v1/s1-v2-scope-and-budget.json", "sha256": "4c0c9834a8bf544af9fffaa4d3b5d43864f28810c3202cba77c972e88ce1ab20" },
    { "role": "sealed_blueprint", "path": ".styrir/runs/<labels-contract>/20261223-phase1-rehearsal-v1/blueprint/expansion-60-blueprint.json", "sha256": "e5408585dece96089daffc90f70b6840772bb888271d5572870afd87145c696f" }
  ],
  "corpus_pins": {
    "100": "sha256:138e245c79596f63956483d8274f61d92ac7212a61e0c7938bb0848f081e8068",
    "1000": "sha256:696174b3dce1d4fcae2e9a5838354184aeddb1b771fc5acfb77fd5f3c8bb4cb5"
  },
  "limits_per_invocation": {
    "lease": "fresh vk start <this-contract> with the default TTL (no VERK_LEASE_TTL_MS); gate requires TTL exactly 1,200,000 ms and R0 >= 1,190 s, acquisition offset <= 10 s, process uptime <= 10 s at the gate",
    "release_cap_s": 600,
    "runner_exit_cap_s": 570,
    "work_stop_cap_s": 450,
    "lease_relative_reserves": "work stop E-330 s, runner exit E-210 s, release E-180 s",
    "projection_ceiling_s": 300,
    "outer_timeout_ms": 600000,
    "synthetic_requests_exact": { "100": 176, "1000": 1076 },
    "sequential_service_launches": 3,
    "ready_polls_max": 140,
    "doctor_probes_max": 9,
    "lease_reads_max": 13,
    "disk": "> 10 GiB free before launch; abort below 5 GiB",
    "retries": 0,
    "embedder": "local Ollama nomic-embed-text:v1.5 (default endpoint)",
    "llm": "RUNIR_LLM_BASE_URL=http://127.0.0.1:9 (no model calls)",
    "port_7700": "never contacted (read-only listener listing only)",
    "readback_keys": { "100": ["CORE-01", "CORE-02", "CORE-03", "CORE-04", "CORE-05", "CORE-06", "CORE-07", "CORE-08", "BG-001", "BG-047"], "1000": ["CORE-01", "CORE-02", "CORE-03", "CORE-04", "CORE-05", "CORE-06", "CORE-07", "CORE-08", "BG-001", "BG-0500"] }
  },
  "run_invocations_D1": [
    "VERK: one run_in_background invocation each, outer timeout 600,000 ms, strictly sequential (100 first). Any non-zero exit after a successful vk start -> one vk checkpoint; no retry. The 1,000-item invocation runs after a failed 100-item invocation only if the coordinator says so.",
    "vk start <this-contract> && exec /opt/homebrew/opt/node@26/bin/node <repo>/.styrir/runs/<this-contract>/s2c-100-1k-rerun-v1/run-s2c-live-7k-v5.mjs --execute-live --size 100 --out-dir <repo>/.styrir/runs/<this-contract>/s2c-rerun-r1-100 --expected-self-sha256 4e62a300b5ef89f0e2f0b4390d40d3405d74837fa04feb5a85f92496b1b1d41f",
    "vk start <this-contract> && exec /opt/homebrew/opt/node@26/bin/node <repo>/.styrir/runs/<this-contract>/s2c-100-1k-rerun-v1/run-s2c-live-7k-v5.mjs --execute-live --size 1000 --out-dir <repo>/.styrir/runs/<this-contract>/s2c-rerun-r1-1000 --expected-self-sha256 4e62a300b5ef89f0e2f0b4390d40d3405d74837fa04feb5a85f92496b1b1d41f"
  ],
  "verify": "Before each run, recompute every bound sha256; stop if any differs. The executor holds no <this-contract> lease when launching, makes no edit-tool calls until release, and releases with one vk checkpoint after each invocation."
}
```

**What happened at launch.**

- All 15 bound files were re-hashed before launch and matched.
- Both invocations ran once each, in order, under the default 1,200,000 ms lease.
- Start-check offsets were 291 ms and 294 ms.
- Both ended with exit 0, `teardown_clean: true` and no audit required.

### 8.2 Attempt B (7,000 items, stopped at 4,000)

**Budget, as approved.** These are the operator terms the operator approved in the coordinator thread on 2026-12-24 (reply "yed", read as yes). The file's heading was written before the approval:

```markdown
# `<this-contract>` 7k run: what the operator would approve (NOTHING APPROVED YET)

One run of the frozen v5 runner (after qualification and freeze), plan `b86e89e1…`, under these exact limits:

- **Lease:** `VERK_LEASE_TTL_MS=1800000` (30 min) on a fresh `vk start <this-contract>`, used once for this run.
- **Time:** at most 26 min (1,560 s) wall time from the runner's gate to the lease release, including cleanup. Work stops by `min(23.5 min, lease remaining − 5.5 min)`. The run aborts early if projected work exceeds `min(21 min, lease remaining − 5.5 min)`, or any 1,000-insert batch averages over 280 ms. The background-invocation timeout is 1,560,000 ms.
- **Requests:** at most 7,076 synthetic HTTP requests (7,000 stores + 11 readbacks + 29 + 29 queries + 7 controls), plus ≤140 readiness polls, ≤9 Doctor probes and ≤13 read-only lease reads. No retries.
- **Processes:** at most 3 sequential isolated services on one disposable path. Local Ollama `nomic-embed-text:v1.5` only. No owner data, no requests to port 7700, no paid inference, no host CLIs.
- **Storage:** more than 10 GiB free before launch, and the run aborts below 5 GiB. It uses about 1.2–1.3 GiB of scratch space at peak under the system temp directory. That space is deleted only after a verified clean teardown; otherwise it is left for one foreground audit.

Also required, and separate from the operator's approval: the coordinator allocates the exclusive service slot and authorizes the run, and a reviewer accepts plan deltas D1 and D2 (`PLAN-DELTA-v5a.md`) and the offline qualification.
```

**Independent review verdicts**, as relayed by the coordinator. All three came before the qualification run of 2026-12-24T23:22Z and the freeze at 23:29Z; their exact times are not recorded.

> Independent static review (<reviewer> thread, run 94) of runner d76968ea / core 471fc3e6: plan rules implemented faithfully; D1 and D2 both ACCEPTED; not ready to freeze.

> Delta recheck (<reviewer> thread, run 95) of runner e85e63ae: all blockers resolved, diff in scope, cleared to write the offline qualification harness.

> Final static review (<reviewer> thread, run 96): GO for exactly one offline run of qualify-s2c-v5c.mjs.

**Freeze manifest** (`sha256:d13cadeb18d437c89da3ecd2c954cb167e3c6e1d42807d42429cfd9f1ec33f74`, embedded sanitized):

```json
{
  "schema_version": "<this-contract>.s2c-7k-runner-v5c-freeze.v1",
  "contract": "<this-contract>",
  "status": "FROZEN-QUALIFIED. Does not authorize a run: the operator approval (OPERATOR-APPROVAL.md) and slot allocation are still required.",
  "coordinator_decision": "runner, core and harness treated as qualified after one offline run, 104/104 (2026-12-25)",
  "product_revision": "2a09ef2c90e862ea56004ffcc8de5c661a6936af",
  "node": "/opt/homebrew/opt/node@26/bin/node v26.15.1",
  "bound_files": [
    { "role": "runner", "path": ".styrir/runs/<this-contract>/s2c-7k-runner-v5c-draft/run-s2c-live-7k-v5.mjs", "sha256": "12e3f8baf3416dd335ae1174f86184f6f36efbac8ebdf4fc82b9f5e044e80e74" },
    { "role": "core", "path": ".styrir/runs/<this-contract>/s2c-7k-runner-v5c-draft/s2c-v5-core.mjs", "sha256": "471fc3e6ab8f41e21178d4c531ef830b334b4693aabb1a52cfb7ab36555e0e08" },
    { "role": "qualification_harness", "path": ".styrir/runs/<this-contract>/s2c-7k-runner-v5c-draft/qualify-s2c-v5c.mjs", "sha256": "2b223335e9df4cee8c14600d23b5a9fa2aa02bce47172d9863897aaad0aa04e5" },
    { "role": "qualification_list", "path": ".styrir/runs/<this-contract>/s2c-7k-runner-v5c-draft/QUALIFICATION.md", "sha256": "6d122a88b82759c9d73a3a28e3bd4cba872def881704c38b30d0ff44beeaf22f" },
    { "role": "plan_delta_D1_D2", "path": ".styrir/runs/<this-contract>/s2c-7k-runner-v5c-draft/PLAN-DELTA-v5a.md", "sha256": "adf79fdd42734300870bd919c26556d07a1c0587376adcdb371fecfe8994dbe1" },
    { "role": "plan_v5", "path": ".styrir/runs/<this-contract>/s2c-7k-prep-v5/plan.md", "sha256": "b86e89e1d7660bfed559856b986ed82a0aa5054d0857ae0512d6e5b2726701c7" },
    { "role": "sealed_blueprint", "path": ".styrir/runs/<labels-contract>/20261223-phase1-rehearsal-v1/blueprint/expansion-60-blueprint.json", "sha256": "e5408585dece96089daffc90f70b6840772bb888271d5572870afd87145c696f" },
    { "role": "qualification_result", "path": ".styrir/runs/<this-contract>/qualify-v5c-run1/result.json", "sha256": "a67b7bc7d22d6af4eecf115b78e51886e9903301d19d09cff73e2f4d472b4755", "summary": "104/104 passed, exit 0" },
    { "role": "operator_approval_block", "path": ".styrir/runs/<this-contract>/s2c-7k-runner-v5c-draft/OPERATOR-APPROVAL.md", "sha256": "819ea78954f3537a7a1c8a2df2b227021f3350da22042002e8a059196ea717f1" },
    { "role": "sealed_overlap_100_1k", "path": ".styrir/runs/<this-contract>/qualify-v5c-run1/sealed-overlap-100-1k.json", "sha256": "c98574a17d485551ab649d0446c2229386a4b7fd042900369609d9da059d21d2", "summary": "no sealed conversation in the 100/1k runs" },
    { "role": "d1_pre_freeze_measurements", "path": ".styrir/runs/<this-contract>/s2c-7k-runner-v5c-freeze/d1-measurements/d1-results.json", "sha256": "fc2bd6f99842a02b9926edb785e275c07f0a2b3912a0dbfc6ba23d8fe2157e20", "summary": "all three D1 conditions hold" }
  ],
  "run_invocation_D1": "VERK_LEASE_TTL_MS=1800000 vk start <this-contract> && exec /opt/homebrew/opt/node@26/bin/node .styrir/runs/<this-contract>/s2c-7k-runner-v5c-draft/run-s2c-live-7k-v5.mjs --execute-live --out-dir <new ignored dir> --expected-self-sha256 12e3f8baf3416dd335ae1174f86184f6f36efbac8ebdf4fc82b9f5e044e80e74  (one run_in_background invocation, timeout 1,560,000 ms; no edit tools until release)",
  "verify": "Before any run, recompute every bound sha256; stop if any differs."
}
```

### 8.3 Attempt C (headline 7,000 items)

**Budget** (the operator-approved terms, embedded sanitized):

```markdown
# `<this-contract>` second 7k attempt: the operator-approved terms

**Approved by the operator on 2026-12-24 in the coordinator thread.** The approval covers one more 7,000-item attempt, run with the v6 runner once it has passed one offline qualification run and been frozen. The plan is `s2c-7k-prep-v6` (`7520d89d…`).

- **Lease:** `VERK_LEASE_TTL_MS=2700000` (45 min) on a fresh `vk start <this-contract>`, used once for this attempt.
- **Time:** at most 35 min (2,100 s) from the runner's start check to the lease release, including cleanup.
  - Work stops by `min(32.5 min, lease remaining − 5.5 min)`.
  - The run aborts early if projected work exceeds `min(30 min, lease remaining − 5.5 min)`, or any 1,000-insert batch averages over 280 ms.
  - The background-invocation timeout is 2,100,000 ms.
- **Requests:** at most 7,076 synthetic HTTP requests, plus at most 140 readiness polls, 9 Doctor probes and 13 read-only lease reads. No retries.
- **Processes:** at most 3 sequential isolated services on one disposable path. Local Ollama `nomic-embed-text:v1.5` only. No owner data, no requests to port 7700, no paid inference, no host CLIs.
- **Storage:** more than 10 GiB free before launch, and the run aborts below 5 GiB. About 1.2–1.3 GiB of scratch space at peak under the system temp directory. It is deleted only after a verified clean teardown; otherwise it is left for one foreground audit.
- **If it stops again:** 7,000 items is recorded as an open evidence gap, and write cost at scale is reported as a finding. There is no further retry and no cutoff tuning.

**Still required before launch, separate from this approval:**

- one delta review;
- one offline qualification run;
- a freeze manifest;
- the exclusive service slot, which a <correction-contract> live run currently holds.
```

**Independent review verdict**, as relayed by the coordinator. It came before the harness fix and the qualification run of 2026-12-25T00:03Z; its exact time is not recorded.

> Delta review (<reviewer> thread, run 98) of v6: constants consistent, both logic changes correct, rows match. One blocker: in qualify-s2c-v5c.mjs line 436 the statement `normal = { w, r: await w.run() };` sits inside the `//` comment, so Q76 never runs and Q71 fails. With that fixed it is GO for one offline qualification run and, if that passes 100% with files unchanged, GO for the single 7k attempt.

**Freeze manifest** (`sha256:b8b865fff6a5cf5ee3bf168f6fb1874693cd8f591605de70aea671e10380ae90`, embedded sanitized):

```json
{
  "schema_version": "<this-contract>.s2c-7k-runner-v6-freeze.v1",
  "contract": "<this-contract>",
  "status": "FROZEN-QUALIFIED for the single second 7,000-item attempt approved by the operator (2026-12-24): 45-minute lease, 2,100 s total, no retries.",
  "delta_review": "<reviewer> run 98: GO after the one-line harness fix",
  "product_revision": "2a09ef2c90e862ea56004ffcc8de5c661a6936af",
  "node": "/opt/homebrew/opt/node@26/bin/node v26.15.1",
  "plan_note": "The plan is v6 (s2c-7k-prep-v6, sha256 7520d89d…). The core exports it under the historical name PLAN_V5_SHA256.",
  "bound_files": [
    { "role": "plan_v6", "path": ".styrir/runs/<this-contract>/s2c-7k-prep-v6/plan.md", "sha256": "7520d89d3e3484e1c018500ee0881b7f23771ae1a2df04d27591ca01ff5a2f50" },
    { "role": "core", "path": ".styrir/runs/<this-contract>/s2c-7k-runner-v6-draft/s2c-v5-core.mjs", "sha256": "120f6efe7685cc51180079bafb1f7f94250472df8144276bb221782c9e33e82a" },
    { "role": "runner", "path": ".styrir/runs/<this-contract>/s2c-7k-runner-v6-draft/run-s2c-live-7k-v5.mjs", "sha256": "7e819b1efa1321a4bfa9c51da5b40e72a3e60d1a8ce8de35ebf66b83961666de" },
    { "role": "qualification_harness", "path": ".styrir/runs/<this-contract>/s2c-7k-runner-v6-draft/qualify-s2c-v5c.mjs", "sha256": "512f70f40db3703879d877b1da0074dedbd724d9aabd5373c7185d196be5d45b", "note": "one-line fix of 5da72fc9 (Q76 statement moved out of the comment)" },
    { "role": "qualification_list", "path": ".styrir/runs/<this-contract>/s2c-7k-runner-v6-draft/QUALIFICATION.md", "sha256": "4606468cb585fb1b25b7ef3412ecd6713c25e6d57378145d0196c9dd93651490" },
    { "role": "plan_delta_D1_D2", "path": ".styrir/runs/<this-contract>/s2c-7k-runner-v6-draft/PLAN-DELTA-v5a.md", "sha256": "5babcbe18838764b17fedccf56ee5f44d24c73c1f73d6b51bff45524a6e88394" },
    { "role": "operator_approval", "path": ".styrir/runs/<this-contract>/s2c-7k-runner-v6-draft/OPERATOR-APPROVAL.md", "sha256": "1360f4e19168e253429557ced5b19b21f63094753505560e5a9533cfa23b5cb6" },
    { "role": "sealed_blueprint", "path": ".styrir/runs/<labels-contract>/20261223-phase1-rehearsal-v1/blueprint/expansion-60-blueprint.json", "sha256": "e5408585dece96089daffc90f70b6840772bb888271d5572870afd87145c696f" },
    { "role": "qualification_result", "path": ".styrir/runs/<this-contract>/qualify-v6-run1/result.json", "sha256": "6a253d518a5e74bd46a1ab07f49a89e52de4430784eaebea1f728aecddf17dda", "summary": "107/107 passed, exit 0, one run" },
    { "role": "d1_measurements", "path": ".styrir/runs/<this-contract>/s2c-7k-runner-v5c-freeze/d1-measurements/d1-results.json", "sha256": "fc2bd6f99842a02b9926edb785e275c07f0a2b3912a0dbfc6ba23d8fe2157e20" }
  ],
  "run_invocation_D1": "VERK_LEASE_TTL_MS=2700000 vk start <this-contract> && exec /opt/homebrew/opt/node@26/bin/node <repo>/.styrir/runs/<this-contract>/s2c-7k-runner-v6-draft/run-s2c-live-7k-v5.mjs --execute-live --out-dir <repo>/.styrir/runs/<this-contract>/s2c-live-7k-v6-run2 --expected-self-sha256 7e819b1efa1321a4bfa9c51da5b40e72a3e60d1a8ce8de35ebf66b83961666de  (one run_in_background invocation, timeout 2,100,000 ms; no edit tools until release)",
  "verify": "Before the run, recompute every bound sha256; stop if any differs."
}
```

## 9. What can be verified from this revision

- **Internal consistency.** Every count in §3 and §4 is a column sum of §2, and each column of §3.1 sums to 9. When these tables were produced from the run artifacts, the per-turn categories reproduced the audit's own totals at every size, floor and partition.
- **Seam approval** is reachable at commit `52451888` (§8).
- **Freeze contents, budgets and review verdicts** are embedded verbatim in §8. Only identifiers are sanitized.
- **The repository boundary test.** The coordinator ran it in this worktree against `82927f1e` (passed, 1 file, 2 tests). For this revision, the coordinator runs it before review is requested.
- **The coordination note** is quoted in §7, with its contract title and timestamp.
- **Not reachable from this revision:** the run artifacts, the scoring audit source and the harnesses, cited by hash in §11.

## 10. Limits

1. **One headline run per size.** The earlier 100/1,000-item trials agree with the reruns on every outcome (§5), but they are leads, not repeats under the same discipline.
2. **A small development set:** 9 empty-evidence and 3 required turns in 3 conversations, so there is no meaningful interval estimate.
3. **HTTP only.** Delivered recall is unobserved. Host-side client skips were not observed in the runs; they are computed offline from the shipped filters (§3.3.1), which shows what each filter decides, not what a live host sent.
4. **Zero-day-old rows.** Every row is newer than the fixed query time, so recency decay is not exercised.
5. **Provisioning differs.** The headline runs install the lockfile-pinned dependencies by offline copy; the earlier trials used `npm ci`.
6. **Paraphrase is one pair per kind**, and there is no dedicated shared-noun prompt (§4).
7. **Deliberate `/memory/think` was qualified offline only**, not exercised live.
8. **The headline records lack the field the audit uses** to split cosine from lexical gate drops (§2.1 †).
9. **The selected rows are not fully deterministic.** At 1,000 items two injected row sets differ from the earlier trial, while the outcomes do not (§5).
10. **The review verdicts for attempts B and C have no exact time** (§8.2, §8.3). They are ordered before the qualification and freeze artifacts that followed them.

## 11. Acceptance map

| Clause | Status | Reason |
|---|---|---|
| Default floor zero and configured 0.55 differ | Met | §2.1 and §3 on frozen runs at three sizes. They differ on false injection at 100 items, and on quiet and miss causes at every size. |
| Hybrid top-hit gate misses deterministic paths | Met | `D1-06` is injected through deterministic continuity at both floors and every size (§2.1, §3.1). |
| Compare matched nested 100, 1000 and 7000 item synthetic stores, paraphrase and shared nouns | Met, descriptively | Frozen runs on nested hash-pinned stores (§1, §8) with per-turn outcomes (§2). Paraphrase is compared per pair (§4.1), and shared-noun distractors, nested at every size, per size and floor (§4.2). One pair per paraphrase kind. |
| Split client skips, errors, continuity, budget and gate | Met | Server adaptive skips, errors, continuity, budget and gate are split per size and floor (§3.3). Host-side client skips are split per turn and host, computed offline on 2026-12-25 from the filters at `2a09ef2c` (§3.3.1): Codex and Pi skip one empty turn, Claude Code none, and no false-injection or miss total changes. Corrected 2026-12-25 from "Partly met". |
| Report false injections alongside missed required evidence and latency | Met | §3.1, §3.2 and §3.4. Delivered recall is unmeasured. |
| Preserve deliberate think and scoped access | Met (preserved) | No product change. Scoped access was exercised live in every headline run. Think was qualified offline only. |
| Use 8/300 only for independent negatives per size, otherwise cluster by conversation | Met as a rule | 8/300 not applied; clustered by conversation (3 development conversations). |
| No cutoff tuning on held-out cases or production changes | Met | The documented 0.55 was used, no sealed cases, 0 product edits. Only run time budgets changed, with approval (§8). |
| Coordinate with the adaptive weak-match work | **Partly met (one-way)** | A tracker note with the findings and evidence digests (§7). No exchange or response is recorded. |
| Baseline 2a09ef2c; report revision, matched evidence, failures and limits | Met | Revision, per-turn evidence (§2, §5), failures (§6, §8.1 qualification) and limits (§10). |
| Research only; synthetic isolated profiles; preserve grants, revocation and Forget | Met | §1 controls in every headline run. |
| No owner service, paid inference, product changes or rollout | Met | No request to port 7700 (listener pid unchanged across all runs); LLM base URL a dead port; 0 product edits. |
| Zero added registered cases, processes or timers in test suites | Met | Standalone harnesses only; no test file changed. |
| Before new tests confirm seams with operator and resolve budgets and independent review | Met for the headline evidence | Seams were approved (§8). Every headline run (R1 at 100 and 1,000; attempt C) had a recorded budget and an independent review before running (§8.1, §8.3). The earlier unreviewed trials and attempt A are not used as headline evidence. |
| Freeze separate run limits before trials | Met for the headline evidence | Freeze manifests `1f1d554d…` (R1) and `b8b865ff…` (C) precede their runs and are embedded (§8). The earlier unfrozen trials are leads only. |

## 12. Evidence digests (primary checkout, gitignored)

| Artifact | sha256 |
|---|---|
| R1 100-item summary | `c7bf376be5524714b436446e1138edb5b2c930729aaa2777866ccc516084d237` |
| R1 100-item arm observations | `c2dcdd8343c780e29a8f49376aac68e3ad9b30697a49098cd08e9e318edfede6` |
| R1 100-item cleanup | `eac075a788aa9ec365ac67c7b8cd3a4c94e691779f65b8869e646c93fa87f02d` |
| R1 1,000-item summary | `d5ecca95dc45de3598ad866fba5b6fd9bb1d733224f55d68e37e12173553da14` |
| R1 1,000-item arm observations | `34924c05e89e8f3c88153d8bd2073aeb040fc6dd3ecee1ceab2c7fc7c3da3853` |
| R1 1,000-item cleanup | `8cc54d438fc5cf7fd8d71e9ad08f0d16074754adb06f07915935c021364038dd` |
| R1 freeze manifest | `1f1d554db24f2e1fa2346fd16c8c5dc8080cb95fe1601a6fd92ebb6a7b96a950` |
| Attempt C summary | `66a1cbec3dce0c2aacfa5bc672bffa51432715fc4bd4afeff85c2a530db67be7` |
| Attempt C arm observations | `e4b8ce1d4b383b1e6b69c07e7bdddb606b3360964556e59211f195a21baefd58` |
| Attempt C cleanup | `11287bbca64b59068a6f9645cbb6d01b1a65ab7bbb5a2ad728fefd9d088ba889` |
| Attempt C freeze manifest | `b8b865fff6a5cf5ee3bf168f6fb1874693cd8f591605de70aea671e10380ae90` |
| Attempt B summary / freeze | `0a5540057a53abd5910a8b2567879b066cb1a7695db82fe498672c418260722a` / `d13cadeb18d437c89da3ecd2c954cb167e3c6e1d42807d42429cfd9f1ec33f74` |
| Attempt A summary | `468be7415cf76f9146774301da25dcf04a9a9bc68bd46f80ad4687aa6a2bb318` |
| Earlier 100-item trial summary (lead) | `9be29c299435b492d4e5d318b7ce4f107dee9553edcfe6923d02d4f1a8037b6b` |
| Earlier 1,000-item trial summary (lead) | `dfb7d8b90c9fd508cb28ed3a590f775826649caa0222d7767360f70a56d7470d` |
| Sealed-overlap check for the earlier trials | `c98574a17d485551ab649d0446c2229386a4b7fd042900369609d9da059d21d2` |
