# Embedded distribution, runtime pins and unattended packaging qualification · 14 December 2026

Contract: `vk-4451` (Track B1 under `vk-4449`).  
Scope: sanitized, reproducible pre-bundling assessment and clean installation probe. **No production code, dependency manifest, or packaging change was made.** **No legal signoff is granted, and public bundling/redistribution of embedded native binaries remains blocked.**

## Executive disposition and failure/gate table

Before any public bundling or fresh-install default cutover (`vk-4460`), the release and packaging owners must resolve the blocking gates recorded below. Private/test engineering on `darwin/arm64` (`vk-4457` / B2) may use the pinned candidate stack only in isolated local/test environments and must keep the embedded SurrealDB addon out of the external database client path. **The service install has other native dependencies** (§5).

| Condition | Outcome | Owner |
| --- | --- | --- |
| Unverified platform (any OS/arch or Node 22 LTS not directly probed) | **Unsupported** (do not ship or claim support) | Packaging owner |
| Legal ambiguity (BSL 1.1 native engine + upstream `Apache-2.0` manifest contradiction + missing third-party notices) | **Block distribution for operator decision** (no public bundling) | Release owner |
| Upstream npm SLSA provenance absent on `@surrealdb/node-native@3.3.5` and platform addons; no detached signatures on GitHub CLI archives | **Allow private/test only with exact lockfile SRI + SHA-256 verification**; operator signoff required before public distribution | Release owner |
| `surrealdb@2.0.3` paired with `@surrealdb/node@3.2.0` (despite satisfied `^2.0.1` peer range) | **Fail at module load** (`LiveDispatcher` missing); pin `surrealdb@2.2.2` for embedded mode | Packaging owner |
| Unpinned `@surrealdb/node-native` peer under `@surrealdb/node@3.2.0` (`^3.3.0-beta.3 \|\| ^4.0.0`) | **Silent drift to SurrealDB 4.x (`4.1.0`)**; pin `@surrealdb/node-native@3.3.5` explicitly | Packaging owner |
| Offline `surreal` `3.1.4` CLI opening an embedded `3.3.5` RocksDB/SurrealKV store | **Fail with deserialization error** (`Invalid revision` on `Tokenizer` / `TableDefinition`); pin lockstep `surreal` `v3.3.5` CLI for embedded backups | Packaging owner |

---

## 1. Exact runtime pins

### 1.1 External database baseline (no embedded engine required by the client)

`package.json` declares `surrealdb: ^2.0.3`; `package-lock.json` fixes the current resolution below. The database server is a separate process, not part of the JS client installation. This inventory covers the database path, not the whole service.

| Role | Package / Artifact | Exact Pin | License |
| --- | --- | --- | --- |
| JS SDK (current) | `surrealdb` | `2.0.3` | `Apache-2.0` |
| Transitive CBOR codec | `@surrealdb/cbor` | `2.0.0-alpha.4` | `Apache-2.0` |
| Transitive UUIDv7 | `uuidv7` | `1.2.1` | `Apache-2.0` |
| SDK peers (both fixtures) | `tslib`, `typescript` | `2.8.1`, `5.9.3` | `0BSD`, `Apache-2.0` |
| External server image (test/legacy) | `surrealdb/surrealdb` | `v3.1.4@sha256:5757ed157c13b539bdc23a798ba2db1ffba6026deb3d15513058bffc77754a60` | `BSL-1.1` (external service, not bundled) |

### 1.2 Embedded candidate stack (private/test pin for B2 only — public bundling blocked)

| Role | Package | Exact Pin | Why exact pin is required |
| --- | --- | --- | --- |
| JS SDK (upgraded) | `surrealdb` | `2.2.2` | `@surrealdb/node@3.2.0` declares peer `surrealdb: ^2.0.1`, but fails at runtime against `2.0.3` with `SyntaxError: The requested module 'surrealdb' does not provide an export named 'LiveDispatcher'`. `2.2.2` resolves this and remains WS-compatible with external SurrealDB `3.1.4`. |
| Transitive SQON codec | `@surrealdb/sqon` | `0.2.1` | Direct dependency of `surrealdb@2.2.2`. |
| Transitive CBOR codec | `@surrealdb/cbor` | `2.0.0-alpha.4` | Direct dependency of `@surrealdb/sqon@0.2.1`. |
| Transitive UUIDv7 | `uuidv7` | `1.2.1` | Direct dependency of `@surrealdb/sqon@0.2.1`. |
| Embedded JS adapter | `@surrealdb/node` | `3.2.0` | Latest thin ESM adapter (`18.1 KB` unpacked) delegating native binaries to per-platform optional packages via `@surrealdb/node-native`. |
| Native engine loader | `@surrealdb/node-native` | `3.3.5` | Latest SurrealDB 3.x embedded N-API loader (`surrealdb/surrealdb` tag `v3.3.5`). Must be pinned explicitly because `@surrealdb/node@3.2.0` allows `^4.0.0` and otherwise resolves `4.1.0` (SurrealDB 4.x, which also lacked a `v4.1.0` GitHub release tag at audit time). |
| Native platform addons | `@surrealdb/node-native-<platform>` | `3.3.5` (8 optional packages) | Built with `napi 3.12.0` and Cargo features `kv-rocksdb,kv-mem,kv-surrealkv` (`surrealdb-rocksdb 0.24.0-surreal.4`, `surrealkv 0.21.4`, `panic = "abort"`). npm installs only the matching host target. |

