# Rúnir test inventory, 13 December 2026

**Use 3,773 distinct Vitest cases across 326 files as the reference at
`1541487f9ca07f02e3517d439cbae340a68875db`.** Count Python and Pi separately.
Recompute from the integration merge base for each change. A fixed ceiling
would let deleted cases grow back.

## What actually ran

The default fast run passed 3,625 cases and skipped 113. Studio, slow and
targeted opt-in runs together exercised every registered case. Across those
profiles, **3,771 distinct cases passed and two native writer cases failed**.
The default CI profile skips both cases.

| Vitest profile | Files | Registered | Passed | Failed | Skipped | Wall time |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Root, fast | 319 | 3,738 | 3,625 | 0 | 113 | 22.12 s median |
| Docker, slow | 7 | 14 | 14 | 0 | 0 | 1.45 s median |
| Review Studio | 9 | 50 | 50 | 0 | 0 | 0.82 s median |
| Native lineage opt-ins | 4 | 72 | 70 | 2 | 0 | 2.00 s once |
| Claude and Hermes opt-ins with capture stub | 6 | 39 | 39 | 0 | 0 | 6.58 s once |

All 14 slow cases also register in fast. Twelve run in both. The two
[container probes](../../test/integration/containerized-deps.test.ts) skip
in fast. Studio repeats nine cases from `think-benchmark.test.ts` and six
from `review-studio-think-adapter.test.ts`, adding 35 cases in seven files.
The 72 native cases, 39 hook cases and two probes account for all 113 fast
skips. None of those optional runs adds a registration.

