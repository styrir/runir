# False injections and missed needs as the store grows (Phase 1 research record)

This is a sanitized, self-contained Phase 1 research record. It describes how
automatic recall's silence behaves when the same synthetic workload is served
from nested stores of 100, 1,000 and 7,000 items. Under the default relevance
floor (0) and the documented floor (0.55), it reports:

- false injections on turns that need no memory;
- missed required evidence;
- the path each turn took (client skip, error, continuity, budget, gate);
- recall latency.

It also records the write cost of building the 7,000-item store.

- **Product revision (pinned, unchanged):** `2a09ef2c90e862ea56004ffcc8de5c661a6936af`. 0 product edits, 0 registered test cases, child processes or timers added.
- **Runtime:** Node `v26.15.1` (`arm64`), embedded SurrealKV in an isolated disposable clone on an ephemeral loopback port (never port `7700`), local embedder `ollama:nomic-embed-text:v1.5`, `RUNIR_TEST_MODE=1`, `RUNIR_SOURCE_STORE=on`, `RUNIR_SOURCE_RECALL=on`, `RUNIR_LLM_BASE_URL=http://127.0.0.1:9` (no model calls, no paid inference).
- **Evidence root (gitignored):** `.styrir/runs/<this-contract>/`. Tracker identifiers are omitted from this file and its name, as required by `src/__tests__/repository-artifact-boundary.test.ts`. Run artifacts and review documents exist only in the primary checkout.

## 1. Method

**Stores.** Three nested synthetic stores, each built in a fresh isolated service and hash-pinned:

- `S_100` (`sha256:138e245c…`)
- `S_1000` (`sha256:696174b3…`)
- `S_7000` (`sha256:e2a04e18…`)

The 7,000-item store adds unrelated distractors, 2,100 same-project shared-noun distractors and other-project rows. All three contain the same 8 core facts. `CORE-04` merges into `CORE-01` on store, so every size ends with 7 distinct core facts.

**Queries.** The same 25 HTTP-eligible prompts and 4 scoped-parity probes per arm, at floor 0 and at floor 0.55. Between arms the store is restored to the same canonical path (binding and tree hash verified).

**Scoring.** The strict quiet audit, clustered by conversation, with no 300-prompt expansion.

| Partition | Turns | Conversations | Empty-evidence turns | Required turns | Excluded (already visible) |
|---|---:|---:|---:|---:|---:|
| `dev_scored` | 13 | 3 | 9 | 3 | 1 |
| `rehearsal_anchor` (invariant control) | 9 | 2 | 1 | 6 | — |

Three of the development prompts are rewordings of control prompts (paraphrase cases).

**Controls at every size:**

- dual-grant scoped positive controls;
- forbidden-project mutation invariance;
- expired-grant denial (`401`);
- Forget followed by readback absence (`404`) and absence from scoped recall;
- effective-floor verification;
- zero `_debug`, cross-project or forbidden-token leaks.

**Comparability.** All three sizes are scored with the same auditor from each run's arm observations. The recomputed 100 and 1k values match the originally recorded ones exactly.

## 2. Results

### 2.1 Development turns (`dev_scored`)

| Size (alpha active) | Floor | Strict quiet | False injection [cause] | Missed required [cause] | Recall p50 / p95 (ms) |
|---|---|---|---|---|---|
| 100 (80) | 0 | 1/9 | 7/9 [hybrid passed floor 6, deterministic continuity bypass 1] | 1/3 [server adaptive 1] | 98.4 / 125.7 |
| 1,000 (845) | 0 | 1/9 | 7/9 [hybrid 6, deterministic 1] | 1/3 [adaptive 1] | 80.1 / 88.1 |
| 7,000 (5,945) | 0 | 1/9 | 7/9 [hybrid 6, deterministic 1] | **2/3** [**candidate pool miss 1**, adaptive 1] | 119.6 / 267.4 |
| 100 | 0.55 | 2/9 | 5/9 [mid-band lexical 4, deterministic 1] | 2/3 [gate cosine 1, adaptive 1] | 81.7 / 104.7 |
| 1,000 | 0.55 | 1/9 | 7/9 [mid-band lexical 6, deterministic 1] | 2/3 [gate cosine 1, adaptive 1] | 88.3 / 108.6 |
| 7,000 | 0.55 | 1/9 | 7/9 [mid-band lexical 6, deterministic 1] | 2/3 [gate lexical 1, adaptive 1] | 113.7 / 195.4 |

**Path split.** The development turns split the same way at every size:

| Path | floor 0 | floor 0.55 |
|---|---:|---:|
| Client (adaptive) skips | 2 | 2 |
| Errors | 0 | 0 |
| Continuity returns | 2 | 2 |
| Budget-fit drop | 1 | 1 |
| Gate drops | 0 | 1 |