### 1.3 Backup utility pin (`surreal` CLI)

- **Embedded `3.3.5` stores (lockstep required):** `surrealdb/surrealdb` **`v3.3.5`** CLI.
  - Empirical probe proved that Rúnir's legacy `surreal` `3.1.4` CLI **cannot** open RocksDB or SurrealKV directories written by `@surrealdb/node-native@3.3.5` (`Invalid revision 2 for type Tokenizer` on Rúnir's BM25 schema; `Invalid revision 4 for type TableDefinition` on plain tables).
  - By contrast, `surreal` `3.3.5` CLI cleanly runs offline `surreal export` and `surreal import` against both `rocksdb://` and `surrealkv://` stores written by `@surrealdb/node-native@3.3.5`, and `@surrealdb/node-native@3.3.5` reads the restored stores back intact.
  - **In-process backup memory caveat (for `vk-4458` / B3):** `@surrealdb/node-native@3.3.5` exposes `db.export()` and `db.import()` over N-API (`surrealdb/node/src/app.rs`), and both work for small stores. However, `SurrealNodeEngine::export` returns `Result<String, Error>` — buffering the entire logical dump in one JS `String` (subject to V8's string length ceiling and RAM spikes on large databases such as Rúnir's 272k-row qualification backup). Large rotating backups and restores (`vk-4458`) therefore must either stream/chunk via an updated engine API or coordinate offline/snapshot execution with the lockstep `surreal` `v3.3.5` CLI.
- **External `3.1.4` deployments (retained):** `surrealdb/surrealdb` **`v3.1.4`**.
  - Logical `.surql` dumps are empirically verified portable across `3.1.4` ↔ `3.3.5`: a dump exported from embedded `3.3.5` imports into external `3.1.4` via `surreal import`, and a dump exported from external `3.1.4` via `surreal export` imports into embedded `3.3.5` via `db.import()`. This provides the logical migration/rollback boundary for `vk-4459` (B4).

---

## 2. Source and checksum verification

### 2.1 npm registry packages (exact resolved URLs, SRI `sha512`, `shasum`, provenance)

Registry metadata at assessment time (not independent signature validation): the packages below are published on `https://registry.npmjs.org/` with npm registry ECDSA signatures (`keyid: SHA256:DhQ8wR5APBvFHLF/+Tc+AYvPOdTpcIDqOhxsBHRwC7U`). **Verification gap:** `surrealdb`, `@surrealdb/sqon`, and `@surrealdb/node` publish npm SLSA v1 provenance attestations, whereas `@surrealdb/cbor`, `@surrealdb/node-native@3.3.5`, and all 8 `@surrealdb/node-native-*@3.3.5` platform packages publish **no** npm SLSA provenance attestation (`HTTP 404` on the npm attestations endpoint; upstream `surrealdb/node/publish.ts` defaults `--provenance` to `false`).

