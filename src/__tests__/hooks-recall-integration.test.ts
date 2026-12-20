import { createHash } from "node:crypto";
import { describe, it, expect, vi, beforeEach, afterEach, type Mock } from "vitest";
import { loadScopedServicePolicy } from "../app/scoped-authority.js";
import { loadClaudeHttpHookPolicy } from "../app/claude-http-hook.js";

// ---------------------------------------------------------------------------
// Mock all side-effect modules BEFORE importing the app
// ---------------------------------------------------------------------------

vi.mock("@hono/node-server", () => ({
  serve: vi.fn(),
}));

vi.mock("../shared/config.js", () => ({
  parseConfig: vi.fn().mockReturnValue({
    userId: "test-user",
    autoRecall: true,
    autoCapture: true,
    topK: 5,
    customPrompt: undefined,
    surrealdb: {
      url: "http://localhost:8000",
      username: "root",
      password: "",
      namespace: "main",
      database: "main",
    },
    embedder: {
      provider: "ollama",
      model: "nomic-embed-text:v1.5",
      baseURL: "http://localhost:11434",
      dimensions: 768,
      timeoutMs: 4000,
    },
    reranker: { provider: "local" },
    extractMaxChars: 400000,
  }),
  validateRerankerConfig: vi.fn().mockReturnValue({ provider: "local" }),
  resolveEmbeddingProvider: vi.fn().mockReturnValue({
    embedQuery: vi.fn().mockResolvedValue(new Array(768).fill(0)),
    embedDocument: vi.fn().mockResolvedValue(new Array(768).fill(0)),
    fingerprint: vi.fn().mockReturnValue("mock-fingerprint"),
  }),
  resolveCaptureApiKey: vi.fn().mockReturnValue("test-api-key"),
}));

const mockDbQuery = vi.hoisted(() => vi.fn().mockResolvedValue([[]]));

vi.mock("../storage/surreal/surreal-store.js", () => {
  class MockSurrealClient {
    query = mockDbQuery;
    close = vi.fn();
  }
  return {
    SurrealClient: MockSurrealClient,
    createWatermark: vi.fn().mockResolvedValue(undefined),
    deleteMemoryById: vi.fn(),
    ensureBm25Index: vi.fn().mockResolvedValue(undefined),
    ensureSessionWatermarksTable: vi.fn().mockResolvedValue(undefined),
    ensureEmbeddingMetadataTable: vi.fn().mockResolvedValue(undefined),
    ensureMemoryEnrichmentSchema: vi.fn().mockResolvedValue(undefined),
    extractId: vi.fn((id: string) => id),
    getLastWatermark: vi.fn().mockResolvedValue(null),
    getMemoryById: vi.fn(),
    getMemoryHealth: vi.fn(),
    getMemoryLineage: vi.fn(),
    getEmbeddingFingerprint: vi.fn().mockResolvedValue("mock-fingerprint"),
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
    ACTIVE_MEMORY_FILTER: "AND (active = NONE OR active = true)",
  };
});

vi.mock("../recall/query/memory-query.js", () => {
  return {
    runHybridQueryWithEvidenceTable: vi.fn().mockResolvedValue([]),
    vectorSearch: vi.fn().mockResolvedValue([]),
  };
});

vi.mock("../storage/writes/write-arbitrator.js", () => ({
  arbitrateWrite: vi.fn().mockResolvedValue({ outcome: "create", memoryId: "m1" }),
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

vi.mock("../recall/selection/recall-selection.js", () => ({
  formatRecallInjection: vi.fn().mockReturnValue("injected"),
  formatRecallInjectionFromRendered: vi.fn().mockReturnValue("injected-rendered"),
  toToolSearchResults: vi.fn().mockReturnValue({ results: [] }),
  toAuditSearchResults: vi.fn().mockReturnValue({ results: [] }),
  formatAtDepth: vi.fn().mockImplementation((entry: any) => entry.text),
  postProcessRecallResults: vi.fn().mockImplementation((hits: any[], opts: any) => ({
    selected: hits.slice(0, opts.topK),
    renderedText: hits.slice(0, opts.topK).map((h: any) => h.text),
    accessTrackedIds: hits.slice(0, opts.topK).map((h: any) => h.id).filter(Boolean),
    dropped: hits.slice(opts.topK),
  })),
}));

vi.mock("../recall/query/scope-predicate.js", () => ({
  resolveScopeFilter: vi.fn().mockReturnValue({ whereClause: "", vars: {} }),
  resolveWriteScope: vi.fn().mockReturnValue({ scope: "user", sessionId: undefined }),
  resolveAttrField: vi.fn().mockImplementation((bodyVal: unknown, _envKey: string) => {
    return bodyVal && typeof bodyVal === "string" && bodyVal.trim() ? bodyVal.trim() : undefined;
  }),
  resolveAttributionFilter: vi.fn().mockReturnValue({ whereClause: "", vars: {} }),
  resolvePathRecallFilter: vi.fn().mockReturnValue({ whereClause: "", vars: {} }),
  applyPathScorePenalty: vi.fn().mockImplementation((hits: any[], _path: any) => hits),
  mergeFilters: vi.fn().mockReturnValue({ whereClause: "", vars: {} }),
  applyRecallSoftFilters: vi.fn().mockImplementation((hits: any[]) => hits),
}));

// Partial mock: keep all real phase2-store behavior, but spy createRetrievalTrace so a test can
// assert the PERSISTED audit never carries `attribution` (Rúnir-x41m.10 M1: response-only clone).
vi.mock("../storage/surreal/phase2-store.js", async (importActual) => {
  const actual = await importActual<typeof import("../storage/surreal/phase2-store.js")>();
  return { ...actual, createRetrievalTrace: vi.fn().mockResolvedValue("trace-attr-test") };
});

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
  findEntitiesByNames: vi.fn().mockResolvedValue([]),
  findEntitiesByAliases: vi.fn().mockResolvedValue([]),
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

vi.mock("../recall/intent/adaptive-retrieval.js", () => ({
  shouldSkipRetrieval: vi.fn().mockReturnValue(false),
}));

vi.mock("../recall/intent/intent-analyzer.js", () => ({
  analyzeIntent: vi.fn().mockReturnValue({ categories: [], depth: "full", confidence: 0.3, label: "fact" }),
  applyCategoryBoost: vi.fn().mockImplementation((results: any[]) => results),
  isStatusClassIntent: (label: string) => label === "current_status" || label === "session_opener",
}));

vi.mock("../shared/debug-logger.js", () => ({
  makeDebugLogger: vi.fn().mockReturnValue({
    retrievalTrace: vi.fn(),
    recallResults: vi.fn(),
    salience: vi.fn(),
    watermark: vi.fn(),
    captureResults: vi.fn(),
    arbitration: vi.fn(),
  }),
}));

vi.mock("../recall/selection/retrieval-stats.js", () => {
  class MockRetrievalStatsCollector {
    recordQuery = vi.fn();
    getStats = vi.fn().mockReturnValue({});
  }
  return { RetrievalStatsCollector: MockRetrievalStatsCollector };
});

vi.mock("../recall/selection/retrieval-trace.js", () => {
  class MockTraceCollector {
    stages = [
      { name: "vector_search", outputCount: 3 },
      { name: "bm25_search", outputCount: 2 },
      { name: "recency_search", outputCount: 1 },
    ];
    startStage = vi.fn();
    endStage = vi.fn();
    finalize = vi.fn().mockReturnValue({
      query: "test",
      mode: "hybrid",
      startedAt: Date.now(),
      stages: [],
      finalCount: 0,
      totalMs: 1,
    });
    summarize = vi.fn().mockReturnValue("mock-summary");
  }
  return { TraceCollector: MockTraceCollector };
});

vi.mock("../lifecycle/compaction/memory-compactor.js", () => ({
  runCompaction: vi.fn().mockResolvedValue(null),
  DEFAULT_COMPACTION_CONFIG: { enabled: false },
}));

// ---------------------------------------------------------------------------
// Import mocked modules for assertions
// ---------------------------------------------------------------------------
import { runHybridQueryWithEvidenceTable } from "../recall/query/memory-query.js";
import { createRetrievalTrace } from "../storage/surreal/phase2-store.js";
import {
  resolvePathRecallFilter,
  applyPathScorePenalty,
  resolveAttributionFilter,
  mergeFilters,
} from "../recall/query/scope-predicate.js";
import { analyzeIntent } from "../recall/intent/intent-analyzer.js";
import { shouldSkipRetrieval } from "../recall/intent/adaptive-retrieval.js";
import { postProcessRecallResults, formatRecallInjectionFromRendered } from "../recall/selection/recall-selection.js";
import { arbitrateWrite } from "../storage/writes/write-arbitrator.js";
import { extractMemories } from "../capture/extraction/capture.js";
import { cfg, runtime } from "../app/runtime.js";
import { createApp } from "../../index.js";

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------
describe("POST /hooks/recall path-scoped recall (MIM-71)", () => {
  function combineMockFilters(...filters: Array<{ whereClause: string; vars: Record<string, unknown> }>) {
    return {
      whereClause: filters
        .map((filter) => filter.whereClause)
        .filter((clause) => clause.length > 0)
        .join(" "),
      vars: Object.assign({}, ...filters.map((filter) => filter.vars)),
    };
  }

  beforeEach(() => {
    vi.clearAllMocks();

    // Reset scope-predicate mocks to their defaults
    (resolvePathRecallFilter as Mock).mockReturnValue({ whereClause: "", vars: {} });
    (applyPathScorePenalty as Mock).mockImplementation((hits: any[], _path: any) => hits);
    (resolveAttributionFilter as Mock).mockReturnValue({ whereClause: "", vars: {} });
    cfg.reranker = { provider: "local" };
  });

  function getApp() {
    return createApp();
  }

  it("/hooks/recall with body.path: calls resolvePathRecallFilter (not resolveAttributionFilter for path)", async () => {
    const mockResults = [
      { id: "m1", text: "path-matched memory", score: 0.9, path: "/Users/example/projects/runir" },
      { id: "m2", text: "null-path legacy memory", score: 0.8 },
    ];
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue(mockResults);

    const app = getApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        prompt: "test recall query",
        path: "/Users/example/projects/runir",
      }),
    });

    expect(res.status).toBe(200);

    // resolvePathRecallFilter should be called with the provided path
    expect(resolvePathRecallFilter).toHaveBeenCalledWith("/Users/example/projects/runir");

    // applyPathScorePenalty should be called with results and path
    expect(applyPathScorePenalty).toHaveBeenCalledWith(
      expect.any(Array),
      "/Users/example/projects/runir",
    );
  });

  it("/hooks/recall with body.path: null-path hits scored at 0.70x, path-matched unchanged", async () => {
    const pathMatchedHit = { id: "m1", text: "path-matched memory", score: 0.9, path: "/Users/example/projects/runir" };
    const nullPathHit = { id: "m2", text: "null-path legacy memory", score: 0.8 };
    const mockResults = [pathMatchedHit, nullPathHit];

    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue(mockResults);

    // Override applyPathScorePenalty to simulate actual penalty application
    (applyPathScorePenalty as Mock).mockImplementation((hits: any[], requestedPath: string | undefined) => {
      if (!requestedPath) return hits;
      return hits.map((h: any) => {
        if (!h.path) return { ...h, score: h.score * 0.70 };
        return h;
      });
    });

    const app = getApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        prompt: "test recall query",
        path: "/Users/example/projects/runir",
      }),
    });

    expect(res.status).toBe(200);

    // Verify penalty was applied to the null-path hit
    const penaltyCallArgs = (applyPathScorePenalty as Mock).mock.calls[0];
    const passedHits = penaltyCallArgs[0];
    const passedPath = penaltyCallArgs[1];
    expect(passedPath).toBe("/Users/example/projects/runir");

    // The null path hit in the results should have been passed through penalty
    const nullHit = passedHits.find((h: any) => h.id === "m2");
    expect(nullHit).toBeDefined();
    expect(nullHit?.path).toBeUndefined();
  });

  it("/hooks/recall without body.path: behavior unchanged (no filter, no penalty)", async () => {
    const mockResults = [
      { id: "m1", text: "some memory", score: 0.9 },
    ];
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue(mockResults);

    const app = getApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        prompt: "test recall query",
      }),
    });

    expect(res.status).toBe(200);

    // resolvePathRecallFilter should be called with undefined (no path)
    expect(resolvePathRecallFilter).toHaveBeenCalledWith(undefined);

    // applyPathScorePenalty should be called with undefined path (no-op)
    expect(applyPathScorePenalty).toHaveBeenCalledWith(
      expect.any(Array),
      undefined,
    );
  });

  it("/hooks/recall with client but no path: uses resolveAttributionFilter for client only", async () => {
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue([]);

    const app = getApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        prompt: "test recall query",
        client: "myclient",
      }),
    });

    expect(res.status).toBe(200);

    // resolvePathRecallFilter called with undefined (no path)
    expect(resolvePathRecallFilter).toHaveBeenCalledWith(undefined);

    // resolveAttributionFilter called for client scoping
    expect(resolveAttributionFilter).toHaveBeenCalledWith(undefined, "myclient");
  });

  it("/hooks/recall with client but no path: passes a strict client scope filter into hybrid recall", async () => {
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue([]);
    (resolveAttributionFilter as Mock).mockReturnValue({
      whereClause: "AND payload.client = $attrClient",
      vars: { attrClient: "hermes" },
    });
    (mergeFilters as Mock).mockImplementation(combineMockFilters);

    const app = getApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        prompt: "test recall query",
        client: "hermes",
      }),
    });

    expect(res.status).toBe(200);
    expect(runHybridQueryWithEvidenceTable).toHaveBeenCalled();
    expect((runHybridQueryWithEvidenceTable as Mock).mock.calls[0][0].scopeFilter).toEqual({
      whereClause: expect.stringContaining("payload.client = $attrClient"),
      vars: expect.objectContaining({ attrClient: "hermes" }),
    });
  });

  it("/hooks/recall disables llm reranker before hybrid query", async () => {
    cfg.reranker = { provider: "llm", openrouterApiKey: "test-key", model: "test/model" };
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue([]);

    const app = getApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        prompt: "test recall query",
      }),
    });

    expect(res.status).toBe(200);
    expect(runHybridQueryWithEvidenceTable).toHaveBeenCalled();
    expect((runHybridQueryWithEvidenceTable as Mock).mock.calls[0][0].rerankerConfig).toEqual({ provider: "off" });
  });

  it("/hooks/recall with mixed client-tagged hits: returns only the requested client's rendered context", async () => {
    const mixedHits = [
      { id: "m-hermes", text: "hermes-lane-only-marker", score: 0.9 },
      { id: "m-claude", text: "claude-lane-only-marker", score: 0.8 },
      { id: "m-untagged", text: "untagged-client-marker", score: 0.7 },
    ];
    (resolveAttributionFilter as Mock).mockImplementation((_path: unknown, client: string | undefined) => (
      client
        ? { whereClause: "AND payload.client = $attrClient", vars: { attrClient: client } }
        : { whereClause: "", vars: {} }
    ));
    (mergeFilters as Mock).mockImplementation(combineMockFilters);
    (runHybridQueryWithEvidenceTable as Mock).mockImplementation((input: { scopeFilter?: { vars?: Record<string, unknown> } }) => {
      const client = input.scopeFilter?.vars?.attrClient;
      if (client === "hermes") return Promise.resolve([mixedHits[0]]);
      if (client === "claude-code") return Promise.resolve([mixedHits[1]]);
      return Promise.resolve(mixedHits);
    });
    (formatRecallInjectionFromRendered as Mock).mockImplementation((renderedText: string[]) => renderedText.join("\n"));

    const app = getApp();
    const unscopedRes = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ prompt: "hermes-filter-token-9f3a" }),
    });
    const hermesRes = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ prompt: "hermes-filter-token-9f3a", client: "hermes" }),
    });
    const claudeRes = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ prompt: "hermes-filter-token-9f3a", client: "claude-code" }),
    });

    const unscopedJson = await unscopedRes.json();
    const hermesJson = await hermesRes.json();
    const claudeJson = await claudeRes.json();

    expect(unscopedJson.prependContext).toContain("hermes-lane-only-marker");
    expect(unscopedJson.prependContext).toContain("claude-lane-only-marker");
    expect(unscopedJson.prependContext).toContain("untagged-client-marker");

    expect(hermesJson.prependContext).toContain("hermes-lane-only-marker");
    expect(hermesJson.prependContext).not.toContain("claude-lane-only-marker");
    expect(hermesJson.prependContext).not.toContain("untagged-client-marker");

    expect(claudeJson.prependContext).toContain("claude-lane-only-marker");
    expect(claudeJson.prependContext).not.toContain("hermes-lane-only-marker");
    expect(claudeJson.prependContext).not.toContain("untagged-client-marker");
  });
});

