# Service storage binding

Service startup owns `~/.runir-storage` (one private directory per service home,
mode 0700). Keep the service home stable and persistent. Back up `binding.json`
(mode 0600) with the store. It holds a mode, target digest and random witness,
not credentials. Do not copy `.env` as a binding or delete a binding to switch
modes. Restore the original home and store together on mismatch.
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
| Existing external configuration or binding | Setup refuses to switch databases. Keep the prior release and its complete configuration. There is no automatic import. |
| Other runtimes or platforms | Setup stops before binding. Use the qualified Mac and Node runtime. |

The canonical embedded home path allows ASCII letters, digits, dot, underscore,
slash and hyphen. Leave `RUNIR_TEST_NS` and every external connection variable
unset. Setup replaces dependencies using npm ci with lifecycle scripts disabled.
It requires the dev loader and includes it even for production. The root lock alone resolves the legacy SDK 2.0.3, which rejects 4.x servers.
Use the [storage lock](../../src/package-lock.json) through setup. It installs
SDK 2.2.2 and the native packages under `src` and verifies the engine before binding.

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
proxy before exposing it beyond loopback. Clients use the HTTP service.
Only the service owner opens SurrealKV.
Run `npm run deploy:preflight` **while stopped** under that same home and
configuration. It opens the selected database and can initialize schema.
After startup verify `GET /ready`.

Before maintenance, stop writers, wait for graceful exit and protect an
independent offline copy of the complete storage directory. Keep the matching
runtime and lockfiles. Automatic backup scheduling is off. For rollback,
restore a verified matching copy in isolation and compare records and
readiness first. Reconcile any newer writes before switching.
Never roll back by changing a mode variable. Setup performs no live cutover.

## Embedding upgrade and rollback

Fresh embedded homes store each semiote embedding as one little-endian Float64
byte string. Noema and salience vectors keep their array format. SurrealDB's
cosine and KNN operators require arrays. Readers outside Rúnir must decode
the bytes before scoring. The storage binding prevents an older release from
silently returning empty matches.

For a bound embedded home on the previous array format, use the same service
account, home, namespace and database throughout. Test the procedure on an
isolated copy before rollout.

1. Stop all writers and wait for a graceful exit. Verify an independent offline
   copy of the complete storage directory. Preserve the old executable, settings
   and lockfiles. Allow free space for rewritten records and the database log.
2. Run `npm run setup` from the new checkout without `--fresh`. It installs
   dependencies and stops with `storage_upgrade_required` for the previous
   format. Resolve any other error before continuing.
3. Run `npm run storage:vectors -- binary` while stopped. The converter requires
   exclusive ownership, checks the store witness, removes the managed semiote
   HNSW index, and converts and verifies up to 64 rows per transaction. It
   leaves missing vectors absent. Both releases refuse a store marked
   `converting`. If interrupted, keep the backup and rerun the same command
   to resume or request the reverse direction. Never edit the binding by hand.
4. Run `npm run setup` again, then `npm run deploy:preflight`. Confirm readiness
   and scoped recall before allowing traffic. Make a new backup in this format.

To roll back, stop the service and protect a current offline copy. From the
**new checkout**, run `npm run storage:vectors -- arrays`. This includes writes
since the upgrade and leaves deleted records absent. Once conversion succeeds,
return to the previous checkout and run its setup and preflight. Releases that
use HNSW rebuild the managed index during schema setup. Use matching backup
and binding formats. A pre-upgrade backup alone lacks later changes.

## Embedded vector lookup

Recall and write similarity share exact vectors under an estimated 64 MiB
index budget, separate from database and runtime allocations. A cold read
streams only SQL-authorized rows and scores them as they arrive. A completed
partition can serve later requests. Writes invalidate affected IDs and the
last reference releases and wipes the cached buffer. SQL checks the winners
again. Ties, concurrent reads and partitions that exceed the budget use
bounded batches of decoded vectors with the same SQL predicates and ordering.
No separate vector cache is persisted.

## Third-party notices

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

## Legacy installations

A saved external binding, `RUNIR_STORAGE_MODE=external` or any of
`SURREAL_URL`, `SURREAL_USER`, `SURREAL_PASS`, `SURREAL_NS` and `SURREAL_DB`
stops startup. Preserve the original service, database and settings. Recover
with the release that created the binding. Do not remove settings and
initialize a new home in place of lost or unreachable data.

## Runtime qualification · 18 December 2026

Embedded setup, startup and offline backup require native Node 26.15.1
on macOS arm64. No other Node patch is accepted. The storage pins and
binding format are unchanged. Keep the existing service home.

With npm 11.21.3 and the locked 4.1.0 engine, the disposable
`node scripts/check-storage-install.mjs` rehearsal passed readiness and
authenticated write and readback after reinstall and restart with an unchanged
binding. The private owner rehearsal passed contention, SIGKILL recovery,
committed search and witness refusal. These checks used synthetic data.

The previous exact pin rejected 26.15.1 before loading the addon. The
private backup rehearsal verified restore and rejected altered data.

### Local deployment and rollback evidence

The operator requested a local deployment after qualification. The deployed
release was `e8717d251e1ea89ae7e672458ab315f543e000ad`, built on the installed
`67a1e9e`. The two runtime files (`service-storage.ts`, `private-backup-cli.ts`),
all three rehearsal scripts and both lockfiles match the reviewed patch at
`72a1874`. The local release excludes unrelated changes on main.

Before switching, the operator's previous launchd job was serving on
26.13.1 with health and readiness both 200. The old release, dependencies
and executable were retained. The saved launchd configuration matched the
original byte for byte. After SIGTERM and owner exit, the offline copy
matched the entire storage directory recursively, including the binding,
excluding only the transient socket. This established a way back to the
previous program and configuration with the original home unchanged.

After switching, the launchd PID was the loopback listener running Node
26.15.1 from the new configuration. Health and readiness returned 200.
The binding bytes and total, active and inactive memory counts matched.

The isolated restore check took place **after cutover**. A separate copy
of the pre-cutover backup's KV directory matched it byte for byte. The
check verified the original target digest, derived a target for the spare
path only and kept the same witness. The previous release on 26.13.1 opened
the spare, passed all 35 strict preflight checks and returned the same three
counts as before cutover. Neither the backup nor live binding was edited.
No live rollback was performed. Reconcile newer writes before any restore
and keep the old runtime offline.

The separate private migration and typed restore-identity scripts remain
unqualified on 26.15.1. The backup rehearsal covers its own restore path.
