import { createHash } from "node:crypto";
import { mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, it, expect, vi, beforeEach } from "vitest";

// Rúnir-pn1l Q4 U0 (2026-07-07) — SPOOF REGRESSION.
//
// Route-level test for the `/memory/store` identity-metadata strip + the
// noemaClaimKey proof-arm drop, exercised TOGETHER through the real HTTP app
// and the real arbitrateWrite (only surreal-store.js / config-adjacent
// leaves are mocked — write-arbitrator.js is deliberately NOT mocked so the
// real proveReferentIdentity / anchor-conflict veto runs).
//
// Scenario: a caller injects `metadata.noemaClaimKey` (and separately
// `metadata.atomicFact`) that matches a stored candidate's, while the two
// facts carry a genuine referent-anchor CONFLICT (same file_line KIND,
// different line — the exact class this brief's setsEqual fix targets;
// Codex code-review P2, 2026-07-07: the earlier "conflicting project tags"
// premise was moot, since `factMetadata()` unconditionally overwrites
// `metadata.tags` with `fact.tags` before it ever reaches arbitration —
// `memory/index.ts:219-221` — so tags sent by the caller are discarded
// regardless of this fix). Before this fix, a matching noemaClaimKey/
// atomicFact alone could PROVE referent identity and authorize a supersede/
// merge across genuinely different facts — an unauthenticated
// client-injected "proof of identity". After this fix:
//   1. The route strips noemaClaimKey/atomicFact from client-supplied metadata
//      before it ever reaches write arbitration (defense-in-depth).
//   2. noemaClaimKey is no longer a ReferentKeys proof arm at all, so even if
//      it reached arbitration unstripped it could not prove identity.
//   3. The genuine anchor conflict deterministically forces the merge-band
//      anchor-conflict veto (outcome: "create"), which ALSO guarantees
//      upsertMemory — not updateMemoryText — is the fn that persists, since
//      updateMemoryText's continuityMetadata param cannot structurally carry
//      noemaClaimKey/atomicFact at all (asserting against it would prove
//      nothing regardless of the fix).
// Net: NO supersede/merge, and the metadata argument ACTUALLY PERSISTED by
// upsertMemory never carries the injected identity-proof keys.

const { mockFindSimilarMemories, mockLogSupersedeShadow, mockSupersedeMemory, mockUpdateMemoryText, mockUpsertMemory } =
  vi.hoisted(() => ({
    mockFindSimilarMemories: vi.fn().mockResolvedValue([]),
    mockLogSupersedeShadow: vi.fn().mockResolvedValue(undefined),
    mockSupersedeMemory: vi.fn().mockResolvedValue(undefined),
    mockUpdateMemoryText: vi.fn().mockResolvedValue(undefined),
    mockUpsertMemory: vi.fn().mockResolvedValue("new-id"),
  }));

// ---------------------------------------------------------------------------
// Mock all side-effect modules index.ts/server.ts import at module level.
// Deliberately mirrors payload-write-source.test.ts's scaffold, EXCEPT
// write-arbitrator.js is NOT mocked (the real arbitrateWrite must run so the
// real proveReferentIdentity / anchor-conflict veto is exercised).
// ---------------------------------------------------------------------------

vi.mock("@hono/node-server", () => ({
  serve: vi.fn(),
}));

vi.mock("../shared/config.js", () => ({
  parseConfig: vi.fn().mockReturnValue({
    userId: "default-user",
    autoRecall: true,
    autoCapture: true,
    topK: 5,
    customPrompt: undefined,
    surrealdb: { url: "http://localhost:8000", username: "root", password: "", namespace: "main", database: "main" },
    embedder: { provider: "ollama", model: "nomic-embed-text:v1.5", baseURL: "http://localhost:11434", dimensions: 8, timeoutMs: 4000 },
    reranker: { provider: "local" },
  }),
  validateRerankerConfig: vi.fn().mockReturnValue({ provider: "local" }),
  resolveEmbeddingProvider: vi.fn().mockReturnValue({
    embedQuery: vi.fn().mockResolvedValue(makeVec(0)),
    embedDocument: vi.fn().mockResolvedValue(makeVec(0)),
    fingerprint: vi.fn().mockReturnValue("mock-fingerprint"),
  }),
  resolveCaptureApiKey: vi.fn().mockReturnValue("test-api-key"),
}));

vi.mock("../storage/surreal/surreal-store.js", () => {
  class MockSurrealClient { query = vi.fn().mockResolvedValue([[]]); close = vi.fn(); }
  return {
    SurrealClient: MockSurrealClient,
    ACTIVE_MEMORY_FILTER: "AND (active = NONE OR active = true)",
    createWatermark: vi.fn().mockResolvedValue(undefined),
    deleteMemoryById: vi.fn(),
    ensureBm25Index: vi.fn().mockResolvedValue(undefined),
    ensureSessionWatermarksTable: vi.fn().mockResolvedValue(undefined),
    ensureEmbeddingMetadataTable: vi.fn().mockResolvedValue(undefined),
    ensureMemoryEnrichmentSchema: vi.fn().mockResolvedValue(undefined),
    ensureSupersedeShadowTable: vi.fn().mockResolvedValue(undefined),
    extractId: vi.fn((id: string) => id),
    getLastWatermark: vi.fn().mockResolvedValue(null),
    getMemoryById: vi.fn(),
    getMemoryHealth: vi.fn(),
    getMemoryLineage: vi.fn(),
    getEmbeddingFingerprint: vi.fn().mockResolvedValue(null),
    setEmbeddingFingerprint: vi.fn().mockResolvedValue(undefined),
    listMemories: vi.fn(),
    listRecentMemories: vi.fn(),
    restoreMemoryById: vi.fn(),
    ensureRejectionLogTable: vi.fn().mockResolvedValue(undefined),
    ensureAttributionFields: vi.fn().mockResolvedValue(undefined),
    backfillHasPath: vi.fn().mockResolvedValue(0),
    logRejection: vi.fn().mockResolvedValue(undefined),
    ensureProjectStateTable: vi.fn().mockResolvedValue(undefined),
    compareAndSwapProjectState: vi.fn().mockImplementation(async (_db: any, state: any) => ({
      id: "ps-1",
      ...state,
      version: (state.expectedVersion ?? 0) + 1,
    })),
    upsertProjectState: vi.fn().mockResolvedValue({ id: "ps-1", userId: "test", activeTicketIds: [], blockers: [], nextSteps: [], supportingMemoryIds: [], confidence: 0.8, updatedAt: new Date().toISOString() }),
    getProjectState: vi.fn().mockResolvedValue(null),
    getProjectStateForCaptureContext: vi.fn().mockResolvedValue(null),
    listRecentFactsForCaptureContext: vi.fn().mockResolvedValue([]),
    listNearbyExistingForCaptureContext: vi.fn().mockResolvedValue([]),
    listContinuityMemoryHits: vi.fn().mockResolvedValue([]),
    hydrateLatestStateRepresentativeHits: vi.fn().mockResolvedValue([]),
    projectStateRecordId: vi.fn().mockReturnValue("project_state_test123"),
    invalidateContinuityStateRecords: vi.fn().mockResolvedValue(0),
    // The write-arbitration surface actually exercised by this test:
    findSimilarMemories: mockFindSimilarMemories,
    logSupersedeShadow: mockLogSupersedeShadow,
    supersedeMemory: mockSupersedeMemory,
    updateMemoryText: mockUpdateMemoryText,
    upsertMemory: mockUpsertMemory,
  };
});

