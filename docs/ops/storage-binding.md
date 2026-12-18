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
runtime and lockfiles. Automatic backup scheduling is off. For rollback,
restore a verified matching copy in isolation and compare records and
readiness first. Reconcile any newer writes before switching.
Never roll back by changing a mode variable. Setup performs no live cutover.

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

## Joining an external store

First external startup needs
schema rights to create `runir_binding:owner`. An existing witness table stops
a second unbound home before local initialization. To join intentionally, stop
the destination, independently verify the trusted source's external target and
witness against the intended database, then create the destination's **absent**
private directory and transfer only the verified `binding.json` with exclusive
creation and owner-only permissions. Configure credentials separately. Never
overwrite an existing identity. The next boot verifies the target and witness.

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
