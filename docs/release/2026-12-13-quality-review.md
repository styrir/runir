# Rúnir quality review, 13 December 2026

**Keep the smaller suite and require evidence for growth.** The [inventory](https://github.com/styrir/runir/blob/9a12824e39c321ff681e390cc80a9024537aeb8d/docs/release/2026-12-13-test-inventory.md) counted 3,773 distinct Vitest registrations after restoring [fast](2026-12-13-fast-ci.md) and [slow](2026-12-13-slow-ci.md) CI. The [pilot](2026-12-13-test-pruning-pilot.md) retired 44. The [wider pass](2026-12-13-test-pruning.md) retired 137 through deletion or consolidation and moved three fixture checks to the compiler. That leaves **3,589**. The 181 credited removals are 4.8% of the baseline. The evidence did not justify the 1,887 removals needed to halve it.

The pilot median for three files fell from 1.55 to 0.95 seconds. The wider affected-suite median rose from 3.99 to 4.67 seconds under concurrent load. A new check runs the real SQL predicate, including legacy missing values and explicit NULL. The wider pass caught 17 of 17 injected faults, up from 15. These measurements establish no overall speedup.

## Ratchets

The [guard](../../scripts/test-guard.mjs) compares the candidate with the integration merge base. CI takes the guard itself from that base. Each integrated deletion lowers the next baseline. Deletions earn no credit toward an unrelated addition. Recheck a stale branch against updated integration before relying on its result.

| What must hold | What the check rejects |
| --- | --- |
| A test ID contains its file, full suite path and expanded title. Count skips and deduplicate only across lanes. | Any unexplained new ID, even in a smaller suite. Restoring a deleted row requires fresh evidence. |
| Each ID retains its profiles and execution obligations. | Unpaired transfers, missing collection, duplicate IDs, new exclusions, focus and unapproved skips. Conditional runtime skips require execution to detect. |
| Match direct waits one for one in their original scope, allowing an approved test rename. | A longer or additional matched wait, an increased or disabled finite deadline, or a new retry. A shorter literal delay can pass. Review indirect helpers and suite-hook changes manually. |

Follow [test admission](../agent-guidance/test-admission.md). Extend the nearest case first. For a distinct regression explain the observable defect and why that case cannot expose it. Pair moves, name skipped profiles and give a reason. Keep the independent approval outside the patch. It binds the base, ID, profiles, claim and file contents. A skip approval may name any lane, so verify a passing result in the designated job. [Disposable controls](../../scripts/check-test-guard.mjs) exercise rejection, approved moves and restoration after deletion. Python and Pi paths are reported separately. Their counts and wall-clock measurements remain advisory.

## Integration evidence

[Hosted comparison](https://github.com/styrir/runir/actions/runs/49051024886) at `ec2d0094e781ef34f5d794da0e71f6f248a46930` against `351d446`. Profiles overlap.

| Lane | Passed | Skipped | Base → candidate seconds |
| --- | ---: | ---: | ---: |
| Fast | 3,441 | 113 | 27.96 → 27.76 |
| Studio | 50 | 0 | 0.74 → 0.75 |
| Slow | 14 | 0 | 2.59 → 2.83 |

- ESLint covers the 233 TypeScript files under `src/__tests__`. The 37 diagnostics in 21 files are gone. An injected unused binding failed. All 368 cases across 18 affected collected files passed. Three edited suites remain excluded by the product profile. The guidance check now finds files inside archived baselines.
- The [domain rule](../../scripts/check-domain-imports.mjs) checks direct imports. The [table rule](../../scripts/check-primary-memory-table.mjs) covers named selections. Eighteen choices now use `PRIMARY_MEMORY_TABLE`. The controls passed 15 and 16 examples respectively. Changing either a capture write or a storage read to the wrong table failed the relevant test. Transitive imports and arbitrary positional arguments still need review.
- A supplied non-string recall prompt now returns HTTP 400. Missing and empty prompts retain their behavior. The [isolated hook runs](2026-12-13-session-end-hook-test-isolation.md) passed 39 cases. Two native supersede races now wait for both metadata reads and reject the injected collisions.

## Decisions and open risks

| Assessment | Decision |
| --- | --- |
| [Formatting](https://github.com/styrir/runir/blob/0090a2e15f839959ad6ee7296cd9a4f0069f19b7/docs/release/2026-12-13-formatting-survey.md) | Keep patch whitespace checks. Review the two unused Python locals before adopting a pinned changed-file rule. Avoid a mass reformat. |
| [Compiler inputs](https://github.com/styrir/runir/blob/9334cde65d579f37daa88efc662b399bc1a47307/docs/release/2026-12-13-compiler-coverage.md) | Preserve strict service checks. The measured program missed all 325 collected suites, 16 scripts and Pi. Probe scripts and tests in the same ESM environment and check Pi against real peers. Retain runtime validation. |
| [Ownership](https://github.com/styrir/runir/blob/cca09030b741025db781ab1acefe03df23f50277/docs/release/2026-12-13-module-ownership-survey.md) | Treat both cycles and duplication metrics as review leads. Preserve persisted entity IDs and a single write decision before extracting shared logic. |
| [Recovery and ranking](https://github.com/styrir/runir/blob/69bf2efcf6986009a8a59032c140e9c9bdfcb843/docs/release/2026-12-13-recovery-ranking-verification.md) | A reserved capture resumed after scoped erase and restored a turn and chunk. The helpers have no public HTTP callers. Protected post-commit readback can misclassify equivalent fractional timestamps. This was the only failure in two 24/25 native reruns after the ordering change. Both defects remain open. Preserve replay before changing recall flags. |

For future work, use Terra 6.1 for inventories and bounded edits with a mechanical check. Use Sol 6.2 to establish behavioral contracts, choose ownership and investigate cross-layer failures. Have a separate reviewer challenge the evidence, especially when deleting coverage or changing a guard.