| Package | Version | Unpacked Size | SRI Integrity (`sha512`) | `shasum` (SHA-1) | npm SLSA v1 Provenance |
| --- | --- | ---: | --- | --- | --- |
| `surrealdb` | `2.0.3` | 589,604 B | `sha512-60dXe7K+7M5EUr6VyIgd/SEUCKFXqc54JHUhCTG8IDlqp7pmuuQQWs2wpgulp2oSXpy+9jwKhgNR/mP3wrEgfw==` | `07621e84dd1b702422f056c2ebc86b05a8042645` | Present |
| `surrealdb` | `2.2.2` | 1,645,230 B | `sha512-AYgr3NlNAeTO0HHe4TIVTXJbTEOJUeEuffMuHzq7VmHdcwy5YKWizADpM+R7rQODNYJXEOaGTx92nsaAXOL29Q==` | `5a85f2855848c7273c9791efca14f86344446443` | Present |
| `@surrealdb/sqon` | `0.2.1` | 571,836 B | `sha512-syLKHRHMoyzbimUAOni3Jn8oeEIGXpsHJjIOaZ5qJ17BQHXQvlvlhqRL5/r83YKWz7ptgt2lVNyoU857lOfvAQ==` | `e8c241cf5e66c3454f0319f500402df4051d1b24` | Present |
| `@surrealdb/cbor` | `2.0.0-alpha.4` | 94,957 B | `sha512-l/hNZ3ZCOJq8rzwx1y5ZV/8b2bYCWdhGqRVY33Pu50NAHyAW5qLsMn3ZBkZow77mAKwNCsbDsRGnyYEuU95mjw==` | `0f94b22d9d4af357b8038b0ce11b79840226338d` | **Absent** |
| `uuidv7` | `1.2.1` | 75,828 B | `sha512-4kPkK3/XTQW9Hbm4CaqfICn+kY9LJtDVEOfgsRRra/+n2Ofg4NqzRFceAkxvQ/Ud/6BpHOPzj8cirqM7TzTN5Q==` | `cdffa346e4750741ad19209b55b5036c787629f9` | Not advertised |
| `@surrealdb/node` | `3.2.0` | 18,111 B | `sha512-ha8pr6rrDtfTuWYeb9WveAZmHMAbGJkFBwpKrKUFOv+3EmiCH/16TFXiQFOrmKu+JWXwbmva6Nd8QMP+jOlZEQ==` | `e542af4d66ab77f5692a05aa91b5ae16464a3a6e` | Present |
| `@surrealdb/node-native` | `3.3.5` | 42,154 B | `sha512-vDu+uXD+kh/a+mAgpczPiD8WzwIum+uxQGo8iRVZiVlyV4DW6a6iUgW9BlbhFnDlF465mnjYWdOHUlEJVO09Qw==` | `9a65eda9942758fc857695396bb00a7cb5bc5316` | **Absent** |
| `@surrealdb/node-native-darwin-arm64` | `3.3.5` | 40,659,206 B | `sha512-ZLRF6QhDrZhGbxl92TlU15/VQ3UQpXeyUdyiKswOsdPXAcQ1CgC0c+HrRTjB8J7oNXS8JWbVeysQjc9f92BKKA==` | `5883ebb1438b19778cd98d158435a5108dcb1014` | **Absent** |
| `@surrealdb/node-native-darwin-x64` | `3.3.5` | 49,358,507 B | `sha512-7RNEMwdt3m6CD+GJ3me5I8x099mCko2dnFH9xOKvkAAkHi3sybe+GdyHr8cDfLysKKg/ZJJQUxP53d63lQPIpQ==` | `106d91c72a69bcfba6416c3b324e3db49eb27ab4` | **Absent** |
| `@surrealdb/node-native-linux-x64-gnu` | `3.3.5` | 52,915,504 B | `sha512-UpTNil89dCCRhp8wK7FHTxyixQc16n3GbQeQOigzFWmbsdEWTraU5raSxQeJEiIJCuTjEABQyrhPXTUjZ8pxhA==` | `b3cb5d6d8289dc460a5ef470f204f4a0c7053909` | **Absent** |
| `@surrealdb/node-native-linux-x64-musl` | `3.3.5` | 52,916,276 B | `sha512-AbXX4t7VK/jn58uECFb3oCk62OrarRK+NPUGdpTCUE0bM3u94wE5qkf78u4uRxBA3UxNyc2a0Y8cPK/FsCC8pQ==` | `cc3a7038b47bdc8105d19836771f3bd81b30613d` | **Absent** |
| `@surrealdb/node-native-linux-arm64-gnu` | `3.3.5` | 47,166,195 B | `sha512-gR27n6R7cPuR6FX1Iv4xw5e2+jtoEHpvmucxHnJA5+bMHkEVs6PiUzjuk/LPBvNdTpLPxBDxCWTSXUPf1aeHDQ==` | `c7795155bd972c07cc7389180babebccfcb58c8a` | **Absent** |
| `@surrealdb/node-native-linux-arm64-musl` | `3.3.5` | 45,618,199 B | `sha512-YLjCOXHWRMaKugtgxsmu44kTb5fgSBVUxW1Vh4+5WFzMBJJ9NuoucxzWyzTS3HHMkKX7KGeJgk44A7Dvd61Fbw==` | `05de09646660e101506b4f56fbf5932215f4c431` | **Absent** |
| `@surrealdb/node-native-win32-x64-msvc` | `3.3.5` | 47,001,389 B | `sha512-9zG7ZaGUCj7NOUxXyljsleycdxppfrZr083B4xekr8AJ7u8UdqiLgZjptnLHkWsXa3mIgRACvVG7z4fJmToo7w==` | `0ca3df4705e65e914ce7b4d503916b892ceddf6d` | **Absent** |
| `@surrealdb/node-native-win32-arm64-msvc` | `3.3.5` | 41,607,992 B | `sha512-Cr+MZg0ojs3E07db7V6n3wC2qU3bN00kxt+e2H/Psvl/xqX9UO1KyD9zw9URJIzAsB+JGxT8ZPC64tXYkOSaKQ==` | `e7c7515251fe67b213e8adf4848101b2682efe91` | **Absent** |

