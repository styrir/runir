# Service storage binding

Service startup owns `~/.runir-storage` (one private directory per service home,
mode 0700). Keep the service home stable and persistent. Back up `binding.json`
(mode 0600) with the store. It holds a mode, target digest and random witness,
not credentials. Do not copy `.env` as a binding or delete a binding to switch
modes. Restore the original home, exact URL, namespace and database on mismatch.
A partial first boot, missing store, unknown identity or conflicting configuration
requires recovery before startup; never empty the directory to bypass a refusal.

## Install and maintain

Run from the checkout root with the service stopped. Use a dedicated checkout
and a persistent service account. Set `RUNIR_API_KEY` and configure embeddings
as described in [setup](../../README.md#setup).

| Installation | Command and outcome |
| --- | --- |
| Confirmed new home, macOS arm64, native Node 26.15.1 | `npm run setup -- --fresh` installs the locked app, fetches the embedded SDK and engine through npm, verifies them and binds local SurrealKV. No database daemon or backup utility is installed. |
| Bound embedded home, same runtime | `npm run setup` reinstalls the packages and checks the existing witness. Use `npm start` for normal restarts. |
| Existing external configuration or binding | Keep the exact URL, credentials, namespace, database and home. `npm run setup` installs the JS client without the embedded adapter or native engine. It leaves external data alone. |
| Intel Mac, Linux, Windows, other Node versions or unsupported home | Embedded setup stops. Configure an external server explicitly on a supported service runtime or restore the original embedded runtime. |

The canonical embedded home path allows ASCII letters, digits, dot, underscore,
slash and hyphen. Leave `RUNIR_TEST_NS` and every external connection variable
unset. Setup replaces dependencies using npm ci with lifecycle scripts disabled.
It requires the dev loader and includes it even for production. The root lock alone resolves the legacy SDK 2.0.3, which rejects 4.x servers.
Use setup in **both** modes. Its [storage lock](../../src/package-lock.json)
installs SDK 2.2.2 under `src` so all typed values use the same SDK. External
setup omits optional packages. Embedded setup includes them, then checks
the actual engine version and native binary before binding.

[SurrealDB 4.x uses SurrealKV](https://surrealdb.com/docs/running/file-backed).
The service uses `surrealkv://` and `~/.runir-storage/kv`. It refuses the
legacy `rocks` directory, a RocksDB `CURRENT` file and the experimental
in-place upgrade flag. Keep the 3.x engine with any 3.x store. Export under
the original version and qualify an isolated logical import separately.
Never point a 4.x process at the only copy.

An empty configuration alone cannot establish a fresh installation. On
`ambiguous_install`, recover the original home and settings first. For
`embedded_pin_mismatch`, stop the service and reinstall with the original
binding. A failed native download before initial binding can be retried with
`--fresh` only after confirming the home is still new. Never fall back to a
different database after an error.

Keep HTTP on loopback with bearer authentication. Terminate TLS at a trusted
proxy before exposing it beyond loopback. For a remote external database use
`https://` or `wss://` with verified certificates and dedicated credentials.
Embedded clients use the service API. Only the service owner opens SurrealKV.
Run `npm run deploy:preflight` **while stopped** under that same home and
configuration. It opens the selected database and can initialize schema.
After startup verify `GET /ready`.

Before maintenance, stop writers, wait for graceful exit and protect an
independent offline copy of the complete storage directory. Keep the matching
runtime and lockfiles. The [backup scheduler](private-offline-backup.md) remains
off. For rollback, restore a verified matching copy in isolation and compare
records and readiness first. Reconcile any newer writes before switching.
Never roll back by changing a mode variable. See the [recovery evidence](private-recovery-qualification.md)
and [migration rehearsal](private-migration.md). Setup performs no live cutover.

## Third-party notices

On 14 December 2026 the release owner recorded legal review and approval
for Rúnir’s intended embedded distribution, with license preservation and
third-party notice verification before shipping. This applies to the source
installer. It does not record approval for a separate binary bundle.

**SurrealDB 4.1.0 uses Business Source License 1.1.** The platform package
contains the license and parameters
at `src/node_modules/@surrealdb/node-native-darwin-arm64/LICENSE`, despite
the Apache identifier in the npm metadata. Comparing the pinned 3.3.5
and 4.1.0 license files showed the same additional use grant. The 4.1.0
package identifies SurrealDB 4.0, copyright 2026, with a change date of
3 November 2030. Startup verifies the license and
native binary SHA-256 values before loading. Preserve this file with the engine.

The installer fetches locked upstream packages directly. This source distribution
includes no native binaries. Keep the following files with installed dependencies.
All paths below are under `src/node_modules` unless linked.

| Component | Notice files |
| --- | --- |
| SurrealDB loader and Darwin arm64 engine 4.1.0 | Platform BSL file above, including the additional use grant |
| JS adapter 3.2.0 and CBOR 2.0.0-alpha.4 | [Apache 2.0 text](../../LICENSE), omitted from those tarballs |
| SDK 2.2.2, SQON 0.2.1, uuidv7 1.2.1 | `surrealdb/LICENSE`, `@surrealdb/sqon/LICENSE`, `uuidv7/LICENSE` |
| TypeScript 5.9.3 and tslib 2.8.1 | `typescript/LICENSE.txt`, `typescript/ThirdPartyNoticeText.txt`, `tslib/LICENSE.txt`, `tslib/CopyrightNotice.txt` |

Before shipping a binary bundle, the release owner must separately verify
notices for statically linked storage, compression and Rust dependencies.
The upstream addon does not supply that inventory. Do not redistribute an
installed dependency tree as a release archive.

## Joining an external store

First external startup needs
schema rights to create `runir_binding:owner`. An existing witness table stops
a second unbound home before local initialization. To join intentionally, stop
the destination, independently verify the trusted source's external target and
witness against the intended database, then create the destination's **absent**
private directory and transfer only the verified `binding.json` with exclusive
creation and owner-only permissions. Configure credentials separately. Never
overwrite an existing identity. The next boot verifies the target and witness.

## Private qualification only

`node scripts/check-private-owner.mjs` requires an ordinary external-only
`npm ci`, cached private npm pins, Darwin arm64 and Node 26.15.1. It installs the separate
private SDK 2.2.2, adapter 3.2.0 and native 4.1.0 (BSL 1.1; no redistribution)
in disposable storage. The rehearsal retains the private environment flags
for compatibility. Normal installations use the setup path above.

The rehearsal passed on this target: a second process was refused while a
transaction held an acknowledged uncommitted update. After SIGKILL, startup
reacquired the Darwin lock despite the stale PID, ran shared preflight and
migrations, observed both committed values and retrieved the committed BM25
hit. A replaced witness and then a missing SurrealKV manifest each stopped startup.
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
fail-closed handling of a missing manifest, changed witness or failed preflight.
All storage is disposable; the embedder probe is synthetic. This does not
qualify an exporter, backup or restore.

## Runtime qualification · 18 December 2026

Embedded setup, startup and offline backup require native Node 26.15.1
on macOS arm64. No other Node patch is accepted. The storage pins and
binding format are unchanged. Keep the existing service home.

With npm 11.21.3 and the locked 4.1.0 engine, the disposable
`node scripts/check-storage-install.mjs` rehearsal passed readiness and
authenticated write and readback after reinstall and restart with an unchanged
binding. The private owner rehearsal passed contention, SIGKILL recovery,
committed search and witness refusal. These checks used synthetic data.

## Historical installation qualification · 14 December 2026

On 14 December 2026 the Rúnir release owner approved the
[installation matrix](#install-and-maintain) for the SurrealDB 4.1.0 source
installer. Only confirmed fresh homes on Apple silicon Macs running native
Node 26.13.1 default to embedded 4.1.0. External mode supports 4.1.0 without
requiring the native SurrealDB addon. Existing installations keep their
storage mode. This approval excludes live upgrades and binary redistribution.

Previously, only private fixtures could load the engine. A standalone preflight
could also use a deferred external client. Setup and preflight now use the
same storage decision as startup.

- On macOS arm64 with Node 26.13.1 and npm 11.20.0, run
  `node scripts/check-storage-install.mjs` with both npm locks cached.
  A disposable checkout and home passed unattended installation, the installed
  TypeScript check, preflight, HTTP authentication, write, shutdown and
  readback after reinstalling a missing addon and restarting with an
  unchanged binding. The fixture used synthetic embeddings. A separate boot
  passed all 35 readiness checks. Conflicting settings, repeat fresh
  confirmation, ambiguous history, absent binary and absent license stopped.
- The external setup probe installed no embedded packages and created no
  binding. A separate external-only checkout using Node 24.14.0, SDK 2.2.2
  and isolated SurrealDB 4.1.0 and legacy 3.1.4 memory servers passed all
  35 checks on each and read back a committed record after client reopen. Node 24.14.0 refused a new
  embedded home before creating storage. The external-only check verifies
  absence of the native SurrealDB loader and addon. Other dependencies
  can use native code. In particular npm warns
  that the transitive better-sqlite3 12.9.0 engine range excludes Node 26.
  Setup skips lifecycle scripts and the tested service does not use SQLite.
- The eight packaged license and notice files listed above were present.
  Keep binary redistribution separate from this source installer. The
  [owner rehearsal](#private-qualification-only) passed independently.
  No running installation, live migration or automatic backup was exercised.
