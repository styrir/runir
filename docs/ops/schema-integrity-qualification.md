# Schema integrity qualification · 14 December 2026

## Diagnosis

Separate delete and create statements could lose a watermark or store several offsets for one session. Matching a turn by tenant and content alone could promote a fact with different project or path metadata. The graph allowed mentions with missing destinations. One inactive memory pointed to its own doubly formatted record ID.

## Checks

The production code and [repair transaction](../../scripts/repair-schema-integrity.surql) are from revision `8098a204`. The rehearsal used a full logical backup labelled `20261214T132528Z` restored into a separate local SurrealDB 3.1.4 RocksDB process, namespace and database `study`. No source text, identifiers or credentials are included here.

- In an initial isolated rehearsal, running the watermark initializer twice preserved the highest offset and latest timestamp at that offset for all 721 keys. A simultaneous first-insert test exposed a RocksDB transaction conflict. After adding bounded retries, 30 fresh keys each received five simultaneous writes with offsets 10, 20, 3, 4 and 12. All 150 calls completed and every key had one row at offset 20.
- A separate 3.1.4 test server ran the schema migration, source turn, source lookup, privacy scrub, edge reassignment and phantom supersession suites. All 18 cases ran with no skips. These include first writes on an uninitialized client, out-of-order counts, tenant isolation, incompatible stored metadata, rejection of missing endpoints and a synthetic repair replay.
- The four-mode synthetic turn-by-turn replay passed 496 turns across 16 scenarios. It used fixture extraction and synthetic embeddings. The restore check below used persisted data.

### Full restore and repeatability

A second, fresh import of the complete backup contained 43 tables and 272,369 rows before any repair. The uncompressed logical export had SHA-256 `fcca7c20bd9031bce5df56dc509b647f3d0243628724c92ebc57085d9d766ca6`. Both runs of the offline transaction completed with successful statement and commit responses.

| Affected rows | First run | Second run |
|---|---:|---:|
| Unavailable primary links (33 incompatible, 16 pending without turns) | 49 | 0 |
| Unavailable evidence links | 121 | 0 |
| Removed orphan mentions | 2 | 0 |
| Cleared self-references on inactive rows | 1 | 0 |

Afterward, both strict application preflights passed all 34 checks with an isolated API key and no embedding provider probe. Watermarks went from 732 rows to 721 distinct pairs. A per-key comparison confirmed all surviving offsets and timestamps. Table metadata reported `DEFINE INDEX idx_sw_key_user ON session_watermarks FIELDS session_key, user_id UNIQUE`. The graph retained 101,205 edges. A separate post-repair scan found zero incompatible primary and evidence links, pending facts without turns, malformed self-links or orphan semiote destinations.

## Installed state and operator boundary

The operator requested verification on a restored copy and deferred live changes until deployment. No service installation, live repair, production restart or flag change was performed. The [deployment procedure](local-launchd-service.md#schema-integrity-repair-during-deployment) requires a fresh backup, an empty spool and stopped writers. Do not mix the old and new watermark writers.

## Limits

The offline repair handles the observed project and path mismatches and pending links without a stored turn. It preserves identity metadata, does not recreate source text and does not change retention. The reader continues to enforce tenant, team, session, scope and integrity checks even for records outside the repair predicates. The concurrency check covers stored offsets, not exactly-once processing of simultaneous session-end requests. Transaction conflict detection was exercised on 3.1.4. Other error formats are not qualified.
