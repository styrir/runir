# Storage DOX - SurrealDB, Writes, Embeddings

## Purpose

Persistence, indexing, write lifecycle, embeddings, reranking providers, and read-your-writes overlay for operational recall.

## Ownership

- `surreal/**`: SurrealDB schema, stores, migrations, session turns, sessions, phase-2/noema/semiote persistence, and continuity-state, continuity-gap and continuity-evidence persistence. `surreal-store.ts` is a re-export barrel over `surreal-client.ts`, `memory-schema-bootstrap.ts`, `memory-crud-store.ts`, `session-watermark-store.ts`, `embedding-fingerprint-store.ts`, `supersede-shadow-store.ts`, `rejection-log-store.ts`, `project-state-store.ts`, and `processing-lineage-schema.ts`. Moves here are behavior-preserving only: do not rewrite SurrealQL planner-sensitive queries when moving code.
- `writes/**`: write arbitration, dedup/merge/supersede/create decisions, trace event emission. Façade is `write-arbitrator.ts` (pipeline + frozen re-exports). Leaf modules: `write-signals.ts` (tag/text signals + `mergeKeepBothReason`), `write-flags.ts` (env-flag readers), `referent-keys.ts` (`incomingReferentKeys`/`candidateReferentKeys`), `recent-writes.ts` (recent-cache helpers), `shadow-snapshots.ts` (`snapshotCandidate`/`snapshotRecentWrite`), `overlay-lifecycle.ts` (`OverlayHandle` + put/trace helpers), plus existing `referent-identity.ts`, `supersession-judge.ts`, `supersede-guards.ts`, `text-normalize.ts`, `overlay-supersession.ts`.
- `overlay/**`: read-your-writes pending durable-index visibility.
- `embeddings/**`: embedding client/provider abstraction; providers: `ollama-provider.ts`, `nomic-provider.ts`, `llamacpp-provider.ts` (OpenAI-compatible `/v1/embeddings`; env via `resolveEmbeddingProvider` in `src/shared/config.ts`).
- `reranking/`: reranker provider implementation.

## Local Contracts

