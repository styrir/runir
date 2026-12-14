# Private recovery qualification · 14 December 2026

**Private rehearsal only.** No installed timer, change to a running service,
migration, redistribution or default activation. The predeclared limit was
60 seconds **per closure of admission through strict readiness**, including
drain and reopen. A published generation must independently pass the full
restore comparison. The target is not a bound on total backup time.

## Environment and controls

Darwin arm64, Node 26.13.1, private SDK 2.2.2, adapter 3.2.0, native engine and
checksummed CLI 3.3.5. Use the [offline preparation and commands](private-offline-backup.md#disposable-verification--14-december-2026)
including the ordinary tests, the small native run and `--scale`. Also run
`node --import tsx/esm scripts/check-private-owner.mjs` with the pins cached.
No download or network database is needed for those tests.

- The small run resumed in 4,040 ms (6,140 ms total). At export spawn the
  service accepted a write and refused another backup. The marker was still
  present. The live write was visible after completion but absent from the
  three-row restore. Wrong witness, deleted row and same-count corruption
  all failed without retiring the last verified copy.
- The owner test covered a competing opener, held request and job drain,
  failed close, strict reopen failure with unavailable reads, shutdown and
  witness changes. Injecting ENOSPC at marker creation initially left reads
  at 503. With the fix, confirmed marker absence allowed strict reopen and
  both readiness and a committed read returned 200. No callback ran. Killing the separate FIFO rehearsal owner left a surviving
  exporter; restart failed before and after EOF until explicit marker recovery.
- The ordinary tests use a killed exporter and injected ENOSPC, not a full
  host disk. They check child exit and prior bytes, damaged and foreign
  generations, refusal to restore in place and delayed shutdown.
- The 2,148,190,142-byte synthetic snapshot run measured 3,660 / 3,438 ms
  downtime for initial / retain-one rotation (42,736 / 42,824 ms total).
  Both trials and fresh restore matched 16,386 rows, 42 tables, 84 ready
  indexes. Fresh readiness passed 35 checks. During interrupted comparison
  an admitted live count succeeded; cancellation settled in 361 ms with two
  pages started, both readers closed and the last good generation preserved.
  Interrupted downtime was 3,417 ms against the same 60 s limit.
  Minimum sampled free space 60.96 GiB; owner peak RSS 6,140,368 KiB.

## Isolated legacy procedure

1. Use only a verified offline copy of the [repair fixture](schema-integrity-qualification.md),
   uncompressed SHA-256 `fcca7c20bd9031bce5df56dc509b647f3d0243628724c92ebc57085d9d766ca6`.
   Require 55 GiB available before import. Create a unique private scratch
   home, restrictive umask, cleared environment and disposable embedded owner
   as in the small rehearsal. Initialize only the binding and witness with
   `startStorage()`, close, and drop both fresh-install variables.
2. With the owner stopped, use the staged CLI to import the fingerprinted
   SQL into the disposable Rocks directory (main namespace and database).
   Reopen with the existing binding. Count each table before changes:
   43 tables / 272,369 rows plus one witness table and row. Apply
   `scripts/repair-schema-integrity.surql` **only there**, then run strict
   preflight. Use the synthetic 0.1-filled provider probe; this checks the
   database, not embedding quality or external provider availability.
3. Before backup and after separate restore, run `bm25Search` and
   `nativeRrfSearch` for runir, database, memory and project, limit 15,
   same fixture tenant, no recency leg and four fixed stored vectors from
   active rows. Compare ordered lexical IDs and scores and ordered hybrid IDs.
   Pass hybrid selections to `annotateSelectedFacts` in on mode. Supply the
   existing source key in memory only for this check, never to the CLI.
   Compare excerpt objects including text and provenance, excluding the
   random wrapper nonce. Repeat at a different user boundary; expect none.
4. Run two `runPrivateBackup` calls (5 s drain, retain one). Close the owner,
   restore the second generation to an absent sibling directory with trusted
   binding, then compare both quiescent stores before any bootstrap using
   `verifyRestoreIdentity`, page size 128. Require the same report as both
   trials, run strict preflight again and repeat step 3. Remove scratch
   including original, snapshot, restored store and dumps after close.
   Keep only aggregate observations; no excerpts, keys or record IDs.

The fully offline baseline at 181da39 took 138,763 / 148,857 ms, despite a
smaller logical export than the scale fixture. The paired comparisons alone
took 28,103 / 23,843 ms. The snapshot path moves export, trial import,
identity and retirement **after** admission resumes; it does not skip them.

## Legacy results (ms, rounded)

| Phase | First | Rotation |
| --- | ---: | ---: |
| Drain and close | 1,576 | 9 |
| Closed store including pin checks and verified copy | 4,787 | 4,718 |
| Reopen and strict readiness | 180 | 208 |
| **Admission downtime** | **6,543** | **4,934** |
| Export | 8,754 | 8,790 |
| Readback | 643 | 601 |
| Trial import and witness | 67,875 | 91,610 |
| Full identity | 19,299 | 27,327 |
| Publication and retirement | 16 | 923 |
| Cleanup | 91 | 125 |
| **Total** | **103,221** | **134,311** |

Both 978,943,846-byte generations and the separate restore matched 44 tables,
86 ready indexes and 272,357 post-repair rows including typed IDs and canonical
content. Both explicit strict preflights passed all 35 checks. Lexical counts
14/13/15/12, hybrid counts 15/15/15/15 and verified excerpt counts 3/2/2/2.
All four comparisons matched in each category; no wrong-user excerpts.
This is before/after recovery parity on the same engine, not a relevance
study, end-to-end live replay or comparison against another engine version.

An earlier snapshot run overlapping synthetic load recorded 6,579 / 17,025 ms
downtime and 261,687 / 152,021 ms total. Do not infer a maximum from these
samples. The repeat used the marker held through cleanup. A subsequent fix
only to the marker-creation failure path was exercised separately by the
owner fault test and followed by the synthetic scale run above.
All disposable stores were removed. The measurements do not authorize
installation, live cutover or enabling unattended schedules.