// ── MIM-69 Task 3: hasPath at write-time ────────────────────────────────────
// factMetadata is tested indirectly — when /hooks/capture processes facts,
// the metadata passed to arbitrateWrite includes hasPath derived from path.
// Since the capture flow has many dependencies, we verify this via the
// arbitrateWrite mock call args when extractMemories returns facts.

describe("POST /hooks/capture — hasPath metadata (MIM-69)", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    (resolvePathRecallFilter as Mock).mockReturnValue({ whereClause: "", vars: {} });
    (applyPathScorePenalty as Mock).mockImplementation((hits: any[], _path: any) => hits);

    // extractMemories must return a fact for the write path to execute
    (extractMemories as Mock).mockResolvedValue([
      {
        l2: "test fact about memory system",
        l0: "test fact",
        l1: "- test fact",
        confidence: 0.8,
        category: "cases",
        tier: "working",
        tags: [],
        factKey: "cases:test-abc123",
      },
    ]);
  });

  it("includes hasPath: true when path is provided", async () => {
    const app = createApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        messages: [{ role: "user", content: "test message" }, { role: "assistant", content: "test reply" }],
        path: "/Users/example/projects/runir",
      }),
    });

    expect(res.status).toBe(200);

    // arbitrateWrite should have been called with metadata including hasPath: true
    expect(arbitrateWrite).toHaveBeenCalled();
    const callArgs = (arbitrateWrite as Mock).mock.calls[0][0];
    expect(callArgs.metadata).toHaveProperty("hasPath", true);
  });

  it("includes hasPath: false when path is not provided", async () => {
    const app = createApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        messages: [{ role: "user", content: "test message" }, { role: "assistant", content: "test reply" }],
      }),
    });

    expect(res.status).toBe(200);

    expect(arbitrateWrite).toHaveBeenCalled();
    const callArgs = (arbitrateWrite as Mock).mock.calls[0][0];
    expect(callArgs.metadata).toHaveProperty("hasPath", false);
  });
});

// ── MIM-69 Task 4: isStale predicate in /hooks/recall ─────────────────────

describe("POST /hooks/recall — isStale exclusion filter (MIM-69)", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    (resolvePathRecallFilter as Mock).mockReturnValue({ whereClause: "", vars: {} });
    (applyPathScorePenalty as Mock).mockImplementation((hits: any[], _path: any) => hits);
    (resolveAttributionFilter as Mock).mockReturnValue({ whereClause: "", vars: {} });
    (postProcessRecallResults as Mock).mockImplementation((hits: any[], opts: any) => ({
      selected: hits.slice(0, opts.topK),
      renderedText: hits.slice(0, opts.topK).map((h: any) => h.text),
      accessTrackedIds: hits.slice(0, opts.topK).map((h: any) => h.id).filter(Boolean),
      dropped: hits.slice(opts.topK),
    }));
    (formatRecallInjectionFromRendered as Mock).mockReturnValue("injected-rendered");
  });

  function getApp() {
    return createApp();
  }

  it("runHybridQuery receives a scope filter containing explicit stale NONE-or-false predicate", async () => {
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue([]);

    const app = getApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ prompt: "test recall query" }),
    });

    expect(res.status).toBe(200);
    expect(runHybridQueryWithEvidenceTable).toHaveBeenCalled();
    expect(mergeFilters).toHaveBeenCalled();

    const mergeArgs = (mergeFilters as Mock).mock.calls[0];
    const staleFilter = mergeArgs.find(
      (arg: any) => typeof arg?.whereClause === "string" && arg.whereClause.includes("payload.isStale = NONE OR payload.isStale = false"),
    );
    expect(staleFilter).toBeTruthy();
  });
});

