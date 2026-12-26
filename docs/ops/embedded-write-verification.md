# Embedded write lookup verification

The shipping code at merge b730809e (PR #17, including #18, #19 and #24)
was compared with its original base ce63f199. This evidence supplements the
[earlier prototype](compact-write-benchmark.md). No deployed store was used.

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
