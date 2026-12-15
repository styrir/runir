# Local embedded cutover qualification · 15 December 2026

One Apple silicon installation moved from an external SurrealDB 3.1.4
database to the [4.1.0 source release](storage-binding.md) at `afdb799`,
with native Node 26.13.1, SDK 2.2.2 and SurrealKV. This was a logical
export and restore into a new service home. The old physical store stayed
with the original engine. No other namespace moved.

## Data and recovery

- Replayed the capture journal read-only before and after stopping writers.
  Both reads showed zero pending turns. Preserved the journal, service and
  backup launch settings, original wrapper and fresh logical export in a
  private rollback directory.
- Compared counts and sorted per-row SHA-256 digests of engine-encoded CBOR
  across all 43 source tables and 281,309 records. No differences before
  repair. The import copy added only the two missing parent definitions for
  `memories.payload` and `staleness_backlog.facts.*`. The new binding lives
  in its own table outside this comparison.
- On the restored copy, the [offline repair](../../scripts/repair-schema-integrity.surql)
  marked 49 primary and 131 evidence links unavailable, removed two orphan
  edges and cleared one self-reference. Repeating the repair changed nothing.
  Startup reduced 732 watermarks to 721 unique pairs. Checked every survivor
  against the largest source count and latest timestamp at that count.
  Verified 44 tables, 86 ready indexes and 281,297 rows including the witness.
- A long interruption during the staged backup exceeded its one-hour limit.
  That attempt published nothing. Before switching, repeated the source
  fingerprints and journal comparison, confirmed no change, stopped the
  staged owner and verified all 18 files in a closed-store recovery copy.
  Total service unavailability was approximately 6 h 35 min by wall clock.
  Do not use the import time alone to estimate an outage.

## Client and owner checks

The isolated four-mode replay passed all 16 scenarios and 496 turns on a
disposable 4.1.0 server with synthetic embeddings. Separately, the production
recall client used the configured local embedding provider and four fixed
requests on the old service, an isolated candidate endpoint, the live
embedded service and the restarted service. The ordered top five matched
on every request. Eight source excerpts became ten. All ten matched
authenticated source turns in the original database. Four wrong-user
lookups returned no source turns. The rendered text differed. These probes
do not establish identical ranking for all queries.

The launch agent retained the loopback endpoint, authentication, tenant,
ranking configuration and original source spool. The active process held
the SurrealKV lock and loaded the native addon without a connection to the
legacy server. After a graceful restart the new listener PID matched both
launchd and the owner lock. The binding was byte-identical. All 35 readiness
checks passed, authorized health succeeded and missing authorization returned
401. The external server remains available for unrelated databases.

## Scheduled backups and rollback

This installation keeps the six-hour launchd schedule. A machine-local
client requests a one-shot backup from the owner over a private Unix socket
inside the owner-only storage root. It does not open database files directly
or enable the private in-process timer. The job inhibits idle sleep while
running. Two verified generations stay beside the store and the archive
retains up to 30 compressed copies with manifests.

The installed job exited successfully. Its trial restore verified 281,306
rows and 86 indexes after service activity. Admission resumed after 7.742 s.
The compressed archive decompressed to the manifest SHA-256, and the
manifest binding matched the live binding. The next scheduled interval
was not observed during this check.

The embedded store is now authoritative. Stop all writers, preserve the
newest verified generation and reconcile later writes before any rollback.
Do not point clients at the frozen source or let old and new writers run
together. Rehearse a restore in a separate home, compare content and verify
readiness and authenticated recall before switching back.