The probe also pins both auto-installed SDK peers to the product lock: `tslib@2.8.1` (0BSD, `package-lock.json:6904`) and `typescript@5.9.3` (Apache-2.0, `package-lock.json:6955`). Their exact registry URLs and SHA-512 SRI values are in `PINNED_MANIFEST.sdkPeers`. Preserve their license texts and applicable notices if redistributed. The probe compares versions, URLs and SRI; it does not authenticate provenance or use SHA-1 as a trust anchor.

Resolved URLs follow standard npm registry paths (`https://registry.npmjs.org/<pkg>/-/<unscoped>-<version>.tgz`) and are enforced verbatim in `PINNED_MANIFEST` inside `scripts/embedded-distribution-probe.mjs`.

### 2.2 Backup utility release archives (`surrealdb/surrealdb` GitHub Releases)

Source repository: `https://github.com/surrealdb/surrealdb`. **Verification gap:** upstream publishes SHA-256 digests in the GitHub Releases API (`assets[].digest`) but publishes **no** detached GPG/cosign signature files and **no** GitHub Artifact Attestations (`HTTP 404` on `/repos/surrealdb/surrealdb/attestations/sha256:...`).

#### Lockstep embedded backup pin — `v3.3.5` (published `2026-10-29T00:36:27Z`)

| Asset | Size (bytes) | SHA-256 Digest | Verification in this run |
| --- | ---: | --- | --- |
| `LICENSE` | 4,633 | `98a94ac615f88370865016487b436fa404560910bd329794ed7502277a94b805` | Fetched & inspected (BSL 1.1) |
| `surreal-v3.3.5.darwin-arm64.tgz` | 91,945,266 | `534140236e7246d86969015ba9ae8dd2f7f8f277ed1412cb17f3d397f95a1090` | **Downloaded, SHA-256 verified, extracted binary SHA-256 `1d2781d65ba1df023bd325ba3586691f281ef31b33a83faf8562e481e5b1312b`, executed offline export/import** |
| `surreal-v3.3.5.darwin-amd64.tgz` | 104,981,054 | `a274451b30cf639df3b180b0e82ab8f7c52bc5244fa66aa65155a085f3eb6d31` | Recorded from GitHub API (unexecuted) |
| `surreal-v3.3.5.linux-amd64.tgz` | 105,509,109 | `8f3bc163405085343fc6db9746a8e0cd55503c939802ad2b35a466675a9c09cf` | Recorded from GitHub API (unexecuted) |
| `surreal-v3.3.5.linux-arm64.tgz` | 98,212,017 | `de945afaf48660a0d7370d7f631dc964a4cceb46b9cfe0c92ede9061df4cc5e6` | Recorded from GitHub API (unexecuted) |
| `surreal-v3.3.5.windows-amd64.exe` | 322,004,480 | `fb859638bd875d658d483897d8d0c3eca6215e94a2946ff75693456b45e3bbbc` | Recorded from GitHub API (unexecuted) |

#### Legacy external backup pin — `v3.1.4` (published `2026-06-10T18:24:22Z`)

| Asset | Size (bytes) | SHA-256 Digest |
| --- | ---: | --- |
| `LICENSE` | 4,633 | `98a94ac615f88370865016487b436fa404560910bd329794ed7502277a94b805` |
| `surreal-v3.1.4.darwin-arm64.tgz` | 41,964,173 | `a5cd2def542cad710581c5ca6f03f0c67fc640e96c790b10ae850ed781d5b39c` |
| `surreal-v3.1.4.darwin-amd64.tgz` | 48,919,219 | `bed4ac044ae09e9768db8320bd80d8762e64640f27ce91ed05300117b3b5be47` |
| `surreal-v3.1.4.linux-amd64.tgz` | 52,447,936 | `ff27994d8024dd35b8e862ca754eb2b478e3929cfcfbe17637f98a5efa5cbdb8` |
| `surreal-v3.1.4.linux-arm64.tgz` | 47,888,652 | `4c2f634b1a5e276b6d24e4f19bf8e5068a0760572ffec0536c3970165c2444d3` |
| `surreal-v3.1.4.windows-amd64.exe` | 113,688,576 | `13781bc97db9348498bd6b5e0090cf2770e9d296640be8adacf73956e8a568a1` |

