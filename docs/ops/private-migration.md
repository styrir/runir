# Private migration and rollback rehearsal · 14 December 2026

**No installed change.** The owner accepted a full maintenance window.
This procedure qualifies a dedicated local Darwin arm64 4.1.0 SurrealKV store
with only main/main. No remote, shared, unbound, 3.x physical store or
public distribution is qualified. An unattended upgrade keeps its binding.

## Operator procedure

1. Rehearse on private copies only. Keep an independent verified backup.
   Drain capture and scheduled work, stop all service and database writers
   and disable their restart. Keep them stopped until the decision. The tool
   refuses a busy SurrealKV LOCK and fences new opens throughout the switch.
   It never signals a process by PID. Keep other maintenance tools out.
2. Use the original private HOME, RUNIR_PRIVATE_EMBEDDED=1, configured
   readiness credentials and provider, no SURREAL_* or mode, fresh or test
   namespace overrides. Supply the absolute canonical owner-only SurrealKV
   directory and exact bound loopback URL including port, without credentials.
   Reserve two full copies plus compaction headroom. The tool needs the
   matching external witness and an already migrated, ready schema.
3. In the pinned private tree run `node --import tsx/esm scripts/private-migrate.mjs migrate SOURCE URL`.
   It checks the closed source against a frozen snapshot, runs strict readiness
   on a candidate and compares all rows, types, schema and indexes before
   publishing the binding. Keep the source offline and intact.
4. Before opening the destination, the same command with `rollback` restores
   the original binding. Any file change on either side, even a read-only
   open that changes engine files, can close this window. After success
   restore the original external settings and start the external server first.
5. On interruption preserve both stores. An external binding with migration.json
   blocks startup. Use rollback with the same inputs to finish recovery.
   Never remove a journal to force startup. Without a journal and with the
   unchanged external binding and no `kv` directory, verify the external
   witness before resuming. Inspect interrupted .migrate-* scratch separately.
   After committed writes or any ambiguous state, stop and back up both sides.
   Restore the latest authoritative store into a new isolated location, compare
   IDs, schema and digests, reconcile any divergent writes with the owner,
   then verify readiness and replay before a separately approved cutover.
   Never point the service at a stale copy or copy over a working database.

## Evidence and limits

Use Node 26.13.1 with the [private pins](storage-binding.md#private-qualification-only)
installed flat in a disposable tree, tsx available, and .styrir/tmp present.
Run `node --import tsx/esm scripts/check-private-migration.mjs check CLI` with
the absolute pinned CLI path. The harness stops its owned server and tests
a busy source, unchanged upgrade, failed strict verification, SIGKILL between
renames, pre-open rollback, source drift and a retained write after refusal.

Each mode used the same seed, fixture extraction, synthetic vectors and 20
concurrent capture/recall pairs with five overlapping consolidation sweeps.
Predeclared limits were 8 s p95 for each hook, 30 s maximum sweep and 4 GiB
RSS (Node high-water plus server RSS sampled after each pair). On 4.1.0 embedded
measured 136/215/279 ms and 222,080 KiB, external 61/77/203 ms and 233,072 KiB.
These are in-process route checks, not production throughput or peak server RSS.

### Historical 3.x rehearsal

The [legacy backup](schema-integrity-qualification.md) was imported
to isolated 3.3.5, externally bound, repaired and checked before shutdown.
Migration verified 272,357 rows, 44 tables, 86 indexes and 35 readiness checks
in 25.63 s (3,395,944,448 bytes peak RSS). Rollback took 1.50 s and restored
the original binding byte for byte. Times exclude setup and shutdown.
