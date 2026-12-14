# Private offline backup rehearsal

`src/storage/private-backup.ts` is an internal operation, not a command, scheduler
or deployment change. The caller must exclusively own the private storage tree,
close Rocks and await `backupClosedStore(rocks, options)` under the maintenance
fence. Supply absolute canonical paths, an absolute `cli` path, the bound
`namespace` and `database`, and a positive `retain` (including this generation).
An optional `signal` or `timeoutMs` (default one hour) requests cancellation;
the operation waits for child close even on stream errors. Do not release the
fence on a separate timer. After a hard owner kill check for an orphaned CLI
before touching files. The primitives assume a trusted local owner and no other
writers to the private directories; a checksum is not a signature.

The executable is copied into private scratch and checked against the B1
Darwin arm64 binary SHA-256 and exact 3.3.5 version before database use.
No CLI is bundled or fetched. The child gets a scratch home and temp directory,
not service credentials. Budget space for the dump, a trial Rocks store, the
binary and retained generations. Existing backups are not scratch space.

| Condition | Result and recovery |
| --- | --- |
| Pin, source binding, export, disk write, readback or trial restore fails | Operation rejects before publication. Caller keeps the last good generation and handles reopen. |
| Trial succeeds | Rename the private generation under `backups/` next to Rocks, sync the directory, then retire only older intact generations for the same binding and scope. |
| Process interrupted or cleanup fails | A complete generation may already be visible. Inspect private `.offline-*` scratch and damaged entries offline; neither counts toward retention. No automatic scavenging of unknown files. |
| Restore requested | `restoreBackup(generationPath, absentRocksPath, { cli, namespace, database, binding })` checks the exact manifest and dump against an independently trusted binding and imports a verified copy under a private parent. Existing destinations are refused. No binding rewrite or cutover. |

Keep a separate trusted copy of `binding.json` as described in
[storage binding](storage-binding.md). The trial and restore check the exact
`runir_binding:owner` witness, not corpus completeness or service readiness.

## Disposable verification · 14 December 2026

On Darwin arm64, Node 26.13.1 with root development dependencies installed:

```sh
node_modules/.bin/vitest run test/private-backup.test.ts
node --import tsx/esm scripts/check-private-backup.mjs /absolute/path/to/surreal
```

Both fault cases passed. Accepting a signalled exit instead published seven
partial bytes; removing the rotation digest check deleted a same-length damaged
generation. Both deliberate changes failed the tests and were reverted.
The real CLI rehearsal used a synthetic two-record Rocks store. It rejected a
version-spoofing executable, restored the sample record, rejected a changed
source witness during trial import and restored the prior generation again.
One 722-byte run measured 2,647 ms export, 8 ms manifest and disk verification,
4,284 ms trial import including witness query. These are separate intervals
inside the maintenance window, not a downtime estimate. Large-store recovery,
full data and index equivalence, readiness, scheduling and downtime limits
remain unqualified. No live service or operator data is required.
