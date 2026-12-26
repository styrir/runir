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
