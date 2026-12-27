# Embedded write lookup verification

The shipping code at merge b730809e (PR #17, including #18, #19 and #24)
was compared with its original base ce63f199. This evidence supplements the
[earlier prototype](compact-write-benchmark.md). No deployed store was used.

## PR #25 follow-up on fully eligible partitions

Merge `fc5d618c` has the same tree as the tested PR head `a8a6104c`.
This section supersedes the earlier large-partition latency warning for
the tested workload. All data was synthetic, using Node 26.15.1 and
disposable embedded stores. No production rollout was tested.

### Lookup after a write

Using the generator in `scripts/measure-service-writes.mjs`, seed 50,000
eligible 768-dimensional vectors. Reopen twice in separate processes.
In each process run one cold lookup and ten further top-five lookups
with a 7,200-hour window, distinct queries and the current clock. Before
each repeat, update the timestamp on `semiote:s1` with the tracked
`{ semiote: "s1" }` effect. Time only `findSimilarMemories`. Each call
attempted one load, streamed all rows once and issued one SQL ranking.
The previous reducer used 782 rankings. Ties can still require more than one.

Cold calls took 655.39 and 660.63 ms. Subsequent wall times in ms were

| Run | Ten observations in order |
| --- | --- |
| 1 | 493.762, 484.458, 475.180, 457.351, 449.839, 461.431, 469.187, 461.015, 461.527, 468.734 |
| 2 | 511.777, 505.052, 510.681, 499.523, 492.338, 490.228, 503.767, 493.107, 494.171, 507.756 |

Median 491.28 ms met the 510 ms target. The nearest-rank p95 was
510.68 ms and 18 of 20 calls finished below 510 ms. The two processes
returned the same ordered ID and score digest. Earlier paired runs on
a busy host before the final hint accounting change measured 548 ms
versus 7,816 ms on `bc289d1f`. Median RSS rose from 621 to 678 MiB.
The 64 MiB retained index allowance does not bound process RSS.

### Mixed readers and writers

At 7,000 rows, overlap similarity, recall and novelty with staggered
tracked writers. Run 32 trials per version, then reverse the order for
another 32. Both versions returned matching output digests and had
zero fallback scans. Writer median, p95 and maximum in ms were
23.75, 36.87 and 41.75 on `bc289d1f`, and 24.35, 37.57 and 57.01
on the PR head. The higher maximum did not recur in the reverse run.
A small latency cost remains possible.

### Native and HTTP verification

At `fc5d618c`, `node --import tsx scripts/check-compact-index.mjs`
passed migration, interruption, resume, rollback, subsequent writes,
scope, updates, erasure, races, restore, crash recovery and shutdown
during warmup. Its SQL control checks include near ties, integer overflow
and deletion during streaming. The default isolated HTTP replay on the
PR head recorded 12 hits including all 11 warm requests.

For the overflow HTTP run on `fc5d618c`, use the same compact replay
in `scripts/verify-runir.mjs` with a disposable preload that sets the
index budget to 9,216 bytes before lookup. Replace the warm-hit expectation
with a required miss and a completed fallback stream. Count rows in
`SurrealClient.vectorRows` for the two-column ID and embedding projection
with a cutoff. All 12 recall and capture pairs completed, each capture
created one memory and issued one initial lookup. The first two hit.
The remaining ten missed and streamed 2 through 11 rows respectively.
This forces the HTTP fallback without changing service code or claiming
that the HTTP fixture measures 50,000-row latency.

## Reproduction

Use macOS arm64, Node 26.15.1 and the root and src installs in the prototype
instructions. Run the same [driver](../../scripts/measure-service-writes.mjs)
from scripts in each checkout. Copy the file to the baseline before running.
It gives each process a fresh home and closes and removes the store afterwards.

```sh
node scripts/measure-service-writes.mjs
node scripts/measure-service-writes.mjs --over-budget
node --import tsx scripts/check-compact-index.mjs
node scripts/verify-runir.mjs compact
```

The last two commands apply to the merged checkout only. The HTTP probe
requires the local embedding model per the [guide](../agent-guidance/verify-runir/SKILL.md).
Run the repository checks in a clean root install without src/node_modules.

## Service measurements

Each process calls openServiceStorage, ensurePhase2Schema and the real
findSimilarMemories with limit five. Baseline uses its original arrays, merged
uses binary Float64 and the default 64 MiB index. Each window starts with
the in-memory index cleared. The first call is cold for that index, not for
the operating system. Ten subsequent queries use different vectors. No seed
time, model call, HTTP handling or write arbitration is in these timings.
The 72-hour window contains 500 recent rows and 65 older rows with recent
updates. All 7,000 qualify at 7,200 hours.

| Window | Revision | First CPU ms | First wall ms | Median subsequent CPU ms | Median subsequent wall ms |
| --- | --- | ---: | ---: | ---: | ---: |
| 72 h | ce63f199 | 67.13 | 65.97 | 51.70 | 47.32 |
| 72 h | b730809e | 27.06 | 19.20 | 3.60 | 2.49 |
| 7,200 h | ce63f199 | 130.94 | 128.46 | 84.40 | 81.67 |
| 7,200 h | b730809e | 169.47 | 68.96 | 8.06 | 7.41 |

The full cold load used more CPU. Repeated reads benefited when the partition
fit. Over budget, a separate 11,000-row fully eligible run fell back to
bounded SQL reductions of 64 rows. First and second calls used 2310.25 and
1622.08 ms CPU (1647.15 and 1422.06 ms wall) versus 393.06 and 259.78 ms
CPU (229.81 and 153.78 ms wall) on the base. These two samples expose a
large regression. Do not extrapolate the warm win to oversized scopes.
Measure eligible partition sizes before rollout. No production migration
or activation is authorized by this report.

The SHA-256 digests of the ordered JSON pairs of ID and numeric similarity
were identical on both revisions for every window. These are fixture checks,
not a general proof of numerical equivalence.

```text
72 h, 11 lookups     b7f80bc9cdf098172aac8770ab5772dad5ad230c04b22f23d02c2fc2da64da69
7200 h, 11 lookups   398715714f292129429af1e5ed8fe0b48fe588b0f5d4a149e6adc875645df657
11000 rows, 2 reads  936a73a1ee101778a5492f40cc9062e29ad54b5e482cab629754db3589f4d745
```

## Isolated controls at b730809e

The compact HTTP driver required one create and one observed lookup per
turn. It exited successfully and stopped its disposable service. The native
driver exercised exact SQL comparisons, cutoff expiry, ties, user and
project boundaries, correction, supersession, deletion, recovery and races.
Its 128-reader test checks a shared cold load and no warm scan.
The final HTTP summary and native output follow.

```text
{"turns":12,"hits":12,"warmHits":11,"warmLookups":11,"outcomes":["compact-replay hit","compact-replay hit","compact-replay hit","compact-replay hit","compact-replay hit","compact-replay hit","compact-replay hit","compact-replay hit","compact-replay hit","compact-replay hit","compact-replay hit","compact-replay hit"]}
migration, interruption, resume, rollback and subsequent writes passed
scope, updates, erasure, races, rollback and restore passed
crash recovery and shutdown during warmup passed
```

## Service comparison with the first PR #17 revision

Run `node scripts/measure-service-writes.mjs --matrix` from this checkout
and from a disposable checkout of 6197583d with the same driver copied
into scripts. Use the root and src installs above. The service source here
is identical to b730809e. The benchmark extends a single store from 1,000
to 7,000 to 50,000 rows. The last 72 hours select 8% of each size. The
7,200-hour window selects all rows. Each window uses three different
queries, first on write lookup, then on the vector recall leg. The index
is cleared before each leg. No writes occur while a leg is measured.

This isolates the vector leg with the same user, scope and cutoff as the
write lookup. The baseline uses the private queryVectorLeg SQL from
6197583d with its original approximate operator. The merged version calls
queryVectorLeg directly. Recall match counts are membership among 15
possible exact write winners. On the merged path the driver also requires
identical ordering. Matching write digests require the same IDs and scores
in order across revisions.

Times are process CPU / elapsed ms, first call and mean of the other two.
These small samples are diagnostic, not estimates of tail latency.

| Rows | Hours | Leg | Base first | Base next | Matches | Merged first | Merged next | Matches |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1000 | 72 | write | 6.29 / 4.69 | 5.05 / 3.21 | — | 11.86 / 9.76 | 4.14 / 3.03 | — |
| 1000 | 72 | recall | 2.60 / 1.93 | 1.61 / 1.43 | 15 | 6.66 / 4.43 | 0.89 / 0.76 | 15 |
| 1000 | 7200 | write | 14.14 / 13.49 | 12.18 / 11.52 | — | 38.31 / 16.83 | 7.96 / 3.00 | — |
| 1000 | 7200 | recall | 2.95 / 2.88 | 2.37 / 2.27 | 15 | 28.66 / 10.66 | 2.58 / 1.54 | 15 |
| 7000 | 72 | write | 22.98 / 11.29 | 11.95 / 9.04 | — | 28.80 / 22.29 | 2.90 / 2.27 | — |
| 7000 | 72 | recall | 4.93 / 4.81 | 4.24 / 4.14 | 15 | 10.90 / 8.94 | 6.30 / 1.64 | 15 |
| 7000 | 7200 | write | 83.71 / 79.52 | 74.85 / 70.78 | — | 136.66 / 61.49 | 9.18 / 8.07 | — |
| 7000 | 7200 | recall | 32.76 / 27.53 | 274.66 / 36.29 | 15 | 94.55 / 46.98 | 7.42 / 6.95 | 15 |
| 50000 | 72 | write | 843.75 / 173.11 | 63.34 / 55.24 | — | 77.30 / 41.76 | 6.60 / 5.13 | — |
| 50000 | 72 | recall | 71.56 / 70.56 | 71.25 / 64.79 | 15 | 64.12 / 31.98 | 4.19 / 4.05 | 15 |
| 50000 | 7200 | write | 1703.43 / 685.72 | 540.40 / 510.12 | — | 9487.06 / 6837.93 | 9505.25 / 6850.47 | — |
| 50000 | 7200 | recall | 49.09 / 48.47 | 48.10 / 47.49 | 4 | 9683.49 / 6855.75 | 9608.79 / 6820.73 | 15 |

```text
1000 72 2c6ee84f6f3bed4991e9095897de479aab13422fbfc6fab2d8e9ad94a22700d2
1000 7200 ea8fddde010ed65589680869c87589dcc708841b4f6442fe49872e711fb2ff93
7000 72 f322ddd873bf68ba40d9d6b8f140c278130e5bf0b8f78e30af44ec2bcafcb450
7000 7200 351f2927bf7c7458487248c561c51dd059114e09144e65f9db30ad76bc5a5632
50000 72 9100362dda2535a2674f5861bcb62e19f4dc9ed549b7f1b14c682d3ac588957b
50000 7200 e56fa698d805e11329d4f7c7051a6634868b931021e64d0eec15d2b756a1947a
```

Repeated write lookups used less CPU in five of six cases. At 50,000 rows
the sparse window fits, but the full window exceeds the index budget.
The full case took about 6.85 seconds per write lookup versus 0.51 seconds
at 6197583d. The old approximate recall returned only 4 of 15 exact winners
in that case. The new path returned all 15, with substantial latency.
This rules out a general claim of faster reads at every size. Treat large
fully eligible partitions as a rollout blocker until separately qualified.

The original prototype was delivered by PR #18. Subsequent implementation
in PRs #19 and #24 added ownership, shared recall, novelty and the offline
binary conversion procedure. Those changes were included in #17 by merging
the branches down the stack. No installed data was converted by these tests.

## Verification with changes and concurrent readers

The original benchmark was proposed in #18. The owner subsequently
requested service integration in #19 and #24, requested the concurrency
change in #24 conditional on a benchmark win, and explicitly authorized
merging #24 into #19, #19 into #18, #18 into #17 and finally #17 into main.
The source changes are intentional. The no-production boundary for these
measurements applies to live data, installed services and rollout. Neither
the offline schema migration nor deployment ran as part of this work.

On the service source from b730809e, run
`node scripts/measure-service-writes.mjs --mutations` with the same
prerequisites. After warming each window on 7,000 synthetic records, each
of ten operations changes one vector and timestamp, runs write lookup and
runs vector recall. Both paths had to return the same ordered IDs, with
the rewritten record first. All 20 passed. Process CPU and wall times
include the update and both lookups. Memory includes the embedded engine.
This run overlapped a separate replay process.

| Window | Median CPU ms | Median wall ms | Max sampled RSS MiB | Process peak MiB so far |
| --- | ---: | ---: | ---: | ---: |
| 72 h | 9.52 | 25.58 | 196.26 | 249.86 |
| 7,200 h | 16.68 | 15.34 | 319.47 | 372.58 |

### Recorded concurrency comparison for #24

The pre-merge decision compared 3245b8d8 to 85a63f61 in disposable
embedded stores. Each version had 48 mixed groups across six paired
processes. We held one update, started warm novelty, recall and write
similarity on 7,000 vectors, submitted two more updates, released the
first, and staggered two further updates at 0, 20, 35, 50 or 70 ms.
Completion includes queue time. Reader results matched sequential controls.

| Metric | Before | With overlap |
| --- | ---: | ---: |
| Group CPU median ms | 89.70 | 41.43 |
| First queued pair median ms | 53.30 | 37.26 |
| First queued pair p95 ms | 95.49 | 70.95 |
| All queued writers median ms | 42.18 | 29.38 |
| All queued writers p95 ms | 79.15 | 66.04 |
| Fallback starts | 52 | 0 |

In a second 16-trial comparison without holding the initial update,
first-pair p95 was 49.73 vs 43.55 ms, maximum 49.73 vs 62.57 ms. Active
writer median was 11.26 vs 12.41 ms. Individual outliers got worse.
The percentiles describe these samples only. In a separate 256-row sweep
of 1 through 128 mixed readers doubling each step, two bursts per setting,
fallback starts fell from 937 to zero. At 128 readers queued writer p95
was 3979.22 vs 45.40 ms. The subsequent #17 fixes were compared with
85a63f61 across 96 staggered trials per version. Aggregate CPU rose 0.9%,
median CPU rose 8.5%, and queued writer p95 was 36.84 vs 35.64 ms.

A separate 85a63f61 process exercised three 7,000-vector workloads
(novelty, recall and write similarity) with distinct queries, comparing
cold, warm and refreshed answers to isolated controls. All 2,295 answers
matched. In each refresh burst a row changed before readers started.
One refresh per workload served the crowd and no fallback started.

| Readers per workload | Results across three refresh bursts | Max sampled array buffers MiB | Process high-water RSS MiB |
| ---: | ---: | ---: | ---: |
| 1 | 3 | 43.9 | 504.1 |
| 2 | 6 | 44.7 | 504.1 |
| 4 | 12 | 46.2 | 504.1 |
| 8 | 24 | 46.2 | 504.1 |
| 16 | 48 | 45.2 | 504.1 |
| 32 | 96 | 51.2 | 504.1 |
| 64 | 192 | 59.2 | 504.1 |
| 128 | 384 | 75.2 | 504.1 |

The peak is cumulative across one process. It cannot isolate allocation by
individual burst. The 64 MiB reservation covers retained index entries.
Temporary query and hydration buffers grow with concurrency. The service
does not promise a fixed bound on total RSS or arbitrary reader counts.

### Sequence of checks

The retained local Vitest log for the initial #24 implementation records
a start at 14:45:34 UTC on December 26, 2026 and duration 171.76 seconds,
319 files passed, 10 skipped, 3,488 tests passed and 109 skipped. The
initial all-mode replay report was captured at 14:49:33 UTC, with 16 of
16 passing. The original implementation commit cbe5f3d7 was authored at
14:50:26 UTC. GitHub recorded #24 opening at 14:50:46 UTC. The native
control recorded scope, update, erasure, race, rollback, restore and crash
recovery passes. The isolated HTTP log recorded 11/11 warm hits. These
are historical observations. They cannot retroactively confer hosted
check status. The final #17 head dcb22d88 had six passing checks before
merge, including a retry after an integration teardown conflict.

### Release replay on the integrated service

Run `node --import tsx scripts/turn-by-turn-replay-harness.ts --source-recall=all`.
The rerun at 9fdf2f9c used the same service tree as b730809e, including
the remote diagnostic correction. All four scenarios in each mode passed.
The comparison with the saved binary service reference normalizes generated
source handles one to one and compares context, excerpt content and order.
The replay used isolated fixtures and did not enable source recall for users.

```text
{'total': 16, 'passed': 16, 'failed': 0, 'failedScenarioIds': []} {'positiveControls': 3, 'positiveControlFailures': 0, 'verifiedSourceIneligibleExcerpts': 0, 'verifiedSourceIneligibleCases': 12, 'verifiedSourceIneligibleReasons': ['other user', 'fact/turn path mismatch', 'session-scoped turn in another session', 'evidence-only link'], 'correctionLeaks': 0, 'correctionCases': 3, 'forbiddenFragmentHits': 0}
pairs and changes 124 0 detail recovery 6 6
normalized differences []
off 4
cross-version normalized differences 0 []
shadow 4
cross-version normalized differences 0 []
on 4
cross-version normalized differences 0 []
on-repeat 4
cross-version normalized differences 0 []
one-to-one source handles 5
```