vi.mock("../capture/source-turn-spool.js", () => ({
  SourceTurnSpool: class {
    initialize = vi.fn().mockResolvedValue(undefined);
    forgetSession = vi.fn().mockResolvedValue([]);
    forgetUser = vi.fn().mockResolvedValue([]);
    forget = vi.fn().mockResolvedValue(undefined);
    snapshot = vi.fn().mockReturnValue({
      appended: 0, replayed: 0, appendFailures: 0, persistFailures: 0, conflicts: 0, pending: 0, pendingBytes: 0,
    });
  },
}));

vi.mock("../recall/query/memory-query.js", () => ({
  runHybridQuery: vi.fn().mockResolvedValue([]),
  runHybridQueryWithEvidenceTable: vi.fn().mockResolvedValue([]),
  runHybridQueryWithEvidenceTableAndEntityTrace: vi.fn().mockResolvedValue({ hits: [], entityMatches: [], legRanks: {} }),
  vectorSearch: vi.fn().mockResolvedValue([]),
}));

vi.mock("../storage/surreal/runir-session-store.js", () => ({
  ensureRunirSessionTable: vi.fn().mockResolvedValue(undefined),
  resolveRunirSession: vi.fn().mockResolvedValue({
    id: "runir_session_test123",
    userId: "default-user",
    projectIdentitySource: "absent",
    nativeSessionAliases: [],
    status: "active",
    openedAt: "2026-07-07T08:00:00.000Z",
    lastSeenAt: "2026-07-07T08:00:00.000Z",
    resolverKey: "resolver",
  }),
}));

vi.mock("../capture/extraction/capture.js", () => ({
  extractMemories: vi.fn().mockResolvedValue([]),
  normalizeCaptureMessages: vi.fn().mockImplementation((msgs: any[]) => msgs),
  resolveCapturePrompt: vi.fn().mockReturnValue("test-prompt"),
  segmentAndSummarize: vi.fn().mockResolvedValue({ topics: [] }),
  normalizeExtractedFact: vi.fn().mockImplementation((raw: any) => ({
    l2: raw.l2,
    l0: raw.l2.slice(0, 100),
    l1: "- " + raw.l2.slice(0, 100),
    confidence: raw.confidence ?? 0.7,
    category: "cases",
    tier: "working",
    tags: [],
    factKey: "cases:test-abc123",
  })),
  isNoisyFact: vi.fn().mockReturnValue(false),
  extractTopicTags: vi.fn().mockReturnValue([]),
  batchDedupFacts: vi.fn().mockImplementation(async (facts: any[]) => facts),
  STOP_WORDS: new Set(["the", "and", "for", "with", "this", "that"]),
}));

vi.mock("../capture/extraction/noise-prototype-bank.js", () => {
  class MockNoisePrototypeBank {
    initialized = false;
    size = 0;
    init = vi.fn().mockResolvedValue(undefined);
    isNoise = vi.fn().mockReturnValue(false);
    learn = vi.fn();
  }
  return { NoisePrototypeBank: MockNoisePrototypeBank };
});

vi.mock("../recall/intent/intent-analyzer.js", () => ({
  analyzeIntent: vi.fn().mockReturnValue({ categories: [], depth: "full", confidence: 0.3, label: "fact" }),
  applyCategoryBoost: vi.fn().mockImplementation((results: any[]) => results),
}));

vi.mock("../lifecycle/compaction/memory-compactor.js", () => ({
  runCompaction: vi.fn().mockResolvedValue(null),
  DEFAULT_COMPACTION_CONFIG: { enabled: false },
}));

vi.mock("../recall/selection/recall-selection.js", () => ({
  formatRecallInjection: vi.fn().mockReturnValue("injected"),
  formatRecallInjectionFromRendered: vi.fn().mockReturnValue("injected-rendered"),
  toToolSearchResults: vi.fn().mockReturnValue({ results: [] }),
  toAuditSearchResults: vi.fn().mockReturnValue({ results: [] }),
  postProcessRecallResults: vi.fn().mockImplementation((hits: any[]) => hits),
}));

vi.mock("../recall/query/scope-predicate.js", () => ({
  resolveScopeFilter: vi.fn().mockReturnValue(undefined),
  resolveWriteScope: vi.fn().mockReturnValue({ scope: "user", sessionId: undefined }),
  resolveAttrField: vi.fn().mockReturnValue(undefined),
  resolveAttributionFilter: vi.fn().mockReturnValue({ whereClause: "", vars: {} }),
  mergeFilters: vi.fn().mockReturnValue({ whereClause: "", vars: {} }),
  applyRecallSoftFilters: vi.fn().mockImplementation((hits) => hits),
}));

vi.mock("../lifecycle/semion/lock.js", () => ({
  ensureConsolidationLockTable: vi.fn().mockResolvedValue(undefined),
  ensureStalenessBacklogTable: vi.fn().mockResolvedValue(undefined),
}));

vi.mock("../lifecycle/semion/consolidation.js", () => ({
  ensureConsolidationLogTable: vi.fn().mockResolvedValue(undefined),
  ensureConsolidationStateTable: vi.fn().mockResolvedValue(undefined),
  startConsolidationScheduler: vi.fn().mockResolvedValue(() => {}),
}));

vi.mock("../lifecycle/semion/staleness-pass.js", () => ({
  runStalenessPass: vi.fn().mockResolvedValue(undefined),
}));

