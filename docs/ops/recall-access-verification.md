# Embedded recall counter verification

On 28 December 2026, the staged release at `dc8e33f99a8f079c04d5dd8d0c02ee2177291025` passed the native storage check on macOS arm64 with Node 26.15.1 and embedded SurrealDB 4.1.0. The release came from a Git archive of that commit, with the locked native dependencies installed under `src`. The test used disposable stores.

The old string-ID update left both counters at zero. The [native check](../../scripts/check-compact-index.mjs#L93) reads both counters back. An unrelated project changed neither counter. Passing the bare and qualified IDs of one visible memory together incremented each counter exactly once. The foreign user's memory and the other session's memory were unchanged.

The command exited with status 0.

    node --import tsx scripts/check-compact-index.mjs
    migration, interruption, resume, rollback and subsequent writes passed
    scope, updates, erasure, races, rollback and restore passed
    crash recovery and shutdown during warmup passed

SHA-256 of the tested inputs

    334f399fda0979263d365e96d38bc02209c084ad6152ee9c3d98da5cb9e73b6f  scripts/check-compact-index.mjs
    3ad350f1c8d401ca8d0150f74fae29c2c1f0e95f5abde4e168191b9097a8c924  src/storage/surreal/memory-crud-store.ts
    8ccf019ea432d5c67374c9a1ba397ded5964dd2d3389a5cfa1438ab0330497a3  src/recall/orchestrator/recall-orchestrator.ts
    3a376bf0a2c96174066ce74d8e5c9407932e155135f54112594134170d8aae38  src/package-lock.json