---

## 3. Licenses, notice obligations, and legal ambiguity gate (BLOCKED)

### 3.1 License inventory and upstream manifest contradiction

| Component | `package.json` / Manifest | Shipped `LICENSE` file in artifact | Upstream source license | Status |
| --- | --- | --- | --- | --- |
| Rúnir (`runir-service`) | `LICENSE` in repo root | `Apache-2.0` | `Apache-2.0` | Permissive OSI |
| `surrealdb@2.2.2` + `@surrealdb/sqon@0.2.1` | `Apache-2.0` | `Apache-2.0` (`LICENSE` present) | `Apache-2.0` (`surrealdb/surrealdb.js`) | Clean |
| `surrealdb@2.0.3`, `@surrealdb/cbor@2.0.0-alpha.4`, `@surrealdb/node@3.2.0` | `Apache-2.0` | **Missing from tarball** | `Apache-2.0` (`surrealdb/surrealdb.js`) | Notice gap (re-include Apache-2.0 text if bundled) |
| `@surrealdb/node-native@3.3.5` | `Apache-2.0` | **Missing from tarball** | **`BSL-1.1`** (`surrealdb/node/Cargo.toml` sets `license-file.workspace = true` → repo `LICENSE`) | **Blocker (contradiction)** |
| `@surrealdb/node-native-<platform>@3.3.5` (all 8) | **`Apache-2.0`** | **`BSL-1.1`** (`LICENSE` copied from `../../LICENSE` by `surrealdb/node/publish.ts`) | **`BSL-1.1`** (`SurrealDB 3.0`, Change Date `2030-01-01`, Change License `Apache-2.0`) | **Blocker (direct manifest-vs-LICENSE contradiction)** |
| `surreal` `v3.3.5` / `v3.1.4` CLI binaries | N/A | **Missing from `.tgz` archive** (published as sibling GitHub asset `LICENSE`) | **`BSL-1.1`** (`SurrealDB 3.0`, Change Date `2030-01-01`, Change License `Apache-2.0`) | **Blocker + notice gap** |
| Statically linked storage engines inside `.node` & `surreal` | N/A | **No `THIRD_PARTY_NOTICES` / SBOM shipped** | `surrealdb-rocksdb 0.24.0-surreal.4` (RocksDB `Apache-2.0` / `GPL-2.0` dual, `lz4`, `snappy`), `surrealkv 0.21.4` (`Apache-2.0`), Rust/C++ crate graph | **Blocker (unverified third-party notice inventory)** |

**Root cause of the upstream contradiction (verified in `surrealdb/surrealdb@v3.3.5`):** `surrealdb/node/package.json` hardcodes `"license": "Apache-2.0"`, and `surrealdb/node/publish.ts` stamps that manifest onto all 8 `@surrealdb/node-native-<platform>` packages while copying workspace root `../../LICENSE` (BSL 1.1) into each platform tarball under an outdated comment assuming it is Apache-2.0. As a result, automated SPDX scanners reading `package.json` misreport the BSL 1.1 native binary as `Apache-2.0`.

### 3.2 Mandatory notice obligations (if redistribution is ever approved)

1. **BSL 1.1 conspicuous display:** BSL 1.1 requires: *"You must conspicuously display this License on each original or modified copy of the Licensed Work"* and preserves the Parameters block (`Licensor: SurrealDB Ltd.`, `Licensed Work: SurrealDB 3.0`, `(c) 2025 SurrealDB Limited`, `Additional Use Grant`, `Change Date: 2030-01-01`, `Change License: Apache License, Version 2.0`), plus MariaDB's BSL trademark notice. Because `surreal-v3.3.5.*.tgz` contains only the `surreal` binary and `@surrealdb/node-native@3.3.5` omits `LICENSE`, any distribution channel would have to ship the full BSL 1.1 `LICENSE` text alongside both artifacts.
2. **BSL 1.1 automatic termination:** Any non-compliant use automatically terminates rights for the current *and all other* versions of the Licensed Work.
3. **Apache-2.0 notice obligations:** Redistributing Rúnir (`Apache-2.0`) with `surrealdb`, `@surrealdb/sqon`, `@surrealdb/cbor`, `uuidv7`, and `@surrealdb/node` requires preserving the Apache-2.0 license text (especially for tarballs that omit `LICENSE`).
4. **Transitive native notices:** Before shipping statically linked `.node` or `surreal` binaries in any release bundle, generate and verify a complete third-party license/notice inventory from `surrealdb/surrealdb@v3.3.5` (`cargo-about` / `Cargo.lock`) covering RocksDB (`Apache-2.0` election), compression libraries, and Rust dependencies.

