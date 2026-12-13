# Test pruning pilot, 13 December 2026

The pilot retired 44 of 179 registrations in three files (24.6%). The
Vitest union fell from 3,773 to 3,729. No test moved to another runner.
No product code changed. This sample does not estimate the fraction of
redundant cases elsewhere.

| File | Before | After | Removed |
| --- | ---: | ---: | ---: |
| [Hexis bypass taxonomy](../../src/__tests__/hexis-bypass-taxonomy.test.ts) | 38 | 8 | 30 |
| [Surreal store](../../src/__tests__/surreal-store-extended.test.ts) | 61 | 50 | 11 |
| [Memory query](../../src/__tests__/memory-query.test.ts) | 80 | 77 | 3 |

## Where each check survives

| Retired registrations | Surviving case or assertion |
| --- | --- |
| Hexis mode 0 (4) | The matching-hit boost case now checks the gate, stage and audit fields. The separate 0.001 gap still exercises hits outside the reorder window. |
| Mode 1 (6) | “hexisMode is 1 on every hit” also checks zero lane weight, gate, unchanged scores, absent stage and audit fields. |
| Mode 2 (4) | “postHexisScore equals preHexisScore” checks the closed gate, mode, absent stage and audit fields. |
| Modes 3 and 4 (4 each) | The forced gate and identity calibration boost cases each verify the matching hit, gate, stage and audit fields. |
| Mode 5 (6) | “hexisMode is 5 on all hits” checks the null-input gap, gate, scores, absent stage and audit fields. An empty normalized signal remains a separate input. |
| Cross-mode schema runs (2) | Every mode calls `assertAudit` on its own result, checking all six numeric fields including mode and restricting string fields for these inputs. |
| Active filter substring (1) | [The expected SurrealQL expression](../../src/__tests__/supersede-crowding.test.ts) distinguishes active from inactive. |
| List length and unscoped similarity query (2) | “applies scope filter” checks the row, user and scope. “returns mapped results” checks absence of the scope clause. [Native reads](../../test/processing-lineage-read-native.test.ts) still verify the unscoped list by ID. |
| Fingerprint reads, cache hit and write (4) | Null caching covers the empty tenant. Client isolation verifies first and cached values. Invalidation verifies the upsert and the fresh value. |
| Rejection schema, creation, length cap and error handling (4) | [The dedicated rejection suite](../../src/__tests__/rejection-log.test.ts) checks named fields, stored values, the 200-character limit and database failure. |
| Timeout success and duplicate no-warning timeout (2) | The phantom-warning case requires the resolved value. The fallback case omits the logger. |
| Second conditional legacy BM25 check (1) | The remaining legacy case requires a matching ID and text. The scored case also requires a positive score, rank and matched terms. |

## Checks and timings

With Node 22.23.5 and Vitest 4.1.2 on macOS ARM64, run the three files with
`vitest run --maxWorkers=1 --reporter=json` and an isolated home. All cases
passed in all three runs per revision. Wall times including startup were
1.72, 1.55 and 1.55 s at `90c7d4b`, then 1.05, 0.94 and 0.95 s. The median
fell from 1.55 to 0.95 s. The stalled linked-source case fell from 503.18
to 1.95 ms median. Fake time verifies the counter before and at the 500 ms
deadline, the original hits and the absence of late warnings after success.

In a temporary archive, all 156 cases passed across these three files,
the rejection and crowding suites and the storage read lineage suite. Each
of ten isolated changes to that copy then failed the corresponding check.

| Deliberate fault | Failing behavior |
| --- | --- |
| Report mode 0 in bypass, or string “5” without a signal | Mode 1 identity or mode 5 audit |
| Leave the cache populated, or add a scope clause by default | Fresh fingerprint or unscoped results |
| Drop the facts on timeout, or fire at 499 ms | Linked-source fallback or deadline |
| Leave the warning timer running after success | Phantom warning |
| Return no BM25 hits | Both scored and legacy retrieval |
| Substitute an inactive predicate, or truncate at 201 characters | Active filter or rejection cap |

The four-worker fast guard used SurrealDB 3.1.4 on a private loopback
memory server. Fast passed 3,625 then 3,581 cases with 113 skips in each
run (21.20 then 19.49 s). Studio passed 50 on both revisions. Slow
collected 14 on each. Single full runs cannot establish a suite-wide speedup.
