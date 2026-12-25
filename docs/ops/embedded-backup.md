# When an embedded backup does not publish

The [native check results](evidence/embedded-backup.txt) cover the service at
`50d2799f`. They include the commands, exit codes, source tree IDs and two
controls. The coordinator fixed a separate failure after a successful copy
by skipping incomplete directories in a pruning script outside this repository.

## The service ran out of time waiting for work to finish

Scheduled and manual runs reported `storage_drain_timeout` after 30 seconds.
[ServiceWork.drain](../../src/storage/service-work.ts) stops admitting work,
then waits for requests and background work it already admitted. New hooks
receive HTTP 503 during that wait. Steady arrivals alone cannot prolong it.
The reports do not identify which earlier job was still active.

[The traffic check](../../scripts/check-private-backup.mjs) holds a capture
request open while reading its body. It sends a recall every 100 ms after
the previous response and releases the capture only when a recall succeeds.
The check uses a 500 ms drain to exercise the timeout. With the previous
service, the first timeout ended the backup. With the fix, the service
accepted recalls between attempts and published a verified backup.

[runPrivateBackup](../../src/app/maintenance.ts) waits one drain interval
with admission open and retries once. With the scheduled 30-second interval,
the second drain starts about a minute after the first. If that drain also
times out, the [scheduler check](../../src/__tests__/private-backup-scheduler.test.ts)
verifies the engine stays open and requests can resume.

## Import lost the database's record of field checks

The first backup after a restart reported `restore_identity:schema_mismatch`.
To isolate it, we populated one row using the [project state schema](../../src/storage/surreal/project-state-store.ts)
from `eca19448`, reopened the store, applied the current schema and waited
for native validation. We set `focus_memory_id` and used the embedded SDK
to export and import into a fresh store without the backup restore step.

The row, field definitions and indexes matched. Only
`project_state.migrations.guaranteed` differed. The source listed the four
new focus and progress references. The raw import listed none.
[The identity check](../../scripts/private-restore-identity.mjs) rejected it.

[Backup and restore](../../src/storage/private-backup.ts) now carry the
verified table and field names in the bounded manifest. After import,
a temporary assertion change in one transaction asks SurrealDB to validate
the rows again. The restore waits for the database to confirm every field.
Verification fails closed for fields with existing assertions or names
outside the supported identifier syntax. Older manifests without this
entry still restore without claiming any extra guarantees.

The upgrade check starts with a populated minimal schema, restarts on the
current one and checks both trial publication and a separate restore.
Before publishing, the service still compares typed rows and the catalog,
including field guarantees. It ignores only the local migration generation
counter in the table metadata.
[Failure checks](../../test/private-backup.test.ts) cover failed validation,
changed or missing rows, preservation of the last backup and cleanup of a
failed restore.

Both native checks use synthetic data, temporary homes and a local embedding
stub. Hooks run in process with no listener. Neither check uses owner storage,
port 7700 or a paid model. These results do not establish live recovery.
