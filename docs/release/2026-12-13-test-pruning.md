# Rúnir test pruning, 13 December 2026

**137 redundant registrations removed, three fixture checks replaced by a compiler check.** Relative to `5d33c7b`, the distinct Vitest count fell from 3,729 to 3,589. The three transfers earn no deletion credit. Including the [pilot](2026-12-13-test-pruning-pilot.md), 181 removals represent 4.8% of the original 3,773. Removing half would require 1,887 defensible deletions. The evidence falls well short of that threshold.

The screen covered 326 discovered files. It compared registration IDs across profiles, normalized the bodies of 3,539 direct test declarations with the TypeScript parser and grouped identical setups, repeated names and direct waits for inspection. Nine body matches included different embedding providers. Identical code can protect distinct adapters. The scan does not classify every generated input or establish a minimum possible count.

## Decisions by batch

| Area | Retired IDs | Surviving coverage |
| --- | ---: | --- |
| Recall, visibility and salience | 35 | Scope enforcement owns session, legacy, fallback and deny behavior. Recall hardening owns both wrapper tags, warnings, content and empty input. The output suite retains actual depth, slicing and sanitization. The vector-path salience case checks the service's normalized signals instead of testing a local clamp. The crowding case executes the production predicate against eight higher-scoring inactive rows in the in-memory SurrealDB CLI. Missing active flags pass. Explicit NULL does not, contrary to the former JavaScript copy. |
| Clustering, alias enrichment and synthesis | 43 | The colocated clusterer suite covers overlap, fingerprints, entity maps and writes. Keep the below-threshold nonzero overlap and founding fingerprint checks. The entity suite covers prompt fields, normalized aliases, skip and empty-result stamps. Separate transport and parse failures remain. Synthesis keeps threshold boundaries, prompt ordering, archive overrides, distinct classification rules, response parsing and creation/update outcomes. |
| Retrieval, providers and capture | 19 | Keep content thresholds, forced retrieval and representative commands, the dedicated tier boundaries, Ollama request prefixes and returned vectors, and direct and quoted rank IDs. Observe access updates after the route response and concurrent enrichment at the fetch boundary. Four fixed sleeps were removed. |
| Logger and schema | 16 | Existing logger emissions cover disabled output and sink delivery. Preserve errors, truncation and the three-fact cap. Assert fields and indexes from a single installation per schema and retain both configured HNSW dimensions. |
| Rendering and scope overlap | 23 | Dedicated depth and intent suites cover fallback, CJK, stored summaries and common intent labels. Selection checks the winning ID and tool result shape. Platform metadata checks stripped prefixes and events. Keep trimmed scopes and write defaults. |
| Fixture-only debug data | 1 | Remove literal self-comparisons. Real trace and wire checks remain in memory-query and processing-lineage-wire-omission. |
| Type transfer | 3 | [Trace shapes](../../test/trace-types.ts) now compile explicitly in the strict project. Runtime emission and ordering remain in the observer and memory-indexed suites. |

## Results

Local macOS ARM64, Node 22.23.5, Vitest 4.1.2, fresh home. Run `node scripts/test-guard.mjs fast` with SurrealDB 3.1.4 in memory on loopback port 18000. All executed cases passed. The slow profile shares root cases. Studio shares 15. No additions or lane transfers occurred within Vitest. The fast lane had 43 retained direct case bodies edited, excluding helper-only changes.

| Profile | Registered | Executed | Skipped | Time before → after |
| --- | --- | --- | --- | --- |
| Fast | 3,694 → 3,554 | 3,581 → 3,441 | 113 → 113 | 28.06 → 33.02 s |
| Studio | 50 → 50 | 50 → 50 | 0 → 0 | 0.57 → 1.07 s |
| Slow, local collection only | 14 → 14 | 0 → 0 | 0 marked in both | 0.46 → 0.89 s collection |

The affected files and their keepers ran three times per tree in temporary copies with two workers. All 672 then 532 cases passed, with no skips. Process times were 3.74, 3.99, 4.28 s before and 6.40, 4.67, 4.03 s after. Other checks ran concurrently. The new SQL check costs roughly 0.4 s locally. There is no demonstrated overall speedup. No Python or Pi tests changed. The 113 optional cases remain outside this execution claim.

## Fault checks

Each change below was applied separately to both temporary trees and reverted after the affected suites ran. Both versions rejected all 15 of these faults.

- Reverse the active flag or exclude missing flags. Widen session reads to legacy rows or remove the missing-session deny condition. Remove the closing untrusted marker or bypass the stored summary.
- Drop alias lowercasing, reject exactly 50% overlap, shorten the hash to 15 characters, reject the synthesis delta boundary, increment update count by two or remove index uniqueness.
- Replace the query prefix with the document prefix, raise the five-worker cap to ten or require event confidence strictly above 0.9.

Only the revised suites rejected labeling a 0.6 similarity as background and tracking all selected IDs instead of the approved subset. Adding `{ type: "unhandled" }` to `TraceLifecycleEvent` passed the original typecheck and raised TS1360 in the new fixture. These controls demonstrate specific failures, not exhaustive equivalence.
