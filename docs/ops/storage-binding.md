# Service storage binding

Service startup owns `~/.runir-storage` (one private directory per service home,
mode 0700). Keep the service home stable and persistent. Back up `binding.json`
(mode 0600) with the store. It holds a mode, target digest and random witness,
not credentials. Do not copy `.env` as a binding or delete a binding to switch
modes. Restore the original home, exact URL, namespace and database on mismatch.
A partial first boot, missing store, unknown identity or conflicting configuration
requires recovery before startup; never empty the directory to bypass a refusal.

Existing `SURREAL_*` connections use the external SDK, without an embedded
addon. With neither a binding nor legacy settings startup stops unless a fresh
installation is explicitly confirmed (`RUNIR_CONFIRM_FRESH=1` plus
`RUNIR_STORAGE_MODE=external`, first boot only). First external startup needs
schema rights to create `runir_binding:owner`. An existing witness table stops
a second unbound home before local initialization. To join intentionally, stop
the destination, independently verify the trusted source's external target and
witness against the intended database, then create the destination's **absent**
private directory and transfer only the verified `binding.json` with exclusive
creation and owner-only permissions. Configure credentials separately. Never
overwrite an existing identity. The next boot verifies the target and witness.

## Private qualification only

`node scripts/check-private-owner.mjs` requires an ordinary external-only
`npm ci`, cached private npm pins, Darwin arm64 and Node 26.13.1. It installs the separate
private SDK 2.2.2, adapter 3.2.0 and native 3.3.5 (BSL 1.1; no redistribution)
in disposable storage, not the product lock. Only the private rehearsal sets
`RUNIR_PRIVATE_EMBEDDED=1` and first-boot `RUNIR_STORAGE_MODE=embedded` with
`RUNIR_CONFIRM_FRESH=1`. Keep all `SURREAL_*` and `RUNIR_TEST_NS` settings
absent. No fresh default, deployment or migration is authorized.

The rehearsal passed on this target: a second process was refused while a
transaction held an acknowledged uncommitted update. After SIGKILL, startup
reacquired the Darwin lock despite the stale PID, ran shared preflight and
migrations, observed both committed values and retrieved the committed BM25
hit. A replaced witness and then missing RocksDB CURRENT each stopped startup.
The PID is diagnostic only. Never remove the lock or open live files from an
adapter or maintenance command.

### Private offline handoff

`src/app/maintenance.ts` exposes `runOfflineMaintenance(operation, drainMs)`
only to trusted service code. The [private backup scheduler](private-offline-backup.md#opt-in-schedule-private-rehearsals-only)
is disabled by default. No route or public CLI invokes it.
The embedded owner stops admitting work, reports `/ready` unavailable and
waits up to `drainMs` for active requests, jobs and database statements. Work
that outlives a request (including the losing side of a query timeout) must be
registered with `retainWork`; independent timer callbacks need fresh admission.
A drain timeout leaves the session open and restores admission. A failed close
stops the handoff and leaves the service unavailable.

The callback receives the absolute path of the **closed** store. It must not
replace the store or binding and must await all offline users, including child
exit on failure. The owner's Darwin lock stays held across the entire handoff.
After callback success or failure, the service opens the pinned location, checks
the original witness and runs strict deployment preflight (including the
embedder) before resuming. Failure here takes precedence over the callback
result and leaves admission closed until operator recovery. No fallback or
fresh initialization is attempted. Normal shutdown waits for an active
handoff; forced process death is not a graceful shutdown.

The private backup path alone can request this same strict reopen early,
after copying and checking the closed store. It exports and compares only
that frozen copy. The marker and exclusive maintenance slot remain until
the backup settles. Generic offline callbacks receive no resume capability.

The same private rehearsal checks the drain with a held request and background
write, independent query and transaction, scheduler catch-up and tick,
source-spool drain and an authorized `/context` read paused during embedding. A competing service process is refused while a separate
native reader opens the closed store and observes both writes. It also checks
concurrent maintenance, timeout without close, failed close and callback,
shutdown during handoff, blocked admission through provider verification, and
fail-closed handling of a missing CURRENT, changed witness or failed preflight.
All storage is disposable; the embedder probe is synthetic. This does not
qualify an exporter, backup or restore.
