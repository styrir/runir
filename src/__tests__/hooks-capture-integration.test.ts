import { createHash } from "node:crypto";
import { describe, it, expect, vi, beforeEach, afterEach, type Mock } from "vitest";
import { loadScopedServicePolicy } from "../app/scoped-authority.js";

const sourceAppend = vi.hoisted(() => vi.fn(async (turns: unknown[]) => turns.map(() => true)));
const sourceExtracted = vi.hoisted(() => new Map<string, string>());
const sourceForgotten = vi.hoisted(() => new Set<string>());
const sourceCommit = vi.hoisted(() => vi.fn(async () => undefined));
vi.mock("../capture/source-turn-spool.js", () => ({
  SourceTurnSpool: class {
    appendBatch = sourceAppend;
    appendBatchWithFresh = async (turns: unknown[]) => ({ accepted: await sourceAppend(turns), fresh: turns.map(() => true) });
    seedKnownIds = vi.fn().mockResolvedValue(undefined);
    seenCandidates = vi.fn(async (turns: Array<{ id: string; contentHmac: string }>) => turns.map((turn) =>
      ({ known: sourceExtracted.has(turn.id) || sourceForgotten.has(turn.id),
        extracted: sourceExtracted.get(turn.id) === turn.contentHmac, forgotten: sourceForgotten.has(turn.id) })));
    reserveCapture = async (turns: unknown[]) => ({ accepted: await sourceAppend(turns), fresh: turns.map(() => true) });
    commitCapture = vi.fn(async (_turns: unknown[], completed: Array<{ id: string; contentHmac: string }>) => {
      await sourceCommit(_turns, completed);
      for (const turn of completed) sourceExtracted.set(turn.id, turn.contentHmac);
    });
    initialize = vi.fn().mockResolvedValue(undefined);
    isExtracted = vi.fn(async (turn: { id: string; contentHmac: string }) => sourceExtracted.get(turn.id) === turn.contentHmac);
    extractedBatch = vi.fn(async (turns: Array<{ id: string; contentHmac: string }>) =>
      turns.map((turn) => sourceExtracted.get(turn.id) === turn.contentHmac));
    markExtracted = vi.fn(async (turns: Array<{ id: string; contentHmac: string }>) => {
      for (const turn of turns) sourceExtracted.set(turn.id, turn.contentHmac);
    });
    drain = vi.fn().mockResolvedValue(undefined);
    snapshot = vi.fn().mockReturnValue({ appended: 0, pending: 0, pendingBytes: 0, appendFailures: 0 });
  },
}));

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
  resolveLlmBaseUrl: vi.fn().mockReturnValue("http://stub-model"),
  resolveLlmTimeoutMs: vi.fn().mockReturnValue(1000),
  resolveReasoningEffort: vi.fn(),
}));