**Invariant control (`rehearsal_anchor`, 3 rehearsal rows at every size).**

- **Unchanged at every size:**
  - quiet 0/1 → 1/1 when the floor rises;
  - false injection 1/1 → 0/1;
  - 0/6 missed at both floors.
- **Latency:** p50 was about 95 ms at 100 and 1k, and about 250 ms at 7k.

**Overall recall p95 at 7,000:** 344 ms.

### 2.2 What changed as the store grew (descriptive, this synthetic workload only)

1. **The documented 0.55 floor's false-injection benefit does not persist.** It reduced false injections from 7/9 to 5/9 at 100 items. At 1,000 and 7,000 items both floors inject on 7 of 9 empty-evidence turns.
2. **Missed required evidence grows at the default floor.** At 7,000 items one required case that floor 0 found at 100 and 1,000 items drops out of the candidate pool. Its five injected items are all background rows. Floor 0 therefore misses 2/3, the same as 0.55. At 0.55 the same case is still gated: its top score fell from 0.531 to 0.506.
3. **The deterministic continuity path bypasses the relevance gate** at both floors and every size. It accounts for one false injection throughout.
4. **Recall latency rises with store size.** The development p95 roughly doubles between 1,000 and 7,000 items.

### 2.3 Write cost at scale (HTTP seconds per 1,000 inserts)

| Batch | Attempt A (stopped at 4,000) | Attempt B (stopped at 4,000) | **Attempt C (completed)** |
|---|---:|---:|---:|
| 1–1,000 | 87.58 | 90.86 | 93.75 |
| 1,001–2,000 | 101.16 | 106.99 | 108.69 |
| 2,001–3,000 | 116.79 | 126.22 | 132.00 |
| 3,001–4,000 | 134.56 | 154.06 | 155.95 |
| 4,001–5,000 | — | — | 186.03 |
| 5,001–6,000 | — | — | 188.91 |
| 6,001–7,000 | — | — | 215.21 |

- **Cost per insert in attempt C** rose from about 94 ms to about 215 ms as the store grew from 0 to 7,000 rows. The seed total was 1,080.5 s; per-insert p50 was 153.7 ms and p95 225.8 ms.
- **Run-to-run spread:** the same first 4,000 inserts cost 440 s, 478 s and 491 s on three occasions.
- **No extrapolation** is claimed beyond 7,000 items.

### 2.4 The three 7,000-item attempts

- **Attempt A:** an early single-lease runner, stopped cleanly at 4,000 inserts by its rate-projection guard.
- **Attempt B:** independently reviewed, qualified and frozen. It ran with an operator-approved 30-minute lease and 1,560 s budget, and stopped cleanly at 4,000 inserts with `projection_exceeds_ceiling`: projected work 1,316 s against a 1,260 s ceiling.
- **Attempt C:** reviewed, requalified (107/107 stub-only checks) and frozen again, with only the time budget changed: an operator-approved 45-minute lease and 2,100 s total. It completed with:
  - exit 0 after 1,126 s;
  - all 7,076 synthetic requests, 3 sequential services, 0 retries;
  - graceful verified teardown, with the owner's port-7700 listener unchanged and no request sent to it.

No recall cutoff was changed between attempts.

## 3. Limits

1. **One run per size.** All recall figures are single observations.
2. **A small synthetic development set:** 9 empty-evidence and 3 required turns in 3 conversations. Clustering by conversation leaves no meaningful interval estimate, and the `8/300` independent-negatives check was not applied (there are not 300 independent negatives).
3. **HTTP only.** Delivered recall (what a host actually inserted into a model) is unmeasured.
4. **Zero-day-old rows.** Every stored row is newer than the fixed query time, so recency decay and aged data are not exercised.
5. **Sealed-overlap check.** For the 100 and 1,000-item runs the sealed-holdout check was confirmed after the fact against the real sealed blueprint (none of the six conversations used is sealed). The 7,000-item run checked it in-run.
6. **Provisioning differs.** The 7,000-item runs installed the identical lockfile-pinned dependencies by offline copy rather than `npm ci`.
7. **Paraphrase and shared-noun effects are not scored as separate categories.**
8. **Deliberate `/memory/think` was qualified offline only**, not exercised in these live runs.

## 4. Bearing on the adaptive weak-match work

The adaptive weak-match work is deferred beyond v1 and is off by default. Its aim is to detect weak context matches per retrieval method and, opt-in, try one bounded alternate retrieval. Four findings here bear on it (synthetic workload, one run per size):

