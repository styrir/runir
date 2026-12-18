# Private offline backup rehearsal

`runPrivateBackup({ cli, retain }, drainMs)` in `src/app/maintenance.ts` is an
internal one-shot operation. It runs `backupClosedStore` only inside the
[embedded owner's offline handoff](storage-binding.md#private-offline-handoff).
Only the opt-in private scheduler and isolated rehearsals invoke it, not a
route or public command. The owner closes admission,
drains work, checks the binding, closes SurrealKV and keeps its Darwin lock.
While the store is closed it takes a private file copy, verifying each size
and SHA-256 against the closed original. It rejects links and special files.
This is not a hot filesystem copy or a guarantee of copy-on-write support.

The owner reopens the original, checks the witness and runs strict readiness
**before** exporting the copy. Later writes belong to a future generation.
Failure to reopen takes precedence over the backup result. The backup keeps
the lock, interruption marker and maintenance slot through cleanup, even
while the service accepts normal queries. Do not equate readiness with
publication. See [recovery qualification](private-recovery-qualification.md).

Use **Darwin arm64 and exactly Node 26.15.1** (`unsupported_backup_cli` for an
unsupported runtime or invalid CLI path). Supply a canonical absolute path
to the [4.1.0 executable](https://download.surrealdb.com/v4.1.0/surreal-v4.1.0.darwin-arm64.tgz), positive `retain` including the new copy, and a positive
drain deadline in milliseconds. The operation checks a private snapshot of
the executable (`backup_cli_checksum` on SHA-256 mismatch), then verifies
4.1.0. Nothing is bundled or fetched. The child gets a scratch home and temp
directory, not service credentials. Budget space for a full physical copy, dump, trial store,
binary and retained generations. A trusted local owner and no other writers
are required; checksums are not signatures.

An optional `signal` or `timeoutMs` (default one hour) requests cancellation,
not unconditional release: wait for child close and outstanding native work.
Never race maintenance with a timer that reopens the store.

| Condition | Result and recovery |
| --- | --- |
| Pin, binding, export, disk write, readback or trial import fails | Reject before publication. Keep the prior generation. Attempt strict reopen if not already resumed. |
| Trial witness matches | Open frozen copy and trial separately with pinned private engines, without bootstrap. [Verify full logical identity](private-restore-identity.md) and close both before publication. Even a single missing or changed row rejects the candidate. |
| Comparison succeeds | Rename the private generation under `backups/` next to SurrealKV, sync the directory, then retire only older intact generations for the same binding and scope. |
| Interruption or cleanup error | A complete generation may already be visible. Inspect private `.offline-*` scratch and damaged entries offline; neither counts toward retention. No automatic scavenging. |
| Restore requested | `restoreBackup(generationPath, absentKvPath, { cli, namespace, database, binding })` checks manifest and dump against an independently trusted binding, imports a verified copy under a private parent and checks its witness. It refuses existing destinations and removes a new one on witness failure. No comparison to a later source, binding rewrite or cutover. |

## Opt-in schedule (private rehearsals only)

**Off by default.** Do not enable this on an installed service. In a disposable
[private embedded service](storage-binding.md#private-qualification-only), set
all three environment variables before starting the process:

- `RUNIR_PRIVATE_BACKUP_CLI`: normalized absolute path to the pinned 4.1.0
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

Measure **service downtime** from admission closure through strict readiness
(`downtimeMs`), not through publication and cleanup (`totalMs`). Verification
still competes for resources after reopen. The scheduler allows 30 s
for drain. The one-hour cancellation request starts inside CLI preparation,
not at admission closure. Neither bounds total downtime: outstanding I/O,
snapshot checks and strict readiness can take longer. On timeout or export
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
*before* opening SurrealKV, even after the child exits. No PID or age can clear it.

**Preserve the original store.** A killed owner may already have resumed
admission while exporting the frozen copy or checking the trial. The original
`kv/` can contain acknowledged writes newer than even a complete generation.
Never replace it with a snapshot, trial or dump to clear an interruption.

1. Disable automatic starts and scheduling. Establish exclusive offline
   access. Check the process table and open files for the service and all
   children, including orphaned export, import and SQL processes using the
   staged executable or scratch. An available lock or a missing parent proves
   too little. If exit is uncertain, keep starts disabled across a host reboot
   and recheck. Never signal a PID from `owner.lock` or remove the lock.
2. Verify the original binding against its trusted copy, the store location
   and the numbered files under `manifest/`. Preserve all generations. Keep `backups/.offline-*` private
   for inspection. Each directory may hold a full snapshot, pending dump
   and trial database. Keep them out of logs, shared folders and support
   bundles. Stop on unexpected entries, links, ownership or permissions.
3. Only after these checks, remove **just the original empty**
   `.runir-storage/offline-active` with `rmdir`. Stop if the marker was
   replaced or its identity is uncertain. Restart with the same home, mode
   and binding. Require the original witness, strict readiness and any known
   post-snapshot writes. On failure stop and investigate offline. Do not
   initialize a new store or switch modes.
4. Once recovery is verified and inspection is complete, dispose of scratch
   under exclusive offline access. Recheck that no process uses it. Identify
   the exact owner-only directory from the interrupted run under the verified
   backup root. Remove only its inspected files and empty directories, without
   following links or using wildcards. Leave ambiguous entries private for
   investigation.

## Disposable verification · 14 December 2026

With root development dependencies installed, the above runtime and the
private pins in the npm cache (SDK 2.2.2, adapter 3.2.0, native 4.1.0):

```sh
node_modules/.bin/vitest run src/__tests__/private-backup-scheduler.test.ts src/__tests__/graceful-shutdown.test.ts test/private-backup.test.ts
node --import tsx/esm scripts/check-private-backup.mjs /absolute/path/to/surreal
```

The script installs only in a disposable `.styrir/tmp` fixture using npm
offline. Verify the [published archive checksum](https://download.surrealdb.com/v4.1.0/surreal-v4.1.0.darwin-arm64.txt)
before extracting. The archive SHA-256 is `41c19319278cbf6931556e78339f9968809995d06d37758befa7a53a43cbbf29`.
The extracted executable SHA-256 is `b0478f7812f8fc1aeab56fef38d519bdc85ff44303859c258715f241f1246b0a`.

On 4.1.0 the small fixture matched 42 tables, 84 indexes and three rows.
Admission resumed in 9.47 seconds. The first backup took 42.31 seconds
including trial restore. The complete run rejected a changed CLI, witness,
missing and changed rows, kept the last good copy, and refused restart during
an interrupted export. Under concurrent load the original 180-second watchdog
killed the multi-import fault suite. The rerun used a ten-minute watchdog
for those seven imports and retained the 15-second admission limit.

### Historical 3.x measurements

The 78,457-byte synthetic dump compared 42 tables, 84 indexes and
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

## Synthetic scale

**Historical full-pause measurements.** The current command tests snapshot
downtime separately from total duration and verifies that the owner can
read during cancellation. See the [current results](private-recovery-qualification.md).
Scheduling remains disabled by default. The original
sequential run below exited nonzero with `downtime_over_budget`.

### Paired-page reruns · 14 December 2026

Same host, pins, fixture, command and 60 s admission-to-readiness target.
One page per independent handle runs concurrently; both must settle before
another pair or engine close. No change to publication, verification of
prior generations or retirement. Milliseconds rounded:

| Measurement | Run 1 | Run 2 |
| --- | ---: | ---: |
| Initial downtime | 40,332 | 40,178 |
| Rotation downtime | 42,185 | 41,638 |
| Rotation identity (included) | 13,554 | 13,135 |
| Rotation publication (included) | 1,684 | 1,628 |
| Abort to ready | 456 | 875 |
| Separate fresh restore | 21,600 | 36,868 |
| Open and compare | 13,039 | 14,710 |
| Strict readiness | 147 | 599 |

Both 2,148,190,142-byte exports per run matched all 16,386 rows in 42
tables with 84 ready indexes. Fresh comparisons matched too, with 35
readiness checks passing. Both aborts stopped after two payload page
reads, closed both engines before reopen and kept the verified rotation.
Minimum free space was 64.23 and 62.49 GiB (rounded down); owner peak RSS
was 9,344,400 and 6,659,904 KiB, excluding children. Allow for overlapping
page memory. Publication and import times varied too, so do not attribute
the whole downtime reduction to concurrency or treat this as a hard bound.

### Original sequential baseline and reproduction

Run from the root with the same runtime, cached pins and staged B1 CLI as
above. The opt-in mode takes **no data or endpoint argument**:

```sh
node --import tsx/esm scripts/check-private-backup.mjs /absolute/path/to/surreal --scale
```

The target declared before measurement was **60 s total downtime per
handoff**, from closing admission through strict readiness, not a CLI
timeout. The script runs an initial backup, rotates it with `retain: 1`,
cancels the next backup during identity and restores the survivor to an
absent directory. It checks the budget after recovery so an overrun still
yields restore evidence. A failed gate blocks scheduling.

Use a quiet volume. Below 55 GiB available the harness refuses setup.
During generation and recovery it checks space before each insert batch
and every 250 ms, requesting cancellation at or below 43 GiB (8 GiB
margin above the 35 GiB reserve) or on a sampling error. The 15-minute
run signal is also cooperative. These are not disk reservations or hard
wall-clock bounds: a native call can delay cancellation. On ordinary
failure the supervisor waits for child exit and removes its unique
fixture, not other scratch. Simulated 54 GiB refused admission; an injected
43 GiB reading during generation aborted and left no fixture. Do not
kill the supervisor to stop a run.

**14 December 2026, Darwin arm64, 64 GiB RAM.** In an otherwise fresh
embedded store with synthetic embeddings, 16,384 rows of 128 KiB repeated
ASCII in 32-row batches took 3.31 s to generate. Each logical export was
2,148,190,142 bytes (>2 GiB). The content compresses well; this tests the
streaming path, not physical store size or a typical workload.

| Downtime phase (ms, rounded) | Initial | Rotation |
| --- | ---: | ---: |
| Drain and close | 215 | 9 |
| Preparation and pin checks | 2983 | 2958 |
| Export | 8133 | 8499 |
| Readback | 1327 | 1381 |
| Trial import and witness | 13878 | 16776 |
| Full identity | 24190 | 26583 |
| Publish and retire | 16 | 5958 |
| Cleanup | 13 | 37 |
| Reopen and strict readiness | 189 | 186 |
| **Total** | **50945** | **62388** |

Before cooperative cancellation the interrupt probe requested abort after
one pair of payload pages but read 256 further pages, taking 21.46 s to
return. With the signal passed through, no next page started. Both engines
finished closing before reopen. The source returned ready in 542 ms
from abort (37,887 ms total); only the prior verified generation remained.

The separate fresh restore took 23,708 ms. Opening both stores and
comparing took 26,044 ms. All 35 strict readiness checks then passed
in 151 ms. Both trials and the fresh comparison matched 42 tables,
84 ready indexes and 16,386 rows, including typed IDs and full row digests
in 128-row pages, before running readiness against the restored store.
Available space started at 70.26 GiB and sampled no lower than 65.13 GiB;
the owner's peak RSS was 7,757,040 KiB (not combined process memory).
These observations do not authorize scheduling or qualify private data,
replay, excerpts or unattended recovery.