vi.mock("../storage/surreal/surreal-store.js", () => {
  class MockSurrealClient {
    query = vi.fn().mockResolvedValue([[]]);
    queryTransaction = vi.fn().mockResolvedValue(undefined);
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
  const runHybridQuery = vi.fn().mockResolvedValue([]);
  return {
    runHybridQuery,
    runHybridQueryWithEvidenceTable: vi.fn((input: any) =>
      runHybridQuery(input.db, input.userId, input.query, input.embedding, input.limit, input.statsCache, input.scopeFilter, input.warn, input.rerankerConfig, input.embeddingProvider, input.trace, input.activeFilter, input.evidenceTable, input.tuning, input.overlay),
    ),
    vectorSearch: vi.fn().mockResolvedValue([]),
  };
});

vi.mock("../storage/writes/write-arbitrator.js", () => ({
  arbitrateWrite: vi.fn().mockResolvedValue({ outcome: "create", memoryId: "m1" }),
}));

vi.mock("../capture/extraction/capture.js", async (importOriginal) => ({
  postProcessExtractedFacts: (await importOriginal<typeof import("../capture/extraction/capture.js")>()).postProcessExtractedFacts,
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
  postProcessRecallResults: vi.fn().mockImplementation((hits: any[], opts: any) => ({
    selected: hits.slice(0, opts.topK),
    renderedText: hits.slice(0, opts.topK).map((h: any) => h.text),
    accessTrackedIds: hits.slice(0, opts.topK).map((h: any) => h.id).filter(Boolean),
    dropped: hits.slice(opts.topK),
  })),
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

vi.mock("../storage/surreal/phase2-store.js", () => ({
  buildSemioteProvenanceEnvelope: vi.fn().mockImplementation((input: any) => input),
  ensurePhase2Schema: vi.fn().mockResolvedValue(undefined),
  createRetrievalTrace: vi.fn().mockResolvedValue("trace-1"),
  getHexisById: vi.fn().mockResolvedValue(null),
  getHexisByScopeKey: vi.fn().mockResolvedValue(null),
  getPrimaryMemoryRowsByIds: vi.fn().mockResolvedValue([]),
  getRetrievalFootprintFromTrace: vi.fn().mockResolvedValue(null),
  getRetrievalTrace: vi.fn().mockResolvedValue(null),
  listRetrievalTraces: vi.fn().mockResolvedValue([]),
  patchRetrievalTraceCaptureReceipt: vi.fn().mockResolvedValue(undefined),
  patchSemioteProvenance: vi.fn().mockResolvedValue(undefined),
  markSemiotesFoldedIntoProjectState: vi.fn().mockResolvedValue(undefined),
  patchSemioteUsefulness: vi.fn().mockResolvedValue(undefined),
  promoteSemioteToNoema: vi.fn().mockResolvedValue({ promoted: false, id: null }),
  initializeSemioteSemiosis: vi.fn().mockResolvedValue(undefined),
  retrievalFootprintIdentityMatches: vi.fn().mockReturnValue(true),
  toRetrievalFootprintIdentitySnapshot: vi.fn().mockImplementation((identity: any) => ({
    userId: identity.userId,
    contextScopeKind: identity.contextScopeKind,
    sessionId: identity.raw?.sessionId,
    projectKey: identity.projectKey,
    agentId: identity.agentId,
    resolvedTaskId: identity.resolvedTaskId,
    path: identity.raw?.path,
    derivation: identity.derivation,
  })),
  upsertSemioteRelation: vi.fn().mockResolvedValue("m1->derived_from->m0"),
  upsertHexis: vi.fn().mockResolvedValue("hexis-1"),
}));

// ---------------------------------------------------------------------------
// Import mocked modules for assertions
// ---------------------------------------------------------------------------
import { extractMemories } from "../capture/extraction/capture.js";
import { createWatermark, getLastWatermark, getProjectState, logRejection } from "../storage/surreal/surreal-store.js";
import { arbitrateWrite } from "../storage/writes/write-arbitrator.js";
import { resolveCaptureApiKey } from "../shared/config.js";
import { getHexisByScopeKey, getPrimaryMemoryRowsByIds, getRetrievalFootprintFromTrace, getRetrievalTrace, listRetrievalTraces, patchRetrievalTraceCaptureReceipt, patchSemioteProvenance, retrievalFootprintIdentityMatches, upsertHexis, upsertSemioteRelation } from "../storage/surreal/phase2-store.js";
import { normalizeCaptureMessages } from "../capture/extraction/capture.js";
import { createApp } from "../../index.js";
import { cfg, runtime, noiseBank } from "../app/runtime.js";
import { scoreSessionSalience } from "../capture/continuity/session-salience.js";
import { sourceLinkMetricsSnapshot } from "../capture/source-link-metrics.js";

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------
describe("POST /hooks/capture integration (MIM-58)", () => {
  afterEach(() => vi.unstubAllEnvs());
  beforeEach(() => {
    // The route adds _debug to responses when RUNIR_DEBUG=1; keep the
    // exact-shape assertions independent of the caller's shell.
    vi.stubEnv("RUNIR_DEBUG", "");
    vi.clearAllMocks();
    sourceExtracted.clear();
    sourceForgotten.clear();
    sourceCommit.mockReset().mockResolvedValue(undefined);
    sourceAppend.mockImplementation(async (turns: unknown[]) => turns.map(() => true));
    (runtime.db.query as Mock).mockResolvedValue([[]]);
    (extractMemories as Mock).mockResolvedValue([]);
    (arbitrateWrite as Mock).mockResolvedValue({ outcome: "create", memoryId: "m1" });
    (resolveCaptureApiKey as Mock).mockReturnValue("test-api-key");
    (getRetrievalFootprintFromTrace as any).mockResolvedValue(null);
    (getPrimaryMemoryRowsByIds as any).mockResolvedValue([]);
    (retrievalFootprintIdentityMatches as any).mockReturnValue(true);
    (patchSemioteProvenance as any).mockResolvedValue(undefined);
    (upsertSemioteRelation as any).mockResolvedValue("m1->derived_from->m0");
  });

  function getApp() {
    return createApp();
  }

  it("POST /hooks/capture with valid transcript calls extractMemories and arbitrateWrite", async () => {
    (extractMemories as Mock).mockResolvedValue([
      { l2: "test fact number one that is long enough", confidence: 0.9, l0: "test", l1: "- test", category: "cases", tier: "working", tags: [], factKey: "cases:test" },
      { l2: "test fact number two that is also long enough", confidence: 0.85, l0: "test2", l1: "- test2", category: "cases", tier: "working", tags: [], factKey: "cases:test2" },
    ]);

    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        messages: [
          { role: "user", content: "hello world this is a test message" },
          { role: "assistant", content: "I understand your test message" },
        ],
      }),
    });

    expect(res.status).toBe(200);
    const json = await res.json();
    expect(extractMemories).toHaveBeenCalled();
    expect(arbitrateWrite).toHaveBeenCalledTimes(2);
    expect(json.factsFound).toBe(2);
    expect(json.outcomes.create).toBe(2);
  });

  it("POST /hooks/capture drops malformed extraction before fact writes with watermark-safe body", async () => {
    (extractMemories as Mock).mockResolvedValueOnce([{ l2: null, confidence: 0.9 }]);
    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ messages: [{ role: "user", content: "synthetic source" }] }),
    });
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body).toMatchObject({ skipped: false, reason: "redaction_assertion_failed", factsFound: 0, units: [] });
    expect(body).not.toHaveProperty("error");
    expect(arbitrateWrite).not.toHaveBeenCalled();
  });

  it("POST /hooks/capture drops an assertion-failing source before extraction", async () => {
    const res = await getApp().request("/hooks/capture", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ messages: [{ role: "user", content: "Authorization: Basic QUFBQUFBQUFBQUFBQUFBQQ==" }] }),
    });
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body).toMatchObject({ skipped: false, reason: "redaction_assertion_failed", factsFound: 0, units: [] });
    expect(body).not.toHaveProperty("error");
    expect(extractMemories).not.toHaveBeenCalled();
    expect(arbitrateWrite).not.toHaveBeenCalled();
  });

  it("POST /hooks/capture keeps synthetic secret canaries out of writer arguments and JSON", async () => {
    const canary = "Bearer AAAAAAAAAAAAAAAAAAAAAAAA";
    const warnings = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    (extractMemories as Mock).mockResolvedValueOnce([{
      l2: `The safe fact includes ${canary}`, l0: `Fact ${canary}`, l1: `- Fact ${canary}`,
      confidence: 0.9, category: "cases", tier: "working", tags: [],
      raw_source_text: `Source ${canary}`,
      rawSpan: { text: `Span ${canary}`, kind: "exact_answer" },
    }]);
    const res = await getApp().request("/hooks/capture", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ captureDebug: true, messages: [{ role: "user", content: `Source ${canary}` }] }),
    });
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(JSON.stringify(body).includes(canary)).toBe(false);
    expect(body.units[0]).not.toHaveProperty("raw_source_text");
    expect(JSON.stringify((arbitrateWrite as Mock).mock.calls).includes(canary)).toBe(false);
    expect(JSON.stringify((arbitrateWrite as Mock).mock.calls)).not.toContain("raw_source_text");
    expect(JSON.stringify(warnings.mock.calls).includes(canary)).toBe(false);
    warnings.mockRestore();
  });

  it("POST /hooks/capture keeps rejection candidates and catch errors out of public text", async () => {
    const canary = "Bearer AAAAAAAAAAAAAAAAAAAAAAAA";
    (extractMemories as Mock).mockImplementationOnce(async (_messages: unknown, _prompt: unknown, _key: unknown,
      _timestamp: unknown, onReject: (fact: { l2: string; confidence: number }, reason: string) => void) => {
      onReject({ l2: `Rejected ${canary}`, confidence: 0.1 }, "low-confidence");
      return [];
    });
    const app = getApp();
    const rejection = await app.request("/hooks/capture", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ messages: [{ role: "user", content: "synthetic source" }] }),
    });
    expect(rejection.status).toBe(200);
    expect(JSON.stringify((logRejection as Mock).mock.calls).includes(canary)).toBe(false);
    (extractMemories as Mock).mockRejectedValueOnce(new Error(canary));
    const failure = await app.request("/hooks/capture", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ messages: [{ role: "user", content: "synthetic source" }] }),
    });
    expect(failure.status).toBe(500);
    expect(await failure.json()).toMatchObject({ error: "capture failed" });
  });

  it("logs a capture failure name and message without request text", async () => {
    const requestText = "Private request text RB-27712 must stay out of logs";
    const errorLog = vi.spyOn(console, "error").mockImplementation(() => undefined);
    const failure = new Error("synthetic extractor failure");
    failure.name = "ExtractionFailure";
    (extractMemories as Mock).mockRejectedValueOnce(failure);
    try {
      const response = await getApp().request("/hooks/capture", {
        method: "POST", headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ messages: [{ role: "user", content: requestText }] }),
      });
      expect(response.status).toBe(500);
      expect(await response.json()).toMatchObject({ error: "capture failed" });
      const logLine = errorLog.mock.calls.map((args) => args.join(" ")).join("\n");
      expect(logLine).toContain("ExtractionFailure");
      expect(logLine).toContain("(other)");
      // Where it was raised tells one failure from another without the message.
      expect(logLine).toMatch(/ at \S+ hooks-capture-integration\.test\.ts:\d+$/m);
      expect(logLine).not.toContain("synthetic extractor failure");
      expect(logLine).not.toContain(requestText);
    } finally {
      errorLog.mockRestore();
    }
  });

  // G004: body.sessionTimestamp must thread through to extractMemories' 4th arg
  // so replay drivers (LoCoMo, etc.) can anchor relative-date extraction to
  // the source conversation's actual wall-clock. Falls back to "now" when
  // absent or invalid. MUST NOT replace operational created_at.
  it("POST /hooks/capture threads body.sessionTimestamp into extractMemories", async () => {
    (extractMemories as Mock).mockResolvedValueOnce([]);

    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: "g004-locomo-conv-26",
        sessionId: "locomo-session-1",
        sessionTimestamp: "2023-05-07T00:00:00.000Z",
        messages: [
          { role: "user", content: "Caroline went yesterday and it was great" },
          { role: "assistant", content: "Glad to hear that" },
        ],
      }),
    });

    expect(res.status).toBe(200);
    expect(extractMemories).toHaveBeenCalledWith(
      expect.anything(),
      expect.anything(),
      expect.anything(),
      "2023-05-07T00:00:00.000Z",
      expect.any(Function),
      expect.anything(),
    );
  });

  it("POST /hooks/capture falls back to new Date() when sessionTimestamp is missing", async () => {
    (extractMemories as Mock).mockResolvedValueOnce([]);

    const app = getApp();
    const before = Date.now();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        messages: [{ role: "user", content: "no timestamp supplied this turn" }],
      }),
    });
    const after = Date.now();

    expect(res.status).toBe(200);
    expect(extractMemories).toHaveBeenCalled();
    const calls = (extractMemories as Mock).mock.calls;
    const tsArg = calls[calls.length - 1][3];
    const parsed = Date.parse(tsArg);
    expect(Number.isNaN(parsed)).toBe(false);
    expect(parsed).toBeGreaterThanOrEqual(before - 1);
    expect(parsed).toBeLessThanOrEqual(after + 1);
  });

  it("POST /hooks/capture rejects garbage sessionTimestamp and falls back to new Date()", async () => {
    (extractMemories as Mock).mockResolvedValueOnce([]);

    const app = getApp();
    const before = Date.now();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        sessionTimestamp: "not a date string at all",
        messages: [{ role: "user", content: "garbage timestamp should not poison the extractor" }],
      }),
    });
    const after = Date.now();

    expect(res.status).toBe(200);
    const calls = (extractMemories as Mock).mock.calls;
    const tsArg = calls[calls.length - 1][3];
    expect(tsArg).not.toBe("not a date string at all");
    const parsed = Date.parse(tsArg);
    expect(Number.isNaN(parsed)).toBe(false);
    expect(parsed).toBeGreaterThanOrEqual(before - 1);
    expect(parsed).toBeLessThanOrEqual(after + 1);
  });

  it("POST /hooks/capture with no messages returns {skipped:true} without calling extract", async () => {
    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        messages: [],
      }),
    });

    expect(res.status).toBe(200);
    const json = await res.json();
    expect(json.skipped).toBe(true);
    expect(json.reason).toBe("no messages");
    // extractMemories should not be called for empty messages
    expect(extractMemories).not.toHaveBeenCalled();
  });

  it("POST /hooks/capture with zero extracted facts still returns an explicit outcomes summary", async () => {
    (extractMemories as Mock).mockResolvedValue([]);

    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: "agent-hermes",
        messages: [{ role: "user", content: "no durable facts should come from this turn" }],
      }),
    });

    expect(res.status).toBe(200);
    const json = await res.json();
    expect(json).toMatchObject({
      skipped: false,
      factsFound: 0,
      outcomes: {
        create: 0,
        skip: 0,
        "merge-update": 0,
        supersede: 0,
      },
      units: [],
      rejections: {
        suppressed: 0,
        rejected_short: 0,
        rejected_noise: 0,
      },
    });
    expect(arbitrateWrite).not.toHaveBeenCalled();
  });

  it("stores redacted source before a no-key early exit when the flag is on", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    (resolveCaptureApiKey as Mock).mockReturnValue(undefined);
    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ userId: "test-user", sessionId: "synthetic-session", client: "codex",
        scope: "global", teamId: "untrusted-team", projectKey: "untrusted-project",
        messages: [{ role: "user", content: "synthetic.person@example.com", turnIndex: 8, sessionEpoch: "epoch:2" }] }),
    });
    expect(res.status).toBe(503);
    expect(await res.json()).toMatchObject({ skipped: true, reason: "no capture API key", retryable: true });
    expect(sourceAppend).toHaveBeenCalledTimes(1);
    const stored = sourceAppend.mock.calls[0]?.[0] as Array<{
      content: string; turnIndex: number; identityQuality: string;
      scope: string; teamId?: string; projectKey?: string;
    }>;
    expect(stored[0]?.content).not.toContain("synthetic.person@example.com");
    expect(stored[0]).toMatchObject({ turnIndex: 8, identityQuality: "ordinal" });
    expect(stored[0]?.scope).toBe("user");
    expect(stored[0]?.teamId).toBeUndefined();
    expect(stored[0]?.projectKey).not.toBe("untrusted-project");
    const status = await app.request("/hooks/source-spool");
    expect(status.status).toBe(200);
    expect(await status.json()).toMatchObject({ pending: 0, appendFailures: 0 });
  });

  it("skips an already captured turn before extraction and extracts only the new turn in a mixed batch", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    const stored = new Map<string, { user_id: string; content_hmac: string }>();
    (runtime.db.query as Mock).mockResolvedValue([[]]);
    sourceAppend.mockImplementation(async (turns: Array<{ id: string; userId: string; contentHmac: string }>) => {
      for (const turn of turns) stored.set(turn.id, { user_id: turn.userId, content_hmac: turn.contentHmac });
      return turns.map(() => true);
    });
    const app = getApp();
    const first = { role: "user", content: "Synthetic first turn", turnKey: "test:first", sessionEpoch: "native" };
    const second = { role: "user", content: "Synthetic second turn", turnKey: "test:second", sessionEpoch: "native" };
    const post = async (messages: typeof first[]) => app.request("/hooks/capture", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ userId: "test-user", sessionId: "synthetic-seen", client: "claudecode", messages }),
    });
    expect((await post([first])).status).toBe(200);
    const extractionCount = (extractMemories as Mock).mock.calls.length;
    const repeated = await post([first]);
    expect(await repeated.json()).toMatchObject({ skipped: true, reason: "already captured" });
    expect((extractMemories as Mock).mock.calls.length).toBe(extractionCount);
    expect(sourceAppend).toHaveBeenCalledTimes(1);
    (extractMemories as Mock).mockResolvedValueOnce([
      { l2: "Synthetic new fact should be written", confidence: 0.9, sourceTurnIndex: 0 },
    ]);
    expect((await post([first, second])).status).toBe(200);
    expect((extractMemories as Mock).mock.calls.at(-1)?.[0]).toEqual([second]);
    expect((sourceAppend.mock.calls.at(-1)?.[0] as unknown[]).length).toBe(1);
    expect((arbitrateWrite as Mock).mock.calls).toHaveLength(1);
    const beforeConflict = (extractMemories as Mock).mock.calls.length;
    expect((await post([{ ...first, content: "Synthetic changed first turn" }])).status).toBe(200);
    expect((extractMemories as Mock).mock.calls.length).toBe(beforeConflict + 1);
    expect(await (await post([{ ...first, content: "Synthetic changed first turn" }])).json())
      .toMatchObject({ skipped: true, reason: "already captured" });
    expect((extractMemories as Mock).mock.calls.length).toBe(beforeConflict + 1);
  });

  it("links real HTTP extraction through corrected compressed indices and drops reworded completed exchanges", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    const actual = await vi.importActual<typeof import("../capture/extraction/capture.js")>("../capture/extraction/capture.js");
    const priorMax = cfg.extractMaxChars;
    (cfg as { extractMaxChars: number }).extractMaxChars = 115;
    const old = { role: "user", content: "The old exchange records a stable compiler setting.", turnKey: "http:old", sessionEpoch: "native" };
    const oldReply = { role: "assistant", content: "I recorded the stable compiler setting.", turnKey: "http:old-reply", sessionEpoch: "native" };
    const filler = { role: "user", content: "ok", turnKey: "http:filler", sessionEpoch: "native" };
    const bulky = { role: "user", content: "filler ".repeat(40), turnKey: "http:bulky", sessionEpoch: "native" };
    const current = { role: "user", content: "The new exchange records the RB-9184 cargo identifier.", turnKey: "http:new", sessionEpoch: "native" };
    const messages = [old, oldReply, filler, bulky, current];
    // Completed turns are left out and "bulky" exceeds the budget, so "current" sits at
    // prompt index 1, position 2 among the new turns and index 4 in the batch.
    const currentPromptIndex = 1;
    let modelCalls = 0;
    const fetchStub = vi.fn(async (_url: string, _init?: RequestInit) => ({ ok: true, json: async () => ({ choices: [{ message: { content: JSON.stringify({ facts:
      ++modelCalls === 1 ? [] : [
        { l2: "The new cargo identifier is RB-9184.", confidence: 0.99, source_turn_index: currentPromptIndex },
      ] }) } }] }) }));
    vi.stubGlobal("fetch", fetchStub);
    (extractMemories as Mock).mockImplementation((...args: Parameters<typeof actual.extractMemories>) => actual.extractMemories(...args));
    const app = getApp();
    const beforeCounts = sourceLinkMetricsSnapshot();
    const post = (turns: typeof messages) => app.request("/hooks/capture", { method: "POST",
      headers: { "Content-Type": "application/json" }, body: JSON.stringify({ userId: "test-user",
        sessionId: "http-shape", client: "claudecode", messages: turns }) });
    try {
      expect((await post([old, oldReply] as typeof messages)).status).toBe(200);
      expect((await post(messages)).status).toBe(200);
      expect(modelCalls).toBe(2);
      expect(String(fetchStub.mock.calls[1]?.[1]?.body)).not.toContain("compiler setting");
      expect((arbitrateWrite as Mock).mock.calls).toHaveLength(1);
      const newTurn = (sourceAppend.mock.calls.flatMap(([turns]) => turns as Array<{ id: string; content: string }>))
        .find((turn) => turn.content.includes("RB-9184"));
      expect(newTurn).toBeDefined();
      expect((runtime.db.query as Mock).mock.calls.some(([sql, params]) =>
        String(sql).includes("source_turn_link_state") && params?.state === "pending" && params?.turnId === newTurn?.id)).toBe(true);
      expect(runtime.db.queryTransaction).toHaveBeenCalledWith(
        expect.stringContaining("UPDATE semiote SET source_turn_link_state"),
        expect.objectContaining({ turnId: newTurn?.id, userId: "test-user" }),
        "unrelated",
      );
      const counts = sourceLinkMetricsSnapshot();
      expect(counts.factsWithValidSourceIndex - beforeCounts.factsWithValidSourceIndex).toBe(1);
      expect(counts.completedTurnDrops - beforeCounts.completedTurnDrops).toBe(0);
      expect(counts.linksPending - beforeCounts.linksPending).toBe(1);
      const health = await (await app.request("/health")).json() as { sourceLinks?: typeof counts };
      expect(health.sourceLinks).toMatchObject(counts);
    } finally {
      (cfg as { extractMaxChars: number }).extractMaxChars = priorMax;
      vi.unstubAllGlobals();
    }
  });

  it("never sends a completed turn to a paid model again when a client reposts a growing backlog", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    const { extractEntities } = await import("../entities/entity-extractor.js");
    (extractEntities as Mock).mockClear();
    const app = getApp();
    const backlog = Array.from({ length: 8 }, (_, index) => ({ role: index % 2 ? "assistant" : "user",
      content: `Backlog item RB-${index} records one distinct value.`, turnIndex: index, sessionEpoch: "epoch:0" }));
    for (let end = 2; end <= backlog.length; end += 2) {
      (extractMemories as Mock).mockResolvedValueOnce([
        { l2: `Backlog item RB-${end - 1} records one distinct value.`, confidence: 0.99 }]);
      const response = await app.request("/hooks/capture", { method: "POST",
        headers: { "Content-Type": "application/json" }, body: JSON.stringify({ userId: "test-user",
          // Debug mode waits for entity linking before it answers.
          sessionId: "growing-backlog", client: "codex", captureDebug: true, messages: backlog.slice(0, end) }) });
      expect(response.status).toBe(200);
    }
    expect(extractEntities).toHaveBeenCalledTimes(4);
    for (const model of [extractMemories as Mock, extractEntities as Mock]) {
      const sent = model.mock.calls.slice(-4).flatMap(([messages]) => messages.map((m: { content: string }) => m.content));
      expect([...sent].sort()).toEqual(backlog.map((m) => m.content).sort());
    }
  });

  it("repeats only a shortened opening message while an exchange grows, and bounds both prompts", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    const { extractEntities } = await import("../entities/entity-extractor.js");
    (extractEntities as Mock).mockClear();
    const priorMax = cfg.extractMaxChars;
    (cfg as { extractMaxChars: number }).extractMaxChars = 9_000;
    const turn = (role: string, index: number, size: number) => ({ role, turnIndex: index, sessionEpoch: "epoch:0",
      content: `Value RB-${index} ${"x".repeat(size)}` });
    const opener = turn("user", 0, 4_000);
    const replies = Array.from({ length: 6 }, (_, index) => turn("assistant", index + 1, 3_000));
    const app = getApp();
    const post = (messages: unknown[]) => app.request("/hooks/capture", { method: "POST",
      headers: { "Content-Type": "application/json" }, body: JSON.stringify({ userId: "test-user",
        sessionId: "growing-exchange", client: "codex", captureDebug: true, messages }) });
    try {
      expect((await post([opener])).status).toBe(200);
      (extractMemories as Mock).mockResolvedValueOnce([
        { l2: "Value RB-1 is the recorded reply value.", confidence: 0.99 }]);
      expect((await post([opener, ...replies])).status).toBe(200);
      expect(extractEntities).toHaveBeenCalledTimes(1);
      for (const model of [extractMemories as Mock, extractEntities as Mock]) {
        const sent = model.mock.calls.at(-1)?.[0] as Array<{ content: string }>;
        expect(sent[0]?.content).toBe(opener.content.slice(0, 2_000));
        expect(sent.reduce((sum, m) => sum + m.content.length, 0)).toBeLessThanOrEqual(9_000);
      }
      // A new reply that leaves no room for the context is still sent.
      const large = turn("assistant", 7, 8_000);
      expect((await post([opener, large])).status).toBe(200);
      expect((extractMemories as Mock).mock.calls.at(-1)?.[0]).toEqual([expect.objectContaining({ content: large.content })]);
    } finally {
      (cfg as { extractMaxChars: number }).extractMaxChars = priorMax;
    }
  });

  it("does not send a forgotten opening message as context", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    const user = { role: "user", content: "Synthetic forgotten opener", turnKey: "gone:1", sessionEpoch: "native" };
    const reply = { role: "assistant", content: "Synthetic later reply", turnKey: "gone:2", sessionEpoch: "native" };
    const app = getApp();
    const post = (messages: unknown[]) => app.request("/hooks/capture", { method: "POST",
      headers: { "Content-Type": "application/json" }, body: JSON.stringify({ userId: "test-user",
        sessionId: "forgotten-opener", client: "claudecode", messages }) });
    expect((await post([user])).status).toBe(200);
    const id = (sourceAppend.mock.calls[0]?.[0] as Array<{ id: string }>)[0]!.id;
    sourceExtracted.delete(id);
    sourceForgotten.add(id);
    expect((await post([user, reply])).status).toBe(200);
    expect((extractMemories as Mock).mock.calls.at(-1)?.[0]).toEqual([
      expect.objectContaining({ content: reply.content })]);
  });

  it("keeps a fact indexed at a prior user turn when its assistant exchange grows", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    const user = { role: "user", content: "The release marker is RB-9184.", turnKey: "held:user", sessionEpoch: "native" };
    const assistant = { role: "assistant", content: "The release marker has been recorded.", turnKey: "held:assistant", sessionEpoch: "native" };
    const app = getApp();
    const post = (messages: typeof user[]) => app.request("/hooks/capture", { method: "POST",
      headers: { "Content-Type": "application/json" }, body: JSON.stringify({ userId: "test-user",
        sessionId: "held-release", client: "claudecode", messages }) });
    expect((await post([user])).status).toBe(200);
    (extractMemories as Mock).mockResolvedValueOnce([{ l2: "The release marker is RB-9184 and remains current.",
      confidence: 0.99, sourceTurnIndex: 0 }]);
    expect((await post([user, assistant])).status).toBe(200);
    expect(arbitrateWrite).toHaveBeenCalledTimes(1);
  });

  it("does not query record IDs for an absent turn", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    const response = await getApp().request("/hooks/capture", { method: "POST",
      headers: { "Content-Type": "application/json" }, body: JSON.stringify({ userId: "test-user",
        sessionId: "absent-id", client: "claudecode", messages: [{ role: "user",
          content: "Synthetic novel turn", turnKey: "novel:1", sessionEpoch: "native" }] }) });
    expect(response.status).toBe(200);
    expect((runtime.db.query as Mock).mock.calls.filter(([sql]) =>
      String(sql).includes("FROM $recordIds"))).toHaveLength(0);
  });

  it("does not complete a turn dropped by compression", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    const previous = cfg.extractMaxChars;
    cfg.extractMaxChars = 45;
    try {
      const app = getApp();
      const post = () => app.request("/hooks/capture", { method: "POST",
        headers: { "Content-Type": "application/json" }, body: JSON.stringify({ userId: "test-user",
          sessionId: "compressed-id", client: "claudecode", messages: [
            { role: "user", content: "ordinary words ".repeat(20), turnKey: "drop:1", sessionEpoch: "native" },
            { role: "user", content: "Decided: choose the ORCHID-42 plan", turnKey: "keep:2", sessionEpoch: "native" },
          ] }) });
      const response = await post();
      expect(response.status).toBe(200);
      const turns = sourceAppend.mock.calls.at(-1)?.[0] as Array<{ id: string }>;
      expect(turns).toHaveLength(2);
      expect(sourceExtracted.has(turns[0]!.id)).toBe(false);
      expect(sourceExtracted.has(turns[1]!.id)).toBe(true);
      const calls = (extractMemories as Mock).mock.calls.length;
      expect(await (await post()).json()).toMatchObject({ skipped: true, reason: "already captured" });
      expect((extractMemories as Mock).mock.calls.length).toBe(calls);
    } finally { cfg.extractMaxChars = previous; }
  });

  it("returns 500 after a failed fused commit, writes put-only on fallback, then extracts on retry", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    sourceCommit.mockRejectedValueOnce(new Error("synthetic sync failure"));
    const app = getApp();
    const post = (content = "Synthetic commit retry") => app.request("/hooks/capture", { method: "POST",
      headers: { "Content-Type": "application/json" }, body: JSON.stringify({ userId: "test-user",
        sessionId: "failed-commit", client: "claudecode", messages: [{ role: "user",
          content, turnKey: "commit:1", sessionEpoch: "native" }] }) });
    expect((await post()).status).toBe(500);
    expect(sourceCommit.mock.calls).toHaveLength(2);
    expect(sourceCommit.mock.calls[0]?.[1]).toHaveLength(1);
    expect(sourceCommit.mock.calls[1]?.[1]).toHaveLength(0);
    expect(sourceExtracted.size).toBe(0);
    expect((await post("Changed synthetic commit retry")).status).toBe(200);
    expect((extractMemories as Mock).mock.calls).toHaveLength(2);
    expect(await (await post("Changed synthetic commit retry")).json()).toMatchObject({ skipped: true, reason: "already captured" });
  });

  it("returns 500 when the noise-bank put-only sync fails, leaving the turn retry eligible", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    vi.mocked(scoreSessionSalience).mockResolvedValueOnce({ score: 0.1, hardOverride: false,
      signals: { lexicalDensity: 0, causalMarkerCount: 0, technicalArtifactScore: 0 }, reason: "mock" } as any);
    noiseBank.initialized = true;
    vi.mocked(noiseBank.isNoise).mockReturnValueOnce(true);
    sourceCommit.mockRejectedValue(new Error("synthetic sync failure"));
    try {
      const post = () => getApp().request("/hooks/capture", { method: "POST",
        headers: { "Content-Type": "application/json" }, body: JSON.stringify({ userId: "test-user",
          sessionId: "noise-sync-failure", client: "claudecode", messages: [{ role: "user",
            content: "synthetic noisy text", turnKey: "noise:1", sessionEpoch: "native" }] }) });
      expect((await post()).status).toBe(500);
      expect(sourceCommit.mock.calls[0]?.[1]).toEqual([]);
      expect(sourceExtracted.size).toBe(0);
      sourceCommit.mockResolvedValue(undefined);
      expect((await post()).status).toBe(200);
      expect((extractMemories as Mock).mock.calls).toHaveLength(1);
    } finally {
      noiseBank.initialized = false;
      vi.mocked(noiseBank.isNoise).mockReturnValue(false);
      vi.mocked(scoreSessionSalience).mockReset().mockResolvedValue({ score: 0.8, hardOverride: false,
        signals: { lexicalDensity: 0.5, causalMarkerCount: 0, technicalArtifactScore: 0.5 }, reason: "mock" } as any);
    }
  });

  it("returns 500 when a fact redaction drop cannot sync its source put", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    (extractMemories as Mock).mockResolvedValue([{ l2: null, confidence: 0.9 }]);
    sourceCommit.mockRejectedValue(new Error("synthetic sync failure"));
    const post = () => getApp().request("/hooks/capture", { method: "POST",
      headers: { "Content-Type": "application/json" }, body: JSON.stringify({ userId: "test-user",
        sessionId: "redaction-sync-failure", client: "claudecode", messages: [{ role: "user",
          content: "synthetic redactable source", turnKey: "redaction:1", sessionEpoch: "native" }] }) });
    expect((await post()).status).toBe(500);
    expect(sourceCommit.mock.calls[0]?.[1]).toEqual([]);
    expect(sourceExtracted.size).toBe(0);
    sourceCommit.mockResolvedValue(undefined);
    expect((await post()).status).toBe(200);
    expect((extractMemories as Mock).mock.calls).toHaveLength(2);
  });

  it("does not resurrect a forgotten turn without a row; unlink retains its marker", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    const app = getApp();
    const post = () => app.request("/hooks/capture", { method: "POST",
      headers: { "Content-Type": "application/json" }, body: JSON.stringify({ userId: "test-user",
        sessionId: "forget-unlink", client: "claudecode", messages: [{ role: "user",
          content: "Synthetic forget turn", turnKey: "forget:1", sessionEpoch: "native" }] }) });
    expect((await post()).status).toBe(200);
    const id = (sourceAppend.mock.calls[0]?.[0] as Array<{ id: string }>)[0]!.id;
    const calls = (extractMemories as Mock).mock.calls.length;
    const unlink = await app.request("/memory/forget", { method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ userId: "test-user", memoryId: "m1" }) });
    expect(unlink.status).toBe(200);
    expect(sourceExtracted.has(id)).toBe(true);
    expect(await (await post()).json()).toMatchObject({ skipped: true, reason: "already captured" });
    sourceExtracted.delete(id);
    sourceForgotten.add(id);
    expect(await (await post()).json()).toMatchObject({ skipped: true, reason: "already captured" });
    expect((extractMemories as Mock).mock.calls.length).toBe(calls);

    // Content-only turns (no turnKey/sessionEpoch/turnIndex) also must not resurrect via extraction once forgotten.
    const postContentOnly = () => app.request("/hooks/capture", { method: "POST",
      headers: { "Content-Type": "application/json" }, body: JSON.stringify({ userId: "test-user",
        sessionId: "forget-content-only", client: "claudecode", messages: [{ role: "user",
          content: "Synthetic content-only forgotten turn" }] }) });
    expect((await postContentOnly()).status).toBe(200);
    const contentOnlyId = (sourceAppend.mock.calls.at(-1)?.[0] as Array<{ id: string }>)[0]!.id;
    const callsAfterContentOnly = (extractMemories as Mock).mock.calls.length;
    sourceExtracted.delete(contentOnlyId);
    sourceForgotten.add(contentOnlyId);
    expect(await (await postContentOnly()).json()).toMatchObject({ skipped: true, reason: "already captured" });
    expect((extractMemories as Mock).mock.calls.length).toBe(callsAfterContentOnly);
  });

  it.each([403, 402])("retries a real HTTP %s extraction failure without completing its source", async (status) => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    const actual = await vi.importActual<typeof import("../capture/extraction/capture.js")>(
      "../capture/extraction/capture.js",
    );
    (extractMemories as Mock).mockImplementation((...args: Parameters<typeof actual.extractMemories>) =>
      actual.extractMemories(...args));
    const fetchStub = vi.fn()
      .mockResolvedValueOnce(new Response("upstream-secret-canary", { status }))
      .mockResolvedValueOnce(Response.json({ choices: [{ message: { content: JSON.stringify({ facts: [
        { l2: "The synthetic compiler setting is RB-2683.", confidence: 0.99, source_turn_index: 0 },
      ] }) } }] }));
    vi.stubGlobal("fetch", fetchStub);
    const app = getApp();
    const post = () => app.request("/hooks/capture", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ userId: "test-user", sessionId: "gateway-retry", client: "claudecode",
        messages: [{ role: "user", content: "The synthetic compiler setting is RB-2683.",
          turnKey: "gateway:1", sessionEpoch: "native" }] }),
    });
    try {
      const failure = await post();
      expect(failure.status).toBe(503);
      expect(await failure.json()).toEqual({ error: "capture extraction failed", retryable: true });
      expect(sourceCommit.mock.calls[0]?.[0]).toHaveLength(1);
      expect(sourceCommit.mock.calls[0]?.[1]).toEqual([]);
      expect(sourceExtracted.size).toBe(0);
      expect(arbitrateWrite).not.toHaveBeenCalled();

      const retry = await post();
      expect(retry.status).toBe(200);
      expect(await retry.json()).toMatchObject({ factsFound: 1, outcomes: { create: 1 } });
      expect(sourceExtracted.size).toBe(1);
      expect(sourceCommit.mock.calls.map((call) => call[1].length)).toEqual([0, 1]);

      const replay = await post();
      expect(replay.status).toBe(200);
      expect(await replay.json()).toMatchObject({ skipped: true, reason: "already captured" });
      expect(fetchStub).toHaveBeenCalledTimes(2);
      expect(arbitrateWrite).toHaveBeenCalledTimes(1);
      expect(sourceCommit).toHaveBeenCalledTimes(2);
    } finally {
      vi.unstubAllGlobals();
    }
  });

  it("completes a genuine empty gateway extraction and makes its replay terminal", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    const actual = await vi.importActual<typeof import("../capture/extraction/capture.js")>(
      "../capture/extraction/capture.js",
    );
    (extractMemories as Mock).mockImplementation((...args: Parameters<typeof actual.extractMemories>) =>
      actual.extractMemories(...args));
    const fetchStub = vi.fn(async () => Response.json({
      choices: [{ message: { content: '{"facts":[]}' } }],
    }));
    vi.stubGlobal("fetch", fetchStub);
    const app = getApp();
    const post = () => app.request("/hooks/capture", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ userId: "test-user", sessionId: "gateway-empty", client: "claudecode",
        messages: [{ role: "user", content: "A synthetic turn with no durable facts.",
          turnKey: "empty:1", sessionEpoch: "native" }] }),
    });
    try {
      const result = await post();
      expect(result.status).toBe(200);
      expect(await result.json()).toMatchObject({ skipped: false, factsFound: 0 });
      expect(sourceExtracted.size).toBe(1);
      expect(sourceCommit.mock.calls[0]?.[1]).toHaveLength(1);
      expect(await (await post()).json()).toMatchObject({ skipped: true, reason: "already captured" });
      expect(fetchStub).toHaveBeenCalledTimes(1);
      expect(arbitrateWrite).not.toHaveBeenCalled();
    } finally {
      vi.unstubAllGlobals();
    }
  });

  it("retries after extraction throws and after a missing API key", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    const app = getApp();
    const post = (turnKey: string) => app.request("/hooks/capture", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ userId: "test-user", sessionId: "retry-session", client: "claudecode",
        messages: [{ role: "user", content: "Synthetic retry turn", turnKey, sessionEpoch: "native" }] }),
    });
    (extractMemories as Mock).mockRejectedValueOnce(new Error("synthetic extraction failure"));
    expect((await post("failed")).status).toBe(500);
    expect((await post("failed")).status).toBe(200);
    expect((extractMemories as Mock).mock.calls).toHaveLength(2);
    (resolveCaptureApiKey as Mock).mockReturnValue("");
    const missingKey = await post("no-key");
    expect(missingKey.status).toBe(503);
    expect(await missingKey.json()).toEqual({ skipped: true, reason: "no capture API key", retryable: true });
    expect(sourceCommit.mock.calls[2]?.[0]).toHaveLength(1);
    expect(sourceCommit.mock.calls[2]?.[1]).toEqual([]);
    expect(sourceExtracted.size).toBe(1); // Only the earlier "failed" turn completed.
    expect(extractMemories).toHaveBeenCalledTimes(2);
    expect(arbitrateWrite).not.toHaveBeenCalled();

    (resolveCaptureApiKey as Mock).mockReturnValue("test-api-key");
    (extractMemories as Mock).mockResolvedValueOnce([
      { l2: "Synthetic retry fact that is long enough", confidence: 0.9, sourceTurnIndex: 0 },
    ]);
    const retry = await post("no-key");
    expect(retry.status).toBe(200);
    expect(await retry.json()).toMatchObject({ skipped: false, factsFound: 1, outcomes: { create: 1 } });
    expect(sourceExtracted.size).toBe(2);
    expect(sourceCommit.mock.calls.map((call) => call[1].length)).toEqual([0, 1, 0, 1]);

    const replay = await post("no-key");
    expect(replay.status).toBe(200);
    expect(await replay.json()).toMatchObject({ skipped: true, reason: "already captured" });
    expect(extractMemories).toHaveBeenCalledTimes(3);
    expect(arbitrateWrite).toHaveBeenCalledTimes(1);
    expect(sourceCommit).toHaveBeenCalledTimes(4);
  });

  it("serializes overlapping identical capture requests through extraction", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    let begin!: () => void;
    let finish!: () => void;
    const entered = new Promise<void>((resolve) => { begin = resolve; });
    const held = new Promise<never[]>((resolve) => { finish = () => resolve([]); });
    (extractMemories as Mock).mockImplementationOnce(async () => { begin(); return held; });
    const app = getApp();
    const post = () => app.request("/hooks/capture", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ userId: "test-user", sessionId: "overlap-session", client: "claudecode",
        messages: [{ role: "user", content: "Synthetic overlap turn", turnKey: "overlap", sessionEpoch: "native" }] }),
    });
    const first = post();
    await entered;
    const second = post();
    finish();
    expect((await first).status).toBe(200);
    expect(await (await second).json()).toMatchObject({ skipped: true, reason: "already captured" });
    expect((extractMemories as Mock).mock.calls).toHaveLength(1);
  });

  it("lets an overlapping waiter extract when the holder fails", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    let begin!: () => void;
    let fail!: () => void;
    const entered = new Promise<void>((resolve) => { begin = resolve; });
    const held = new Promise<never[]>((_resolve, reject) => { fail = () => reject(new Error("synthetic failure")); });
    (extractMemories as Mock).mockImplementationOnce(async () => { begin(); return held; });
    const app = getApp();
    const post = () => app.request("/hooks/capture", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ userId: "test-user", sessionId: "overlap-fail-session", client: "claudecode",
        messages: [{ role: "user", content: "Synthetic overlap failure", turnKey: "overlap-fail" }] }),
    });
    const first = post();
    await entered;
    const second = post();
    fail();
    expect((await first).status).toBe(500);
    expect((await second).status).toBe(200);
    expect((extractMemories as Mock).mock.calls).toHaveLength(2);
  });

  it("keeps content-only repeats and later ordinal repeats eligible", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    const app = getApp();
    const post = (message: Record<string, unknown>) => app.request("/hooks/capture", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ userId: "test-user", sessionId: "repeat-session", client: "grok",
        messages: [{ role: "user", content: "Exactly repeated text", ...message }] }),
    });
    expect((await post({})).status).toBe(200);
    expect((await post({})).status).toBe(200);
    expect((await post({ turnIndex: 0, sessionEpoch: "e" })).status).toBe(200);
    expect((await post({ turnIndex: 1, sessionEpoch: "e" })).status).toBe(200);
    expect((extractMemories as Mock).mock.calls).toHaveLength(4);
  });

  it("extracts when source storage is off or its HMAC key is unavailable", async () => {
    const app = getApp();
    const post = (sessionId: string) => app.request("/hooks/capture", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ userId: "test-user", sessionId, client: "codex",
        messages: [{ role: "user", content: "Synthetic key fallback", turnIndex: 0, sessionEpoch: "e" }] }),
    });
    vi.stubEnv("RUNIR_SOURCE_STORE", "off");
    expect((await post("store-off")).status).toBe(200);
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "");
    expect((await post("key-empty")).status).toBe(200);
    expect((extractMemories as Mock).mock.calls).toHaveLength(2);
    expect(sourceAppend).not.toHaveBeenCalled();
  });

  it("counts a failed spool append and returns normal capture with an unavailable fact link", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    sourceAppend.mockResolvedValueOnce([false]);
    (extractMemories as Mock).mockResolvedValueOnce([
      { l2: "A synthetic compiler fact with sufficient length", confidence: 0.9, sourceTurnIndex: 0 },
    ]);
    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ userId: "test-user", sessionId: "synthetic-session", client: "codex",
        messages: [{ role: "user", content: "synthetic compiler fact", turnIndex: 0, sessionEpoch: "epoch:0" }] }),
    });
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.error).toBeUndefined();
    expect(body.skipped).toBe(false);
    expect((runtime.db.query as Mock).mock.calls.some(([sql, params]) =>
      String(sql).includes("source_turn_link_state") && params?.state === "unavailable")).toBe(true);
  });

  it("refuses a changed HMAC key from the process latch without rescanning but still accepts capture", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "different-synthetic-key");
    (runtime.db.query as Mock).mockImplementation(async (sql: string) =>
      String(sql).includes("SELECT VALUE key_fingerprint FROM session_turn")
        ? [["0000000000000000"]] : [[]]);
    const errorLog = vi.spyOn(console, "error").mockImplementation(() => undefined);
    (extractMemories as Mock).mockResolvedValueOnce([
      { l2: "A synthetic compiler fact with sufficient length", confidence: 0.9, sourceTurnIndex: 0 },
    ]);
    try {
      const res = await getApp().request("/hooks/capture", {
        method: "POST", headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ userId: "test-user", sessionId: "synthetic-key-mismatch", client: "grok",
          messages: [{ role: "user", content: "synthetic compiler fact" }] }),
      });
      expect(res.status).toBe(200);
      expect((await res.json()).error).toBeUndefined();
      expect(sourceAppend).not.toHaveBeenCalled();
      expect(errorLog).toHaveBeenCalledWith(expect.stringMatching(/key fingerprint mismatch configured=[0-9a-f]{16} recorded=[0-9a-f]{16}/));
      expect((runtime.db.query as Mock).mock.calls.some(([sql]) => String(sql).includes("GROUP BY key_fingerprint"))).toBe(false);
      expect((runtime.db.query as Mock).mock.calls.some(([sql, params]) =>
        String(sql).includes("source_turn_link_state") && params?.state === "unavailable")).toBe(true);
    } finally {
      errorLog.mockRestore();
      (runtime.db.query as Mock).mockResolvedValue([[]]);
    }
  });

  it("POST /hooks/capture persists an exact headless capture receipt on the retrieval trace", async () => {
    const prompt = "Which deployment target did we choose?";
    const answer = "production";
    (getRetrievalTrace as Mock).mockResolvedValue({
      id: "trace-headless",
      userId: "agent-hermes",
      sessionId: "00000000-0000-4000-8000-000000000123",
      prompt,
      intentLabel: "fact",
      laneLabel: "fact",
      retrievalPath: "hybrid",
      accessTrackedIds: ["semiote:m1", "semiote:m2"],
      items: [
        { id: "semiote:m1", score: 0.9 },
        { id: "semiote:m2", score: 0.8 },
      ],
      createdAt: "2026-08-04T00:00:00.000Z",
    });

    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: "agent-hermes",
        client: "grok",
        sessionId: "00000000-0000-4000-8000-000000000123",
        path: "/repo",
        retrievalTraceId: "trace-headless",
        memoryIds: ["semiote:m1", "semiote:m2"],
        captureReceipt: true,
        messages: [
          { role: "user", content: prompt },
          { role: "assistant", content: answer },
        ],
      }),
    });

    expect(res.status).toBe(200);
    expect(patchRetrievalTraceCaptureReceipt).toHaveBeenCalledWith(
      expect.anything(),
      "trace-headless",
      "agent-hermes",
      {
        sessionId: "00000000-0000-4000-8000-000000000123",
        memoryIds: ["semiote:m1", "semiote:m2"],
        prompt,
        answer,
        client: undefined,
        path: undefined,
      },
    );
  });

  it("persists the capture receipt on an all-seen replay with a success body", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    (getRetrievalTrace as Mock).mockResolvedValue({
      id: "trace-replay", userId: "agent-hermes", sessionId: "receipt-session", prompt: "Receipt prompt",
      accessTrackedIds: ["semiote:m1"], items: [{ id: "semiote:m1", score: 0.9 }],
      createdAt: "2026-08-04T00:00:00.000Z",
    });
    const app = getApp();
    const post = () => app.request("/hooks/capture", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ userId: "agent-hermes", client: "grok", sessionId: "receipt-session",
        retrievalTraceId: "trace-replay", memoryIds: ["semiote:m1"], captureReceipt: true,
        messages: [
          { role: "user", content: "Receipt prompt", turnKey: "receipt-user" },
          { role: "assistant", content: "Receipt answer", turnKey: "receipt-assistant" },
        ] }),
    });
    expect((await post()).status).toBe(200);
    const replay = await post();
    expect(replay.status).toBe(200);
    expect(await replay.json()).toMatchObject({ skipped: false, factsFound: 0 });
    expect((extractMemories as Mock).mock.calls).toHaveLength(1);
    expect(patchRetrievalTraceCaptureReceipt).toHaveBeenCalledTimes(2);
  });

  it("POST /hooks/capture ignores malformed memoryIds for legacy non-receipt clients", async () => {
    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: "agent-hermes",
        memoryIds: "legacy-non-array-value",
        messages: [
          { role: "user", content: "legacy prompt" },
          { role: "assistant", content: "legacy answer" },
        ],
      }),
    });

    expect(res.status).toBe(200);
    expect(extractMemories).toHaveBeenCalled();
  });

  it("POST /hooks/capture rejects a headless receipt whose memory identities do not exactly match the trace", async () => {
    vi.stubEnv("RUNIR_SOURCE_STORE", "on");
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", "synthetic-key");
    (getRetrievalTrace as Mock).mockResolvedValueOnce({
      id: "trace-headless",
      userId: "agent-hermes",
      sessionId: "sess-1",
      prompt: "original prompt",
      intentLabel: "fact",
      laneLabel: "fact",
      retrievalPath: "hybrid",
      accessTrackedIds: ["semiote:m1"],
      items: [{ id: "semiote:m1", score: 0.9 }],
      createdAt: "2026-08-04T00:00:00.000Z",
    });

    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: "agent-hermes",
        sessionId: "sess-1",
        retrievalTraceId: "trace-headless",
        memoryIds: ["m2"],
        captureReceipt: true,
        messages: [
          { role: "user", content: "original prompt" },
          { role: "assistant", content: "final answer" },
        ],
      }),
    });

    expect(res.status).toBe(409);
    expect(await res.json()).toMatchObject({ error: "capture receipt memoryIds mismatch" });
    expect(listRetrievalTraces).not.toHaveBeenCalled();
    expect(extractMemories).not.toHaveBeenCalled();
    expect(patchRetrievalTraceCaptureReceipt).not.toHaveBeenCalled();
    expect(sourceAppend).not.toHaveBeenCalled();
  });

  it("POST /hooks/capture rejects prefix-normalized memoryIds instead of rewriting the receipt", async () => {
    (getRetrievalTrace as Mock).mockResolvedValueOnce({
      id: "trace-headless",
      userId: "agent-hermes",
      sessionId: "sess-1",
      prompt: "original prompt",
      intentLabel: "fact",
      laneLabel: "fact",
      retrievalPath: "hybrid",
      accessTrackedIds: ["semiote:m1"],
      items: [{ id: "semiote:m1", score: 0.9 }],
      createdAt: "2026-08-04T00:00:00.000Z",
    });

    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: "agent-hermes",
        sessionId: "sess-1",
        retrievalTraceId: "trace-headless",
        memoryIds: ["m1"],
        captureReceipt: true,
        messages: [
          { role: "user", content: "original prompt" },
          { role: "assistant", content: "final answer" },
        ],
      }),
    });

    expect(res.status).toBe(409);
    expect(await res.json()).toMatchObject({ error: "capture receipt memoryIds mismatch" });
    expect(patchRetrievalTraceCaptureReceipt).not.toHaveBeenCalled();
  });

  it("POST /hooks/capture skips when normalization yields no eligible messages", async () => {
    (normalizeCaptureMessages as Mock).mockReturnValueOnce([]);

    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: "agent-hermes",
        messages: [{ role: "tool", content: "tool-only noise" }],
      }),
    });

    expect(res.status).toBe(200);
    const json = await res.json();
    expect(json).toMatchObject({
      skipped: true,
      reason: "no normalizable messages",
    });
    expect(extractMemories).not.toHaveBeenCalled();
    expect(arbitrateWrite).not.toHaveBeenCalled();
  });

  it("POST /hooks/capture without API key returns a retryable 503", async () => {
    (resolveCaptureApiKey as Mock).mockReturnValue(null);

    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        messages: [{ role: "user", content: "test message" }],
      }),
    });

    expect(res.status).toBe(503);
    expect(await res.json()).toEqual({ skipped: true, reason: "no capture API key", retryable: true });
    expect(extractMemories).not.toHaveBeenCalled();
    expect(arbitrateWrite).not.toHaveBeenCalled();
  });

  it("POST /hooks/capture does not write facts that are too short", async () => {
    (extractMemories as Mock).mockResolvedValue([
      { l2: "one fact here is sufficiently long", confidence: 0.9, l0: "test", l1: "- test", category: "cases", tier: "working", tags: [], factKey: "cases:test" },
      { l2: "too short", confidence: 0.9, l0: "short", l1: "- short", category: "cases", tier: "working", tags: [], factKey: "cases:short" },
    ]);

    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        messages: [{ role: "user", content: "test content that is long enough" }],
      }),
    });

    expect(res.status).toBe(200);
    const json = await res.json();
    expect(json.factsFound).toBe(2);
    expect(json.outcomes.create).toBe(1);
    expect(json.outcomes.skip).toBe(0);
    expect(arbitrateWrite).toHaveBeenCalledTimes(1);
    expect((arbitrateWrite as Mock).mock.calls[0]?.[0]?.text).toBe("one fact here is sufficiently long");
  });

  it("POST /hooks/capture: when arbitrateWrite returns skip, increments skipped count in outcomes", async () => {
    (extractMemories as Mock).mockResolvedValue([
      { l2: "fact one is long enough to pass", confidence: 0.9, l0: "test1", l1: "- test1", category: "cases", tier: "working", tags: [], factKey: "cases:test1" },
      { l2: "fact two is also long enough", confidence: 0.9, l0: "test2", l1: "- test2", category: "cases", tier: "working", tags: [], factKey: "cases:test2" },
      { l2: "fact three is definitely long enough", confidence: 0.9, l0: "test3", l1: "- test3", category: "cases", tier: "working", tags: [], factKey: "cases:test3" },
    ]);

    // First call creates, second skips, third creates
    (arbitrateWrite as Mock)
      .mockResolvedValueOnce({ outcome: "create", memoryId: "m1" })
      .mockResolvedValueOnce({ outcome: "skip", reason: "duplicate" })
      .mockResolvedValueOnce({ outcome: "create", memoryId: "m2" });

    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        messages: [{ role: "user", content: "test content here" }],
      }),
    });

    expect(res.status).toBe(200);
    const json = await res.json();
    expect(json.factsFound).toBe(3);
    expect(json.outcomes.create).toBe(2);
    expect(json.outcomes.skip).toBe(1);
  });

  it("POST /hooks/capture: malformed userId returns 400 and does not extract", async () => {
    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: { injection: "attempt" },
        messages: [{ role: "user", content: "test message" }],
      }),
    });

    expect(res.status).toBe(400);
    expect(extractMemories).not.toHaveBeenCalled();
    expect(arbitrateWrite).not.toHaveBeenCalled();
  });

  it("POST /hooks/capture suppresses exact shown-memory re-mentions when retrievalTraceId is provided", async () => {
    (extractMemories as Mock).mockResolvedValue([
      { l2: "The capture hook writes semiote records directly.", confidence: 0.95, l0: "capture hook", l1: "- capture hook", category: "cases", tier: "working", tags: [], factKey: "cases:test-abc123" },
    ]);
    (getRetrievalFootprintFromTrace as any).mockResolvedValue({
      traceId: "trace-1",
      identity: {
        userId: "agent-hermes",
        contextScopeKind: "agent",
        derivation: {
          contextScopeKind: { value: "agent", source: "default" },
          agentId: { source: "absent" },
          resolvedTaskId: { source: "absent" },
          projectKey: { source: "absent" },
        },
      },
      shownMemoryIds: ["semiote:mem-1"],
      selectedMemoryIds: ["semiote:mem-1"],
      createdAt: "2026-04-16T07:00:00.000Z",
      retrievalPath: "hybrid",
      intentLabel: "fact",
    });
    (getPrimaryMemoryRowsByIds as any).mockResolvedValue([
      { id: "semiote:mem-1", payload: { l2: "The capture hook writes semiote records directly.", factKey: "cases:test-abc123" } },
    ]);

    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: "agent-hermes",
        retrievalTraceId: "trace-1",
        captureDebug: true,
        messages: [{ role: "user", content: "The capture hook writes semiote records directly." }],
      }),
    });

    const json = await res.json();
    expect(res.status).toBe(200);
    expect(arbitrateWrite).not.toHaveBeenCalled();
    expect(json._debug.suppressedShownRementionCount).toBe(1);
    expect(upsertSemioteRelation).not.toHaveBeenCalled();
  });

  it("POST /hooks/capture fails closed on footprint identity mismatch and does not suppress writes", async () => {
    (extractMemories as Mock).mockResolvedValue([
      { l2: "The capture hook writes semiote records directly.", confidence: 0.95, l0: "capture hook", l1: "- capture hook", category: "cases", tier: "working", tags: [], factKey: "cases:test-abc123" },
    ]);
    (getRetrievalFootprintFromTrace as any).mockResolvedValue({
      traceId: "trace-1",
      identity: {
        userId: "other-user",
        contextScopeKind: "agent",
        derivation: {
          contextScopeKind: { value: "agent", source: "default" },
          agentId: { source: "absent" },
          resolvedTaskId: { source: "absent" },
          projectKey: { source: "absent" },
        },
      },
      shownMemoryIds: ["semiote:mem-1"],
      selectedMemoryIds: ["semiote:mem-1"],
      createdAt: "2026-04-16T07:00:00.000Z",
      retrievalPath: "hybrid",
      intentLabel: "fact",
    });
    (retrievalFootprintIdentityMatches as any).mockReturnValue(false);

    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: "agent-hermes",
        retrievalTraceId: "trace-1",
        captureDebug: true,
        messages: [{ role: "user", content: "The capture hook writes semiote records directly." }],
      }),
    });

    const json = await res.json();
    expect(res.status).toBe(200);
    expect(arbitrateWrite).toHaveBeenCalledTimes(1);
    expect(json._debug.captureContext.identityMatchedFootprint).toBe(false);
    expect(json._debug.suppressedShownRementionCount).toBe(0);
    expect(upsertSemioteRelation).not.toHaveBeenCalled();
  });

  it("POST /hooks/capture still sends materially changed corrections to arbitration when retrievalTraceId is provided", async () => {
    (extractMemories as Mock).mockResolvedValue([
      {
        l2: "The capture hook writes semiote records directly after the April fix.",
        confidence: 0.95,
        l0: "capture hook",
        l1: "- capture hook",
        category: "cases",
        tier: "working",
        tags: [],
        factKey: "cases:test-abc123",
      },
    ]);
    (getRetrievalFootprintFromTrace as any).mockResolvedValue({
      traceId: "trace-1",
      identity: {
        userId: "agent-hermes",
        contextScopeKind: "agent",
        derivation: {
          contextScopeKind: { value: "agent", source: "default" },
          agentId: { source: "absent" },
          resolvedTaskId: { source: "absent" },
          projectKey: { source: "absent" },
        },
      },
      shownMemoryIds: ["semiote:mem-1"],
      selectedMemoryIds: ["semiote:mem-1"],
      createdAt: "2026-04-16T07:00:00.000Z",
      retrievalPath: "hybrid",
      intentLabel: "fact",
    });
    (getPrimaryMemoryRowsByIds as any).mockResolvedValue([
      { id: "semiote:mem-1", payload: { l2: "The capture hook writes semiote records directly.", factKey: "cases:test-abc123" } },
    ]);

    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: "agent-hermes",
        retrievalTraceId: "trace-1",
        captureDebug: true,
        messages: [{ role: "user", content: "The capture hook writes semiote records directly after the April fix." }],
      }),
    });

    const json = await res.json();
    expect(res.status).toBe(200);
    expect(arbitrateWrite).toHaveBeenCalledTimes(1);
    expect(json._debug.suppressedShownRementionCount).toBe(0);
    expect(patchSemioteProvenance).toHaveBeenCalledTimes(1);
    expect(upsertSemioteRelation).toHaveBeenCalledWith(
      expect.anything(),
      expect.objectContaining({
        kind: "derived_from",
        retrievalTraceId: "trace-1",
        sourceWrite: "capture",
      }),
    );
    expect(json._debug.createdDerivedFromCount).toBe(1);
  });

  it("POST /hooks/capture does not create derived_from relations for supersede outcomes", async () => {
    (extractMemories as Mock).mockResolvedValue([
      {
        l2: "The capture hook now writes provenance envelopes after the April fix.",
        confidence: 0.95,
        l0: "capture hook",
        l1: "- capture hook",
        category: "cases",
        tier: "working",
        tags: [],
        factKey: "cases:test-abc123",
      },
    ]);
    (arbitrateWrite as Mock).mockResolvedValue({ outcome: "supersede", memoryId: "m2" });
    (getRetrievalFootprintFromTrace as any).mockResolvedValue({
      traceId: "trace-1",
      identity: {
        userId: "agent-hermes",
        contextScopeKind: "agent",
        derivation: {
          contextScopeKind: { value: "agent", source: "default" },
          agentId: { source: "absent" },
          resolvedTaskId: { source: "absent" },
          projectKey: { source: "absent" },
        },
      },
      shownMemoryIds: ["semiote:mem-1"],
      selectedMemoryIds: ["semiote:mem-1"],
      createdAt: "2026-04-16T07:00:00.000Z",
      retrievalPath: "hybrid",
      intentLabel: "fact",
    });
    (getPrimaryMemoryRowsByIds as any).mockResolvedValue([
      { id: "semiote:mem-1", payload: { l2: "The capture hook writes semiote records directly.", factKey: "cases:test-abc123" } },
    ]);

    const app = getApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: "agent-hermes",
        retrievalTraceId: "trace-1",
        captureDebug: true,
        messages: [{ role: "user", content: "The capture hook now writes provenance envelopes after the April fix." }],
      }),
    });

    const json = await res.json();
    expect(res.status).toBe(200);
    expect(patchSemioteProvenance).toHaveBeenCalledTimes(1);
    expect(upsertSemioteRelation).not.toHaveBeenCalled();
    expect(json._debug.createdDerivedFromCount).toBe(0);
  });
});

