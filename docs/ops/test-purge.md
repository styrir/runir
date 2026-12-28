# Test purge record

What was removed from the Vitest suites, what was protected, and what it changed. Measured at `691e791e`; the commit that adds this record changes no test, script or workflow.

## Before and after

| Measure | Before | After |
| --- | --- | --- |
| Test files tracked | 368 | 345 |
| Lines in test files | 100,768 | 93,026 |
| Registered cases (fast, Studio and slow, counted once) | 3,632 | 3,374 |
| Cases skipped per run | 113 | 106 |
| New cases, skips, exclusions, retries, longer deadlines | | 0 |
| Summed test time, fast and Studio, median of 10 runs | 65.4 s | 69.6 s |
| Fast lane wall time, median of 10 runs (range) | 19.5 s (15.8 to 22.3) | 20.3 s (17.6 to 23.9) |
| Studio lane wall time, median of 10 runs | 0.75 s | 0.7 s |
| Runs with a flaky failure, of 10 | 0 | 0 |
| CI wall time, green run | 171 s median over 30 days (p90 206 s) | 116 s |

The two sets of 10 local runs were taken back to back on one machine in the same hour (load average 54 to 153), the first on an archive of merge base `ec7049cb`, the second on `691e791e`. The suite is no faster: the removed cases took 2.4 s of summed test time, which is inside the run-to-run spread. In the archive copy two repository-boundary cases fail on every run because the copy is not a git checkout; they are not counted as flaky.

An earlier pair of 10-run sets, taken a day apart under heavier and unequal load, gave 64.7 s and 75.6 s for the fast lane and one timeout in the second set. Those sets are kept in [`local-runs.json`](evidence/test-purge/local-runs.json) but are not comparable with each other. The case that timed out, in `src/mcp/__tests__/server-stdio.test.ts`, started over 100 child processes one after another; exchanges that share no state now run together, and it passed in all 10 runs here.

## CI wall time

