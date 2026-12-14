# Private offline restore identity (B3c)

For the B3 restore rehearsal (vk-4458), supply two **already open**, trusted
private SDK handles to `scripts/private-restore-identity.mjs`. The caller owns
both lifetimes. Use distinct isolated SurrealKV directories, the pinned private
engine (SDK 2.2.2, adapter 3.2.0, native 4.1.0), unrestricted reads and the
intended namespace/database on each. Keep writers, migrations, jobs and schema
changes stopped throughout. Verify the source is the intended offline fixture
and the destination is the fresh restore before calling. The verifier checks
engine versions and rejects the same handle, not aliases, permissions or path
provenance. Do not pass a live client, service wrapper or endpoint.

```js
import { verifyRestoreIdentity } from "./scripts/private-restore-identity.mjs";

// Inside the offline harness, before any bootstrap, replay or repair:
const report = await verifyRestoreIdentity(original, restored, 128);
// Only success returns { equivalent: true, tables, indexes, rows } (totals).
```

A rejection (`restore_identity:*`) means **no equivalence**. Stop the gate;
do not publish the candidate or continue to replay on a failed comparison.
Do not log query results, SQL, handles or SDK errors. The verifier returns no
names, IDs, values or digests. It neither opens nor closes either store.
An optional fourth argument, `signal`, requests cooperative cancellation
between tables, indexes and page reads. Cancellation rejects with the
caller's abort reason, not an equivalence report. Await settlement before
closing either handle: cancellation does not interrupt an SDK read.

- Compares complete database and per-table `INFO` definitions as rendered by
  4.1.0 (not hidden secrets or physical state), including empty tables. Refuses
  a database with no tables or identifiers requiring backtick/backslash escapes.
  Each declared index on both sides must report `ready` with zero pending.
  Exclude only the table-local `migrations.generation` counter from the
  catalog digest. Replaying equivalent DDL changes this counter. Compare
  the migration entries and guarantees as well as field and index definitions.
  Background compaction and build counters need not match.
- Counts each table independently, scans forward in exclusive record-key
  ranges of 1–512 rows (default 128), checks each page against the count and
  requires a final empty read. Compares typed CBOR keys and SHA-256 of base64
  of the engine's full CBOR row, including its ID. Engine-side encoding sorts
  object keys and preserves array order, record links and nanosecond dates.
  No JSON conversion, SDK number coercion or whole-table buffer is involved.

## Disposable verification

Run `node scripts/check-private-restore.mjs` from the repository root on
Darwin arm64 / Node 26.13.1 with the pinned packages in the npm cache (offline). This opt-in script installs the
private dependencies only under temporary `.styrir/tmp` storage (BSL 1.1;
no redistribution). It takes no input paths. The small synthetic SurrealKV
export/import and reopen passed with two tables, two indexes and four rows
at page sizes one and two. It refused link-to-text, integer-to-float,
one-nanosecond, vector, ID type, count, field, index and empty-table changes,
plus injected pending-index, truncated-read and SDK-error cases.
Each pair starts one page per handle, including the empty end probe.
An injected rejection on either side waited for a delayed peer read before
returning. Substituting a fail-fast Promise.all join failed the peer-settled
assertion. Abort is cooperative between pairs, not native query interruption. The fixture's
in-memory SQL export is **not** a large backup path. See the separate
[streaming scale rehearsal](private-offline-backup.md#synthetic-scale)
for synthetic restore and readiness, and [private recovery qualification](private-recovery-qualification.md)
for the isolated legacy replay and excerpt checks.