vi.mock("../entities/entity-store.js", () => ({
  ensureEntityTables: vi.fn().mockResolvedValue(undefined),
  findEntityByName: vi.fn().mockResolvedValue([]),
  getEntityNeighbors: vi.fn().mockResolvedValue([]),
  getSupportingMemoryIds: vi.fn().mockResolvedValue([]),
  linkEntityToMemory: vi.fn().mockResolvedValue(undefined),
}));

vi.mock("../entities/entity-arbitrator.js", () => ({
  normalizeEntityName: vi.fn((n: string) => n.toLowerCase()),
  arbitrateEntity: vi.fn().mockResolvedValue({ entityId: "e1", outcome: "create" }),
}));

vi.mock("../entities/entity-extractor.js", () => ({
  extractEntities: vi.fn().mockResolvedValue([]),
}));

vi.mock("../capture/continuity/salience-schema.js", () => ({
  ensureSalienceSchema: vi.fn().mockResolvedValue(undefined),
}));

vi.mock("../capture/continuity/salience-prototypes.js", () => ({
  upsertSeedPrototypes: vi.fn().mockResolvedValue(undefined),
  deriveCentroids: vi.fn().mockResolvedValue(undefined),
  fetchSalienceCentroids: vi.fn().mockResolvedValue(new Map()),
  SEED_PROTOTYPES: [],
}));

vi.mock("../capture/continuity/session-salience.js", () => ({
  scoreSessionSalience: vi.fn().mockResolvedValue({
    score: 0.8,
    hardOverride: false,
    signals: { lexicalDensity: 0.5, causalMarkerCount: 0, technicalArtifactScore: 0.5 },
    reason: "mock",
    vectorSignals: undefined,
  }),
  setSalienceVectorReady: vi.fn(),
  salienceVectorReady: false,
}));

vi.mock("../shared/debug-logger.js", () => ({
  makeDebugLogger: vi.fn().mockReturnValue({
    segmentation: vi.fn(), factExtraction: vi.fn(), arbitrationOutcome: vi.fn(),
    entityExtraction: vi.fn(), entityOutcome: vi.fn(), recallResults: vi.fn(),
    watermark: vi.fn(), normalize: vi.fn(), salience: vi.fn(),
  }),
}));

vi.mock("../lifecycle/semion/dag-guard.js", () => ({
  wouldCreateCycle: vi.fn().mockResolvedValue(false),
}));

function makeVec(seed: number, len = 8): number[] {
  return Array.from({ length: len }, (_, i) => (i === seed % len ? 1 : 0));
}

import { createApp } from "../../index.js";
import { loadScopedServicePolicy } from "../app/scoped-authority.js";
// `recentWrites` is a REAL module-level in-memory dedup cache (not mocked here —
// write-arbitrator.js/runtime.ts are deliberately left real so the actual
// proveReferentIdentity/anchor-conflict veto runs). It must be cleared between
// tests in this file, otherwise test 2's write can be caught by test 1's
// exact-normalized-duplicate skip band (recentWrites persists across `it()`
// blocks within the same test file/module graph).
import { bm25StatsCache, overlayRegistry, recentWrites, runtime } from "../app/runtime.js";
import { prepareSourceTurn } from "../capture/source-turn-identity.js";
import { getMemoryById, getMemoryLineage } from "../storage/surreal/surreal-store.js";
import { ProducerPolicyRefusalError } from "../app/processing-policy/authority.js";

function getApp() { return createApp(); }

const NOW = new Date().toISOString();