### 3.3 Unresolved legal / operator decision questions (no signoff granted)

Public bundling and redistribution are **BLOCKED** pending an explicit release-owner / operator legal decision on:

1. **Additional Use Grant applicability:** Confirm whether Rúnir's local-first context/memory service (which manages fixed internal schemas rather than exposing arbitrary third-party schema/table management) qualifies as permitted use under the BSL 1.1 Additional Use Grant ("may not use the Licensed Work as a Database Service"), including when embedded inside downstream agent hosts or enterprise deployments.
2. **Bundling vs. user-fetched installation model:** Decide whether Rúnir should (a) forbid public binary bundling altogether and keep `@surrealdb/node-native` / `surreal` as opt-in user-installed packages with explicit BSL 1.1 disclosure, (b) obtain commercial/redistribution clarification from SurrealDB Ltd., or (c) wait for upstream correction of `@surrealdb/node-native`'s license metadata and notice artifacts.
3. **Apache-2.0 repository vs. non-OSI BSL 1.1 component boundary:** Confirm how Rúnir's top-level `Apache-2.0` packaging, README, and release notes must segregate optional BSL 1.1 runtime dependencies so downstream adopters are not misled by npm's erroneous `Apache-2.0` metadata.

---

## 4. Supported OS / architecture evidence matrix

Rule enforced by `vk-4451`: **Unverified platform | unsupported | packaging owner.** Only platforms directly exercised by the clean installation probe are marked probed (for private/test only; public bundling remains blocked by §3).

| Target (`@surrealdb/node-native@3.3.5`) | Node Runtime | Upstream Package Published | Backup CLI `v3.3.5` Archive | Qualification Status | Owner |
| --- | --- | --- | --- | --- | --- |
| `darwin-arm64` | `v26.13.1` | Yes (`40.7 MB`) | Yes (`surreal-v3.3.5.darwin-arm64.tgz`, verified) | **Probed (private/test only; public bundling blocked by legal gate)** | Packaging owner |
| `darwin-arm64` | `22.x` LTS (`>=22.12`) | Yes | Yes | **Unsupported (unverified on Node 22 LTS)** | Packaging owner |
| `darwin-x64` | `>=22.12` | Yes (`49.4 MB`) | Yes (`darwin-amd64.tgz`) | **Unsupported (unverified)** | Packaging owner |
| `linux-x64-gnu` | `>=22.12` | Yes (`52.9 MB`) | Yes (`linux-amd64.tgz`) | **Unsupported (unverified)** | Packaging owner |
| `linux-x64-musl` | `>=22.12` | Yes (`52.9 MB`) | No separate musl CLI asset | **Unsupported (unverified)** | Packaging owner |
| `linux-arm64-gnu` | `>=22.12` | Yes (`47.2 MB`) | Yes (`linux-arm64.tgz`) | **Unsupported (unverified)** | Packaging owner |
| `linux-arm64-musl` | `>=22.12` | Yes (`45.6 MB`) | No separate musl CLI asset | **Unsupported (unverified)** | Packaging owner |
| `win32-x64-msvc` | `>=22.12` | Yes (`47.0 MB`) | Yes (`windows-amd64.exe`) | **Unsupported (unverified)** | Packaging owner |
| `win32-arm64-msvc` | `>=22.12` | Yes (`41.6 MB`) | No arm64 Windows CLI asset | **Unsupported (unverified)** | Packaging owner |

---

## 5. External database path without the embedded native addon

### Product lockfile evidence

`inspectProductLock()` reads this checkout's manifest and lock, separately from the clean installations. It checks the current SDK, CBOR, UUIDv7 and SDK peer pins (version, resolved URL and SHA-512 SRI), rejects embedded packages including nested platform addons, and reports these existing native dependencies:

