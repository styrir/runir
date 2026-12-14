# Private recovery qualification · 14 December 2026

**Private rehearsal only.** No installed timer, change to a running service,
migration, redistribution or default activation. The predeclared limit was
60 seconds **per closure of admission through strict readiness**, including
drain and reopen. A published generation must independently pass the full
restore comparison. The target is not a bound on total backup time.

## SurrealDB 4.1.0 and SurrealKV

The current rehearsal uses Apple silicon, Node 26.13.1, SDK 2.2.2, adapter
3.2.0 and the 4.1.0 engine and [verified CLI](private-offline-backup.md).
Use the isolated procedure below. Never open a 3.x store with the new engine.
The 3.x measurements farther down are historical.

For this one fingerprinted export, `importLegacy` adds the two parent field
definitions required by 4.1.0, `memories.payload` and
`staleness_backlog.facts.*`. It checks the unmodified stream against the
original fingerprint and verifies the transformed SQL against SHA-256
`cf6b3e852b58c71e8744e805ea056092312601088ee099917f0c9814c2e2f0ba`
before initializing storage. No source file or record is rewritten.
The byte offsets apply only to this fixture.

### Isolated results on 14 December 2026

The 4.1.0 rehearsal used the code staged for `242b2ac`, synthetic embeddings
and the verified offline archive. Import took 132.90 seconds. After repair
and initialization, both trial restores and a separate restore matched 44
tables, 86 ready indexes and 272,357 rows. Both explicit strict readiness
checks passed all 35 probes. Each dump was 978,939,382 bytes.

| Stage | Admission closed | Total time |
| --- | ---: | ---: |
| Initial backup and verification | 46.88 s | 433.73 s |
| Retain-one rotation and verification | 35.02 s | 360.99 s |

Both closures were below the 60-second threshold. Other local tests ran
concurrently. These are individual observations. The separate restore took
169.87 seconds, followed by 18.90 seconds to open and compare the two stores.
Before backup and after restore, the four ordered lexical results
with scores, four ordered hybrid ID lists and nine verified excerpts matched. Eight wrong-user probes returned
zero excerpts. The disposable home was removed.

This compares 4.1.0 before and after recovery. It does not establish ranking
equivalence between 3.x and 4.x or qualify a live cutover.

## Historical 3.3.5 environment and controls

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

Run from a clean checkout of the revision under test. Record `git rev-parse HEAD`
alongside the aggregate output. Use the Darwin runtime, offline npm cache
and checksummed 4.1.0 executable above. The only other inputs are the gzip archive
below and its existing source HMAC key. Supply the key as a single line from
an approved secret reader over a private pipe. Do not export it, type it as
an argument or write it to a file. With the pipe connected to stdin, run

```sh
node --import tsx/esm scripts/check-private-backup.mjs /absolute/path/to/surreal --legacy /absolute/path/to/offline.surql.gz
```

The command has no service endpoint or destination option. It bounds
decompression, checks the staged SQL before initializing storage, and
discards the child processes' diagnostic streams. Only the replay child
receives the pipe. It sets the source key for annotation and clears it
before invoking backup or restore. A failed gate exits nonzero. Discard
partial results even if some counts were printed. After an abrupt process
kill, treat the private scratch directory as sensitive and verify all
children have exited before removing it.

Each replay prints four triples of lexical hits, hybrid hits and verified
excerpts in the query order below. The final matched count requires exact
ordered equality and successful denied lookups. A 60 s overrun fails the
run even if the remaining comparisons pass.

1. Use only a verified offline copy of the [repair fixture](schema-integrity-qualification.md),
   uncompressed SHA-256 `fcca7c20bd9031bce5df56dc509b647f3d0243628724c92ebc57085d9d766ca6`.
   Require 55 GiB available before import. Create a unique private scratch
   home, restrictive umask, cleared environment and disposable embedded owner
   as in the small rehearsal. Initialize only the binding and witness with
   `startStorage()`, close, and drop both fresh-install variables.
2. With the owner stopped, use the staged CLI to import the fingerprinted
   SQL with its verified parent field additions into the disposable SurrealKV directory (main namespace and database).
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

## Historical 3.3.5 legacy results (ms, rounded)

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
Before cutover, qualify end-to-end live replay separately through the actual
client, configured providers, service and rendered recall response. The
offline check uses stored vectors and calls search and annotation directly.

An earlier snapshot run overlapping synthetic load recorded 6,579 / 17,025 ms
downtime and 261,687 / 152,021 ms total. Do not infer a maximum from these
samples. The repeat used the marker held through cleanup. A subsequent fix
only to the marker-creation failure path was exercised separately by the
owner fault test and followed by the synthetic scale run above.
All disposable stores were removed. The measurements do not authorize
installation, live cutover or enabling unattended schedules.

## Automated rehearsal at `6c39a23`

The command above rejected a different gzip fixture before storage
initialization. With the verified archive, import took 216,936 ms. Inventory
and repair matched the procedure, including 49 unavailable primary links,
121 unavailable evidence links, two orphan edges and one self-reference.
Both 978,943,846-byte generations passed full identity. The first backup
overlapped heavy host load. Initial and retain-one admission downtime was
40,268 and 5,027 ms respectively, with totals of 209,529 and 109,346 ms.
Only the second generation remained.

Separate restore took 67,902 ms. Opening and comparing the unbootstrapped
stores took another 18,270 ms. All three comparisons matched 44 tables,
86 ready indexes and 272,357 rows. Both explicit strict preflights passed
35 checks. Replay took 13,942 ms before backup and 7,406 ms after restore.
All four ordered lexical and hybrid results and all nine authenticated
excerpts matched, with zero excerpts across eight wrong-user attempts.
The disposable home was removed. No live service or installed configuration
changed. The separate end-to-end replay gate remains open.