describe("memory-store-identity-spoof (Rúnir-pn1l Q4 U0, 2026-07-07)", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockFindSimilarMemories.mockResolvedValue([]);
    mockLogSupersedeShadow.mockResolvedValue(undefined);
    mockSupersedeMemory.mockResolvedValue(undefined);
    mockUpdateMemoryText.mockResolvedValue(undefined);
    mockUpsertMemory.mockResolvedValue("new-id");
    recentWrites.clear();
    delete process.env.RUNIR_SUPERSEDE_CUE_GATE;
    delete process.env.RUNIR_MERGE_KEEPBOTH_GUARD;
    delete process.env.RUNIR_ADDITIVE_SKIP_GUARD;
    delete process.env.RUNIR_SUPERSEDE_TEMPORAL_GUARD;
    delete process.env.RUNIR_SUPERSEDE_JUDGE_GATE;
    delete process.env.RUNIR_SUPERSEDE_CANDIDATE_FLOOR;
    delete process.env.RUNIR_SUPERSEDE_SHADOW;
  });

  it("injected noemaClaimKey matching a conflicting candidate does NOT supersede; persisted upsertMemory metadata carries no injected key", async () => {
    // Rúnir-pn1l Q4 U0 P2 fix (Codex code-review, 2026-07-07): the prior version of
    // this test used "conflicting project tags" as the differentiator, but that premise
    // is moot — factMetadata() unconditionally overwrites metadata.tags with fact.tags
    // (memory/index.ts:219-221; the mocked normalizeExtractedFact always returns tags:
    // []), so any tags the caller sends are discarded before arbitration ever sees them.
    // This version instead uses a real referent-anchor conflict (same file_line anchor
    // KIND, DIFFERENT line — the exact class of conflict this brief's fix targets) as
    // the genuine differentiator between the two facts, which ALSO deterministically
    // forces the merge-band anchor-conflict veto to fire (outcome: "create", not
    // "merge-update"), guaranteeing upsertMemory (not updateMemoryText) is the fn that
    // actually persists — updateMemoryText's continuityMetadata param shape
    // (memoryRole/validAt/continuitySubjectKey only, surreal-store.ts:836-840) cannot
    // structurally carry noemaClaimKey/atomicFact at all, so asserting against it would
    // prove nothing regardless of the fix.
    //
    // Same statement key ("deploy target") on both sides so F1 (deterministic_text)
    // NOMINATES the candidate — the veto, not a missing nomination, must be what stops
    // the supersede. The caller also injects a noemaClaimKey that matches the
    // candidate's exactly — an attempted spoof of the key:noemaClaimKey proof arm that
    // (pre-fix) could alone PROVE referent identity and authorize a supersede/merge.
    mockFindSimilarMemories.mockResolvedValue([
      {
        id: "candidate-1",
        l2: "deploy target: src/config.ts:10 needs an update",
        similarity: 0.90,
        createdAt: NOW,
        updatedAt: NOW,
        noemaClaimKey: "claim:spoofed-shared-key",
      },
    ]);

    const app = getApp();
    const res = await app.request("/memory/store", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        // Same file_line KIND (src/config.ts) but a DIFFERENT line (99 vs 10) — a real
        // anchor conflict, not a tag artifact that factMetadata would discard anyway.
        text: "deploy target: src/config.ts:99 needs an update",
        metadata: {
          noemaClaimKey: "claim:spoofed-shared-key",
        },
      }),
    });

    expect(res.status).toBe(200);
    const json = await res.json();
    expect(json.success).toBe(true);
    expect(json.outcome).toBe("create");
    expect(mockSupersedeMemory).not.toHaveBeenCalled();
    expect(mockUpdateMemoryText).not.toHaveBeenCalled();

    // Assert the ACTUAL persisted metadata argument, not an incidental object in the
    // call args. upsertMemory's signature is (db, id, text, userId, embedding, metadata,
    // scope, sessionId, lifecycle, tableName) — metadata is positional argument index 5
    // (write-arbitrator.ts create-path call site, `await upsertMemory(input.db, id,
    // input.text, input.userId, input.embedding, { ...input.metadata, ... }, ...)`).
    expect(mockUpsertMemory).toHaveBeenCalledTimes(1);
    const persistedMetadata = mockUpsertMemory.mock.calls[0][5] as Record<string, unknown>;
    expect(persistedMetadata).toBeDefined();
    expect(persistedMetadata.noemaClaimKey).toBeUndefined();
  });

  it("injected atomicFact matching a conflicting candidate does NOT supersede; persisted upsertMemory metadata carries no injected atomicFact", async () => {
    // Same P2 fix as above, mirrored for the atomicFact spoof arm. Distinct l2 text vs
    // the noemaClaimKey test above (different file path in the anchor, different
    // statement-key value) — the module-level recentWrites cache in runtime.ts is real
    // and shared across tests in this file, so an identical incoming text here would be
    // caught by the earlier exact-duplicate skip band instead of exercising this test's
    // own scenario.
    mockFindSimilarMemories.mockResolvedValue([
      {
        id: "candidate-2",
        l2: "release target: src/deploy.ts:10 needs an update",
        similarity: 0.90,
        createdAt: NOW,
        updatedAt: NOW,
        atomicFact: { subject: "shared-subject", predicate: "shared-predicate", value: "candidate-value" },
      },
    ]);

    const app = getApp();
    const res = await app.request("/memory/store", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        text: "release target: src/deploy.ts:99 needs an update",
        metadata: {
          // Injected atomicFact with the SAME subject|predicate as the candidate's
          // (an attempted spoof of the key:atomicFactIdentity proof arm).
          atomicFact: { subject: "shared-subject", predicate: "shared-predicate", value: "incoming-value" },
        },
      }),
    });

    expect(res.status).toBe(200);
    const json = await res.json();
    expect(json.success).toBe(true);
    expect(json.outcome).toBe("create");
    expect(mockSupersedeMemory).not.toHaveBeenCalled();
    expect(mockUpdateMemoryText).not.toHaveBeenCalled();

    expect(mockUpsertMemory).toHaveBeenCalledTimes(1);
    const persistedMetadata = mockUpsertMemory.mock.calls[0][5] as Record<string, unknown>;
    expect(persistedMetadata).toBeDefined();
    expect(persistedMetadata.atomicFact).toBeUndefined();

    // A value-only change with the same injected key, close enough (cosine 0.97) for the
    // near-duplicate band. It carries no proof of identity, so the stored fact is not
    // retired; it carries a value the stored fact lacks, so it is not dropped either.
    const stored = {
      id: "candidate-3",
      l2: "Northwind runs client 3.2.",
      similarity: 0.97,
      createdAt: NOW,
      updatedAt: NOW,
      atomicFact: { subject: "northwind", predicate: "runs_client_version", value: "3.2" },
    };
    mockFindSimilarMemories.mockResolvedValue([stored]);
    const store = async (text: string) => (await app.request("/memory/store", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        text,
        metadata: { atomicFact: { subject: "northwind", predicate: "runs_client_version", value: "4.1" } },
      }),
    })).json();

    const corrected = await store("Northwind runs client 4.1.");
    expect(corrected).toMatchObject({ success: true, outcome: "create", matchedId: "candidate-3" });
    expect(corrected.id).not.toBe("candidate-3");
    expect(corrected.reason).toContain("kept both");
    expect(mockUpsertMemory).toHaveBeenCalledTimes(2);
    expect(mockUpsertMemory.mock.calls[1][2]).toBe("Northwind runs client 4.1.");

    // A correction in other words (cosine 0.90, the merge band) is kept as its own fact,
    // not folded into the old one.
    mockFindSimilarMemories.mockResolvedValue([{ ...stored, similarity: 0.90 }]);
    const reworded = await store("Correction: Northwind upgraded to client 4.1 this morning and no longer runs 3.2.");
    mockFindSimilarMemories.mockResolvedValue([stored]);
    expect(reworded).toMatchObject({ success: true, outcome: "create", matchedId: "candidate-3" });
    expect(reworded.reason).toContain("the matched memory lacks");
    // A code the stored fact already holds in lower case is not a new value: the save,
    // which neither contains nor is contained by the stored text, merges as before.
    mockFindSimilarMemories.mockResolvedValue([{ ...stored, l2: "Northwind runs the pong client.", similarity: 0.90 }]);
    expect((await store("Northwind keeps the PONG client.")).outcome).toBe("merge-update");
    mockUpdateMemoryText.mockClear();
    mockFindSimilarMemories.mockResolvedValue([stored]);
    expect(mockUpsertMemory).toHaveBeenCalledTimes(3);

    // A genuine duplicate is still skipped, and the response names the fact and the reason.
    // (Every mocked embedding is identical, so clear the cache of recent saves first.)
    recentWrites.clear();
    const duplicate = await store("Northwind runs the client 3.2.");
    expect(duplicate).toMatchObject({ success: true, outcome: "skip", id: "candidate-3", matchedId: "candidate-3" });
    expect(duplicate.reason).toContain("skipped similar recent memory");
    // Saving the skipped text again matches only the cache of recent saves, which holds
    // no stored row with that wording. The skip still names the fact.
    const duplicateAgain = await store("Northwind runs the client 3.2.");
    expect(duplicateAgain).toMatchObject({ success: true, outcome: "skip", id: "candidate-3", matchedId: "candidate-3" });
    // The same holds when the duplicate is caught by the in-memory cache of recent saves.
    recentWrites.clear();
    mockFindSimilarMemories.mockResolvedValue([]);
    const first = await store("Northwind runs client 3.2.");
    expect(first.outcome).toBe("create");
    const repeated = await store("Northwind runs client 3.2.");
    expect(repeated).toMatchObject({ success: true, outcome: "skip", id: first.id, matchedId: first.id });
    expect(repeated.reason).toContain("duplicate");

    expect(mockUpsertMemory).toHaveBeenCalledTimes(4);
    expect(mockSupersedeMemory).not.toHaveBeenCalled();
    expect(mockUpdateMemoryText).not.toHaveBeenCalled();

    // A save that names the fact it replaces. Each refusal writes nothing.
    const lineage = vi.mocked(getMemoryLineage);
    const named = { id: "fact-3", text: "Northwind runs client 3.2.", active: true, scope: "user", createdAt: NOW };
    const successor = (id: string, text: string) => [
      { ...named, active: false, supersededBy: id }, { id, text, active: true, scope: "user" },
    ];
    const replace = async (text: string, replaces: unknown) => {
      const res = await app.request("/memory/store", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ text, replaces, metadata: { atomicFact: stored.atomicFact } }),
      });
      return { status: res.status, ...(await res.json()) };
    };
    recentWrites.clear();
    for (const [chain, replaces, status, why] of [
      [[named], "not an id!", 400, "must be the id of one stored fact"],
      [[named], 7, 400, "must be the id of one stored fact"],
      [[], "fact-3", 404, "no fact fact-3 for this user"], // missing, or another user's
      [[{ ...named, scope: "session" }], "fact-3", 409, "different scope"],
      [successor("fact-9", "Northwind runs client 5.0."), "fact-3", 409, "already retired"],
      [[{ ...named, active: false, inactiveReason: "forgotten" }], "fact-3", 409, "already retired"],
    ] as const) {
      lineage.mockResolvedValue(chain as any);
      const refused = await replace("Northwind runs client 4.1.", replaces);
      expect(refused, why).toMatchObject({ status, success: false });
      expect(refused.error).toContain(why);
    }
    expect(mockUpsertMemory).toHaveBeenCalledTimes(4);
    expect(mockSupersedeMemory).not.toHaveBeenCalled();

    // The name alone retires the fact: no similar candidate is offered.
    lineage.mockResolvedValue([named] as any);
    mockFindSimilarMemories.mockResolvedValue([{ ...stored, id: "fact-3" }]);
    expect(await store("Northwind runs client 3.2.")).toMatchObject({ outcome: "skip", id: "fact-3" });
    const replaced = await replace("Northwind runs client 4.1.", "fact-3");
    expect(replaced).toMatchObject({ status: 200, outcome: "supersede", matchedId: "fact-3", replacedId: "fact-3" });
    expect(mockSupersedeMemory).toHaveBeenCalledTimes(1);
    const [, retired, replacement] = mockSupersedeMemory.mock.calls[0];
    expect(retired).toMatchObject({ id: "fact-3", l2: "Northwind runs client 3.2." });
    expect(replacement).toMatchObject({ id: replaced.id, l2: "Northwind runs client 4.1.", userId: "default-user", scope: "user" });
    expect(replacement.metadata.atomicFact).toBeUndefined();
    // The retired value saved again is stored, not skipped against the retired fact.
    mockFindSimilarMemories.mockResolvedValue([]);
    expect((await store("Northwind runs client 3.2.")).id).not.toBe("fact-3");
    expect(mockUpsertMemory).toHaveBeenCalledTimes(5);

    // The same request again, and a save equal to the named fact, change nothing.
    lineage.mockResolvedValue(successor(replaced.id, "Northwind runs client 4.1.") as any);
    expect(await replace("Northwind runs client 4.1.", "fact-3")).toMatchObject({ status: 200, outcome: "skip", id: replaced.id });
    lineage.mockResolvedValue([named] as any);
    expect(await replace("northwind runs client 3.2.", "fact-3")).toMatchObject({ status: 200, outcome: "skip", id: "fact-3" });
    expect(mockSupersedeMemory).toHaveBeenCalledTimes(1);
    expect(mockUpsertMemory).toHaveBeenCalledTimes(5);

    // The new value is already stored as another active fact: that fact becomes the
    // replacement, so no second copy is written.
    recentWrites.clear();
    mockFindSimilarMemories.mockResolvedValue([{ ...stored, id: "fact-4", l2: "Northwind runs client 4.1.", similarity: 0.999 }]);
    // Not reused: a copy in another scope or session, one a protected producer wrote, a
    // fact that is only similar, and one that already replaced another fact.
    const l2 = "Northwind runs client 4.1.";
    for (const row of [
      { payload: { l2, scope: "session", sessionId: "s-1" } },
      { payload: { l2, scope: "user" }, processing_lineage: { version: 1 } },
      { payload: { l2: "Northwind runs the client 4.1 build.", scope: "user" } },
      { payload: { l2, scope: "user", supersedesId: "fact-0" } },
    ]) {
      vi.mocked(getMemoryById).mockResolvedValue([{ id: "fact-4", ...row }] as any);
      const fresh = await replace("Northwind runs client 4.1.", "fact-3");
      expect(fresh).toMatchObject({ outcome: "supersede", replacedId: "fact-3" });
      expect(fresh.id).not.toBe("fact-4");
      recentWrites.clear();
    }
    vi.mocked(getMemoryById).mockResolvedValue([{ id: "fact-4", payload: { l2, scope: "user" } }] as any);
    expect(await replace("Northwind runs client 4.1.", "fact-3")).toMatchObject({ outcome: "supersede", id: "fact-4", replacedId: "fact-3" });
    expect(mockSupersedeMemory.mock.calls[5][2]).toMatchObject({ id: "fact-4" });

    // Naming a protected producer's fact is refused with a reason, not reported as a failure.
    mockSupersedeMemory.mockRejectedValueOnce(new ProducerPolicyRefusalError("lineage_present"));
    const protectedFact = await replace("Northwind runs client 6.0.", "fact-3");
    expect(protectedFact).toMatchObject({ status: 409, success: false });
    expect(protectedFact.error).toContain("replace refused: the named fact was written by a protected producer");
    expect(mockUpsertMemory).toHaveBeenCalledTimes(5);

    // Scoped explicit store (`rst_*`): enforces user-scope only, server-bound identity &
    // projectKey (worktree/colliding-basename immune), uniform 403 on cross-project replaces
    // (no existence oracle), project-isolated similarity lookup, and mid-flight revocation.
    const prevApiKey = process.env.RUNIR_API_KEY;
    const prevScopedEnabled = process.env.RUNIR_SCOPED_AUTH_ENABLED;
    const prevScopedGrants = process.env.RUNIR_SCOPED_GRANTS;
    const prevHost = process.env.RUNIR_HOST;
    const northStoreTok = `rst_${"a".repeat(64)}`;
    const userPrefStoreTok = `rst_${"b".repeat(64)}`;
    const multiStoreTok = `rst_${"e".repeat(64)}`;
    const sha = (v: string) => createHash("sha256").update(v).digest("hex");
    const localPeer = { incoming: { socket: { remoteAddress: "127.0.0.1" } } };
    try {
      process.env.RUNIR_API_KEY = "owner-key-for-store-test";
      process.env.RUNIR_HOST = "127.0.0.1";
      process.env.RUNIR_SCOPED_AUTH_ENABLED = "1";
      process.env.RUNIR_SCOPED_GRANTS = JSON.stringify([
        {
          tokenSha256: sha(northStoreTok),
          userId: "u-north",
          client: "claudecode",
          provider: "anthropic",
          project: "project:north",
          operations: ["memory:store"],
          expiresAtMs: Date.now() + 3_600_000,
        },
        {
          tokenSha256: sha(userPrefStoreTok),
          userId: "u-north",
          client: "codex",
          provider: "openai",
          project: null,
          operations: ["memory:store"],
          expiresAtMs: Date.now() + 3_600_000,
        },
        {
          tokenSha256: sha(multiStoreTok),
          userId: "u-north",
          client: "claudecode",
          provider: "anthropic",
          projects: ["project:north", "project:south"],
          operations: ["memory:store"],
          expiresAtMs: Date.now() + 3_600_000,
        },
      ]);
      const policy = loadScopedServicePolicy();
      expect(policy).not.toBeNull();
      const scopedApp = createApp({ scopedPolicy: policy });
      const postScoped = (token: string, rawBody: string | Record<string, unknown>) =>
        scopedApp.request("/memory/store", {
          method: "POST",
          headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
          body: typeof rawBody === "string" ? rawBody : JSON.stringify(rawBody),
        }, localPeer);

      // Malformed JSON -> 400 (never 500)
      expect((await postScoped(northStoreTok, "{bad")).status).toBe(400);

      // Conflicting userId, client, provider, projectId, overlapping project name, non-user scope, longTerm:false -> 403
      for (const bad of [
        { userId: "u-other", text: "nope" },
        { client: "codex", text: "nope" },
        { provider: "openai", text: "nope" },
        { projectId: "south", text: "nope" },
        { projectId: "north-admin", text: "nope" },
        { scope: "session", sessionId: "s1", text: "nope" },
        { longTerm: false, sessionId: "s1", text: "nope" },
      ]) {
        expect((await postScoped(northStoreTok, bad)).status, JSON.stringify(bad)).toBe(403);
      }
      // Projectless user-scope grant rejects any project selector.
      expect((await postScoped(userPrefStoreTok, { projectId: "north", text: "nope" })).status).toBe(403);
      expect((await postScoped(userPrefStoreTok, { project: "project:north", text: "nope" })).status).toBe(403);

      // Cross-project / missing / wrong-scope replaces all return uniform 403 { success: false, error: "forbidden" }.
      for (const chain of [
        [],
        [{ id: "south-1", text: "South receipt", active: true, scope: "user", projectKey: "project:south", createdAt: NOW }],
        [{ id: "north-s", text: "North session", active: true, scope: "session", projectKey: "project:north", createdAt: NOW }],
      ]) {
        lineage.mockResolvedValueOnce(chain as any);
        const res = await postScoped(northStoreTok, { text: "Attempt override", replaces: "south-1" });
        expect(res.status).toBe(403);
        expect(await res.json()).toEqual({ success: false, error: "forbidden" });
      }
      expect(mockUpsertMemory).toHaveBeenCalledTimes(5);

      // Allowed project-bound store from a worktree alias confines findSimilarMemories to project:north.
      recentWrites.clear();
      mockFindSimilarMemories.mockClear();
      mockFindSimilarMemories.mockResolvedValue([]);
      const okNorth = await postScoped(northStoreTok, {
        text: "North uses strict scoped store from worktree.",
        path: "/tmp/north-wt2",
      });
      expect(okNorth.status).toBe(200);
      expect(mockFindSimilarMemories.mock.calls[0][9]).toBe("project:north");
      expect(mockUpsertMemory.mock.calls.at(-1)?.[3]).toBe("u-north");

      // Allowed project-bound replaces targeting a North user-scope fact succeeds.
      lineage.mockResolvedValueOnce([
        { id: "north-1", text: "North old value.", active: true, scope: "user", projectKey: "project:north", createdAt: NOW },
      ] as any);
      const okReplace = await postScoped(northStoreTok, {
        text: "North updated value.",
        replaces: "north-1",
      });
      expect(okReplace.status).toBe(200);
      expect(await okReplace.json()).toMatchObject({ success: true, outcome: "supersede", replacedId: "north-1" });

      // Allowed projectless user-scope preference grant confines similarity lookup to null (projectless only)
      // and refuses replacing a project-bound North fact.
      lineage.mockResolvedValueOnce([
        { id: "north-1", text: "North value", active: true, scope: "user", projectKey: "project:north", createdAt: NOW },
      ] as any);
      expect((await postScoped(userPrefStoreTok, { text: "Override project", replaces: "north-1" })).status).toBe(403);
      mockFindSimilarMemories.mockClear();
      const okPref = await postScoped(userPrefStoreTok, { text: "Prefer concise diff summaries across repos." });
      expect(okPref.status).toBe(200);
      expect(mockFindSimilarMemories.mock.calls[0][9]).toBeNull();

      // One store grant listing North and South: the request must name a listed project;
      // none, an unlisted one, or replacing a fact outside the named project is a uniform 403.
      const upsertsBeforeMulti = mockUpsertMemory.mock.calls.length;
      for (const bad of [
        { text: "No project named." },
        { project: "project:west", text: "Unlisted project." },
      ]) {
        const res = await postScoped(multiStoreTok, bad);
        expect(res.status, JSON.stringify(bad)).toBe(403);
        expect(await res.json()).toEqual({ error: "forbidden" });
      }
      lineage.mockResolvedValueOnce([
        { id: "south-1", text: "South receipt", active: true, scope: "user", projectKey: "project:south", createdAt: NOW },
      ] as any);
      const crossReplace = await postScoped(multiStoreTok, { project: "project:north", text: "Override", replaces: "south-1" });
      expect(crossReplace.status).toBe(403);
      expect(await crossReplace.json()).toEqual({ success: false, error: "forbidden" });
      expect(mockUpsertMemory.mock.calls.length).toBe(upsertsBeforeMulti);
      for (const [named, key] of [["project:south", "project:south"], ["north", "project:north"]] as const) {
        recentWrites.clear();
        mockFindSimilarMemories.mockClear();
        const res = await postScoped(multiStoreTok, { project: named, text: `Stored under ${key} by a two-project grant.` });
        expect(res.status, named).toBe(200);
        expect(mockFindSimilarMemories.mock.calls[0][9]).toBe(key);
      }
      expect((await scopedApp.request("/memory/forget", {
        method: "POST",
        headers: { Authorization: `Bearer ${multiStoreTok}`, "Content-Type": "application/json" },
        body: JSON.stringify({ memoryId: "north-1" }),
      }, localPeer)).status).toBe(403);

      // Mid-flight revocation while resolving lineage withholds write with 403.
      const started = Promise.withResolvers<void>();
      const gate = Promise.withResolvers<any[]>();
      lineage.mockImplementationOnce(() => {
        started.resolve();
        return gate.promise;
      });
      const pending = postScoped(northStoreTok, { text: "Revoked mid-flight.", replaces: "north-1" });
      await started.promise;
      policy!.revoke(sha(northStoreTok));
      gate.resolve([{ id: "north-1", text: "North old value.", active: true, scope: "user", projectKey: "project:north", createdAt: NOW }]);
      expect((await pending).status).toBe(403);

      // Owner-only POST /memory/forget memoryId suppresses sole-supported derived dependents
      // while scoped store tokens remain denied on /memory/forget.
      const scopedForget = await scopedApp.request("/memory/forget", {
        method: "POST",
        headers: { Authorization: `Bearer ${userPrefStoreTok}`, "Content-Type": "application/json" },
        body: JSON.stringify({ memoryId: "north-1" }),
      }, localPeer);
      expect(scopedForget.status).toBe(403);
      const saved = { project: "north", text: "Rehearsal station uses the Cobalt protocol." };
      recentWrites.clear();
      const firstSave = await (await postScoped(multiStoreTok, saved)).json() as { id: string };
      expect(firstSave.id).toBeTruthy();
      expect(await (await postScoped(multiStoreTok, saved)).json()).toMatchObject({ outcome: "skip", id: firstSave.id });
      const previousMap = recentWrites;
      const snapshot = [...previousMap].map(([key, rows]) => [key, [...rows]] as const);
      const okMemForget = await scopedApp.request("/memory/forget", {
        method: "POST",
        headers: { Authorization: "Bearer owner-key-for-store-test", "Content-Type": "application/json" },
        body: JSON.stringify({ userId: "u-north", memoryId: firstSave.id }),
      }, localPeer);
      expect(okMemForget.status).toBe(200);
      expect(await okMemForget.json()).toMatchObject({ success: true, suppressedDependents: [] });

      // An arbitration admitted before deletion may finish afterwards.
      for (const [key, rows] of snapshot) previousMap.set(key, rows);
      const savedAgain = await (await postScoped(multiStoreTok, saved)).json();
      expect(savedAgain).toMatchObject({ outcome: "create" });
      expect(savedAgain.id).not.toBe(firstSave.id);

      // Owner-only POST /memory/forget exact sourceSessionId contract:
      // Exercises real SourceTurnSpool compaction + overlayRegistry eviction + owner auth + validation.
      const { SourceTurnSpool: RealSourceTurnSpool } =
        await vi.importActual<typeof import("../capture/source-turn-spool.js")>("../capture/source-turn-spool.js");
      const spoolDir = mkdtempSync(join(tmpdir(), "runir-forget-route-"));
      try {
        const realSpool = new RealSourceTurnSpool(spoolDir);
        const hmacKey = "route-test-hmac-key";
        const targetTurn = prepareSourceTurn({
          userId: "u-north",
          client: "claudecode",
          sessionId: "project:north::sess-1",
          turnIndex: 1,
          role: "user",
          content: "NORTH_SECRET_PLAINTEXT_TOKEN_ALPHA",
          occurredAt: NOW,
          scope: "user",
          projectKey: "project:north",
        }, hmacKey);
        const prefixNeighborTurn = prepareSourceTurn({
          userId: "u-north",
          client: "claudecode",
          sessionId: "project:north::sess-10",
          turnIndex: 1,
          role: "user",
          content: "NORTH_PREFIX_NEIGHBOR_PLAINTEXT_BETA",
          occurredAt: NOW,
          scope: "user",
          projectKey: "project:north",
        }, hmacKey);
        const southNeighborTurn = prepareSourceTurn({
          userId: "u-north",
          client: "claudecode",
          sessionId: "project:south::sess-1",
          turnIndex: 1,
          role: "user",
          content: "SOUTH_NEIGHBOR_PLAINTEXT_GAMMA",
          occurredAt: NOW,
          scope: "user",
          projectKey: "project:south",
        }, hmacKey);
        await realSpool.appendBatch([targetTurn, prefixNeighborTurn, southNeighborTurn]);

        const forgetApp = createApp({ scopedPolicy: policy, sourceTurnSpool: realSpool });
        const postForget = (authHeader: string | null, rawBody: string | Record<string, unknown>) =>
          forgetApp.request("/memory/forget", {
            method: "POST",
            headers: {
              ...(authHeader ? { Authorization: authHeader } : {}),
              "Content-Type": "application/json",
            },
            body: typeof rawBody === "string" ? rawBody : JSON.stringify(rawBody),
          }, localPeer);

        // Non-owner tokens and unauthenticated requests cannot invoke sourceSessionId forget.
        expect((await postForget(`Bearer ${userPrefStoreTok}`, { userId: "u-north", sourceSessionId: "project:north::sess-1" })).status).toBe(403);
        expect((await postForget(`Bearer ${northStoreTok}`, { userId: "u-north", sourceSessionId: "project:north::sess-1" })).status).toBe(401);
        expect((await postForget(`Bearer rctx_${"c".repeat(64)}`, { userId: "u-north", sourceSessionId: "project:north::sess-1" })).status).toBe(401);
        expect((await postForget(`Bearer rpsg_${"d".repeat(64)}`, { userId: "u-north", sourceSessionId: "project:north::sess-1" })).status).toBe(401);
        expect((await postForget(null, { userId: "u-north", sourceSessionId: "project:north::sess-1" })).status).toBe(401);

        // Invalid JSON, ambiguous selectors, bad sourceSessionId, or non-permanent hardDelete -> 400 (no spool mutation).
        for (const badBody of [
          "{not-json",
          "[]",
          { userId: "u-north" },
          { userId: "u-north", sourceSessionId: "" },
          { userId: "u-north", sourceSessionId: "   " },
          { userId: "u-north", sourceSessionId: " project:north::sess-1" },
          { userId: "u-north", sourceSessionId: "project:north::sess-1\n" },
          { userId: "u-north", sourceSessionId: "a".repeat(513) },
          { userId: "u-north", sourceSessionId: 42 },
          { userId: "u-north", sourceSessionId: "project:north::sess-1", memoryId: "north-1" },
          { userId: "u-north", sourceSessionId: "project:north::sess-1", query: "alpha" },
          { userId: "u-north", sourceSessionId: "project:north::sess-1", hardDelete: false },
          { userId: "u-north", sourceSessionId: "project:north::sess-1", hardDelete: "true" },
        ]) {
          const res = await postForget("Bearer owner-key-for-store-test", badBody as any);
          expect(res.status, JSON.stringify(badBody)).toBe(400);
        }
        // Spool still holds target plaintext after rejected calls.
        expect(readFileSync(join(spoolDir, "turns.jsonl"), "utf8")).toContain("NORTH_SECRET_PLAINTEXT_TOKEN_ALPHA");

        // Seed overlay entries + bm25 cache to verify immediate in-memory eviction on forget.
        const userOverlay = overlayRegistry.forUser("u-north");
        userOverlay.put({ factKey: "fk-direct", continuitySubjectKey: "s-1" }, {
          memoryId: "fact-direct-1",
          text: "Derived from forgotten north turn",
          lockKey: { factKey: "fk-direct", continuitySubjectKey: "s-1" },
          userId: "u-north",
          score: 0.9,
          committedAtMs: Date.now(),
          expiresAtMs: Date.now() + 60_000,
          lastAccessedAtMs: Date.now(),
          active: true,
          outcome: "create",
        });
        userOverlay.put({ factKey: "fk-keep", continuitySubjectKey: "s-keep" }, {
          memoryId: "fact-neighbor-keep",
          text: "Independent south survivor",
          lockKey: { factKey: "fk-keep", continuitySubjectKey: "s-keep" },
          userId: "u-north",
          score: 0.9,
          committedAtMs: Date.now(),
          expiresAtMs: Date.now() + 60_000,
          lastAccessedAtMs: Date.now(),
          active: true,
          outcome: "create",
        });
        const overlayCountBeforeForget = userOverlay.snapshot().length;
        expect(userOverlay.snapshot().map((e) => e.memoryId)).toContain("fact-direct-1");
        bm25StatsCache.set("u-north", { docCount: 2, avgDocLen: 10, docFreqs: new Map(), computedAt: Date.now() } as any);

        // Transient DB failure returns 500 (never falsely acknowledges), and retry completes erasure.
        const dbQuerySpy = vi.mocked(runtime.db.query);
        dbQuerySpy.mockReset();
        dbQuerySpy.mockRejectedValueOnce(new Error("transient db offline"));
        const failedRes = await postForget("Bearer owner-key-for-store-test", {
          userId: "u-north",
          sourceSessionId: "project:north::sess-1",
        });
        expect(failedRes.status).toBe(500);

        // Retry succeeds: DB returns affected fact-direct-1, transaction succeeds, no further dependents.
        dbQuerySpy.mockImplementation(async (sql: string) => {
          if (sql.includes("FROM session_turn WHERE")) return [[]];
          if (sql.includes("FROM semiote WHERE user_id = $userId AND source_turn_id IN")) return [["fact-direct-1"]];
          return [[]];
        });
        const okSessionForget = await postForget("Bearer owner-key-for-store-test", {
          userId: "u-north",
          sourceSessionId: "project:north::sess-1",
        });
        expect(okSessionForget.status).toBe(200);
        expect(okSessionForget.headers.get("cache-control")).toBe("no-store");
        expect(await okSessionForget.json()).toMatchObject({
          success: true,
          sourceSessionId: "project:north::sess-1",
          forgottenTurns: 1,
          suppressedFacts: ["fact-direct-1"],
        });

        // Spool journal physically compacted: target plaintext gone, neighbors intact, no .compact temp files.
        expect(readdirSync(spoolDir)).toEqual(["turns.jsonl"]);
        const compacted = readFileSync(join(spoolDir, "turns.jsonl"), "utf8");
        expect(compacted).not.toContain("NORTH_SECRET_PLAINTEXT_TOKEN_ALPHA");
        expect(compacted).toContain("NORTH_PREFIX_NEIGHBOR_PLAINTEXT_BETA");
        expect(compacted).toContain("SOUTH_NEIGHBOR_PLAINTEXT_GAMMA");
        expect(compacted).toContain(`"op":"forget","id":"${targetTurn.id}"`);

        // Overlay evicted only suppressed fact; neighbor and unrelated entries survived; bm25 cache cleared.
        const remainingOverlayIds = userOverlay.snapshot().map((e) => e.memoryId);
        expect(remainingOverlayIds).not.toContain("fact-direct-1");
        expect(remainingOverlayIds).toContain("fact-neighbor-keep");
        expect(remainingOverlayIds.length).toBe(overlayCountBeforeForget - 1);
        expect(bm25StatsCache.size).toBe(0);

        // Idempotent repeat returns 200 with zero turns/facts and preserves neighbors.
        const repeatRes = await postForget("Bearer owner-key-for-store-test", {
          userId: "u-north",
          sourceSessionId: "project:north::sess-1",
        });
        expect(repeatRes.status).toBe(200);
        expect(await repeatRes.json()).toMatchObject({
          success: true,
          sourceSessionId: "project:north::sess-1",
          forgottenTurns: 0,
          suppressedFacts: [],
        });
        dbQuerySpy.mockResolvedValue([[]]);
      } finally {
        rmSync(spoolDir, { recursive: true, force: true });
      }
    } finally {
      if (prevApiKey === undefined) delete process.env.RUNIR_API_KEY;
      else process.env.RUNIR_API_KEY = prevApiKey;
      if (prevScopedEnabled === undefined) delete process.env.RUNIR_SCOPED_AUTH_ENABLED;
      else process.env.RUNIR_SCOPED_AUTH_ENABLED = prevScopedEnabled;
      if (prevScopedGrants === undefined) delete process.env.RUNIR_SCOPED_GRANTS;
      else process.env.RUNIR_SCOPED_GRANTS = prevScopedGrants;
      if (prevHost === undefined) delete process.env.RUNIR_HOST;
      else process.env.RUNIR_HOST = prevHost;
    }
  });
});