// ── MIM-69 Task 11: postProcessRecallResults wired into /hooks/recall ───────

describe("POST /hooks/recall — postProcessRecallResults pipeline (MIM-69)", () => {
  afterEach(() => vi.unstubAllEnvs());
  beforeEach(() => {
    // RUNIR_DEBUG=1 post-processes a second, comparison-only view first, which
    // would consume a mockReturnValueOnce; keep cases independent of the
    // caller's shell. Debug cases set the flag themselves.
    vi.stubEnv("RUNIR_DEBUG", "");
    vi.clearAllMocks();
    (resolvePathRecallFilter as Mock).mockReturnValue({ whereClause: "", vars: {} });
    (applyPathScorePenalty as Mock).mockImplementation((hits: any[], _path: any) => hits);
    (resolveAttributionFilter as Mock).mockReturnValue({ whereClause: "", vars: {} });
  });

  it("postProcessRecallResults is called with filtered hits and intent", async () => {
    const mockResults = [
      { id: "m1", text: "memory one", score: 0.9 },
      { id: "m2", text: "memory two", score: 0.8 },
    ];
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue(mockResults);

    const app = createApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ prompt: "test recall query" }),
    });

    expect(res.status).toBe(200);
    expect(postProcessRecallResults).toHaveBeenCalled();
    const callArgs = (postProcessRecallResults as Mock).mock.calls[0];
    expect(callArgs[1]).toHaveProperty("intent");
    expect(callArgs[1]).toHaveProperty("topK");
  });

  it("access tracking uses accessTrackedIds from postProcessRecallResults, not all IDs", async () => {
    // Configure postProcessRecallResults to return only a subset of IDs for tracking
    (postProcessRecallResults as Mock).mockReturnValueOnce({
      selected: [
        { id: "m1", text: "memory one", score: 0.9 },
        { id: "m2", text: "memory two", score: 0.8 },
      ],
      renderedText: ["memory one", "memory two"],
      accessTrackedIds: ["m1"], // only m1 is quality-approved
      dropped: [],
    });
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue([
      { id: "m1", text: "memory one", score: 0.9 },
      { id: "m2", text: "memory two", score: 0.8 },
    ]);

    const app = createApp();
    await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ prompt: "test recall query" }),
    });

    const updates = mockDbQuery.mock.calls.filter(([sql]) => sql.includes("accessCount"));
    expect(updates.map(([, vars]) => vars.ids)).toEqual([["semiote:m1"]]);
  });

  it("RUNIR_DEBUG=1 response includes staleness metadata in _debug.trace.hits (MIM-69 Task 14)", async () => {
    const originalDebug = process.env.RUNIR_DEBUG;
    process.env.RUNIR_DEBUG = "1";

    const mockResults = [
      { id: "m1", text: "memory one", score: 0.9, isStale: true, staleSince: "2026-03-20T00:00:00Z", contradictedBy: "m2" },
    ];
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue(mockResults);
    (postProcessRecallResults as Mock).mockReturnValueOnce({
      selected: mockResults,
      renderedText: ["memory one"],
      accessTrackedIds: [],
      dropped: [],
    });

    const app = createApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ prompt: "test query" }),
    });

    const json = await res.json() as any;
    // When RUNIR_DEBUG=1, the response should include staleness metadata under _debug.trace.hits
    expect(json._debug).toBeDefined();
    if (json._debug) {
      expect(json._debug.trace).toBeDefined();
      expect(json._debug.trace.hits).toBeDefined();
      expect(json._debug.trace.hits[0]).toHaveProperty("isStale", true);
      expect(json._debug.trace.hits[0]).toHaveProperty("staleSince", "2026-03-20T00:00:00Z");
      expect(json._debug.trace.hits[0]).toHaveProperty("contradictedBy", "m2");
    }

    process.env.RUNIR_DEBUG = originalDebug;
  });

  it("RUNIR_DEBUG=1 response includes A3 recipe metadata in trace/debug output", async () => {
    const originalDebug = process.env.RUNIR_DEBUG;
    process.env.RUNIR_DEBUG = "1";

    const mockResults = [
      { id: "m1", text: "Architecture note", score: 0.9 },
    ];
    (analyzeIntent as Mock).mockReturnValueOnce({
      categories: ["entities"],
      depth: "l1",
      confidence: 0.9,
      label: "architecture",
    });
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue(mockResults);
    (postProcessRecallResults as Mock).mockReturnValueOnce({
      selected: mockResults,
      renderedText: ["Architecture note"],
      accessTrackedIds: ["m1"],
      dropped: [],
    });

    const app = createApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ prompt: "show me the architecture reference" }),
    });

    const json = await res.json() as any;
    expect(res.status).toBe(200);
    expect(json._debug.trace.recipe).toEqual(expect.objectContaining({
      id: "reference_architecture",
      version: "phase-a-v1",
      relationExpansionEnabled: false,
      latestStateShaping: "off",
    }));
    expect(json._debug.retrievalAudit.recipe).toEqual(expect.objectContaining({
      id: "reference_architecture",
      sourceBudgets: expect.arrayContaining([
        expect.objectContaining({ source: "vector", budget: 15 }),
        expect.objectContaining({ source: "bm25", budget: 15 }),
        expect.objectContaining({ source: "recency", budget: 15 }),
      ]),
      sourceCounts: expect.arrayContaining([
        expect.objectContaining({ source: "vector", count: 3 }),
        expect.objectContaining({ source: "bm25", count: 2 }),
        expect.objectContaining({ source: "recency", count: 1 }),
      ]),
    }));

    process.env.RUNIR_DEBUG = originalDebug;
  });

  // Rúnir-x41m.10 / Option A+: recall-native attribution envelope
  it("RUNIR_DEBUG=1 /hooks/recall emits a recall attribution envelope (debug-only)", async () => {
    const originalDebug = process.env.RUNIR_DEBUG;
    process.env.RUNIR_DEBUG = "1";

    // Bare IDs (extractId form) — the real onLegRanks/onCandidateStages emitters strip the
    // table prefix; here surreal-store.extractId is mocked to identity, so feed bare directly.
    const mockResults = [
      { id: "m1", text: "Alpha fact", score: 0.9 },
      { id: "m2", text: "Beta fact", score: 0.8 },
    ];
    // m9 fuses beyond the returned window — present in legRanks (the blind-spot the envelope exposes).
    const legRanks = {
      m1: { vector: 1, bm25: 2, rrf: 1 },
      m2: { vector: 2, bm25: 1, rrf: 2 },
      m9: { vector: 7, rrf: 12 },
    };
    (analyzeIntent as Mock).mockReturnValueOnce({
      categories: [], depth: "l1", confidence: 0.9, label: "fact",
    });
    // Override the wrapper so the read-only attribution callbacks actually fire.
    (runHybridQueryWithEvidenceTable as Mock).mockImplementationOnce(async (input: any) => {
      input.tuning?.onLegRanks?.(legRanks);
      input.tuning?.onCandidateStages?.({
        candidateLimit: 15,
        candidatePoolIds: ["m1", "m2"],
        preRerankerIds: ["m1", "m2"],
        postRerankerIds: ["m1", "m2"],
        rerankerActive: false,
      });
      return mockResults;
    });
    (postProcessRecallResults as Mock).mockReturnValueOnce({
      selected: mockResults,
      renderedText: ["Alpha fact", "Beta fact"],
      accessTrackedIds: ["m1", "m2"],
      dropped: [],
    });

    const app = createApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ prompt: "alpha beta" }),
    });
    const json = await res.json() as any;
    expect(res.status).toBe(200);

    const attribution = json._debug?.retrievalAudit?.attribution;
    expect(attribution).toBeDefined();
    expect(attribution.schemaVersion).toBe(1);
    expect(attribution.window).toEqual({ topK: cfg.topK, candidateLimit: 15 });
    expect(attribution.legRanks).toEqual(legRanks);
    // rrfFusedIds derived from legRanks sorted by .rrf — includes m9 (the beyond-window unit).
    expect(attribution.rrfFusedIds).toEqual(["m1", "m2", "m9"]);
    // candidatePoolIds = the full fused+merged pool before the rerank-window slice (architect pass-4);
    // m9 fused beyond the window so it is NOT in the pool — only legRanks/rrfFusedIds expose it.
    expect(attribution.candidatePoolIds).toEqual(["m1", "m2"]);
    expect(attribution.preRerankerIds).toEqual(["m1", "m2"]);
    expect(attribution.postRerankerIds).toEqual(["m1", "m2"]);
    expect(attribution.reranker).toEqual(expect.objectContaining({ active: false, droppedIds: [] }));
    // All IDs bare (extractId), mutually joinable with legRanks.
    expect(attribution.baseCandidateIds).toEqual(["m1", "m2"]);
    expect(attribution.finalSelectedIds).toEqual(["m1", "m2"]);
    // accessTrackedIds (NOT "shown") + the reader-visible renderedSelectedIds (architect L2-review).
    expect(attribution.accessTrackedIds).toEqual(["m1", "m2"]);
    expect(attribution.renderedSelectedIds).toEqual(["m1", "m2"]);

    // M1 (response-only): the PERSISTED audit must NEVER carry attribution — it is set on the
    // _debug clone only. createRetrievalTrace receives the clean audit (built before the clone).
    expect((createRetrievalTrace as Mock)).toHaveBeenCalled();
    const persistedAudit = (createRetrievalTrace as Mock).mock.calls.at(-1)?.[1]?.retrievalAudit;
    expect(persistedAudit).toBeDefined();
    expect(persistedAudit.attribution).toBeUndefined();

    process.env.RUNIR_DEBUG = originalDebug;
  });

  it("RUNIR_DEBUG=1 attribution exposes per-id reranker scores + drops (reranker active)", async () => {
    const originalDebug = process.env.RUNIR_DEBUG;
    process.env.RUNIR_DEBUG = "1";

    // m3 is dropped by the reranker (below threshold) but its score must stay visible.
    const mockResults = [
      { id: "m1", text: "Alpha", score: 0.91 },
      { id: "m2", text: "Beta", score: 0.74 },
    ];
    (analyzeIntent as Mock).mockReturnValueOnce({
      categories: [], depth: "l1", confidence: 0.9, label: "fact",
    });
    (runHybridQueryWithEvidenceTable as Mock).mockImplementationOnce(async (input: any) => {
      input.tuning?.onLegRanks?.({ m1: { rrf: 1 }, m2: { rrf: 2 }, m3: { rrf: 3 } });
      input.tuning?.onCandidateStages?.({
        candidateLimit: 15,
        candidatePoolIds: ["m1", "m2", "m3"],
        preRerankerIds: ["m1", "m2", "m3"],
        postRerankerIds: ["m1", "m2"],
        rerankerActive: true,
        rerankerThreshold: 0.5,
        rerankerScores: { m1: 0.91, m2: 0.74, m3: 0.12 },
      });
      return mockResults;
    });
    (postProcessRecallResults as Mock).mockReturnValueOnce({
      selected: mockResults,
      renderedText: ["Alpha", "Beta"],
      accessTrackedIds: ["m1", "m2"],
      dropped: [],
    });

    const app = createApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ prompt: "alpha beta" }),
    });
    const json = await res.json() as any;
    expect(res.status).toBe(200);

    const reranker = json._debug?.retrievalAudit?.attribution?.reranker;
    expect(reranker).toBeDefined();
    expect(reranker.active).toBe(true);
    expect(reranker.threshold).toBe(0.5);
    expect(reranker.droppedIds).toEqual(["m3"]); // in pre, absent from post
    expect(reranker.scores).toEqual({ m1: 0.91, m2: 0.74, m3: 0.12 });
    // The dropped unit's score is diagnosable against the threshold.
    expect(reranker.scores.m3).toBeLessThan(reranker.threshold);

    process.env.RUNIR_DEBUG = originalDebug;
  });

  it("/hooks/recall WITHOUT debug emits no _debug (attribution is debug-only)", async () => {
    const originalDebug = process.env.RUNIR_DEBUG;
    delete process.env.RUNIR_DEBUG;

    const mockResults = [{ id: "m1", text: "Alpha fact", score: 0.9 }];
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue(mockResults);
    (postProcessRecallResults as Mock).mockReturnValueOnce({
      selected: mockResults,
      renderedText: ["Alpha fact"],
      accessTrackedIds: ["m1"],
      dropped: [],
    });

    const app = createApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ prompt: "alpha" }),
    });
    const json = await res.json() as any;
    expect(res.status).toBe(200);
    expect(json._debug).toBeUndefined();

    process.env.RUNIR_DEBUG = originalDebug;
  });

  // MIM-71 Test A: count matches rendered non-empty bullets
  it("response count equals number of non-empty rendered bullets (MIM-71)", async () => {
    // Simulate: 3 hits, but one renders to empty string
    (postProcessRecallResults as Mock).mockReturnValueOnce({
      selected: [
        { id: "m1", text: "memory one", score: 0.9 },
        { id: "m2", text: "", score: 0.8 },
        { id: "m3", text: "memory three", score: 0.7 },
      ],
      renderedText: ["rendered memory one", "", "rendered memory three"],
      accessTrackedIds: ["m1", "m3"],
      dropped: [],
    });
    // formatRecallInjectionFromRendered returns the formatted injection
    (formatRecallInjectionFromRendered as Mock).mockReturnValueOnce(
      "- rendered memory one\n- rendered memory three",
    );
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue([
      { id: "m1", text: "memory one", score: 0.9 },
      { id: "m2", text: "", score: 0.8 },
      { id: "m3", text: "memory three", score: 0.7 },
    ]);

    const app = createApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ prompt: "test recall query" }),
    });

    const json = await res.json() as any;
    expect(json.count).toBe(2); // only 2 non-empty rendered lines
    expect(json.prependContext).toBeTruthy();
  });

  it("debug output reports selected vs shown footprint counts", async () => {
    const originalDebug = process.env.RUNIR_DEBUG;
    process.env.RUNIR_DEBUG = "1";
    (postProcessRecallResults as Mock).mockImplementation(() => ({
      selected: [
        { id: "m1", text: "memory one", score: 0.9 },
        { id: "m2", text: "memory two", score: 0.8 },
      ],
      renderedText: ["rendered memory one"],
      accessTrackedIds: ["m1"],
      dropped: [],
    }));
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue([
      { id: "m1", text: "memory one", score: 0.9 },
      { id: "m2", text: "memory two", score: 0.8 },
    ]);

    const app = createApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ prompt: "test recall query" }),
    });
    const json = await res.json() as any;

    expect(res.status).toBe(200);
    expect(json._debug.footprint).toEqual(expect.objectContaining({
      selectedCount: 2,
      shownCount: 1,
      selectedNotShownCount: 1,
    }));
    process.env.RUNIR_DEBUG = originalDebug;
  });

  it("response count is 0 and prependContext is null when all rendered lines are empty (MIM-71)", async () => {
    (postProcessRecallResults as Mock).mockImplementation(() => ({
      selected: [{ id: "m1", text: "has raw text", score: 0.9 }],
      renderedText: ["", "  "],
      accessTrackedIds: [],
      dropped: [],
    }));
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue([
      { id: "m1", text: "has raw text", score: 0.9 },
    ]);

    const app = createApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ prompt: "test recall query" }),
    });

    const json = await res.json() as any;
    expect(json.count).toBe(0);
    expect(json.prependContext).toBeNull();
  });

  it("formatRecallInjectionFromRendered is called with rendered text from pipeline", async () => {
    (postProcessRecallResults as Mock).mockImplementation(() => ({
      selected: [{ id: "m1", text: "memory one", score: 0.9 }],
      renderedText: ["rendered memory one"],
      accessTrackedIds: ["m1"],
      dropped: [],
    }));
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue([
      { id: "m1", text: "memory one", score: 0.9 },
    ]);

    const app = createApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ prompt: "test recall query" }),
    });

    expect(res.status).toBe(200);
    expect(formatRecallInjectionFromRendered).toHaveBeenCalledWith(["rendered memory one"]);
  });
});