- SurrealDB is the operational source of truth.
- The `processing_lineage` hierarchy is optional and additive. `processing-lineage-schema.ts` must inspect the exact `INFO FOR TABLE` parent, nested and array-element definitions before accepting an existing hierarchy; partial, incompatible or extra definitions refuse before protected writes. Legacy rows stay absent and are never backfilled.
- Protected writes (create, known-id merge, supersede, Noema promotion) use the exact authority mint result at the point of use, write top-level canonical `processing_lineage` in one transaction, join incoming and stored lineage monotonically, and guard the stored user/lineage snapshot with compare-and-set plus affected-row assertions. Id collisions fail atomically (`CREATE ONLY`). A transaction error is reconciled with bounded metadata-only readback as committed, rolled back or unresolved; the SDK error is never proof of rollback and the write is never blindly retried. Generic arbitration, consolidation, staleness and archival paths touch only absent-lineage rows; protected rows stay outside them.
- Generic supersede preparation (`prepareSupersedeMemory`) is read-only and provider-free. It captures the exact DB/table/user context, reads a content-free metadata projection before any full-row witness (a server-side `crypto::sha256` digest), and refuses on a wrong user, invalid target metadata or present lineage. Its input freeze rejects symbol keys, functions and accessors; the one exception is the similarity-search candidate's own lineage carrier, which is left out of the copy at the top level and never read. The replacement's `writeSource` may be an arbitration source or the runtime label the write arbitrator forwards (`capture`, `agent-write`, `session-end`); anything else is refused. Mutation batches use one server-generated transaction timestamp and full digest-plus-metadata compare-and-set guards.
- Noema promotion selects id, user, lineage and non-content branch metadata before any payload read, refuses present lineage, and derives content only from the guarded row, never from the caller's carrier. Support rows, source markers and the target mutation are guarded in one `queryTransaction`.
- Preserve the source memory and exact session of each warmed focus and progress field. Both Forget paths clear matching fields and refresh stored continuity in the deletion transaction. See [project-state Forget](../../docs/ops/project-state-forget.md).
- Supersede or inactivate by default; hard-delete only on explicit user intent.
- Continuity-state keys carry a `workspaceId` axis canonicalized to the literal `"-"` (never `null`/`NONE`); the store layer enforces it with `canonicalizeWorkspaceId` at the top of every exported function. New callers pass the raw `workspaceId`. `project_continuity_state` is one canonical row per `(userId, workspaceId, projectKey)`, guarded by a version compare-and-set. Fields with varying nested keys (`source_evidence_refs`, `continuity_gap.evidence`, `candidate_task_preview`, `continuity_evidence.ref`) are stored as JSON strings because a SCHEMAFULL `array<object>` rejects them; parse defensively on read. A failed compare-and-set create is discriminated by re-reading: a raced row is `version_mismatch`; anything else rethrows the real error.
- `continuity_gap` and `continuity_evidence` follow the same canonicalization and a read-then-branch upsert. Dedupe is a UNIQUE index plus a deterministic record id folding the key (`dedupe_key` for gaps; the `(user, workspace, project, source_type, source_id)` tuple for evidence). `first_seen_at` is set once; `dismissed`, `materialized` and `superseded` gap status is sticky unless a caller passes `reopenIfSuperseded`. `continuity_gap.evidence` is detector output; `continuity_evidence` is ingest input; never conflate them. ORDER BY idioms must appear in the SELECT projection.
- Write arbitration features are opt-in env flags in `writes/write-flags.ts`. All default OFF, and with a flag off behavior is byte-identical to before. Each can only turn a supersede or merge into keep-both unless stated: `RUNIR_SUPERSEDE_CUE_GATE` (currentness cue plus same-subject value change enables slot supersession), `RUNIR_SUPERSEDE_JUDGE_GATE` (single-pair OLD/NEW judge, an injected dependency, escalated only on in-band, cued, non-conflicting candidates), `RUNIR_SUPERSEDE_F2_JUDGE_CONFIRM` (the judge as a negative veto only: it may downgrade a supersede to keep-both, never create one), `RUNIR_MERGE_KEEPBOTH_GUARD` (distinct-occasion, cross-entity and ambiguous slot-change merges keep both), `RUNIR_ADDITIVE_SKIP_GUARD` (a near-duplicate that adds enough novel tokens is kept), `RUNIR_SUPERSEDE_TEMPORAL_GUARD` (durability and temporal-ordering predicates in `writes/supersede-guards.ts` keep both), `RUNIR_ATOMICFACT_IDENTITY_PROOF` (atomic-fact identity as a correction proof), and `RUNIR_SUPERSEDE_SHADOW` (observe-only logging of what the other flags would have decided; it changes no applied behavior).
- Supersession invariants: a deterministic-text match only nominates a candidate and never authorizes retirement on its own; an anchor `conflict` verdict vetoes at every band; text overlap alone is never proof of identity. The supersede-candidacy floor is an optional `ArbitrationConfig.supersedeCandidateFloor` that defaults to the effective merge threshold. Shadow rows carry `live_flags` and a schema version (`src/storage/surreal/shadow-schema.ts` is the single source of truth for the DDL and the report script); never analyze rows from before and after a schema or flag-set change as one pool. Test-only seams (`nowMs`, `shadowCorrelationId`, `shadowJudge`) are optional and omitted in production.
- Do not bypass write arbitration for durable memory writes.
- Preserve lineage, trace event separation (`memory_committed` vs `memory_indexed`), and overlay read-your-writes semantics.
- SurrealDB planner quirks are load-bearing: verify query shape before “simplifying” graph edge or `id IN` patterns.
- Embedding dimension/model fingerprints are correctness guards, not cosmetic metadata.
- Owned read projections select the top-level `processing_lineage` field and call `attachSelectedSearchHitLineage`. The shared one-argument mapper stays selection-agnostic and returns `unavailable`. Generic similarity search keeps its `processing_lineage = NONE` predicate.
- The read-your-writes overlay keeps the lineage carrier neutral. `mergeOverlayLeg` validates requested-id membership, both user identities and `active === true` before reading lineage; missing, malformed, foreign, inactive or unrequested rows fail closed. Overlay text and score precedence never authorize or replace current durable lineage state.

## Work Guidance

- Trace storage and retrieval code before changing queries, write arbitration, reranking, or scope filtering.
- Pair with the `surrealdb-3x-patterns` skill for nontrivial SurrealDB query/schema changes.
- Trace all callers before changing schema fields, row shapes, arbitrator decisions, or event fields.

## Verification

- Storage/write changes: focused storage/write tests plus `npm run typecheck`.
- Schema/event changes: run schema validation where relevant.
- Real-DB tests should use the established skip-without-DB pattern and isolated test DBs.

## Child DOX Index

This subtree has no child AGENTS.md files yet.