| Evidence at this revision | Packaging consequence |
| --- | --- |
| `package.json:53`; `package-lock.json:6775,1983,7045,6904,6955` | The current external SDK and its dependencies are locked without `@surrealdb/node`, `@surrealdb/node-native` or platform packages. |
| `package.json:52`; `package-lock.json:5157,5183,2782` | Direct dependency `mem0ai@3.0.13` requires peer `better-sqlite3@12.9.0` (not optional or dev-only). Its install script may need a compatible prebuild or local native build. Its declared Node range excludes Node 26. Omitting optional packages does not remove this peer. |
| `package.json:10,67`; `package-lock.json:6910,3384,503` | `npm start` imports dev dependency `tsx@4.22.5`, which uses `esbuild@0.28.1` and platform binaries (e.g. `@esbuild/darwin-arm64`). Omitting dev dependencies removes the declared loader; omitting optional packages can remove esbuild's platform binary. Neither is a qualified deployment recipe. |

These are examples, not a complete native inventory. No full-service install, startup, compiler-free deployment or service-wide license conclusion follows from this probe. A requirement to remove *all* native dependencies from the service would remain unmet and require separate packaging work.

### Runtime evidence

The full command in §6 creates two independent SDK fixtures, one per version. It installs exact pins with `npm install --ignore-scripts --no-audit --no-fund`, checks the generated lock before importing, and rejects unexpected entries. The extension scan covers `.node`, `.so`, `.dylib`, `.dll` and `.exe`; it is not a detector for arbitrary extensionless executables.

For each SDK the probe stages the repository's `src/storage/surreal/surreal-client.ts` and its local runtime imports in that SDK's directory. It changes relative `.js` import suffixes to `.ts` for Node's type stripper, not client logic. Each child has empty `PATH`, no inherited Node configuration, `--no-global-search-paths` and `--no-addons`. It checks that neither embedded package resolves, then uses **Rúnir's own** `SurrealClient` to connect over WebSocket, sign in, select a database, commit a bound marker with `queryTransaction()` and read it back with `query()`. The harness, not the client, supplies a disposable loopback-only in-memory `surreal` 3.1.4 server. The separate mixed embedded/external dump rehearsal is **not** evidence of addon independence.

**B2 packaging requirement:** Keep the adapter, native loader and platform packages out of the required external dependency graph. Import the adapter dynamically only after selecting embedded mode. Dynamic import alone does not make an npm dependency optional.

---

## 6. Clean installation probe & sanitized recorded run

### 6.1 Reproducible commands

```bash
# Offline unit tests for pin manifest, lockfile verification, license blocker detection, platform gating, and sanitizer
node --test scripts/test-embedded-distribution-probe.mjs

# Partial smoke run: SDK imports, embedded runtime and license audit; no platform qualification
node scripts/embedded-distribution-probe.mjs --markdown

# Full integration check: requires npm registry and GitHub access, curl, tar and trusted surreal 3.1.4 on PATH
node scripts/embedded-distribution-probe.mjs --markdown --verify-backup-cli --check-local-cli
```

The probe reads repository sources and manifests, not the service configuration or installed dependencies. It uses fresh scratch directories, isolated child homes and an npm cache shared only within the run. It stops its own server and removes scratch files in `finally`. The installed legacy CLI is checked by version, **not** authenticated against the recorded release digest. The downloaded 3.3.5 archive is SHA-256 checked before extraction. No live service or existing store is needed.

The full command is the networked integration check. A failed install, pin mismatch, runtime error, failed readback or failed requested CLI check gives a nonzero exit; only a passing run with **both** flags marks the current host probed for private testing. The default JSON report includes per-package integrity results; `--markdown` summarizes them. Neither grants distribution approval.

### 6.2 Sanitized results recorded on 14 December 2026 (`darwin-arm64`, Node `v26.13.1`, npm `11.20.0`)