| Run | Head | Hosted run | Result | Wall time |
| --- | --- | --- | --- | --- |
| 30 days before, 65 green runs | | | | 171 s median |
| First run on the pull request, nothing cached | `41c5d064` | [51959866347](https://github.com/styrir/runir/actions/runs/51959866347) | passed | 163 s |
| Installed dependencies restored | `286a3685` | [51961302861](https://github.com/styrir/runir/actions/runs/51961302861) | passed | 122 s |
| After rebase onto `ec7049cb` | `af41d459` | [52154128351](https://github.com/styrir/runir/actions/runs/52154128351) | passed | 122 s |
| Measured revision | `691e791e` | [52161251620](https://github.com/styrir/runir/actions/runs/52161251620) | passed | 116 s (fast job 110 s, slow job 93 s) |
| This record added | `8a2bddd6` | [52162271249](https://github.com/styrir/runir/actions/runs/52162271249) | failed | 165 s |
| Tracker ids in the record replaced | `4e13efe9` | [52162652071](https://github.com/styrir/runir/actions/runs/52162652071) | passed, all 6 jobs | 144 s |

The run on `8a2bddd6` failed in the fast job: `src/__tests__/repository-artifact-boundary.test.ts` rejected tracker ids inside test titles quoted by the evidence files. `4e13efe9` replaced them with `<id>`. The secret scan and the PII scan passed on both. Commits after `4e13efe9` change only this record and its evidence files; their runs are on the pull request.

The drop comes from the workflow, not from the removed cases:

- **Installed dependencies are reused** when the lockfile and Node version match. This removed about 40 s from each of the two test jobs and is what the table shows.
- **The guard can reuse the merge base's recorded cases** in place of running the base tree again. This is not in the figures above. CI runs the guard from the merge base, so it starts once this change is on main and main has recorded a run. `scripts/check-test-guard.mjs` exercises the reuse and its refusals in a scratch repository; the save and restore across a real main push has not been observed yet.

## What was removed

Every entry is in [`deletions.json`](evidence/test-purge/deletions.json) with its ground, the surviving case that covers it where one applies, and the reviewer's reasoning. Tracker ids that appear inside test titles are written as `<id>` in these files.

| Group | Count |
| --- | --- |
| Collected cases deleted (258 registered IDs; two entries are rows of one parameterised case) | 260 entries |
| Collected cases trimmed, case kept | 75 |
| Files that no profile ran and that could not be loaded | 20 |
| The container reachability probe file | 1 |
| Cases deleted from files no profile ran (the guard cannot print these) | 34 |
| Files no profile ran, removed because collected cases catch every break theirs could | 2 |

Grounds for the 335 collected entries: repeats a surviving case 259, cannot fail 64, asserts a removed feature stays gone 3, tests the framework 5, restates what the type checker proves 3, checks wording only 1.

How each deletion was reviewed:

1. A small model proposed a verdict for every registered case, in two passes. The second pass had to write a verdict for all 3,381 cases it read.
2. A stronger model tried to reject each of the 576 proposals against the surviving code and rejected 190.
3. Seven pairs where one deletion relied on another deleted case were found, and five deletions were dropped to keep the cover.
4. A separate agent applied each batch and ran lint and the affected files. It refused one trim that conflicted with a deletion, and one trim was partly reverted after it showed an assertion had no other cover.
5. Cases in files no profile ran were also run against deliberately broken product code. A case was deleted as a repeat only when a collected case failed under the same break.

One loss was found in review after the fact and restored: the removed synthetic failed-transaction case was the only one that read back the first statement after the abort. The surviving real-abort case in `src/__tests__/source-layer-privacy-live-sql.test.ts` now asserts it.

## What was protected

[`kept-evidence.json`](evidence/test-purge/kept-evidence.json) lists 85 cases in 43 files that failed for a real reason in the 30 days to 2026-12-26, either in a CI run (run ids given) or in a local agent session (counts and days given; session text is not published). Failures caused by the runner, the lockfile or a missing tool were left out. All 85 are still registered at `691e791e`, and none was trimmed. Five cases carry a day before the window (`07-07`, `09-24` and `11-10`), and four of those have no failure inside it. They came from sessions in the searched set and are protected anyway.

Sources searched: the logs of all 62 failed CI runs of the 127 in that window, and 380 local agent session transcripts from three coding hosts.

## Why CI failed

[`ci-failures.json`](evidence/test-purge/ci-failures.json) classifies the 62 failed runs. A run can have two causes.

| Cause | Runs |
| --- | --- |
| Secret scan false positives (fixed on 2026-12-20) | 28 |
| Test guard approval missing on a direct push to main, suite passed | 25 |
| SurrealDB CLI unavailable on the runner | 5 |
| Timeouts on the runner | 4 |
| Lockfile out of sync | 2 |
| PII scan could not download its language model (HTTP 503) | 1 |
| A test caught a defect | about 8 |

## Left as it is

- The slow job started an Ollama container that nothing used. CI runs the merge base's slow suite, which still had the probe, so the container was removed once the purge was on main, in commit `60bd8eb3` on [pull request 28](https://github.com/styrir/runir/pull/28).

### Removing the unused container

`60bd8eb3` is the only commit that changes `docker-compose.test.yml` or the workflow; commits after it on that pull request change only this record.

| | Main, before | Pull request 28, after |
| --- | --- | --- |
| Head | `aa741a74` | `60bd8eb3` |
| Hosted run | [52240253637](https://github.com/styrir/runir/actions/runs/52240253637) | [52240456638](https://github.com/styrir/runir/actions/runs/52240456638) |
| Result | passed, all 6 jobs | passed, all 6 jobs |
| Slow job | passed, 133 s | passed, 119 s |
| Container start step | 36 s (`Start containerized deps (SurrealDB + Ollama)`) | 10 s (`Start the SurrealDB container`) |
| Guard, slow lane | | passed: 3374 distinct cases at the merge base and 3374 at the head, no deletion or new case printed |

The whole run took 217 s on the pull request against 156 s on main. That is not the container: the run started before main's run had saved its installed dependencies, so both test jobs ran `npm ci` (the log shows no cache found for the `modules-` key). Step times come from the run's job list, which is public at `https://api.github.com/repos/styrir/runir/actions/runs/52240456638/jobs`.

Main's run on `aa741a74` did not record its cases: it ran the guard from `ec7049cb`, which predates recording. The first main push after it is the first that can.
- 19 cases in five files no profile runs (`extract-raw-source-text`, `extraction-selectivity`, `memory-query-splitwindow`, `session-opener`, `ranking-profile`) check behaviour no collected case checks. Each failed under a deliberate break while the nearest collected case passed. Admitting them needs claims and an independent approval under [test admission](../agent-guidance/test-admission.md), so they were not admitted with the purge. A follow-up removes the five exclusions and adds a claim for each in `test/regressions.json`. Two of the 19, both in `ranking-profile`, had been judged config echoes; the admission review showed that deleting an intent's stale-signal list from the checked-in profile, or thinning the session-opener list, fails only those two, so they are put forward too.

### Admission review of the 19 cases

Reviewers that did not write the change checked each claim on their own runs: break the product code (or, for the two profile-file cases, the checked-in profile) so it gives the wrong result the claim states, see the case fail, see the collected suite still pass with the break in place, restore.

| Round | Revision | Result |
| --- | --- | --- |
| 1 | `e18929ac` | 17 claims reviewed, 15 approved, 2 rejected |
| 2 | `41ab22e2` | the 6 changed or new claims reviewed, 5 approved, 1 rejected with a tested fix |

What the rejections changed:

- `memory-query-splitwindow`: the case read only the argument passed to the merge, so clipping the merged result left it passing. It now also checks the size of the returned pool. Its fixture has no noema candidates, so it does not guard clipping inside the branches that merge active noema hits.
- `session-opener`, typed directives: the claim named more directive kinds than the assertions on the next list cover. The claim now names action and avoid only.
- `ranking-profile`, unset path: the result depended on `RUNIR_RANKING_PROFILES` in the shell. Pinning it to an empty string still passed when the default was changed to fall back to the checked-in profile, so the case now unsets the variable. The reviewer ran that fix: it passes with the variable unset, set to the checked-in profile and set to a missing path, and fails under four separate breaks.
- `extract-raw-source-text`, out-of-range index: approved, but it only checked that one reply was absent. It now requires an empty source.

Not checked: the claim for the split-window case no longer cites the live noema fusion suite, because that suite needs a database and was not run under the break. Emptying, as opposed to deleting, the `recent_work` or `architecture` list in the profile fails no case.
- `test/plugin-packaging.test.ts` stayed excluded with the purge: one of its cases failed because `npm run build:plugin-archives` exited 1 on a clean checkout, reading a marketplace file that is gitignored and in no commit.

### Plugin packaging cases

The plugins are installed from the repository, so a follow-up removes the archive script and the one case that ran it, removes the exclusion, and puts the five remaining cases forward under test admission.

- A reviewer that did not write the change checked four of the claims at `6d816e0a` the same way as the 19 above, with targeted runs only: three approved, one rejected.
- The rejected case, the Claude plugin registration check, only looked for four command strings anywhere in the file. Dropping the failure-stop hook, swapping two scripts, misnaming an event or narrowing the session-start matcher all left it passing. It now compares each event with its matcher, hook type, full command and timeout. The reviewer ran the exact-comparison fix against those breaks; the automated pull request review added the bare-script-name and missing-type breaks, and both now fail the case.
- The fifth case reads the Codex plugin manifest. It was first removed as an echo of two fields, and the Verk review sent it back. Its evidence comes from two separate reviewers: adding a `hooks` key to the manifest failed it while every collected case passed, and nothing else in the repository checks the manifest's `skills` pointer or the absence of a `hooks` key. It now also requires the skills folder to exist.
- Known limits: the activation case seeds a foreign hook on one event only; the scope case passes every path explicitly, so the verifier's default paths are not covered; the miswired case has all five events, so a missing event is not tested.
- `src/__tests__/cross-scenario-bleed-e2e.test.ts`, `src/__tests__/recall-integration.test.ts` and `src/__tests__/turn-by-turn-replay-harness.live.test.ts` are opt-in: they need a live database, an embedder or a running service.

## Reproduce

- `npm run test:guard -- fast` prints `Review deletion:` for each of the 258 removed IDs and fails on any new case, skip, exclusion, retry, wait or longer deadline.
- `node scripts/check-test-guard.mjs` exercises the guard, including recorded-case reuse.
- Each line of `local-runs.json` is one `vitest run` of a lane with a fresh home directory and `CI=1`, giving exit code, wall seconds and load average.
