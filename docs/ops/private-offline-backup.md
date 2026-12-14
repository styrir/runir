# Private offline backup rehearsal

`runPrivateBackup({ cli, retain }, drainMs)` in `src/app/maintenance.ts` is an
internal one-shot operation. It runs `backupClosedStore` only inside the
[embedded owner's offline handoff](storage-binding.md#private-offline-handoff).
No route, scheduler or public command invokes it. The owner closes admission,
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
node_modules/.bin/vitest run test/private-backup.test.ts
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

## Synthetic scale

**Scheduling blocked.** Rotation took **62.388 s**, 2.388 s over the
predeclared target. The scale command exited nonzero with
`downtime_over_budget`. Investigate taking verification and retirement of
the prior generation off the admission-critical path, preserving exclusive
ownership and last-good recovery. Repeat the gate before scheduling; the
faster initial backup alone is not sufficient.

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