- **Probe self-tests (`scripts/test-embedded-distribution-probe.mjs`):** 7/7 passed.
- **Product lock:** five current SDK/peer pins matched, including `uuidv7@1.2.1`; zero embedded packages. Both native dependency chains in §5 were present.
- **Isolated external clients:** `surrealdb@2.0.3` (5 locked packages) and `surrealdb@2.2.2` (6 with SQON) each passed install, full lock verification and import with zero matching native files. Both real client transactions returned the committed marker with native addons disabled.
- **Peer-dependency mismatch (`surrealdb@2.0.3` + `@surrealdb/node@3.2.0`):** npm install accepted without peer error; runtime import failed as expected (`SyntaxError: The requested module 'surrealdb' does not provide an export named 'LiveDispatcher'`).
- **Embedded candidate (`surrealdb@2.2.2` + `@surrealdb/node@3.2.0` + `@surrealdb/node-native@3.3.5`):**
  - Unattended `--ignore-scripts` install passed; version, URL and SRI matched all 16 non-root lock entries (6 SDK/peer packages, adapter, loader and 8 platform options); exactly 1 native binary installed (`@surrealdb/node-native-darwin-arm64@3.3.5`, 40.7 MB unpacked).
  - `mem://`, `rocksdb://`, and `surrealkv://` all reported `surrealdb-3.3.5` and passed Rúnir schema & query primitives (`DEFINE ANALYZER ... snowball(english)`, `FULLTEXT ... BM25` + `search::score(1)`, `HNSW DIMENSION 4 DIST COSINE TYPE F32 EFC 150 M 12` + `<|2,16|>` + `vector::distance::knn()`, `SCHEMAFULL` + composite `UNIQUE` index, `BEGIN TRANSACTION ... COMMIT TRANSACTION` + `.responses()`, `RELATE`).
  - Persistence across `close()` + reopen passed on both `rocksdb://` and `surrealkv://` (2/2 rows).
  - In-process `db.export()` (2,294 bytes) and `db.import()` into fresh stores passed on both `rocksdb://` and `surrealkv://` (2/2 rows).
  - Concurrent second-process open while Process 1 held the store open was rejected on both `rocksdb://` and `surrealkv://`. **Note for `vk-4457` (B2):** the SDK surfaces a generic error (`An unexpected connection error occurred`), and the N-API addon is built with `panic = "abort"`. B2 must therefore pair engine locking with an explicit OS lockfile and owner metadata for unambiguous contention/stale-lock diagnostics.
  - License audit automatically flagged `LICENSE_MANIFEST_CONTRADICTION` (`Apache-2.0` vs `BSL-1.1`) on `@surrealdb/node-native-darwin-arm64@3.3.5` and `MISSING_SHIPPED_LICENSE_FILE` on `@surrealdb/cbor@2.0.0-alpha.4`, `@surrealdb/node@3.2.0`, and `@surrealdb/node-native@3.3.5`, setting `publicBundlingAllowed: false` and `legalDistributionBlocked: true`.
- **Backup utility (`surreal` `v3.3.5` CLI):** downloaded `surreal-v3.3.5.darwin-arm64.tgz` into temp dir; SHA-256 matched `534140236e7246d86969015ba9ae8dd2f7f8f277ed1412cb17f3d397f95a1090`; confirmed archive contains only `surreal` (`LICENSE` absent); extracted binary (`3.3.5 for macos on aarch64`, SHA-256 `1d2781d65ba1df023bd325ba3586691f281ef31b33a83faf8562e481e5b1312b`) cleanly exported and re-imported both `rocksdb://` and `surrealkv://` stores written by `@surrealdb/node-native@3.3.5` (2/2 rows verified by embedded readback).
- **Local legacy CLI (`3.1.4 for macos on aarch64`):** confirmed offline export of `3.3.5` `rocksdb://` and `surrealkv://` directories fails (`Invalid revision 2 for type Tokenizer`), while logical `.surql` dumps round-trip cleanly between embedded `3.3.5` and an ephemeral isolated external `3.1.4` server (`surrealdb@2.2.2` WS transaction ok; 2/2 rows restored in embedded `3.3.5`).

---

## 7. Unresolved gates and handoff to downstream contracts

1. **Release owner (legal / distribution gate — blocks public bundling & `vk-4460`):** Decide the BSL 1.1 redistribution posture (§3.3) and whether missing npm SLSA provenance / GitHub signatures on `@surrealdb/node-native@3.3.5` and `surreal` `v3.3.5` are acceptable with lockfile SRI + SHA-256 pinning.
2. **Packaging owner (platform matrix gate — blocks non-macOS-arm64 claims & `vk-4460`):** Run `node scripts/embedded-distribution-probe.mjs --verify-backup-cli --check-local-cli` on Node 22 LTS (`darwin-arm64`) and each intended Linux/macOS/Windows target before reclassifying any target from `unsupported`.
3. **B2 (`vk-4457`):** Pin `surrealdb@2.2.2`, `@surrealdb/node@3.2.0`, and `@surrealdb/node-native@3.3.5` strictly for private/test embedded verification; load `@surrealdb/node` dynamically only when B0 resolves embedded mode so the external database client does not require the embedded engine; layer an explicit OS lockfile + owner PID metadata above the engine lock.
4. **B3 (`vk-4458`) & B4 (`vk-4459`):** Do not rely on single-string `db.export()` alone for large databases; use lockstep `surreal` `v3.3.5` for offline embedded backups/restores and logical `.surql` exports for `3.1.4` ↔ `3.3.5` migration/rollback rehearsals.