// Product-eval Step 3.0: a PER-REQUEST `body.captureFixtureFacts` array
// overrides the process-global RUNIR_TEST_CAPTURE_FACTS_JSON env blob (so the
// product-eval lane can inject distinct facts per session), gated by
// RUNIR_TEST_MODE=1; production (RUNIR_TEST_MODE unset) ignores the body field.
describe("POST /hooks/capture per-request captureFixtureFacts body override", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    (arbitrateWrite as Mock).mockResolvedValue({ outcome: "create", memoryId: "m1" });
    (resolveCaptureApiKey as Mock).mockReturnValue("test-api-key");
  });

  const SAVED_TEST_MODE = process.env.RUNIR_TEST_MODE;
  const SAVED_ENV_BLOB = process.env.RUNIR_TEST_CAPTURE_FACTS_JSON;

  afterEach(() => {
    if (SAVED_TEST_MODE === undefined) delete process.env.RUNIR_TEST_MODE;
    else process.env.RUNIR_TEST_MODE = SAVED_TEST_MODE;
    if (SAVED_ENV_BLOB === undefined) delete process.env.RUNIR_TEST_CAPTURE_FACTS_JSON;
    else process.env.RUNIR_TEST_CAPTURE_FACTS_JSON = SAVED_ENV_BLOB;
  });

  it("in fixture mode, body.captureFixtureFacts overrides the env blob and bypasses extractMemories without an API key", async () => {
    (resolveCaptureApiKey as Mock).mockReturnValue("");
    process.env.RUNIR_TEST_MODE = "1";
    process.env.RUNIR_TEST_CAPTURE_FACTS_JSON = JSON.stringify([
      { l2: "ENV blob fact that should be overridden", confidence: 0.5 },
    ]);
    (extractMemories as Mock).mockResolvedValue([]);

    const app = createApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: "eval-pe-x",
        sessionId: "s1",
        captureFixtureFacts: [
          { l2: "BODY fact one that is long enough to keep", confidence: 0.95 },
          { l2: "BODY fact two that is long enough to keep", confidence: 0.9 },
        ],
        messages: [{ role: "user", content: "session one message" }],
      }),
    });

    expect(res.status).toBe(200);
    const json = await res.json();
    // The body facts (2) drove the write path, NOT the env blob (1) and NOT extraction.
    expect(extractMemories).not.toHaveBeenCalled();
    expect(json.factsFound).toBe(2);
    expect(arbitrateWrite).toHaveBeenCalledTimes(2);
  });

  it("ignores body.captureFixtureFacts in production (RUNIR_TEST_MODE unset) and runs extraction", async () => {
    delete process.env.RUNIR_TEST_MODE;
    delete process.env.RUNIR_TEST_CAPTURE_FACTS_JSON;
    (extractMemories as Mock).mockResolvedValue([
      { l2: "real extracted fact long enough", confidence: 0.9, l0: "x", l1: "- x", category: "cases", tier: "working", tags: [], factKey: "cases:x" },
    ]);

    const app = createApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: "prod-user",
        sessionId: "s1",
        captureFixtureFacts: [
          { l2: "BODY fact that MUST be ignored in production", confidence: 0.99 },
        ],
        messages: [{ role: "user", content: "production message that should be extracted" }],
      }),
    });

    expect(res.status).toBe(200);
    const json = await res.json();
    // Production path ignores the body field entirely and goes through extraction.
    expect(extractMemories).toHaveBeenCalled();
    expect(json.factsFound).toBe(1);
  });

  // Rúnir-x41m.1 D9: extract-mode child env pins RUNIR_TEST_MODE="0" (not mere omit)
  // and neutralizes RUNIR_TEST_CAPTURE_FACTS_JSON. Even with a stale non-empty
  // fixture blob in the env, fixture mode must stay OFF and extractMemories runs.
  // extractMemories spy is allowed ONLY in this zero-cost service-contract test.
  it('RUNIR_TEST_MODE="0" + stale non-empty fixture blob still routes to extractMemories', async () => {
    process.env.RUNIR_TEST_MODE = "0";
    process.env.RUNIR_TEST_CAPTURE_FACTS_JSON = JSON.stringify([
      { l2: "STALE env blob fact that must NOT bypass extraction", confidence: 0.99 },
    ]);
    (extractMemories as Mock).mockResolvedValue([
      {
        l2: "real extracted fact long enough for keep",
        confidence: 0.9,
        l0: "x",
        l1: "- x",
        category: "cases",
        tier: "working",
        tags: [],
        factKey: "cases:x",
      },
    ]);

    const app = createApp();
    const res = await app.request("/hooks/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        userId: "eval-extract",
        sessionId: "s1",
        // Body field present but fixture mode is OFF — must be ignored.
        captureFixtureFacts: [
          { l2: "BODY fact that must be ignored when RUNIR_TEST_MODE is 0", confidence: 0.99 },
        ],
        messages: [{ role: "user", content: "extract mode message that should hit extractMemories" }],
      }),
    });

    expect(res.status).toBe(200);
    const json = await res.json();
    expect(extractMemories).toHaveBeenCalled();
    expect(json.factsFound).toBe(1);
    // Stale blob / body inject must not drive multi-fact write from fixture path.
    expect(arbitrateWrite).toHaveBeenCalledTimes(1);

    // Scoped hook:capture & hook:session_end enforce server-bound identity & projectKey,
    // suppress _debug, forward projectKey to arbitrateWrite, avoid getProjectState fallback,
    // and reject conflicting identity/project or revoked tokens.
    const prevApiKey = process.env.RUNIR_API_KEY;
    const prevScopedEnabled = process.env.RUNIR_SCOPED_AUTH_ENABLED;
    const prevScopedGrants = process.env.RUNIR_SCOPED_GRANTS;
    const prevHost = process.env.RUNIR_HOST;
    const prevSourceStore = process.env.RUNIR_SOURCE_STORE;
    const prevSourceHmac = process.env.RUNIR_SOURCE_HMAC_KEY;
    const hookTok = `rhk_${"d".repeat(64)}`;
    const southHookTok = `rhk_${"f".repeat(64)}`;
    const multiHookTok = `rhk_${"e".repeat(64)}`;
    const sha = (v: string) => createHash("sha256").update(v).digest("hex");
    // A folder without a git remote resolves to git:<fp24("root:<folder name>")>.
    const northFolderKey = `git:${sha("root:north").slice(0, 24)}`;
    const southFolderKey = `git:${sha("root:south").slice(0, 24)}`;
    const localPeer = { incoming: { socket: { remoteAddress: "127.0.0.1" } } };
    try {
      process.env.RUNIR_API_KEY = "owner-key-capture-test";
      process.env.RUNIR_HOST = "127.0.0.1";
      process.env.RUNIR_SCOPED_AUTH_ENABLED = "1";
      process.env.RUNIR_SOURCE_STORE = "on";
      process.env.RUNIR_SOURCE_HMAC_KEY = "synthetic-key";
      process.env.RUNIR_SCOPED_GRANTS = JSON.stringify([{
        tokenSha256: sha(hookTok),
        userId: "u-north",
        client: "claudecode",
        provider: "anthropic",
        project: "project:north",
        operations: ["hook:capture", "hook:session_end"],
        expiresAtMs: Date.now() + 3_600_000,
      }, {
        tokenSha256: sha(southHookTok),
        userId: "u-north",
        client: "claudecode",
        provider: "anthropic",
        project: "project:south",
        operations: ["hook:capture", "hook:session_end"],
        expiresAtMs: Date.now() + 3_600_000,
      }, {
        tokenSha256: sha(multiHookTok),
        userId: "u-north",
        client: "claudecode",
        provider: "anthropic",
        projects: [northFolderKey, southFolderKey],
        operations: ["hook:capture", "hook:session_end"],
        expiresAtMs: Date.now() + 3_600_000,
      }]);
      const policy = loadScopedServicePolicy();
      expect(policy).not.toBeNull();
      const scopedApp = createApp({ scopedPolicy: policy });
      const postHook = (path: string, body: Record<string, unknown>, token = hookTok) =>
        scopedApp.request(path, {
          method: "POST",
          headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
          body: JSON.stringify(body),
        }, localPeer);

      (arbitrateWrite as Mock).mockClear();
      (getProjectState as Mock).mockClear();
      for (const bad of [
        { userId: "u-other", messages: [{ role: "user", content: "hello" }] },
        { client: "codex", messages: [{ role: "user", content: "hello" }] },
        { projectId: "south", messages: [{ role: "user", content: "hello" }] },
      ]) {
        expect((await postHook("/hooks/capture", bad)).status, JSON.stringify(bad)).toBe(403);
        expect((await postHook("/hooks/session-end", bad)).status, JSON.stringify(bad)).toBe(403);
      }
      expect(arbitrateWrite).not.toHaveBeenCalled();

      sourceAppend.mockClear();
      (getHexisByScopeKey as Mock).mockClear();
      (upsertHexis as Mock).mockClear();
      (runtime.db.query as Mock).mockClear();
      const okCap = await postHook("/hooks/capture", {
        sessionId: "north-cap-1",
        path: "/tmp/north-wt2",
        agentId: "spoof-agent",
        hexis: { label: "north-debug" },
        captureDebug: true,
        captureTimingDebug: true,
        messages: [{ role: "user", content: "North capture fact under scoped hook grant.", timestamp: "2026-12-18T00:00:00.000Z" }],
      });
      expect(okCap.status).toBe(200);
      const capJson = await okCap.json();
      expect(capJson._debug).toBeUndefined();
      expect(arbitrateWrite).toHaveBeenCalledTimes(1);
      expect((arbitrateWrite as Mock).mock.calls[0][0]).toMatchObject({
        userId: "u-north",
        projectKey: "project:north",
      });
      expect(getProjectState).not.toHaveBeenCalled();

      // Same sessionId under project:south must isolate source_turn, Hexis, and runir_session rows.
      const okSouthCap = await postHook("/hooks/capture", {
        sessionId: "north-cap-1",
        path: "/tmp/south-wt2",
        agentId: "spoof-agent",
        hexis: { label: "south-plan" },
        messages: [{ role: "user", content: "North capture fact under scoped hook grant.", timestamp: "2026-12-18T00:00:00.000Z" }],
      }, southHookTok);
      expect(okSouthCap.status).toBe(200);

      // 1) session_turn source spool rows carry distinct project-prefixed sessionIds and distinct turn IDs.
      const appendedTurns = sourceAppend.mock.calls.flatMap(([turns]) => turns as Array<{ id: string; sessionId: string; projectKey?: string }>);
      expect(appendedTurns.map((t) => ({ sessionId: t.sessionId, projectKey: t.projectKey }))).toEqual([
        { sessionId: "project:north::north-cap-1", projectKey: "project:north" },
        { sessionId: "project:south::north-cap-1", projectKey: "project:south" },
      ]);
      expect(appendedTurns[0]!.id).not.toBe(appendedTurns[1]!.id);

      // 2) Hexis scope keys are isolated by granted project + project-prefixed sessionId (agentId & path dropped).
      const hexisKeys = (getHexisByScopeKey as Mock).mock.calls.map((c) => c[2] as string);
      expect(hexisKeys).toContain("u-north::session::project:north::north-cap-1");
      expect(hexisKeys).toContain("u-north::session::project:south::north-cap-1");
      expect(hexisKeys.some((k) => k === "u-north::session::north-cap-1" || k.includes("spoof-agent") || k.includes("/tmp/"))).toBe(false);

      // 3) runir_session keeps nativeSessionId raw ("north-cap-1") while keying distinctly per projectKey.
      const sessionQueries = (runtime.db.query as Mock).mock.calls
        .filter(([sql]) => typeof sql === "string" && sql.includes("runir_session"))
        .map(([, vars]) => vars as Record<string, unknown> | undefined)
        .filter((v): v is Record<string, unknown> => Boolean(v && typeof v.nativeSessionId === "string"));
      expect(sessionQueries.some((v) => v.nativeSessionId === "north-cap-1" && v.projectKey === "project:north")).toBe(true);
      expect(sessionQueries.some((v) => v.nativeSessionId === "north-cap-1" && v.projectKey === "project:south")).toBe(true);

      (getLastWatermark as Mock).mockClear();
      (createWatermark as Mock).mockClear();
      const okEnd = await postHook("/hooks/session-end", {
        sessionId: "north-cap-1",
        path: "/tmp/north-wt2",
        hexisDebug: true,
        messages: [{ role: "user", content: "Closing north session." }],
      });
      expect(okEnd.status).toBe(200);
      expect((await okEnd.json())._debug).toBeUndefined();
      const okSouthEnd = await postHook("/hooks/session-end", {
        sessionId: "north-cap-1",
        path: "/tmp/south-wt2",
        messages: [{ role: "user", content: "Closing south session." }],
      }, southHookTok);
      expect(okSouthEnd.status).toBe(200);
      // Scoped session-end watermarks must namespace by granted projectKey so
      // reusing another project's sessionId cannot collide or advance its watermark.
      expect((getLastWatermark as Mock).mock.calls.map((c) => c[1])).toEqual([
        "project:north::north-cap-1",
        "project:south::north-cap-1",
      ]);
      expect((createWatermark as Mock).mock.calls.map((c) => c[1])).toEqual([
        "project:north::north-cap-1",
        "project:south::north-cap-1",
      ]);

      // One grant listing North and South: each request's project comes from the folder
      // the hook sends. An unlisted folder, no folder, or a conflicting explicit project is
      // refused with the same uniform 403 before any write.
      (arbitrateWrite as Mock).mockClear();
      (getLastWatermark as Mock).mockClear();
      (createWatermark as Mock).mockClear();
      for (const bad of [
        { sessionId: "multi-1", path: "/tmp/west", messages: [{ role: "user", content: "hello" }] },
        { sessionId: "multi-1", messages: [{ role: "user", content: "hello" }] },
        { sessionId: "multi-1", path: "/tmp/north", projectId: "west", messages: [{ role: "user", content: "hello" }] },
      ]) {
        const capRes = await postHook("/hooks/capture", bad, multiHookTok);
        expect(capRes.status, JSON.stringify(bad)).toBe(403);
        expect(await capRes.json()).toEqual({ error: "forbidden" });
        expect((await postHook("/hooks/session-end", bad, multiHookTok)).status, JSON.stringify(bad)).toBe(403);
      }
      expect(arbitrateWrite).not.toHaveBeenCalled();
      expect(getLastWatermark).not.toHaveBeenCalled();
      for (const [folder, key] of [["/tmp/north", northFolderKey], ["/work/south", southFolderKey]] as const) {
        (arbitrateWrite as Mock).mockClear();
        const multiCap = await postHook("/hooks/capture", {
          sessionId: "multi-1",
          path: folder,
          messages: [{ role: "user", content: `Capture fact written from ${folder}.`, timestamp: "2026-12-18T00:00:00.000Z" }],
        }, multiHookTok);
        expect(multiCap.status, folder).toBe(200);
        expect((arbitrateWrite as Mock).mock.calls[0][0]).toMatchObject({ userId: "u-north", projectKey: key });
        expect((await postHook("/hooks/session-end", {
          sessionId: "multi-1",
          path: folder,
          messages: [{ role: "user", content: "Closing." }],
        }, multiHookTok)).status, folder).toBe(200);
      }
      expect((getLastWatermark as Mock).mock.calls.map((c) => c[1])).toEqual([
        `${northFolderKey}::multi-1`,
        `${southFolderKey}::multi-1`,
      ]);
    } finally {
      if (prevApiKey === undefined) delete process.env.RUNIR_API_KEY;
      else process.env.RUNIR_API_KEY = prevApiKey;
      if (prevScopedEnabled === undefined) delete process.env.RUNIR_SCOPED_AUTH_ENABLED;
      else process.env.RUNIR_SCOPED_AUTH_ENABLED = prevScopedEnabled;
      if (prevScopedGrants === undefined) delete process.env.RUNIR_SCOPED_GRANTS;
      else process.env.RUNIR_SCOPED_GRANTS = prevScopedGrants;
      if (prevHost === undefined) delete process.env.RUNIR_HOST;
      else process.env.RUNIR_HOST = prevHost;
      if (prevSourceStore === undefined) delete process.env.RUNIR_SOURCE_STORE;
      else process.env.RUNIR_SOURCE_STORE = prevSourceStore;
      if (prevSourceHmac === undefined) delete process.env.RUNIR_SOURCE_HMAC_KEY;
      else process.env.RUNIR_SOURCE_HMAC_KEY = prevSourceHmac;
    }
  });
});