1. **A fixed floor does not separate weak from relevant as the store grows.** The documented 0.55 floor reduced false injections at 100 items (7/9 → 5/9). At 1,000 and 7,000 items it gives no reduction: 7/9 at both floors. A calibrated per-method weak-match rule would have to beat this baseline, which flattens at scale.
2. **Two paths let false injections through regardless of the floor.**
   - The deterministic continuity path bypasses the gate at every size (1 of 7).
   - The mid-band lexical rule admits the rest at 0.55 (6 of 7 at 1,000 and 7,000).
   
   A weak-match rule evaluated only on the hybrid top hit would not see either path.
3. **At 7,000 items, a weak-relevance miss appears that a floor cannot fix.** One required case that floor 0 found at 100 and 1,000 items drops out of the candidate pool; all five injected items are background rows. That is a case where one bounded alternate retrieval, within the same project and limits, could matter. A threshold cannot.
4. **Two server adaptive skips occur at every size and both floors.** One is a required case (missed) and one an empty-evidence turn (correctly quiet). They are existing adaptive behaviour that a weak-match rule would need to account for, so that it does not double-count abstention.

These findings were handed to that work as a one-way note in the tracker, with the evidence digests from §6. No exchange with or response from that work is recorded.

## 5. Acceptance map

| Clause | Status | Reason |
|---|---|---|
| Default floor zero and configured 0.55 differ | Met | Characterised at three sizes (§2.1, §2.2). |
| Hybrid top-hit gate misses deterministic paths | Met | The continuity bypass injects at both floors at every size. |
| Compare matched nested 100, 1000 and 7000 item synthetic stores | Met | Nested hash-pinned stores, same prompts, same auditor; one run per size. |
| Paraphrase and shared nouns | Partly met | Both are present (3 reworded cases; 2,100 shared-noun distractors at 7,000) but are not scored as separate categories. |
| Split client skips, errors, continuity, budget and gate | Met | §2.1. |
| Report false injections alongside missed required evidence and latency | Met | §2.1. Delivered recall is unmeasured. |
| Preserve deliberate think and scoped access | Partly met | Scoped access was verified live at every size. Deliberate think was qualified offline only. |
| Use 8/300 only for independent negatives, otherwise cluster by conversation | Met as a rule; statistically uninformative | 8/300 was not applied; counts are clustered by conversation (3 development conversations). |
| No cutoff tuning on held-out cases or production changes | Met | The documented 0.55 was used, no sealed cases were used, 0 product edits; only the run time budget changed (operator-approved). |
| Coordinate with the adaptive weak-match work | Partly met (one-way only) | The relevant findings (§4) were handed over as a one-way tracker note with evidence digests. No exchange with or response from that work is recorded, so there was no two-way coordination. |
| Research only; synthetic isolated profiles; preserve grants, revocation and Forget; no owner service, paid inference, product changes or rollout | Met | §1 controls; port 7700 untouched. |
| Zero added registered cases, processes or timers; seams confirmed; budgets resolved; independent review; run limits frozen before trials | Met | Standalone harnesses; operator-approved seams and budgets; a static review and a freeze manifest before each live attempt. |

## 6. Evidence digests (primary checkout, gitignored)

| Artifact | sha256 |
|---|---|
| Consolidated evidence (`scale-evidence.md`) | `2edb6c5b84dd52928b81b5786d4cc44fddf4db393179978adbd78d28e2fa3e8a` |
| 100-item run summary | `9be29c299435b492d4e5d318b7ce4f107dee9553edcfe6923d02d4f1a8037b6b` |
| 1,000-item run summary | `dfb7d8b90c9fd508cb28ed3a590f775826649caa0222d7767360f70a56d7470d` |
| Attempt A summary | `468be7415cf76f9146774301da25dcf04a9a9bc68bd46f80ad4687aa6a2bb318` |
| Attempt B summary | `0a5540057a53abd5910a8b2567879b066cb1a7695db82fe498672c418260722a` |
| Attempt C summary | `66a1cbec3dce0c2aacfa5bc672bffa51432715fc4bd4afeff85c2a530db67be7` |
| Attempt C cleanup | `11287bbca64b59068a6f9645cbb6d01b1a65ab7bbb5a2ad728fefd9d088ba889` |
| Same-auditor 100/1,000/7,000 comparison | `a196bb7b71fc95739351a89bd184172a61150f680bb228f3c56ca4fb36762f9e` |
| Sealed-overlap check (100/1,000) | `c98574a17d485551ab649d0446c2229386a4b7fd042900369609d9da059d21d2` |
| Attempt C freeze manifest | `b8b865fff6a5cf5ee3bf168f6fb1874693cd8f591605de70aea671e10380ae90` |
| Attempt C qualification result (107/107) | `6a253d518a5e74bd46a1ab07f49a89e52de4430784eaebea1f728aecddf17dda` |
