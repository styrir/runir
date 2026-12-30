# Rúnir release runbook

**Release on demand.** Most changes go from a release candidate (RC) on the
daily Mac to stable for everyone else. Install explicitly. Skip quiet weeks.

This takes the candidate and stable channels from
[Syncthing](https://docs.syncthing.net/users/releases) and the distinction
between [daily builds](https://developer.blender.org/docs/handbook/tooling/buildbot/)
and [release stages](https://developer.blender.org/docs/handbook/release_process/release_cycle/)
from Blender. A single daily tester can exercise a complete change without
waiting for a calendar window or running a beta for every fix.

## Check this Mac

From the repository root, run `apps/mac/scripts/release-status.sh`. It reads
local tags and `origin/main`. Refresh them with `git fetch origin main --tags`
before making a release decision. Investigate any tag conflict without forcing it.

- The Mac line checks signature integrity and both bundle stamps. The installer
  separately checks the expected signer. **Untagged** means
  the build predates this process or came from development. Never assign a
  release by matching dates or by finding a nearby tag.
- The source comparison covers `apps/mac`. A later service commit can leave
  those files unchanged. A matching tag alone cannot prove which bytes ran.
- The listener's working directory, the session search binary's SHA-256 and
  the checkout's plugin versions are separate observations. Check readiness
  and the copies loaded by each host separately. A cache can contain old copies.

## Choose the cut

Use one [semantic version](https://semver.org/) for the service, combined Mac app,
optional session search daemon and clients. The compatibility promise covers
documented hooks, HTTP and MCP interfaces, supported configuration and upgrade
paths. Record package versions and hashes under that product version.

| Stage | Trigger | Destination |
| --- | --- | --- |
| Alpha | When testing active work overnight, build only if main changed and passed checks. Identify the snapshot by date and commit. | Disposable environment. No standing nightly job or daily install. |
| Beta | A named question needs feedback, such as whether an upgrade preserves history. Cut `v2.0.0-beta.1` and define what would pass. | Opt-in testers on isolated data. Skip when the RC checks cover the question. |
| RC | The intended changes are complete and the checks below pass. Cut `v2.0.0-rc.1`. | One approved in-place install on the daily Mac. |
| Stable | The owner accepts the tested candidate. Promote its commit and artifacts as `v2.0.0`. | Default release. No second install for the RC tester. |

Use a **patch** for compatible fixes (`2.0.1`), a **minor** for compatible
additions (`2.1.0`) and a **major** for incompatible changes. The example
uses 2.0 because [1.0](../../CHANGELOG.md) allowed an external database and
[current setup](../ops/storage-binding.md) refuses that configuration. Give
affected owners a migration plan or keep the previous release and store together.

## Cut a candidate

1. Select the reviewed, passing commit on `main`. Compare it with the last
   stable tag. Write the change, known limits, test scenario and recovery
   steps. For an urgent fix when main has unrelated work, start at the last
   stable tag, take only the fix and ensure main gets it too.
2. Verify changed components in isolation, then their interaction. Use the
   [service check](../agent-guidance/verify-runir/SKILL.md) and, for recall
   changes, the [turn replay](../../scripts/source-layer/README.md#turn-by-turn-recall-release-check).
   For Mac changes run the [Mac checks](../../apps/mac/AGENTS.md#testing).
   For MCP changes rebuild with `npm run build:runir-mcp`, run
   `npm run test:runir-mcp:installed` and the affected
   [host contract checks](../../README.md#clients). Check session search
   separately when its executable or interface changes.
3. Keep a release record with the product tag, full commit, previous stable,
   changed components, exact artifacts or hashes, compatibility notes and
   rollback target. Record the service runtime and storage format. Keep
   installation times, machine-specific paths and local proof private.
4. Create an annotated tag at the chosen commit. For a **new Mac build**,
   allocate the next unused integer above all issued and installed builds,
   including abandoned candidates. The tag's final paragraph contains one
   `Mac-Build` trailer. The signing operator checks the tag history and the
   install record first. The example assumes build 1 was the highest.

   ```sh
   git tag -l 'v*' --format='%(refname:short) %(trailers:key=Mac-Build,valueonly)'
   ```

   From the clean checkout of the reviewed commit, create the local RC tag.

   ```sh
   rc=v2.0.0-rc.1
   sha=$(git rev-parse --verify HEAD)
   git tag -a "$rc" "$sha" -m "Rúnir $rc" -m "Mac-Build: 2"
   ```

   For an **unchanged Mac**, first confirm the prior tagged build's sources,
   dependencies, packaging and signing requirements still apply. Use
   `Mac-From: v2.0.0-rc.1` in place of `Mac-Build`, naming the original build
   tag directly. Reuse its signed bytes. Skip Mac preparation and installation.
   This lets a service patch leave a working app untouched. The first
   tagged Mac release needs a new build.

## Prepare and try the Mac build

Use a clean checkout pinned to the tag with no ignored files, including
`.build`. Keep test output elsewhere. Set the private signing inputs listed
in [prepare-runir.sh](../../apps/mac/scripts/prepare-runir.sh) and preserve
the installed identity and bundle IDs. With `rc` and `sha` from the cut, run

```sh
apps/mac/scripts/prepare-runir.sh --commit "$sha" --release "$rc" --system-tools
apps/mac/scripts/release-status.sh "$PWD/apps/mac/.build/candidate/Rúnir.app"
```

Stop on an error or unexpected tag, source or build. Omitting `--release`
produces a development build. Both signed bundles must show the same
[numeric version](https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundleshortversionstring)
and increasing [build number](https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundleversion).
The full tag and channel are in `RunirReleaseTag` and `RunirReleaseChannel`.
Keep the exact signed candidate and its digest for recovery.

For an approved update, record the installed full commit as `old`, supply
`RUNIR_INSTALLED_FINGERPRINT` privately and quit the app, readers and CLI.
Run the combined installer from the prepared checkout and retain the recovery
directory it prints.

```sh
apps/mac/scripts/install-runir.sh --checkout "$PWD/apps/mac" --destination /Applications \
  --commit "$sha" --update "$old" --system-tools
apps/mac/scripts/release-status.sh
```

Record the actual installed build, then launch it. Check existing permissions,
capture and pause, a timeline lookup and a relaunch. Check the changed workflow
in normal use. For a service upgrade follow [storage setup and rollback](../ops/storage-binding.md)
first, verify readiness and scoped capture/recall, then check the affected hosts.

## Promote or recover

- **Promote** after a normal work session and relaunch with no blocking
  regression. For storage changes require an isolated restore rehearsal and
  a successful backup cycle. For urgent fixes use the shortest session that
  reproduces the failure and verifies recovery. Elapsed time alone never passes.
- With approval, tag the exact RC commit. Copy the original Mac build tag
  into `Mac-From` even when the RC itself reused an older app. The following
  example assumes that the RC issued the Mac build.

  ```sh
  git tag -a v2.0.0 "$(git rev-parse --verify "refs/tags/$rc^{commit}")" \
    -m "Rúnir 2.0.0" -m "Mac-From: $rc"
  ```

  Keep the RC stamp intact. Compare artifact digests with the accepted RC.
  Update the [changelog](../../CHANGELOG.md) and README in a follow-up.
  When publishing, push only the selected tags, mark betas and RCs as
  [GitHub pre-releases](https://docs.github.com/en/repositories/releasing-projects-on-github/managing-releases-in-a-repository)
  and mark the stable release latest. Keep local Apple Development builds private.
- **Reject** a failed RC. Preserve the evidence, fix the problem and cut
  `-rc.2` or later. Never move a tag or replace an issued artifact.
- **Recover** by stopping affected processes and identifying both copies
  before any exchange. Verify the retained previous candidate against the
  install record and recovery `backup.app`. Run the same guarded update from
  its original clean checkout with the previous commit as target and the
  installed commit as `--update`. Recheck signature, status and the failed
  scenario. For a first update from an untagged app, retain a clean checkout
  of its stamped commit and use a verified copy of `backup.app` as its
  `apps/mac/.build/candidate/Rúnir.app`. If the copies disagree, stop and
  retain the recovery directory.
  The installer backs up the app only. For a converted store follow the
  [reverse conversion](../ops/storage-binding.md#embedding-upgrade-and-rollback)
  with writers stopped and preserve newer writes and deletions.