The [hosted run](https://github.com/styrir/runir/actions/runs/49037957604)
independently reported the same fast and slow counts. Its Linux timings
are separate from the local measurements.

### What the optional runs uncovered

- **Native writes.** The [lineage change](../../test/processing-lineage-writes-native.test.ts#L917)
  and [other-user collision](../../test/processing-lineage-writes-native.test.ts#L1096)
  cases expected rejection but the operation resolved. The writer-only rerun
  reproduced both failures, with 23 of 25 passing. A diagnostic run observed
  the target reads but neither injection fired. Both hooks match
  `SELECT id, user_id`. The [actual query](../../src/storage/surreal/memory-crud-store.ts#L1690)
  begins with `SELECT <string>id AS id`. Repair the race setup and prove the
  competing changes occur before drawing a conclusion about storage safety.
- **Session end.** The first isolated run passed 36 of 39. Three payload
  waits expired with the capture service unreachable. The [worker](../../plugins/runir-claudecode/hooks/runir-session-end-worker.sh#L67)
  flushes capture before posting session end. A fresh home with a separate
  loopback capture stub received six requests and all 39 cases passed.
  The payload tests need both endpoints under test control.

### Python and Pi

| Runner | Files | Collected or emitted | Passed | Skipped | Wall time, one run |
| --- | ---: | ---: | ---: | ---: | ---: |
| pytest, Claude Code | 2 | 24 | 24 | 0 | 5.55 s |
| pytest, Codex | 4 | 77 | 77 | 0 | 6.46 s |
| pytest, Grok | 34 | 282 | 280 | 2 | 17.97 s |
| Pi OM-4 | 1 | 18 | 18 | 0 | 1.72 s |
| Pi OM-5 | 1 | 19 | 19 | 0 | 2.39 s |
| Pi OM-6 | 1 | 14 | 14 | 0 | 0.16 s |
| Pi store | 1 | 24 | 24 | 0 | 0.16 s |

pytest collected 383 items and passed 381. Grok skipped the real-home
canary and live headless run. The four Pi scripts emitted 75 distinct
scenarios by script and name. The [store loop](../../plugins/runir-pi/test/store-harness.mjs#L313)
alone emits four outcomes. Count each emitted result and require a successful
exit. The four live Pi smokes were outside this isolated run.

Other checks passed separately. The offline launchd wrapper took 24.48 s,
including a [real child deadline](../../scripts/test-runir-launchd-wrapper.py#L224).
The local Claude and Codex contract scripts reported five and four successful
outcomes. The installed-style MCP smoke passed for both staged packages.
All five event fixtures validated. Keep these script outcomes separate from
test registrations. The Markdown contract commands repeat the same checks.

## Where the count can go wrong

- Of 357 tracked `.test.ts` files, the two active configurations leave out
  31. The [root exclusions](../../vitest.config.ts#L17) cover four optional
  or live files, 23 lab-dependent files and four client or packaging files.
  An include-only profile with those paths and `vitest list --staticParse`
  found 222 labels in 28 files. Three live files yielded none. Runtime counts for all 31 remain unknown. Do not book them as
  deletions or turn them on implicitly.
- The [export overlay](styrir-product-overlay/vitest.config.ts)
  would select 310 root files. It additionally omits the replay harness and
  `src/testing/**`, nine files with 80 root registrations. It is a template,
  not another CI run.
- In the fast profile 41 source locations register 199 cases. Counting each
  location once loses 158 cases. For example, the [retrieval policy loop](../../src/recall/policy/__tests__/retrieval-policy.test.ts#L30)
  emits 17 rows. Preserve expanded rows, profile membership and skip state.
  Pair explicit moves or renames and report duplicate keys.
- The earlier 3,843 count came from a different history. Four files covering
  reconnects, query abandonment, lock outcomes and read classification
  accounted for 79 cases absent here. Seven identity checks and two restored Docker
  registrations offset nine. The net change of 70 is not pruning.

## What to prune first

| Candidate | Keep this evidence |
| --- | --- |
| [Filter substring](../../src/__tests__/surreal-store-extended.test.ts#L84) | The [stronger assertion](../../src/__tests__/supersede-crowding.test.ts#L104) already requires the complete predicate. The word “inactive” alone satisfies the weaker check. Preserve real active versus inactive retrieval behavior. |
| [Hexis number check](../../src/__tests__/hexis-bypass-taxonomy.test.ts#L446) | The [preceding six-mode case](../../src/__tests__/hexis-bypass-taxonomy.test.ts#L414) covers the same inputs and checks all six numeric fields, including `hexisMode`. Retain mode-specific outcomes. |
| [Stalled source lookup](../../src/__tests__/memory-query.test.ts#L396) | Its median was 502 ms. Advance a fake clock and verify both fallback hits and the failure counter. The [delayed warning case](../../src/__tests__/memory-query.test.ts#L143) can also advance time deterministically. |
| [Pi compaction waits](../../plugins/runir-pi/test/om4-harness.mjs#L163) | Use controlled completion for the late response. Keep the claim that stale results cannot overwrite a newer projection. |

Twenty-nine fast cases exceeded 250 ms in at least two of three runs.
The [delayed session-end test](../../test/claude-plugin-session-end-lifecycle.test.ts#L214)
had the highest median at 3.09 s. Retain the actual process handoff,
the 64 MiB spool boundary and the 10,000-file vault budget. A slow test
can be the only check of a real limit. This inventory does not establish
that half the cases are redundant.

A syntax scan found 49 direct timer or wait calls in 23 root test files,
none in Studio-only files, 45 in the Pi harnesses and eight Python
`time.sleep` calls in five plugin test files. The JS scan counted bare
`setTimeout`, `setInterval`, `sleep` and `delay` calls. These counts include
fake timers, helpers and skipped cases. They miss indirect waits and cannot
measure elapsed time.

## Reproduction conditions

Use a clean checkout, Node 22.23.5, npm 10.9.9, Vitest 4.1.2 and four workers.
The local runs used macOS ARM64, a fresh home, the system temporary directory
outside the checkout and synthetic inputs. An initial run with the temporary
directory inside the checkout triggered backup and working-directory safety
checks. Those runs were discarded. Start the pinned Docker stack before
timing, provide the native SurrealDB 3.1.4 binary for owned fixtures, and
remove the stack afterward.

1. Run the root, slow and Studio commands from [package.json](../../package.json)
   with `--maxWorkers=4 --includeTaskLocation` and a Vitest reporter. Use `test:ci:fast`,
   `test:ci:slow` and `review-studio:test`, respectively.
   Set `SURREAL_URL` to loopback port 18000 for fast. In slow mode leave the
   test URLs at their defaults and set the fallback to unused port 18001.
2. In `onTestRunEnd`, iterate every module's `children.allTests()`.
   Use relative module path and full test name as the key. Capture mode,
   result state, duration and source location. Check for collection errors
   and duplicate keys before taking unions. All three measured runs per
   profile had identical keys and outcomes. Process times including startup
   were 22.12, 21.84 and 23.64 s for fast, 1.42, 1.55 and 1.45 s for slow,
   and 0.82, 0.88 and 0.81 s for Studio.
3. Target the four flag-gated native files with `RUNIR_LINEAGE_NATIVE`
   and its `_BACKLOG`, `_NOEMA` and `_WRITES` variants set to 1. Separately
   target the five `test/session-capture-*` suites and the Hermes hook suite
   with `RUNIR_CLAUDE_HOOKS_INSTALLED=1`. Stage the packaged Claude hooks and
   installed Hermes handler in an isolated home. Point `RUNIR_CAPTURE_URL`
   at a loopback stub returning HTTP 200 and `{"ok":true}`.
4. Run pytest 8.4.1 on Python 3.13 separately in each plugin test directory.
   Compare `--collect-only -q` node IDs with JUnit results. Disable plugin
   autoload and keep live credentials out of the environment. Build the Pi
   bundle as in [run.sh](../../plugins/runir-pi/test/run.sh), resolving
   `@earendil-works/pi-tui` 1.10.0 from the managed Pi installation.
   Run the four stub harnesses individually and count the named outcomes.
