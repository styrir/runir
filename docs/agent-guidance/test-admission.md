# Test admission

Extend the nearest case when one action can expose both failures. Add a case only for a distinct observable failure, a trust or data boundary, a race or a measured limit. Show the failure on the old behavior or a deliberately broken implementation. Prefer one owner.

| Behavior | Where to test |
| --- | --- |
| Decision or parser | Existing suite beside the owning module or its local `__tests__` |
| Route or service contract | Existing integration suite under `src/__tests__` |
| CLI, installed hooks, native storage or containers | `test/` or `test/integration/` with owned resources and teardown |
| Plugin translation or Studio interaction | The plugin's own tests or `tools/review-studio/__tests__/` |

Skip fixture echoes, JS primitives, DOM defaults, private call order and static guarantees the actual compiler run proves. Keep runtime validation, accessibility and isolation. Preserve the only effective check for a failure even if it is slow. Use injected clocks, explicit completion signals and bounded readiness. Review every deletion against its surviving coverage. Moving assertions into a loop or another runner earns no pruning credit.

## How to change the suite

Run `npm run test:guard` from the root after fetching the integration branch. It also runs in `npm run lint`. The guard compares the working tree with the merge base of HEAD and `origin/main`. Each integrated deletion lowers the next baseline. There is no allowance to spend, even in a change that removes more cases than it adds.

1. For each new ID printed by the guard, add a key to `test/regressions.json`. Use the exact relative file and full name including suites. Explain the observable wrong result in `regression` and why extending the closest case cannot catch it in `gap`. Give each expanded row its own rationale.
2. For a rename, use `from` with the exact retired ID instead. A lane change also requires `lanes` with the sorted comma-separated destination profiles. Use the same ID in `from` for a lane-only transfer. One source can move once. Remove entries for retired IDs.
3. A new skip needs the exact affected lanes in `skip` (one sorted, comma-separated string without duplicates or spaces) and an explanation in `reason`, even for an existing case. For a case that registers in fast but needs the slow job's containers to run, add `"skip": "fast", "reason": "Requires the slow job's containers"` to its claim. A skip in slow still fails. For opt-in suites, identify the check that exercises the case and verify that run separately before approval. A skip declaration never replaces the regression and gap for a new ID.
4. Have an independent reviewer check each claim or pairing against the diff, including the assertions and the failure demonstrated. The guard emits a JSON mapping for each proposed ID. The reviewer supplies the approved mappings as one JSON object in `RUNIR_TEST_APPROVALS` to the local check environment and through the Actions repository variable of that name for CI. Keep approvals outside the patch. Each value binds the merge base, ID, destination profiles, claim and test file contents. A changed input needs fresh review. Clear the variable after integration CI finishes.

Example entries for separate changes

```json
{
  "test/cli.test.ts > export > hides revoked rows": {
    "regression": "A revoked row remains readable through export after a successful revoke.",
    "gap": "The existing revoke case reads only through HTTP. Export bypasses that route."
  },
  "test/cli.test.ts > export > keeps ordering": {
    "from": "test/old.test.ts > keeps ordering",
    "lanes": "fast,slow"
  }
}
```

## Verification and limits

CI uses the PR base or the pre-push tip and the guard from their merge base with HEAD. Both trees use the same installed Node and Vitest, four workers and fresh homes. With `RUNIR_TEST_INVENTORY` set to a directory outside the repository, the guard records each committed tree's cases there and reads the merge base back when the Node version, Vitest version, installed lockfile, lane and guard file all match; otherwise it runs the base tree. CI keeps that directory per main commit, so a pull request runs only its own tree once main has recorded the base. Fast executes root and Studio. Pull requests and main pushes also execute the slow container profile in parallel. This costs a second container setup on PRs and catches slow-only runtime skips before integration. Direct pushes need local execution for that protection before landing. Each collects the other profiles too. Compare wall times per lane separately from case counts. Repeat noisy measurements before attributing a slowdown.

If the merge base is missing, fetch the integration history with `git fetch origin main` (add `--unshallow` for a shallow clone). Check `git merge-base HEAD origin/main`. In CI restore the original event base from a checkout that still has it, or open a fresh PR against the current integration branch. Never substitute HEAD to make a missing baseline pass.

Collection sees registered skips. A conditional `ctx.skip()` inside a test only appears when that branch executes. With the pinned SurrealDB CLI on PATH and the test ports 18000 and 21434 free, run `npm run test:ci:slow:up`, then `npm run test:guard -- fast` and `npm run test:guard -- slow`. Always tear down owned containers with `npm run test:ci:slow:down`. Look for the candidate's named case passing in the designated job and its lane summary marked `execution`. A successful collection or an approved fast skip proves nothing about slow execution.

The union counts a case once across lanes and rejects duplicate names within a lane. Skips count. Unapproved skips, new exclusions, focus, missing collection, retries and increased deadlines fail. The syntax check compares direct waits and common clock loops in test sources and helpers. A literal delay may shrink in the same file and full suite path, including an approved rename. Each previous wait can cover only one matching call. Dynamic titles and indirect helpers need manual review. The check can flag fake timer calls and miss indirect waits. Review helper changes, conditional registration, assertion strength, the guard and CI wiring explicitly. Python and Pi paths are reported separately. Run those harnesses separately when affected.

`node scripts/check-test-guard.mjs` exercises the policy in a disposable repository using real Vitest registrations. Lint runs this control whenever either guard script changes. It never edits the product suites.
