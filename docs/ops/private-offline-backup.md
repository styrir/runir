# Private offline backup rehearsal

`runPrivateBackup({ cli, retain }, drainMs)` in `src/app/maintenance.ts` is an
internal one-shot operation. It runs `backupClosedStore` only inside the
[embedded owner's offline handoff](storage-binding.md#private-offline-handoff).
Only the opt-in private scheduler and isolated rehearsals invoke it, not a
route or public command. The owner closes admission,
drains work, checks the binding, closes Rocks and keeps its Darwin lock. On
return it reopens the source and checks the witness and strict readiness
before resuming. Failure to reopen takes precedence over the backup result.

Use **Darwin arm64 and exactly Node 26.13.1** (`unsupported_backup_cli` for an
unsupported runtime or invalid CLI path). Supply a canonical absolute path
to the B1 executable, positive `retain` including the new copy, and a positive
drain deadline in milliseconds. The operation checks a private snapshot of
the executable (`backup_cli_checksum` on SHA-256 mismatch), then verifies
3.3.5. Nothing is bundled or fetched. The child gets a scratch home and temp
directory, not service credentials. Budget space for the dump, trial store,
binary and retained generations. A trusted local owner and no other writers
are required; checksums are not signatures.

An optional `signal` or `timeoutMs` (default one hour) requests cancellation,
not unconditional release: wait for child close and outstanding native work.
Never race maintenance with a timer that reopens the store.

| Condition | Result and recovery |
| --- | --- |
| Pin, binding, export, disk write, readback or trial import fails | Reject before publication. Owner keeps the prior generation and attempts strict reopen. |
| Trial witness matches | Open source and trial separately with pinned private engines, without bootstrap. [Verify full logical identity](private-restore-identity.md) and close both before publication. Even a single missing or changed row rejects the candidate. |
| Comparison succeeds | Rename the private generation under `backups/` next to Rocks, sync the directory, then retire only older intact generations for the same binding and scope. |
| Interruption or cleanup error | A complete generation may already be visible. Inspect private `.offline-*` scratch and damaged entries offline; neither counts toward retention. No automatic scavenging. |
| Restore requested | `restoreBackup(generationPath, absentRocksPath, { cli, namespace, database, binding })` checks manifest and dump against an independently trusted binding, imports a verified copy under a private parent and checks its witness. It refuses existing destinations and removes a new one on witness failure. No comparison to a later source, binding rewrite or cutover. |

## Opt-in schedule (private rehearsals only)

**Off by default.** Do not enable this on an installed service. In a disposable
[private embedded service](storage-binding.md#private-qualification-only), set
all three environment variables before starting the process:

- `RUNIR_PRIVATE_BACKUP_CLI`: normalized absolute path to the pinned 3.3.5
  executable above. The snapshot, checksum and version checks run at each backup.
- `RUNIR_PRIVATE_BACKUP_INTERVAL_MS`: decimal milliseconds, `60000` through
  `2147483647` inclusive (for example `86400000` for a daily interval).
- `RUNIR_PRIVATE_BACKUP_RETAIN`: positive decimal safe integer, including the
  new generation (for example `3`). Use digits without leading zeros.

External owners ignore the settings. Missing all three creates no timer;
partial or invalid syntax produces a fixed warning and disables scheduling.
After strict startup readiness, the service registers one unref'd timer outside
startup admission. The first attempt waits a full interval. Ticks during a
handoff are skipped, not queued. There is no catch-up on restart.

Budget **service downtime** for the whole handoff. The scheduler allows 30 s
for drain. The one-hour cancellation request starts inside CLI preparation,
not at admission closure. Neither bounds total downtime: outstanding I/O,
native comparisons and strict readiness can take longer. On timeout or export
failure the service reports a fixed warning without paths or raw errors and
retries at the next tick only if admission has resumed. Failed reopen leaves
`/ready` at 503 and stops the schedule. Investigate offline; do not switch modes.

To roll back scheduling, stop the disposable service gracefully, remove all
three settings and restart with the **same** home, mode and binding. SIGTERM
or SIGINT stops the timer and requests cancellation of active backup work.
The owner retains its fence through settlement. The normal five-second exit
backstop waits until the active handoff ends; a previously failed reopen does
not disable it. Allow time for settlement rather than forcing termination.
Rollback does not remove any generation or restore data.

## Interrupted handoff

The embedded owner exclusively creates the empty `offline-active` directory
under `.runir-storage` **before** dispatching any offline work. It removes it
only on callback settlement, including child close on error. If the owner dies,
its lock can be available while a CLI is still running. Startup checks for the
marker *after* taking the lock and refuses with `storage_handoff_interrupted`
*before* opening Rocks, even after the child exits. No PID or age can clear it.

For recovery, keep automatic starts disabled. Establish exclusive offline
access and prove all prior service and CLI processes have exited (if uncertain,
keep starts disabled across a host reboot). Never signal a PID from `owner.lock`
or remove the lock. Check the original binding against its trusted copy, the
store location and `CURRENT`; preserve backups and scratch for inspection.
Only then remove **just the empty** `.runir-storage/offline-active` with
`rmdir` and restart normally. Stop on any ambiguity, unexpected entry, witness
failure or failed readiness. Do not initialize a new store or switch modes.

## Disposable verification · 14 December 2026

With root development dependencies installed, the above runtime and the
private pins in the npm cache (SDK 2.2.2, adapter 3.2.0, native 3.3.5):

```sh
node_modules/.bin/vitest run src/__tests__/private-backup-scheduler.test.ts src/__tests__/graceful-shutdown.test.ts test/private-backup.test.ts
node --import tsx/esm scripts/check-private-backup.mjs /absolute/path/to/surreal
```

The script installs only in a disposable `.styrir/tmp` fixture using npm
offline. The 78,457-byte synthetic dump compared 42 tables, 84 indexes and
three rows. One run in milliseconds: drain/close 20, preparation including
pin checks 4,207, export 968, readback 125, trial import and witness 1,477,
identity 184, publication/rotation 10, cleanup 14, reopen/strict readiness
184. Admission closure through readiness took 7,188 ms (15 s small-fixture
budget; synthetic embedder). These are observations, not a production bound.

A false executable and wrong trial witness failed. With `retain: 1`, deleting
or changing a trial record without changing its witness left just the original
backup, which restored again. A wrong restore witness left no destination.
Bypassing comparison made the ordinary rotation test publish instead of
rejecting. A real pinned export blocked on a FIFO outlived SIGKILL of the
owner. Restart was refused during export and after EOF; explicit marker
recovery reopened the original fixture.

The ordinary scheduler tests use a captured timer context, simulated native
engine and controlled export settlement. Moving registration inside startup
admission made the timer-context query fail with `storage_unavailable`.
Removing the shutdown handoff wait forced exit before the exporter settled.
A separate disposable smoke with the private pins, synthetic embeddings,
loopback port 0 and a manually fired registered callback observed `/ready`
200 → 503 → 200, one published generation despite a concurrent tick, and the
original synthetic row after reopen (5,153 ms including probes on one run).
This does not qualify production scheduling, large or private legacy stores,
replay or excerpts.