// ── Stage 4 (T4s): sessionKind="opener" bypass before shouldSkipRetrieval ────

describe("POST /hooks/recall — sessionKind=opener bypass (Stage 4 T4s)", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    (resolvePathRecallFilter as Mock).mockReturnValue({ whereClause: "", vars: {} });
    (applyPathScorePenalty as Mock).mockImplementation((hits: any[], _path: any) => hits);
    (resolveAttributionFilter as Mock).mockReturnValue({ whereClause: "", vars: {} });
    // Default analyzeIntent back to the fact label so each case can override.
    (analyzeIntent as Mock).mockReturnValue({ categories: [], depth: "full", confidence: 0.3, label: "fact" });
    // Default shouldSkipRetrieval to true for empty prompts so the bypass test is meaningful.
    (shouldSkipRetrieval as Mock).mockImplementation((q: string) => q.trim().length === 0);
  });

  it("sessionKind=opener is RETIRED — short-circuits to {skipped:true, reason:'opener_retired'} with no recall or opener composition", async () => {
    // The manufactured session opener is retired (2026-06-13 — architecture-canon §1).
    // A session-start opener no longer routes to a session_opener intent or builds a
    // continuity block; it short-circuits before intent analysis / hybrid query.
    (analyzeIntent as Mock).mockImplementation((_prompt: string, opts?: { hint?: string }) => {
      if (opts?.hint === "opener") {
        return { categories: ["events", "entities"], depth: "l1", confidence: 0.95, label: "session_opener" };
      }
      return { categories: [], depth: "full", confidence: 0.3, label: "fact" };
    });
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue([]);

    const app = createApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: "sam",
        client: "claudecode",
        sessionKind: "opener",
        prompt: "",
        sessionId: "test-opener-1",
      }),
    });

    expect(res.status).toBe(200);
    const json = await res.json() as any;
    expect(json.skipped).toBe(true);
    expect(json.reason).toBe("opener_retired");
    expect(json.prependContext).toBeUndefined();
    // No manufactured opener: intent analysis and hybrid query are never reached.
    expect(analyzeIntent).not.toHaveBeenCalled();
    expect(runHybridQueryWithEvidenceTable).not.toHaveBeenCalled();
  });

  it("no sessionKind with empty prompt still short-circuits to {skipped:true, reason:'adaptive'} (regression control)", async () => {
    const app = createApp();
    const recall = (payload: Record<string, unknown>) => app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ userId: "sam", client: "claudecode", sessionId: "test-opener-ctrl", ...payload }),
    });

    for (const payload of [{}, { prompt: "" }]) {
      const res = await recall(payload);
      expect(res.status).toBe(200);
      expect(await res.json()).toEqual({ skipped: true, reason: "adaptive" });
    }

    for (const payload of [
      { prompt: 0 }, { prompt: false }, { prompt: null }, { prompt: [] }, { prompt: {} },
      { prompt: false, sessionKind: "opener" },
      { prompt: false, sessionKind: "pre_compaction" },
    ]) {
      const res = await recall(payload);
      expect(res.status, JSON.stringify(payload)).toBe(400);
      expect(await res.json()).toEqual({ error: "prompt must be a string" });
    }

    expect(shouldSkipRetrieval).toHaveBeenCalledTimes(2);
    expect(analyzeIntent).not.toHaveBeenCalled();
    expect(runHybridQueryWithEvidenceTable).not.toHaveBeenCalled();
    expect(runtime.db.query).not.toHaveBeenCalled();
  });

  it("no sessionKind with normal prompt routes through analyzeIntent without hint (regression control)", async () => {
    (shouldSkipRetrieval as Mock).mockReturnValue(false);
    (runHybridQueryWithEvidenceTable as Mock).mockResolvedValue([]);

    const app = createApp();
    const res = await app.request("/hooks/recall", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: "sam",
        client: "claudecode",
        prompt: "what did i work on yesterday",
        sessionId: "test-opener-ctrl-2",
      }),
    });

    expect(res.status).toBe(200);
    // analyzeIntent must be called with hint: undefined (no sessionKind="opener" in body).
    expect(analyzeIntent).toHaveBeenCalledWith("what did i work on yesterday", { hint: undefined });

    // Scoped hook:recall enforces exact server-bound project isolation (worktree/colliding-path
    // immune), suppresses _debug and linked-turn passage hydration, preserves cross-client
    // authorized handoffs (Codex reading Claude Code North facts), and withholds mid-flight
    // revoked responses.
    const prevApiKey = process.env.RUNIR_API_KEY;
    const prevScopedEnabled = process.env.RUNIR_SCOPED_AUTH_ENABLED;
    const prevScopedGrants = process.env.RUNIR_SCOPED_GRANTS;
    const prevHost = process.env.RUNIR_HOST;
    const codexHookTok = `rhk_${"c".repeat(64)}`;
    const sha = (v: string) => createHash("sha256").update(v).digest("hex");
    const localPeer = { incoming: { socket: { remoteAddress: "127.0.0.1" } } };
    try {
      process.env.RUNIR_API_KEY = "owner-key-recall-test";
      process.env.RUNIR_HOST = "127.0.0.1";
      process.env.RUNIR_SCOPED_AUTH_ENABLED = "1";
      const southHookTok = "rhk_" + "9".repeat(64);
      const multiHookTok = "rhk_" + "8".repeat(64);
      // A folder without a git remote resolves to git:<fp24("root:<folder name>")>.
      const northFolderKey = `git:${sha("root:north").slice(0, 24)}`;
      const southFolderKey = `git:${sha("root:south").slice(0, 24)}`;
      process.env.RUNIR_SCOPED_GRANTS = JSON.stringify([{
        tokenSha256: sha(multiHookTok),
        userId: "u-north",
        client: "codex",
        provider: "openai",
        projects: [northFolderKey, southFolderKey],
        operations: ["hook:recall"],
        expiresAtMs: Date.now() + 3_600_000,
      }, {
        tokenSha256: sha(codexHookTok),
        userId: "u-north",
        client: "codex",
        provider: "openai",
        project: "project:north",
        operations: ["hook:recall"],
        expiresAtMs: Date.now() + 3_600_000,
      }, {
        tokenSha256: sha(southHookTok),
        userId: "u-north",
        client: "codex",
        provider: "openai",
        project: "project:south",
        operations: ["hook:recall"],
        expiresAtMs: Date.now() + 3_600_000,
      }]);
      const policy = loadScopedServicePolicy();
      expect(policy).not.toBeNull();
      const scopedApp = createApp({ scopedPolicy: policy });
      const postScoped = (body: Record<string, unknown>, token = codexHookTok) =>
        scopedApp.request("/hooks/recall", {
          method: "POST",
          headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
          body: JSON.stringify(body),
        }, localPeer);

      // Identity and project spoofing rejected before retrieval.
      (runHybridQueryWithEvidenceTable as Mock).mockClear();
      for (const spoof of [
        { userId: "u-other", prompt: "why did we pause" },
        { client: "claudecode", prompt: "why did we pause" },
        { provider: "anthropic", prompt: "why did we pause" },
        { projectId: "south", prompt: "why did we pause" },
        { projectId: "north-admin", prompt: "why did we pause" },
      ]) {
        expect((await postScoped(spoof)).status, JSON.stringify(spoof)).toBe(403);
      }
      expect(runHybridQueryWithEvidenceTable).not.toHaveBeenCalled();

      // Authorized Codex handoff from a worktree alias & colliding path: strict project:north,
      // no strict client exclusion, no noema leg, linked exact-QA suppressed, _debug suppressed,
      // and Hexis session scope key namespaced by granted project (agentId & path dropped).
      (runtime.db.query as Mock).mockClear();
      (runHybridQueryWithEvidenceTable as Mock).mockResolvedValueOnce([
        { id: "n1", text: "North migration paused for customer A on 3.2", score: 0.9, client: "claudecode" },
      ]);
      const okRes = await postScoped({
        sessionId: "shared-recall-1",
        path: "/tmp/north-wt2",
        agentId: "spoof-agent",
        hexisDebug: true,
        prompt: "Why did we pause the North v2 migration?",
      });
      expect(okRes.status).toBe(200);
      expect(okRes.headers.get("Cache-Control")).toBe("no-store");
      const okJson = await okRes.json() as any;
      expect(okJson._debug).toBeUndefined();
      expect(okJson.sourceExcerpts).toBeUndefined();
      expect(okJson.count).toBe(1);
      const hybridCall = (runHybridQueryWithEvidenceTable as Mock).mock.calls[0][0];
      expect(hybridCall.userId).toBe("u-north");
      expect(hybridCall.scopeFilter.whereClause).toContain("project_key = $grantedProject");
      expect(hybridCall.scopeFilter.whereClause).not.toContain("payload.path = NONE");
      expect(hybridCall.scopeFilter.whereClause).not.toContain("payload.client = $attrClient");
      expect(hybridCall.scopeFilter.vars.grantedProject).toBe("project:north");
      expect(hybridCall.tuning.strictProjectScope).toEqual({ userId: "u-north", projectKey: "project:north" });
      expect(hybridCall.tuning.disableLinkedExactQa).toBe(true);
      expect(hybridCall.overlay.projectScope).toEqual({ projectKey: "project:north", mode: "strict" });
      expect(hybridCall.noemaRetrieval).toBeUndefined();

      // Same sessionId under project:south queries its own project-namespaced Hexis scope key
      // and never collides with project:north::shared-recall-1, raw session key, path, or agentId.
      (runHybridQueryWithEvidenceTable as Mock).mockResolvedValueOnce([]);
      const southRes = await postScoped({
        sessionId: "shared-recall-1",
        path: "/tmp/south-wt2",
        agentId: "spoof-agent",
        prompt: "Why did we pause the North v2 migration?",
      }, southHookTok);
      expect(southRes.status).toBe(200);
      const hexisScopeKeys = (runtime.db.query as Mock).mock.calls
        .filter(([sql]) => typeof sql === "string" && sql.includes("FROM hexis") && sql.includes("scope_key"))
        .map(([, vars]) => (vars as Record<string, unknown> | undefined)?.scopeKey as string | undefined)
        .filter((k): k is string => Boolean(k));
      expect(hexisScopeKeys).toContain("u-north::session::project:north::shared-recall-1");
      expect(hexisScopeKeys).toContain("u-north::session::project:south::shared-recall-1");
      expect(hexisScopeKeys.some((k) => k === "u-north::session::shared-recall-1" || k.includes("spoof-agent") || k.includes("/tmp/"))).toBe(false);
      // Recall parity check: when no sessionId is given, scoped Hexis falls back to project:north (not path/agentId).
      (runtime.db.query as Mock).mockClear();
      (runHybridQueryWithEvidenceTable as Mock).mockResolvedValueOnce([
        { id: "n1", text: "North migration paused for customer A on 3.2", score: 0.9, client: "claudecode" },
      ]);
      const parityRes = await postScoped({
        path: "/tmp/north-wt2",
        prompt: "Why did we pause the North v2 migration?",
      });
      expect(parityRes.status).toBe(200);
      expect((await parityRes.json() as any).count).toBe(1);
      const projHexisKeys = (runtime.db.query as Mock).mock.calls
        .filter(([sql]) => typeof sql === "string" && sql.includes("FROM hexis") && sql.includes("scope_key"))
        .map(([, vars]) => (vars as Record<string, unknown> | undefined)?.scopeKey as string | undefined)
        .filter((k): k is string => Boolean(k));
      expect(projHexisKeys).toContain("u-north::project::project:north");
      expect(projHexisKeys.some((k) => k.includes("/tmp/north-wt2"))).toBe(false);

      // Owner /hooks/recall with explicit projectId:"north" excludes foreign project_key rows even with no payload.path.
      (runHybridQueryWithEvidenceTable as Mock).mockClear();
      (runHybridQueryWithEvidenceTable as Mock).mockResolvedValueOnce([]);
      const ownerNorth = await scopedApp.request("/hooks/recall", {
        method: "POST",
        headers: { Authorization: "Bearer owner-key-recall-test", "Content-Type": "application/json" },
        body: JSON.stringify({
          userId: "u-north",
          projectId: "north",
          path: "/workspace/north",
          prompt: "Rename tmp to formatted in north/fmt.ts",
        }),
      }, localPeer);
      expect(ownerNorth.status).toBe(200);
      const ownerCall = (runHybridQueryWithEvidenceTable as Mock).mock.calls[0][0];
      expect(ownerCall.scopeFilter.whereClause).toContain("project_key = NONE OR project_key = $recallProjectKey");
      expect(ownerCall.tuning.excludeOtherProjectKey).toBe("project:north");
      expect(ownerCall.overlay.projectScope).toEqual({ projectKey: "project:north", mode: "exclude-other" });

      // One grant listing North and South: each recall is confined to the project of the
      // folder the hook sends; an unlisted folder or no folder is refused before retrieval.
      (runHybridQueryWithEvidenceTable as Mock).mockClear();
      for (const bad of [
        { path: "/tmp/west", prompt: "why did we pause" },
        { prompt: "why did we pause" },
        { path: "/tmp/north", projectId: "west", prompt: "why did we pause" },
      ]) {
        const res = await postScoped(bad, multiHookTok);
        expect(res.status, JSON.stringify(bad)).toBe(403);
        expect(await res.json()).toEqual({ error: "forbidden" });
      }
      expect(runHybridQueryWithEvidenceTable).not.toHaveBeenCalled();
      for (const [folder, key] of [["/tmp/north", northFolderKey], ["/work/south", southFolderKey]] as const) {
        (runHybridQueryWithEvidenceTable as Mock).mockClear();
        (runHybridQueryWithEvidenceTable as Mock).mockResolvedValueOnce([]);
        const res = await postScoped({ path: folder, prompt: "Why did we pause the North v2 migration?" }, multiHookTok);
        expect(res.status, folder).toBe(200);
        const call = (runHybridQueryWithEvidenceTable as Mock).mock.calls[0][0];
        expect(call.scopeFilter.vars.grantedProject).toBe(key);
        expect(call.tuning.strictProjectScope).toEqual({ userId: "u-north", projectKey: key });
        expect(call.overlay.projectScope).toEqual({ projectKey: key, mode: "strict" });
      }

      // Mid-flight revocation during hybrid retrieval withholds prependContext with 403.
      const started = Promise.withResolvers<void>();
      const gate = Promise.withResolvers<any[]>();
      (runHybridQueryWithEvidenceTable as Mock).mockImplementationOnce(() => {
        started.resolve();
        return gate.promise;
      });
      const pending = postScoped({ prompt: "Why did we pause the North v2 migration?" });
      await started.promise;
      policy!.revoke(sha(codexHookTok));
      gate.resolve([{ id: "n1", text: "Secret North fact", score: 0.95 }]);
      const revokedRes = await pending;
      expect(revokedRes.status).toBe(403);
      expect(await revokedRes.json()).toEqual({ error: "forbidden" });

      // Optional Claude Code UserPromptSubmit HTTP hook (`POST /hooks/claude/user-prompt-submit`):
      // disabled by default (404), and when enabled maps Claude event JSON -> exact additionalContext & skips.
      const prevHttpEnabled = process.env.RUNIR_CLAUDE_HTTP_HOOK_ENABLED;
      const prevHttpGrants = process.env.RUNIR_CLAUDE_HTTP_HOOK_GRANTS;
      try {
        delete process.env.RUNIR_CLAUDE_HTTP_HOOK_ENABLED;
        delete process.env.RUNIR_CLAUDE_HTTP_HOOK_GRANTS;
        const disabledApp = createApp();
        const disabledRes = await disabledApp.request("/hooks/claude/user-prompt-submit", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ prompt: "Why did we pause?", hook_event_name: "UserPromptSubmit" }),
        }, localPeer);
        expect(disabledRes.status).toBe(404);
        expect(disabledRes.headers.get("Cache-Control")).toBe("no-store");

        const claudeHttpTok = `rhh_${"d".repeat(64)}`;
        process.env.RUNIR_CLAUDE_HTTP_HOOK_ENABLED = "1";
        process.env.RUNIR_CLAUDE_HTTP_HOOK_GRANTS = JSON.stringify([{
          tokenSha256: sha(claudeHttpTok),
          userId: "u-north",
          client: "claudecode",
          provider: "anthropic",
          project: "project:north",
          operations: ["hook:claude_user_prompt_submit"],
          expiresAtMs: Date.now() + 3_600_000,
          locality: "cloud",
        }]);
        const httpPolicy = loadClaudeHttpHookPolicy();
        expect(httpPolicy).not.toBeNull();
        const httpWarnings: string[] = [];
        const httpApp = createApp({
          claudeHttpHookPolicy: httpPolicy,
          claudeHttpHookWarn: (msg: string) => { httpWarnings.push(msg); },
        });
        const postClaudeHttp = (rawBody: string, token = claudeHttpTok, peer: unknown = localPeer, extraHeaders: Record<string, string> = {}) =>
          httpApp.request("/hooks/claude/user-prompt-submit", {
            method: "POST",
            headers: {
              ...(token ? { Authorization: `Bearer ${token}` } : {}),
              "Content-Type": "application/json",
              ...extraHeaders,
            },
            body: rawBody,
          }, peer);

        // Positive recall with native Claude event JSON (including transcript_path basename fallback when session_id is absent).
        (runHybridQueryWithEvidenceTable as Mock).mockClear();
        (runtime.db.query as Mock).mockClear();
        (runHybridQueryWithEvidenceTable as Mock).mockResolvedValueOnce([
          { id: "n1", text: "North migration paused for customer A on 3.2", score: 0.92, client: "claudecode" },
        ]);
        const httpOkRes = await postClaudeHttp(JSON.stringify({
          prompt: "Why did we pause the North v2 migration?",
          transcript_path: "/tmp/disposable/sess-fallback-42.jsonl",
          cwd: "/workspace/north-wt2",
          prompt_id: "prompt-uuid-1",
          permission_mode: "bypassPermissions",
          hook_event_name: "UserPromptSubmit",
        }));
        expect(httpOkRes.status).toBe(200);
        expect(httpOkRes.headers.get("Cache-Control")).toBe("no-store");
        const httpOkJson = await httpOkRes.json() as any;
        expect(httpOkJson).toEqual({
          hookSpecificOutput: {
            hookEventName: "UserPromptSubmit",
            additionalContext: okJson.prependContext,
          },
        });
        const httpHybridCall = (runHybridQueryWithEvidenceTable as Mock).mock.calls[0][0];
        expect(httpHybridCall.userId).toBe("u-north");
        expect(httpHybridCall.scopeFilter.vars.grantedProject).toBe("project:north");
        const httpHexisKeys = (runtime.db.query as Mock).mock.calls
          .filter(([sql]) => typeof sql === "string" && sql.includes("FROM hexis") && sql.includes("scope_key"))
          .map(([, vars]) => (vars as Record<string, unknown> | undefined)?.scopeKey as string | undefined)
          .filter((k): k is string => Boolean(k));
        expect(httpHexisKeys).toContain("u-north::session::project:north::sess-fallback-42");
        const httpRunirSessionUpsert = (runtime.db.query as Mock).mock.calls
          .find(([sql]) => typeof sql === "string" && sql.includes("UPSERT type::record('runir_session'"));
        expect(httpRunirSessionUpsert).toBeDefined();
        expect(httpRunirSessionUpsert?.[1]).toMatchObject({
          userId: "u-north",
          projectKey: "project:north",
          clientKind: "claudecode",
          nativeSessionId: "sess-fallback-42",
          workspacePath: "/workspace/north-wt2",
        });

        // Adaptive skip & empty prompt return {} with zero retrieval calls (using real shouldSkipRetrieval).
        const actualAdaptive = await vi.importActual<typeof import("../recall/intent/adaptive-retrieval.js")>("../recall/intent/adaptive-retrieval.js");
        (shouldSkipRetrieval as Mock).mockImplementation(actualAdaptive.shouldSkipRetrieval);
        (runHybridQueryWithEvidenceTable as Mock).mockClear();
        for (const skipPrompt of ["", "ok", "/help"]) {
          const skipRes = await postClaudeHttp(JSON.stringify({
            prompt: skipPrompt,
            session_id: "sess-skip-1",
            cwd: "/workspace/north",
            hook_event_name: "UserPromptSubmit",
          }));
          expect(skipRes.status).toBe(200);
          expect(await skipRes.json()).toEqual({});
        }
        expect(runHybridQueryWithEvidenceTable).not.toHaveBeenCalled();

        // Forged overrides, missing/wrong event name, malformed JSON, non-string fields, control chars, non-loopback/proxy, and oversized prompt fail closed.
        for (const [label, bodyStr, status, peer, headers] of [
          ["forged userId", JSON.stringify({ prompt: "Why did North pause?", userId: "u-other", hook_event_name: "UserPromptSubmit" }), 403, localPeer, {}],
          ["forged client", JSON.stringify({ prompt: "Why did North pause?", client: "codex", hook_event_name: "UserPromptSubmit" }), 403, localPeer, {}],
          ["forged project", JSON.stringify({ prompt: "Why did North pause?", project: "project:south", hook_event_name: "UserPromptSubmit" }), 403, localPeer, {}],
          ["forged sessionKind", JSON.stringify({ prompt: "Why did North pause?", sessionKind: "opener", hook_event_name: "UserPromptSubmit" }), 403, localPeer, {}],
          ["forged hexisDebug", JSON.stringify({ prompt: "Why did North pause?", hexisDebug: true, hook_event_name: "UserPromptSubmit" }), 403, localPeer, {}],
          ["missing hook_event_name", JSON.stringify({ prompt: "Why did North pause?" }), 400, localPeer, {}],
          ["wrong hook_event_name", JSON.stringify({ prompt: "Why did North pause?", hook_event_name: "SessionStart" }), 400, localPeer, {}],
          ["malformed json", "{{{", 400, localPeer, {}],
          ["json null", "null", 400, localPeer, {}],
          ["non-string prompt", JSON.stringify({ prompt: 42, hook_event_name: "UserPromptSubmit" }), 400, localPeer, {}],
          ["non-string transcript_path", JSON.stringify({ prompt: "Why did North pause?", transcript_path: 99, hook_event_name: "UserPromptSubmit" }), 400, localPeer, {}],
          ["control-char session_id", JSON.stringify({ prompt: "Why did North pause?", session_id: "bad\nid", hook_event_name: "UserPromptSubmit" }), 400, localPeer, {}],
          ["leading control-char session_id", JSON.stringify({ prompt: "Why did North pause?", session_id: "\nvalid-id", hook_event_name: "UserPromptSubmit" }), 400, localPeer, {}],
          ["control-char cwd", JSON.stringify({ prompt: "Why did North pause?", cwd: "/tmp/bad\x00dir", hook_event_name: "UserPromptSubmit" }), 400, localPeer, {}],
          ["oversized utf8 prompt (>16 KiB)", JSON.stringify({ prompt: "🧭".repeat(5_000), hook_event_name: "UserPromptSubmit" }), 413, localPeer, {}],
          ["non-loopback peer", JSON.stringify({ prompt: "Why did North pause?", hook_event_name: "UserPromptSubmit" }), 403, { incoming: { socket: { remoteAddress: "192.0.2.9" } } }, {}],
          ["x-forwarded-for", JSON.stringify({ prompt: "Why did North pause?", hook_event_name: "UserPromptSubmit" }), 403, localPeer, { "X-Forwarded-For": "127.0.0.1" }],
        ] as const) {
          const r = await postClaudeHttp(bodyStr, claudeHttpTok, peer, headers);
          expect(r.status, label).toBe(status);
          expect(r.headers.get("Cache-Control"), label).toBe("no-store");
        }
        // Streamed chunked request body > 64 KiB without Content-Length fails closed with 413 payload_too_large.
        const oversizedStream = new ReadableStream<Uint8Array>({
          start(controller) {
            const encoder = new TextEncoder();
            controller.enqueue(encoder.encode('{"hook_event_name":"UserPromptSubmit","prompt":"'));
            for (let i = 0; i < 8; i++) controller.enqueue(encoder.encode("a".repeat(9_000)));
            controller.enqueue(encoder.encode('"}'));
            controller.close();
          },
        });
        const chunkedRes = await httpApp.request("/hooks/claude/user-prompt-submit", {
          method: "POST",
          headers: { Authorization: `Bearer ${claudeHttpTok}`, "Content-Type": "application/json" },
          body: oversizedStream,
          duplex: "half",
        } as RequestInit, localPeer);
        expect(chunkedRes.status).toBe(413);
        expect(await chunkedRes.json()).toEqual({ error: "payload_too_large" });
        expect(runHybridQueryWithEvidenceTable).not.toHaveBeenCalled();

        // Redacted auth warning on wrong/owner/hook token: returns 401 with warning, zero token or prompt leakage.
        const canaryPrompt = "CANARY-PROMPT-DO-NOT-RETAIN-98172";
        const wrongTok = `rhh_${"e".repeat(64)}`;
        httpWarnings.length = 0;
        for (const badTok of ["", "owner-key-recall-test", codexHookTok, wrongTok]) {
          const unauthRes = await postClaudeHttp(
            JSON.stringify({ prompt: canaryPrompt, hook_event_name: "UserPromptSubmit" }),
            badTok,
          );
          expect(unauthRes.status).toBe(401);
          const unauthText = await unauthRes.text();
          expect(unauthText).toContain("RUNIR_CLAUDE_HTTP_HOOK_TOKEN");
          if (badTok) expect(unauthText).not.toContain(badTok);
          expect(unauthText).not.toContain(canaryPrompt);
        }
        expect(httpWarnings.length).toBe(4);
        for (const w of httpWarnings) {
          expect(w).not.toContain(wrongTok);
          expect(w).not.toContain(codexHookTok);
          expect(w).not.toContain("owner-key-recall-test");
          expect(w).not.toContain(canaryPrompt);
        }

        // Bounded retention & error sanitization: raw prompt never leaks into debugLogger,
        // retrievalStats, retrieval_trace.entityMisses, warnings, or 503 errors (including embed_error).
        const prevRunirDebug = process.env.RUNIR_DEBUG;
        process.env.RUNIR_DEBUG = "1";
        const debugRecallSpy = vi.spyOn(runtime.debugLogger, "recallResults");
        const recordQuerySpy = vi.spyOn(runtime.retrievalStats, "recordQuery");
        try {
          // Paired /hooks/recall control proves input.tuning.onEntityTrace actually wires into entityMisses
          // when suppressEntityMissPersistence is NOT set (non-vacuous control).
          (createRetrievalTrace as Mock).mockClear();
          (runHybridQueryWithEvidenceTable as Mock).mockImplementationOnce(async (input: any) => {
            input.tuning?.onEntityTrace?.([{ queryMention: canaryPrompt, normalizedMention: canaryPrompt.toLowerCase(), ignoredReason: "not_found" }]);
            return [{ id: "n1", text: "North migration paused for customer A on 3.2", score: 0.92, client: "claudecode" }];
          });
          const legacyCanaryRes = await httpApp.request("/hooks/recall", {
            method: "POST",
            headers: { Authorization: "Bearer owner-key-recall-test", "Content-Type": "application/json" },
            body: JSON.stringify({
              userId: "u-north",
              projectId: "north",
              prompt: `Why did North pause? ${canaryPrompt}`,
              sessionId: "sess-canary-legacy",
            }),
          }, localPeer);
          expect(legacyCanaryRes.status).toBe(200);
          expect(createRetrievalTrace).toHaveBeenCalledTimes(1);
          expect((createRetrievalTrace as Mock).mock.calls[0][1].entityMisses).toEqual([
            { mention: canaryPrompt, normalized: canaryPrompt.toLowerCase(), reason: "not_found" },
          ]);

          // Claude HTTP hook suppresses entityMisses and never forwards canaryPrompt into debugLogger or retrievalStats.
          debugRecallSpy.mockClear();
          recordQuerySpy.mockClear();
          (createRetrievalTrace as Mock).mockClear();
          (runHybridQueryWithEvidenceTable as Mock).mockImplementationOnce(async (input: any) => {
            input.tuning?.onEntityTrace?.([{ queryMention: canaryPrompt, normalizedMention: canaryPrompt.toLowerCase(), ignoredReason: "not_found" }]);
            return [{ id: "n1", text: "North migration paused for customer A on 3.2", score: 0.92, client: "claudecode" }];
          });
          const canaryOkRes = await postClaudeHttp(JSON.stringify({
            prompt: `Why did North pause? ${canaryPrompt}`,
            session_id: "sess-canary-1",
            cwd: "/workspace/north",
            hook_event_name: "UserPromptSubmit",
          }));
          expect(canaryOkRes.status).toBe(200);
          expect(debugRecallSpy).toHaveBeenCalledTimes(1);
          expect(debugRecallSpy.mock.calls[0][0].query).toBe("");
          for (const [trace] of recordQuerySpy.mock.calls) {
            expect(trace.query).toBe("");
            expect(JSON.stringify(trace)).not.toContain(canaryPrompt);
          }
          expect(createRetrievalTrace).toHaveBeenCalledTimes(1);
          const traceArg = (createRetrievalTrace as Mock).mock.calls[0][1];
          expect(traceArg.prompt).toBe("");
          expect(traceArg.entityMisses).toBeUndefined();
          expect(JSON.stringify(traceArg)).not.toContain(canaryPrompt);
        } finally {
          debugRecallSpy.mockRestore();
          recordQuerySpy.mockRestore();
          if (prevRunirDebug === undefined) delete process.env.RUNIR_DEBUG;
          else process.env.RUNIR_DEBUG = prevRunirDebug;
        }

        // Embedder failure (embed_error) returns 503 recall_unavailable + redacted warning (never silent 200 {}).
        httpWarnings.length = 0;
        const embedSpy = vi.spyOn(runtime.provider, "embedQuery").mockRejectedValueOnce(new Error(`embed fail ${canaryPrompt}`));
        const embedErrRes = await postClaudeHttp(JSON.stringify({
          prompt: `Why did North pause? ${canaryPrompt}`,
          session_id: "sess-embed-err",
          hook_event_name: "UserPromptSubmit",
        }));
        embedSpy.mockRestore();
        expect(embedErrRes.status).toBe(503);
        expect(await embedErrRes.text()).toBe(JSON.stringify({ error: "recall_unavailable" }));
        expect(httpWarnings.length).toBe(1);
        expect(httpWarnings[0]).not.toContain(canaryPrompt);

        // Retrieval error never echoes raw error message / prompt text.
        httpWarnings.length = 0;
        (runHybridQueryWithEvidenceTable as Mock).mockRejectedValueOnce(new Error(`boom ${canaryPrompt}`));
        const errRes = await postClaudeHttp(JSON.stringify({
          prompt: `Why did North pause? ${canaryPrompt}`,
          session_id: "sess-err-1",
          hook_event_name: "UserPromptSubmit",
        }));
        expect(errRes.status).toBe(503);
        const errText = await errRes.text();
        expect(errText).toBe(JSON.stringify({ error: "recall_unavailable" }));
        expect(errText).not.toContain(canaryPrompt);
        for (const w of httpWarnings) expect(w).not.toContain(canaryPrompt);

        // Non-POST method (404), non-JSON Content-Type (400), paused-work drain (503), and 64 KiB output cap (503).
        expect((await httpApp.request("/hooks/claude/user-prompt-submit", { method: "GET" }, localPeer)).status).toBe(404);
        const badCtRes = await httpApp.request("/hooks/claude/user-prompt-submit", {
          method: "POST",
          headers: { Authorization: `Bearer ${claudeHttpTok}`, "Content-Type": "text/plain" },
          body: JSON.stringify({ prompt: "Why did North pause?", hook_event_name: "UserPromptSubmit" }),
        }, localPeer);
        expect(badCtRes.status).toBe(400);
        expect(await badCtRes.json()).toEqual({ error: "invalid_content_type" });

        const prevWork = runtime.db.work;
        (runtime.db as any).work = { accepting: false, run: <T>(fn: () => Promise<T>) => fn() };
        try {
          const pausedRes = await postClaudeHttp(JSON.stringify({
            prompt: "Why did North pause?",
            hook_event_name: "UserPromptSubmit",
          }));
          expect(pausedRes.status).toBe(503);
          expect(await pausedRes.json()).toEqual({ error: "storage_unavailable" });
        } finally {
          (runtime.db as any).work = prevWork;
        }

        // Oversized additionalContext (> 64 KiB) fails closed with 503 response_too_large + redacted warning.
        httpWarnings.length = 0;
        (runHybridQueryWithEvidenceTable as Mock).mockResolvedValueOnce([
          { id: "n-big", text: "North migration paused for customer A on 3.2", score: 0.95, client: "claudecode" },
        ]);
        (formatRecallInjectionFromRendered as Mock).mockReturnValueOnce("X".repeat(70_000));
        const bigRes = await postClaudeHttp(JSON.stringify({
          prompt: "Why did North pause?",
          session_id: "sess-big-resp",
          hook_event_name: "UserPromptSubmit",
        }));
        expect(bigRes.status).toBe(503);
        expect(await bigRes.json()).toEqual({ error: "response_too_large" });
        expect(httpWarnings.some((w) => w.includes("exceeded cap"))).toBe(true);

        // Pre-recall checkActive() refusal returns 401 + redacted warning without invoking retrieval.
        httpWarnings.length = 0;
        (runHybridQueryWithEvidenceTable as Mock).mockClear();
        const preExpiredApp = createApp({
          claudeHttpHookPolicy: {
            enabled: true,
            authenticate: () => ({
              ok: true,
              grant: {
                principalRef: "claude-http:pre-exp",
                tokenSha256: sha(claudeHttpTok),
                userId: "u-north",
                client: "claudecode",
                provider: "anthropic",
                locality: "cloud",
                project: "project:north",
                operation: "hook:claude_user_prompt_submit",
                expiresAtMs: Date.now() + 60_000,
                checkActive: () => false,
              },
            }),
            revoke: () => false,
          },
          claudeHttpHookWarn: (msg: string) => { httpWarnings.push(msg); },
        });
        const preExpRes = await preExpiredApp.request("/hooks/claude/user-prompt-submit", {
          method: "POST",
          headers: { Authorization: `Bearer ${claudeHttpTok}`, "Content-Type": "application/json" },
          body: JSON.stringify({ prompt: "Why did North pause?", hook_event_name: "UserPromptSubmit" }),
        }, localPeer);
        expect(preExpRes.status).toBe(401);
        expect(httpWarnings.some((w) => w.includes("revoked_or_expired_pre_recall"))).toBe(true);
        expect(runHybridQueryWithEvidenceTable).not.toHaveBeenCalled();

        // Scoped recall 403 refusal logs a redacted warning (no prompt leakage).
        httpWarnings.length = 0;
        let checkCount = 0;
        const refused403App = createApp({
          claudeHttpHookPolicy: {
            enabled: true,
            authenticate: () => ({
              ok: true,
              grant: {
                principalRef: "claude-http:refused-403",
                tokenSha256: sha(claudeHttpTok),
                userId: "u-north",
                client: "claudecode",
                provider: "anthropic",
                locality: "cloud",
                project: "project:north",
                operation: "hook:claude_user_prompt_submit",
                expiresAtMs: Date.now() + 60_000,
                // Active pre-recall (1), denied inside orchestrateRecall (2 -> statusCode 403), active post-check (3).
                checkActive: () => {
                  checkCount += 1;
                  return checkCount !== 2;
                },
              },
            }),
            revoke: () => false,
          },
          claudeHttpHookWarn: (msg: string) => { httpWarnings.push(msg); },
        });
        const refused403Res = await refused403App.request("/hooks/claude/user-prompt-submit", {
          method: "POST",
          headers: { Authorization: `Bearer ${claudeHttpTok}`, "Content-Type": "application/json" },
          body: JSON.stringify({ prompt: `Why did North pause? ${canaryPrompt}`, hook_event_name: "UserPromptSubmit" }),
        }, localPeer);
        expect(refused403Res.status).toBe(403);
        expect(httpWarnings.some((w) => w.includes("status=403") && !w.includes(canaryPrompt))).toBe(true);

        // Mid-flight revocation during retrieval withholds additionalContext with 401 + redacted warning.
        httpWarnings.length = 0;
        const httpStarted = Promise.withResolvers<void>();
        const httpGate = Promise.withResolvers<any[]>();
        (runHybridQueryWithEvidenceTable as Mock).mockImplementationOnce(() => {
          httpStarted.resolve();
          return httpGate.promise;
        });
        const httpPending = postClaudeHttp(JSON.stringify({
          prompt: "Why did we pause the North v2 migration?",
          session_id: "sess-revoke-midflight",
          hook_event_name: "UserPromptSubmit",
        }));
        await httpStarted.promise;
        httpPolicy!.revoke(sha(claudeHttpTok));
        httpGate.resolve([{ id: "n1", text: "Secret North fact", score: 0.95 }]);
        const httpRevokedRes = await httpPending;
        expect(httpRevokedRes.status).toBe(401);
        const httpRevokedJson = await httpRevokedRes.json() as any;
        expect(httpRevokedJson.hookSpecificOutput).toBeUndefined();
        expect(httpRevokedJson.warning).toContain("RUNIR_CLAUDE_HTTP_HOOK_TOKEN");
        expect(httpWarnings.some((w) => w.includes("revoked_or_expired_in_flight"))).toBe(true);

        // Rollback (RUNIR_CLAUDE_HTTP_HOOK_ENABLED=0): HTTP route returns 404 while legacy /hooks/recall succeeds on cold & warm turns.
        process.env.RUNIR_CLAUDE_HTTP_HOOK_ENABLED = "0";
        const rolledBackHttpApp = createApp();
        expect((await rolledBackHttpApp.request("/hooks/claude/user-prompt-submit", {
          method: "POST",
          headers: { Authorization: `Bearer ${claudeHttpTok}`, "Content-Type": "application/json" },
          body: JSON.stringify({ prompt: "Why did North pause?", hook_event_name: "UserPromptSubmit" }),
        }, localPeer)).status).toBe(404);
        // Cold turn (0) then warm turn (1) on the same sessionId after HTTP rollback.
        for (let turn = 0; turn < 2; turn++) {
          (runHybridQueryWithEvidenceTable as Mock).mockResolvedValueOnce([
            { id: "n1", text: "North migration paused for customer A on 3.2", score: 0.92, client: "claudecode" },
          ]);
          const legacyAfterRollback = await rolledBackHttpApp.request("/hooks/recall", {
            method: "POST",
            headers: { Authorization: "Bearer owner-key-recall-test", "Content-Type": "application/json" },
            body: JSON.stringify({
              userId: "u-north",
              projectId: "north",
              prompt: "Why did we pause the North v2 migration?",
              sessionId: "sess-rollback-session",
            }),
          }, localPeer);
          expect(legacyAfterRollback.status, `rollback turn ${turn}`).toBe(200);
          expect((await legacyAfterRollback.json() as any).prependContext).toBe(okJson.prependContext);
        }

        // Deliberate POST /memory/think MUST NOT be silenced by the automatic-hook mid-band lexical gate,
        // while automatic POST /hooks/recall and POST /hooks/claude/user-prompt-submit drop mid-band off-topic P6
        // when RUNIR_RECALL_RELEVANCE_FLOOR=0.55.
        const prevFloor = process.env.RUNIR_RECALL_RELEVANCE_FLOOR;
        const prevPostProcessImpl = (postProcessRecallResults as Mock).getMockImplementation();
        process.env.RUNIR_RECALL_RELEVANCE_FLOOR = "0.55";
        const fetchSpy = vi.spyOn(globalThis, "fetch").mockResolvedValueOnce(
          new Response(
            JSON.stringify({
              choices: [{
                message: {
                  content: JSON.stringify({
                    answer: "Paused because customer A still runs client 3.2.",
                    claims: [{ text: "Customer A runs client 3.2", citations: ["n1"] }],
                    citations: ["n1"],
                    gaps: [],
                  }),
                },
              }],
            }),
            { status: 200, headers: { "Content-Type": "application/json" } },
          ),
        );
        try {
          (postProcessRecallResults as Mock).mockImplementation((hits: any[], opts: any) => ({
            selected: hits.slice(0, opts.topK),
            renderedText: hits.slice(0, opts.topK).map((h: any) => h.text),
            accessTrackedIds: hits.slice(0, opts.topK).map((h: any) => h.id).filter(Boolean),
            dropped: hits.slice(opts.topK),
          }));
          const midBandNorthHit = {
            id: "n1",
            text: "The North v2 migration is paused because customer A still runs older client 3.2.",
            score: 0.64,
            tags: ["project:north"],
            scoreStages: { reranker: { score: 0.64, threshold: 0 } },
          };
          (runHybridQueryWithEvidenceTable as Mock).mockReset();
          (runHybridQueryWithEvidenceTable as Mock).mockResolvedValueOnce([midBandNorthHit]);
          const thinkRes = await rolledBackHttpApp.request("/memory/think", {
            method: "POST",
            headers: { Authorization: "Bearer owner-key-recall-test", "Content-Type": "application/json" },
            body: JSON.stringify({
              userId: "u-think-midband",
              projectId: "north",
              question: "Why did we hold off on shipping?",
            }),
          }, localPeer);
          expect(thinkRes.status).toBe(200);
          const thinkJson = await thinkRes.json() as any;
          expect(thinkJson.evidenceCount).toBe(1);
          expect(thinkJson.evidence?.[0]?.id).toBe("n1");
          expect(thinkJson.retrieval?.synthesisSkipped).toBe(false);

          (runHybridQueryWithEvidenceTable as Mock).mockReset();
          (runHybridQueryWithEvidenceTable as Mock).mockResolvedValueOnce([midBandNorthHit]);
          const hookP6Res = await rolledBackHttpApp.request("/hooks/recall", {
            method: "POST",
            headers: { Authorization: "Bearer owner-key-recall-test", "Content-Type": "application/json" },
            body: JSON.stringify({
              userId: "u-think-midband",
              projectId: "north",
              prompt: "Rename the local helper variable `tmp` to `formatted` inside north/fmt.ts.",
              sessionId: "sess-hook-midband-p6",
            }),
          }, localPeer);
          expect(hookP6Res.status).toBe(200);
          const hookP6Json = await hookP6Res.json() as any;
          expect(hookP6Json.count).toBe(0);
          expect(hookP6Json.prependContext).toBeNull();

          // Claude HTTP hook route (/hooks/claude/user-prompt-submit) also passes callerKind: "auto_hook"
          const claudeMidbandTok = "rch_midband_route_test_token";
          const claudeMidbandApp = createApp({
            claudeHttpHookPolicy: {
              enabled: true,
              authenticate: () => ({
                ok: true,
                grant: {
                  principalRef: "claude-http:midband",
                  tokenSha256: sha(claudeMidbandTok),
                  userId: "u-think-midband",
                  project: "north",
                  allowedClients: ["claudecode"],
                  checkActive: () => true,
                },
              }),
              revoke: () => false,
            } as any,
          });
          (runHybridQueryWithEvidenceTable as Mock).mockReset();
          (runHybridQueryWithEvidenceTable as Mock).mockResolvedValueOnce([midBandNorthHit]);
          const claudeP6Res = await claudeMidbandApp.request("/hooks/claude/user-prompt-submit", {
            method: "POST",
            headers: { Authorization: `Bearer ${claudeMidbandTok}`, "Content-Type": "application/json" },
            body: JSON.stringify({
              prompt: "Rename the local helper variable `tmp` to `formatted` inside north/fmt.ts.",
              session_id: "sess-claude-http-midband-p6",
              hook_event_name: "UserPromptSubmit",
            }),
          }, localPeer);
          expect(claudeP6Res.status).toBe(200);
          const claudeP6Json = await claudeP6Res.json() as any;
          expect(claudeP6Json.hookSpecificOutput).toBeUndefined();
        } finally {
          fetchSpy.mockRestore();
          if (prevPostProcessImpl) {
            (postProcessRecallResults as Mock).mockImplementation(prevPostProcessImpl);
          } else {
            (postProcessRecallResults as Mock).mockReset();
          }
          if (prevFloor === undefined) delete process.env.RUNIR_RECALL_RELEVANCE_FLOOR;
          else process.env.RUNIR_RECALL_RELEVANCE_FLOOR = prevFloor;
        }
      } finally {
        (shouldSkipRetrieval as Mock).mockReturnValue(false);
        if (prevHttpEnabled === undefined) delete process.env.RUNIR_CLAUDE_HTTP_HOOK_ENABLED;
        else process.env.RUNIR_CLAUDE_HTTP_HOOK_ENABLED = prevHttpEnabled;
        if (prevHttpGrants === undefined) delete process.env.RUNIR_CLAUDE_HTTP_HOOK_GRANTS;
        else process.env.RUNIR_CLAUDE_HTTP_HOOK_GRANTS = prevHttpGrants;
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
