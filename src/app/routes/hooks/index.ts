import type { Hono } from "hono";
import { setImmediate as nextTurn } from "node:timers/promises";
import { retainWork } from "../../../storage/service-work.js";
import { RecordId } from "surrealdb";
import { redactFact, redactFactText, redactSourceTurn, redactSourceTurnWithProof } from "../../../shared/source-redaction.js";
import { resolveLlmBaseUrl, resolveLlmTimeoutMs } from "../../../shared/config.js";
import { prepareSourceTurn, sourceKeyFingerprint, userExtractionProject, type SourceTurn } from "../../../capture/source-turn-identity.js";
import { SourceTurnSpool } from "../../../capture/source-turn-spool.js";
import { ExtractionFailure } from "../../../capture/extraction/extraction-failure.js";
import { countSourceLink } from "../../../capture/source-link-metrics.js";
import { assertSourceKeyFingerprint, SourceKeyMismatchError, upsertSourceTurn } from "../../../storage/surreal/session-turn-store.js";
import { markFactSourceLink, reconcileSourceTurnLinks } from "../../../storage/surreal/source-turn-link-store.js";
import type { EntityMention, ExtractedFact, MemoryRole, RawExtractedFact } from "../../../domain/memory/types.js";
import {
  scoreHexisFit,
  type HexisHint,
  type HexisState,
} from "../../../hexis/runtime-hexis.js";
import {
  resolveActiveHexisCached,
} from "../../../hexis/active-hexis-cache.js";
import {
  batchDedupFacts,
  extractMemories,
  isNoisyFact,
  normalizeCaptureMessages,
  normalizeExtractedFact,
  postProcessExtractedFacts,
  resolveCapturePrompt,
} from "../../../capture/extraction/capture.js";
import { compressMessages, compressMessagesWithIndices, compressIncompleteMessages } from "../../../capture/continuity/session-compressor.js";
import { scoreSessionSalience } from "../../../capture/continuity/session-salience.js";
import { buildWarmedProjectState, type WarmingFact } from "../../../capture/continuity/project-state-warming.js";
import { buildCaptureContextPacket } from "../../../capture/capture-context-assembler.js";
import {
  classifyRecallMemoryKind,
} from "../../../recall/continuity/recall-status-policy.js";
import {
  resolveAttrField,
} from "../../../recall/query/scope-predicate.js";
import {
  createWatermark,
  extractId,
  getLastWatermark,
  getProjectState,
  logRejection,
  upsertProjectState,
} from "../../../storage/surreal/surreal-store.js";
import { getProjectStateByProjectKey } from "../../../storage/surreal/project-state-store.js";
import {
  buildScopedCanonicalContext,
  getRequestAuth,
  validateScopedRequestBody,
} from "../../scoped-authority.js";
import { linkEntityToMemory } from "../../../entities/entity-store.js";
import { getProjectEnrollment, upsertProjectEnrollment } from "../../../storage/surreal/continuity-state-store.js";
import { ingestEvidenceBatch } from "../../../lifecycle/evidence/evidence-ingest.js";
import { canonicalizeWorkspaceId } from "../../../identity/canonical-context.js";
import { runConsolidationForScope } from "../../../lifecycle/semion/consolidation.js";
import { resolveSemioteOriginContext } from "../../semiote-write-context.js";
import { recordPipelineDrop } from "../../../obs/counters.js";
import { applyUsefulnessFeedback } from "../../../lifecycle/semion/usefulness-feedback.js";
import {
  accrueUsefulnessFromCapture,
  type AccrualCaptureMessage,
  type PriorSemioteUsefulness,
  type UsefulnessAccrualDeps,
} from "../../../lifecycle/semion/usefulness-accrual.js";
import { resolveCaptureApiKey } from "../../../shared/config.js";
import {
  getPrimaryMemoryRowsByIds,
  getRetrievalTrace,
  listRetrievalTraces,
  patchRetrievalTraceAnswer,
  patchRetrievalTraceCaptureReceipt,
  patchRetrievalTraceRating,
  patchSemioteUsefulness,
  promoteSemioteToNoema,
  TRACE_RATINGS,
  type TraceRating,
  upsertSemioteRelation,
} from "../../../storage/surreal/phase2-store.js";
import {
  type CanonicalContextIdentity,
} from "../../../identity/canonical-context.js";
import { resolveRunirSession } from "../../../storage/surreal/runir-session-store.js";
import { PRIMARY_MEMORY_TABLE, type RunirSessionRecord } from "../../../domain/memory/types.js";
import { resolveBodyCanonicalContext } from "../../../recall/body-resolution.js";
import { orchestrateRecall } from "../../../recall/orchestrator/recall-orchestrator.js";
import { THINK_RETRIEVAL_TOP_K } from "../../../recall/orchestrator/think-synthesis.js";
import { registerThinkRoute } from "./think-route.js";
import {
  bm25StatsCache,
  cfg,
  debugLogger,
  deriveContinuityMetadata,
  factMetadata,
  noiseBank,
  provider,
  resolveUserId,
  retrievalStats,
  runtime,
  resolveActiveHexis,
  writeWithArbitration,
} from "../../runtime.js";

const sourceTurnSpool = new SourceTurnSpool();
export function getSourceTurnSpool(): SourceTurnSpool {
  return sourceTurnSpool;
}
let captureExtractionInvocations = 0;
const captureExtractionInputSizes: number[] = [];
export function takeCaptureExtractionInvocationsForTesting(): number {
  if (process.env.RUNIR_TEST_MODE !== "1") throw new Error("capture extraction test seam unavailable");
  const count = captureExtractionInvocations;
  captureExtractionInvocations = 0;
  return count;
}
export function takeCaptureExtractionInputSizesForTesting(): number[] {
  if (process.env.RUNIR_TEST_MODE !== "1") throw new Error("capture extraction test seam unavailable");
  return captureExtractionInputSizes.splice(0);
}
const sourceStoreTimings: Array<{ fingerprintMs: number; prepareMs: number; seenMs: number; appendMs: number }> = [];
export function takeSourceStoreTimingsForTesting(): Array<{ fingerprintMs: number; prepareMs: number; seenMs: number; appendMs: number }> {
  if (process.env.RUNIR_TEST_MODE !== "1") throw new Error("source timing test seam unavailable");
  return sourceStoreTimings.splice(0);
}

/** Fixture-only access for tombstone/append-fault gates; never exposed as an HTTP route. */
export function sourceTurnSpoolForTesting(): SourceTurnSpool {
  if (process.env.RUNIR_TEST_MODE !== "1") throw new Error("source spool test seam unavailable");
  return sourceTurnSpool;
}
const sourceStoreEnabled = () => process.env.RUNIR_SOURCE_STORE === "on";
// The local service runs one process. These locks serialize matching capture
// requests within that process; a multi-process deployment needs shared locks.
const captureTurnLocks = new Map<string, Promise<void>>();
async function lockCaptureTurns(ids: string[]): Promise<() => void> {
  const releases: Array<() => void> = [];
  for (const id of [...new Set(ids)].sort()) {
    const prior = captureTurnLocks.get(id);
    let release!: () => void;
    const held = new Promise<void>((resolve) => { release = resolve; });
    captureTurnLocks.set(id, held);
    if (prior) await prior;
    releases.push(() => {
      if (captureTurnLocks.get(id) === held) captureTurnLocks.delete(id);
      release();
    });
  }
  return () => { for (const release of releases.reverse()) release(); };
}
/** Coarse failure class for logs; never the raw message, which can quote stored values. */
function captureFailureKind(error: Error): string {
  const message = error.message.toLowerCase();
  if (/transaction|conflict|read or write conflict|can be retried/.test(message)) return "db-conflict";
  if (/timed? ?out|timeout|aborted/.test(message)) return "timeout";
  if (/econnrefused|econnreset|socket|connection|network/.test(message)) return "connection";
  if (/redact|secret/.test(message)) return "redaction";
  return "other";
}

/**
 * Where the error was raised: the first stack frame as `function file:line`.
 * The message is cut off first and the directory dropped, because messages can
 * quote memory content and directories name the install path.
 */
function captureFailureOrigin(error: Error): string {
  const stack = typeof error.stack === "string" ? error.stack : "";
  const header = `${error.name}: ${error.message}`;
  const frames = stack.startsWith(header) ? stack.slice(header.length) : stack;
  const match = /^\s*at (?:([\w$.<> ]+) \()?(?:[^()\n]*[\\/])?([\w.-]+:\d+):\d+\)?$/m.exec(frames);
  return match ? `${match[1] ?? "<anonymous>"} ${match[2]}` : "unknown origin";
}

function recordSourceKeyRefusal(error: SourceKeyMismatchError, model: string): void {
  recordPipelineDrop("capture", "element", "source_key_mismatch", model);
  console.error(`[runir] source-store write refused: key fingerprint mismatch configured=${error.configured} recorded=${error.recorded}`);
}
let sourceDrainInFlight = false;
let sourceDrainTimer: ReturnType<typeof setInterval> | undefined;
let sourceDrainStoppedForTesting = false;
export async function stopSourceDrainForTesting(): Promise<void> {
  if (process.env.RUNIR_TEST_MODE !== "1") throw new Error("source spool test seam unavailable");
  sourceDrainStoppedForTesting = true;
  if (sourceDrainTimer) clearInterval(sourceDrainTimer);
  sourceDrainTimer = undefined;
  const deadline = Date.now() + 10_000;
  while (sourceDrainInFlight) {
    if (Date.now() >= deadline) throw new Error("source drain did not stop");
    await new Promise((done) => setTimeout(done, 25));
  }
}
export function startSourceDrainForTesting(): void {
  if (process.env.RUNIR_TEST_MODE !== "1") throw new Error("source spool test seam unavailable");
  sourceDrainStoppedForTesting = false;
  if (!sourceDrainTimer) {
    sourceDrainTimer = setInterval(scheduleSourceDrain, 5_000);
    sourceDrainTimer.unref();
  }
}
function scheduleSourceDrain(): void {
  if (sourceDrainStoppedForTesting && process.env.RUNIR_TEST_MODE === "1") return;
  const work = runtime.db.work;
  if (sourceDrainInFlight || work?.accepting === false) return;
  sourceDrainInFlight = true;
  const drain = async () => {
    await nextTurn();
    await sourceTurnSpool.drain(async (turn) => {
      const configured = sourceKeyFingerprint(process.env.RUNIR_SOURCE_HMAC_KEY ?? "");
      if (turn.keyFingerprint !== configured) {
        const error = new SourceKeyMismatchError(configured, turn.keyFingerprint);
        recordSourceKeyRefusal(error, "source-drain");
        throw error;
      }
      try {
        await upsertSourceTurn(runtime.db, turn);
        await reconcileSourceTurnLinks(runtime.db, turn);
      } catch (error) {
        if (error instanceof SourceKeyMismatchError) recordSourceKeyRefusal(error, "source-drain");
        throw error;
      }
    });
  };
  void (work ? work.run(drain) : drain()).catch(() => undefined).finally(() => { sourceDrainInFlight = false; });
}

function optionalTrimmedString(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed ? trimmed : undefined;
}

/** A-1: accept only a credential-stripped remote identity, never a raw URL or path. */
function isSeamSafeRepoRemote(value: string): boolean {
  if (/^[a-z]+:\/\//i.test(value)) return false;
  if (value.includes("@")) return false;
  if (value.startsWith("/") || value.startsWith(".") || value.startsWith("file:")) return false;
  if (/^[a-z]:[\\/]/i.test(value)) return false;
  if (/\.git$/i.test(value)) return false;
  return value.length > 0 && !value.includes("://");
}

function isFp24(value: string): boolean {
  return /^[0-9a-f]{24}$/.test(value);
}

function entityMentionOverlapsWithFact(mention: EntityMention, factText: string): boolean {
  const nameLower = mention.name.toLowerCase();
  const factLower = factText.toLowerCase();
  if (factLower.includes(nameLower)) return true;
  const mentionWords = nameLower.split(/\s+/).filter((w) => w.length > 2);
  const factWords = new Set(factLower.split(/\s+/));
  const overlap = mentionWords.filter((w) => factWords.has(w));
  return overlap.length >= Math.min(3, mentionWords.length) && overlap.length > 0;
}

/**
 * Builds the DB-seam deps for capture-path usefulness auto-accrual (Rúnir-mmg2.2)
 * over the live runtime DB, and fires ONE evaluation fire-and-forget. The caller
 * MUST NOT await this on the response path (R1) — errors are swallowed/warn-logged
 * inside accrueUsefulnessFromCapture, so the returned promise never rejects, but we
 * also `.catch` here belt-and-braces so a thrown deps wiring error can never reach
 * the capture response.
 *
 * The persist patch is SURGICAL (R5): it carries only the usefulness fields + the
 * two status counters — no hexis* fields, no access counters, no other
 * ranking-feeding field.
 */
function parseCaptureReceiptMemoryIds(value: unknown): string[] | undefined {
  if (!Array.isArray(value)) return undefined;
  if (!value.every((item) => typeof item === "string" && item.trim().length > 0)) {
    return undefined;
  }
  // Preserve order, prefixes, whitespace, and duplicates exactly as submitted.
  // Receipt validation proves byte-for-byte array equality with the trace.
  return [...value] as string[];
}

function sameMemoryIds(left: readonly string[], right: readonly string[]): boolean {
  if (left.length !== right.length) return false;
  return left.every((id, index) => id === right[index]);
}

class CaptureReceiptRequestError extends Error {
  constructor(
    message: string,
    readonly status: 400 | 403 | 404 | 409,
  ) {
    super(message);
  }
}

type ValidatedCaptureReceipt = {
  retrievalTraceId: string;
  sessionId: string;
  memoryIds: string[];
  prompt: string;
  answer: string;
  client?: string;
  path?: string;
};

async function validateCaptureTraceReceipt(args: {
  userId: string;
  retrievalTraceId?: string;
  sessionId?: string;
  memoryIds: string[];
  messages: unknown[];
  client?: string;
  path?: string;
  requiredProjectKey?: string;
}): Promise<ValidatedCaptureReceipt> {
  if (!args.retrievalTraceId) throw new CaptureReceiptRequestError("capture receipt requires retrievalTraceId", 400);
  if (!args.sessionId) throw new CaptureReceiptRequestError("capture receipt requires sessionId", 400);

  const captureText = (message: unknown, role: "user" | "assistant"): string => {
    if (!message || typeof message !== "object") return "";
    const row = message as Record<string, unknown>;
    return row.role === role && typeof row.content === "string" ? row.content : "";
  };
  const prompt = args.messages.map((message) => captureText(message, "user")).find(Boolean) ?? "";
  const answer = args.messages.map((message) => captureText(message, "assistant")).reverse().find(Boolean) ?? "";
  if (!prompt.trim() || !answer.trim()) {
    throw new CaptureReceiptRequestError("capture receipt requires original prompt and final answer", 400);
  }

  const trace = await getRetrievalTrace(runtime.db, args.retrievalTraceId, args.userId);
  if (!trace) {
    if (args.requiredProjectKey) throw new CaptureReceiptRequestError("forbidden", 403);
    throw new CaptureReceiptRequestError("capture receipt retrieval trace not found", 404);
  }
  if (args.requiredProjectKey && trace.canonicalIdentity?.projectKey !== args.requiredProjectKey) {
    throw new CaptureReceiptRequestError("forbidden", 403);
  }
  if (trace.sessionId !== args.sessionId) throw new CaptureReceiptRequestError("capture receipt sessionId mismatch", 409);
  if (trace.prompt && trace.prompt !== prompt) throw new CaptureReceiptRequestError("capture receipt prompt mismatch", 409);
  const traceMemoryIds = trace.items.map((item) => item.id);
  if (!sameMemoryIds(traceMemoryIds, args.memoryIds)) {
    throw new CaptureReceiptRequestError("capture receipt memoryIds mismatch", 409);
  }

  return {
    retrievalTraceId: args.retrievalTraceId,
    sessionId: args.sessionId,
    memoryIds: args.memoryIds,
    prompt,
    answer,
    client: args.client,
    path: args.path,
  };
}

async function persistCaptureTraceReceipt(userId: string, receipt: ValidatedCaptureReceipt): Promise<void> {
  await patchRetrievalTraceCaptureReceipt(runtime.db, receipt.retrievalTraceId, userId, {
    sessionId: receipt.sessionId,
    memoryIds: receipt.memoryIds,
    prompt: receipt.prompt,
    answer: receipt.answer,
    client: receipt.client,
    path: receipt.path,
  });
}

function fireUsefulnessAccrual(args: {
  userId: string;
  sessionId?: string;
  messages: AccrualCaptureMessage[];
}): void {
  const deps: UsefulnessAccrualDeps = {
    listTraces: (userId, limit) => listRetrievalTraces(runtime.db, userId, limit),
    loadPriorState: async (ids) => {
      const rows = await getPrimaryMemoryRowsByIds(runtime.db, ids, "semiote");
      return rows.map((row): PriorSemioteUsefulness => {
        const payload = row.payload ?? {};
        return {
          id: extractId(row.id),
          memoryText: String(payload.l2 ?? payload.data ?? ""),
          statusRetrievedCount: Number(row.status_retrieved_count ?? 0),
          statusUsedCount: Number(row.status_used_count ?? 0),
          previous: {
            usefulnessAlpha: Number(row.usefulness_alpha ?? payload.usefulnessAlpha ?? 0),
            usefulnessBeta: Number(row.usefulness_beta ?? payload.usefulnessBeta ?? 0),
            usefulnessScore: Number(row.usefulness_score ?? payload.usefulnessScore ?? payload.confidence ?? 0.5),
            retrievedCount: Number(row.retrieved_count ?? payload.retrievedCount ?? 0),
            usedCount: Number(row.used_count ?? payload.usedCount ?? 0),
            successfulUseCount: Number(row.successful_use_count ?? payload.successfulUseCount ?? 0),
            crossSessionUseCount: Number(row.cross_session_use_count ?? payload.crossSessionUseCount ?? 0),
            contradictionCount: Number(row.contradiction_count ?? payload.contradictionCount ?? 0),
            lastRetrievedAt: typeof row.last_retrieved_at === "string" ? row.last_retrieved_at : payload.lastRetrievedAt,
            lastUsedAt: typeof row.last_used_at === "string" ? row.last_used_at : payload.lastUsedAt,
            lastEvaluatedAt: typeof row.last_evaluated_at === "string" ? row.last_evaluated_at : payload.lastEvaluatedAt,
          },
        };
      });
    },
    persistPatch: (patch) =>
      patchSemioteUsefulness(runtime.db, patch.id, {
        usefulnessAlpha: patch.usefulnessAlpha,
        usefulnessBeta: patch.usefulnessBeta,
        usefulnessScore: patch.usefulnessScore,
        retrievedCount: patch.retrievedCount,
        usedCount: patch.usedCount,
        successfulUseCount: patch.successfulUseCount,
        crossSessionUseCount: patch.crossSessionUseCount,
        contradictionCount: patch.contradictionCount,
        lastRetrievedAt: patch.lastRetrievedAt,
        lastUsedAt: patch.lastUsedAt,
        lastEvaluatedAt: patch.lastEvaluatedAt,
        // Status counters present ONLY for status-class intents; absent → the
        // UPDATE leaves the existing status counters untouched.
        statusRetrievedCount: patch.statusRetrievedCount,
        statusUsedCount: patch.statusUsedCount,
      }),
  };
  void retainWork(accrueUsefulnessFromCapture(deps, {
    userId: args.userId,
    sessionId: args.sessionId,
    messages: args.messages,
  })).catch(() => console.warn("runir-capture: usefulness auto-accrual wiring failed"));
}

type EntityFactRecordPair = { text: string; confidence: number; replacementMemoryId: string };

async function linkExtractedEntitiesToFacts(args: {
  formatted: ReturnType<typeof normalizeCaptureMessages>;
  apiKey: string | undefined;
  sessionKey: string;
  userId: string;
  sessionTimestamp: string;
  factRecordPairs: EntityFactRecordPair[];
  sourceProject: string;
}) {
  if (args.factRecordPairs.length === 0) {
    return { mentions: 0, links: 0 };
  }

  let entityMentions: EntityMention[] = [];
  try {
    if (!args.apiKey) throw new Error("entity extraction skipped: no capture API key");
    const { extractEntities } = await import("../../../entities/entity-extractor.js");
    entityMentions = (await extractEntities(args.formatted, args.apiKey, args.sessionTimestamp, cfg.extractTimeoutMs))
      .map((mention) => ({ ...redactFact(mention), context: redactSourceTurn(mention.context) }));
    debugLogger.entityExtraction({
      session: args.sessionKey,
      count: entityMentions.length,
      names: "redacted",
    });
  } catch {
    console.warn("runir-service: entity extraction failed (non-fatal)");
  }

  if (entityMentions.length === 0) {
    return { mentions: 0, links: 0 };
  }

  let links = 0;
  try {
    const { arbitrateEntity } = await import("../../../entities/entity-arbitrator.js");

    for (const mention of entityMentions) {
      try {
        const result = await arbitrateEntity(runtime.db, mention, args.userId, "session", args.sessionKey, args.sourceProject);
        debugLogger.entityOutcome({ session: args.sessionKey, name: "redacted", outcome: result.outcome });

        for (const pair of args.factRecordPairs) {
          if (!entityMentionOverlapsWithFact(mention, pair.text)) continue;
          await linkEntityToMemory(runtime.db, result.entityId, pair.replacementMemoryId, {
            confidence: mention.confidence,
            contextText: mention.context.slice(0, 200),
            sourceProject: args.sourceProject,
            scope: "session",
            sessionId: args.sessionKey,
          }, "semiote");
          links += 1;
        }
      } catch {
        console.warn("runir-service: entity arbitration failed for mention");
        debugLogger.entityOutcome({ session: args.sessionKey, name: "redacted", outcome: "error", err: "entity_error" });
      }
    }
  } catch {
    console.warn("runir-service: entity wiring failed (non-fatal)");
  }

  return { mentions: entityMentions.length, links };
}

function readHarnessJsonEnv<T>(envKey: string): T | undefined {
  const raw = process.env[envKey];
  if (!raw) return undefined;
  try {
    return JSON.parse(raw) as T;
  } catch (error) {
    console.warn(`runir-service: ignoring invalid ${envKey}:`, error);
    return undefined;
  }
}

function readHarnessJsonArrayEnv<T>(envKey: string): T[] | undefined {
  const parsed = readHarnessJsonEnv<unknown>(envKey);
  if (parsed === undefined) return undefined;
  if (Array.isArray(parsed)) return parsed as T[];
  console.warn(`runir-service: ignoring non-array ${envKey}`);
  return undefined;
}

/**
 * Validate/normalize an ALREADY-PARSED request-body value as a fixture-mode
 * fact array (the body is already JSON, so no re-parse). Returns the array only
 * when it is an array of records; otherwise undefined so the caller can fall
 * back to the process-global env blob. Mirrors `readHarnessJsonArrayEnv`'s
 * error-tolerance. Only ever consulted under `isHarnessFixtureMode()`, so
 * production (`RUNIR_TEST_MODE !== "1"`) never reads the body field at all.
 */
function readHarnessJsonArrayValue<T>(value: unknown): T[] | undefined {
  if (value === undefined || value === null) return undefined;
  if (!Array.isArray(value)) {
    console.warn("runir-service: ignoring non-array captureFixtureFacts body field");
    return undefined;
  }
  if (!value.every((el) => el !== null && typeof el === "object" && !Array.isArray(el))) {
    console.warn("runir-service: ignoring captureFixtureFacts body field with non-record elements");
    return undefined;
  }
  return value as T[];
}

function isHarnessFixtureMode(): boolean {
  return process.env.RUNIR_TEST_MODE === "1";
}

/**
 * G004: parse a client-supplied session timestamp into a normalized ISO string.
 *
 * Used by /hooks/capture to let replay drivers (e.g. the LoCoMo eval) anchor
 * the extractor's relative-date reasoning to the source conversation's actual
 * wall-clock instead of the harness's "now". Invalid input → undefined, so
 * the caller falls back to `new Date().toISOString()`.
 *
 * The returned value flows ONLY into extractMemories' sessionTimestamp arg
 * (i.e., the `{SESSION_TIMESTAMP}` template substitution in the LLM prompt).
 * It must NOT replace operational `created_at` on stored memories — the
 * retrieval recency leg keys off that field, and silently rewriting write
 * time semantics would change prod retrieval ranking.
 */
function resolveSessionTimestamp(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  if (!trimmed) return undefined;
  const ms = Date.parse(trimmed);
  if (Number.isNaN(ms)) return undefined;
  return new Date(ms).toISOString();
}

type CaptureTimingStep = { name: string; durationMs: number };
type CaptureTimingSnapshot = {
  totalMs: number;
  phases: CaptureTimingStep[];
  longest: CaptureTimingStep | null;
  nested?: Record<string, CaptureTimingStep[]>;
};

function createCaptureTimer() {
  const routeStartedAt = Date.now();
  let lastMarkAt = routeStartedAt;
  const phases: CaptureTimingStep[] = [];
  const nested: Record<string, CaptureTimingStep[]> = {};
  return {
    mark(name: string): void {
      const now = Date.now();
      phases.push({ name, durationMs: now - lastMarkAt });
      lastMarkAt = now;
    },
    markNested(group: string, name: string, durationMs: number): void {
      (nested[group] ??= []).push({ name, durationMs });
    },
    snapshot(): CaptureTimingSnapshot {
      const totalMs = Date.now() - routeStartedAt;
      const longest = phases.reduce<CaptureTimingStep | null>(
        (max, phase) => (max === null || phase.durationMs > max.durationMs ? phase : max),
        null,
      );
      return { totalMs, phases: [...phases], longest, ...(Object.keys(nested).length ? { nested } : {}) };
    },
  };
}

function resolveHexisHint(value: unknown): HexisHint | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    return undefined;
  }
  return value as HexisHint;
}

function shouldDisableHexis(body: Record<string, unknown>): boolean {
  return body.disableHexis === true;
}

function resolveHexisContext(args: {
  userId: string;
  sessionId?: string;
  path?: string;
  projectId?: string;
  agentId?: string;
  hexisHint?: HexisHint;
  persistHint?: boolean;
}): Promise<HexisState | null> {
  return resolveActiveHexis({
    userId: args.userId,
    sessionId: args.sessionId,
    path: args.path,
    projectId: args.projectId,
    agentId: args.agentId,
    hint: args.hexisHint,
    persistHint: args.persistHint,
  });
}

async function resolveBodyRunirSession(
  body: Record<string, unknown>,
  userId: string,
  identity: CanonicalContextIdentity,
  path: string | undefined,
  sessionId?: string,
  clientOverride?: string,
) {
  const clientKind = clientOverride ?? resolveAttrField(body.client, "RUNIR_SCOPE_CLIENT");
  return resolveRunirSession(runtime.db, {
    userId,
    projectKey: identity.projectKey,
    projectIdentitySource: identity.derivation.projectKey.marker ?? "absent",
    clientKind: clientKind ?? undefined,
    nativeSessionId: sessionId,
    workspacePath: path,
    workspaceFingerprint: typeof body.workspaceFingerprint === "string" ? body.workspaceFingerprint : undefined,
    hostId: typeof body.hostId === "string" ? body.hostId : undefined,
    deviceLabel: typeof body.deviceLabel === "string" ? body.deviceLabel : undefined,
    status: "active",
  });
}

function resolveBodyHexisContext(
  body: Record<string, unknown>,
  userId: string,
  path: string | undefined,
  sessionId?: string,
  options?: {
    persistHint?: boolean;
    allowHintRichCacheRead?: boolean;
    scopedProject?: string;
  },
): Promise<HexisState | null> {
  if (shouldDisableHexis(body)) {
    return Promise.resolve(null);
  }
  const hexisHint = resolveHexisHint(body.hexis);
  const scopedProject = options?.scopedProject;
  let projectId: string | undefined;
  let agentId: string | undefined;
  let effectivePath = path;
  let effectiveSessionId = sessionId;
  if (scopedProject) {
    projectId = scopedProject;
    effectivePath = undefined;
    effectiveSessionId = sessionId ? `${scopedProject}::${sessionId}` : undefined;
  } else {
    const contextIdentity = resolveBodyCanonicalContext(body, userId, path, sessionId);
    projectId = contextIdentity.raw.projectId;
    agentId = contextIdentity.raw.agentId;
  }
  return resolveActiveHexisCached({
    userId,
    sessionId: effectiveSessionId,
    path: effectivePath,
    projectId,
    agentId,
    hexisHint,
    allowHintRichCacheRead: options?.allowHintRichCacheRead,
  }, () => resolveHexisContext({
    userId,
    sessionId: effectiveSessionId,
    path: effectivePath,
    projectId,
    agentId,
    hexisHint,
    persistHint: options?.persistHint,
  }));
}

function scoreFactHexis(args: {
  text: string;
  tags?: string[];
  memoryRole: MemoryRole;
  path?: string;
  category?: string;
  hexis: HexisState | null;
}): { fit: number; explanation: string[] } {
  return scoreHexisFit({
    text: args.text,
    tags: args.tags,
    memoryRole: args.memoryRole,
    path: args.path,
    category: args.category,
  }, args.hexis);
}

function normalizeComparisonText(value: unknown): string {
  return String(value ?? "").trim().toLowerCase().replace(/\s+/g, " ");
}

function selectDerivedFromSourceId(args: {
  shownRows: any[];
  fact: ExtractedFact;
  resultMemoryId?: string;
  outcome: string;
}): string | undefined {
  if (!args.resultMemoryId || args.outcome === "supersede" || !args.fact.factKey) {
    return undefined;
  }

  const normalizedFactText = normalizeComparisonText(args.fact.l2);
  const factKeyMatches = args.shownRows
    .map((row) => {
      const payload = row?.payload ?? {};
      return {
        id: extractId(row?.id),
        factKey: typeof payload.factKey === "string" ? payload.factKey : undefined,
        normalizedText: normalizeComparisonText(payload.l2 ?? payload.data ?? ""),
        sessionId: typeof row?.session_id === "string" ? row.session_id : payload.sessionId,
      };
    })
    .filter((candidate) =>
      candidate.id
      && candidate.id !== args.resultMemoryId
      && !candidate.sessionId
      && candidate.factKey === args.fact.factKey
      && candidate.normalizedText
      && candidate.normalizedText !== normalizedFactText,
    );

  if (factKeyMatches.length !== 1) {
    return undefined;
  }

  return factKeyMatches[0]?.id;
}

export function registerHookRoutes(app: Hono) {
  if (sourceStoreEnabled() && !sourceDrainTimer) {
    scheduleSourceDrain();
    sourceDrainTimer = setInterval(scheduleSourceDrain, 5_000);
    sourceDrainTimer.unref();
  }
  if (sourceStoreEnabled()) {
    app.get("/hooks/source-spool", (c) => c.json(sourceTurnSpool.snapshot()));
  }
  // Forced/manual trigger for the nightly demand-driven entity repair
  // (Rúnir-b40x.4). Same auth class as /hooks/maintenance. Body:
  // { userId?, sinceHours? (default 24), maxMentions?, maxReextractions? }.
  app.post("/hooks/entity-repair", async (c) => {
    const secret = process.env.MAINTENANCE_SECRET;
    const auth = c.req.header("Authorization");
    if (!secret || auth !== `Bearer ${secret}`) {
      return c.json({ error: "unauthorized" }, 401);
    }
    const body = await c.req.json().catch(() => ({}));
    let uid: string;
    try { uid = resolveUserId(body.userId, cfg); } catch { return c.json({ error: "unauthorized" }, 400); }
    const apiKey = resolveCaptureApiKey(cfg);
    if (!apiKey) {
      return c.json({ error: "entity repair requires capture API key" }, 400);
    }
    const sinceHours = typeof body.sinceHours === "number" && body.sinceHours > 0 ? body.sinceHours : 24;
    const { runNightlyEntityRepair } = await import("../../../lifecycle/entity-repair/nightly-entity-repair.js");
    const report = await runNightlyEntityRepair({
      db: runtime.db,
      userId: uid,
      apiKey,
      sinceIso: new Date(Date.now() - sinceHours * 3600 * 1000).toISOString(),
      limits: {
        ...(typeof body.maxMentions === "number" ? { maxMentions: body.maxMentions } : {}),
        ...(typeof body.maxReextractions === "number" ? { maxReextractions: body.maxReextractions } : {}),
      },
      logger: (msg) => console.info(`runir-service: ${msg}`),
    });
    return c.json(report);
  });

  // Ingest entity candidates from the nightly LangExtract deep sweep
  // (Rúnir-b40x.5). Candidates flow through the EXISTING arbitrateEntity path
  // (same canonicalization/merge as session-end extraction) as session-scoped
  // stubs; the repair job's promotion sweep lifts them to user scope. Body:
  // { userId?, sessionId, candidates: [{ name, kind, context, confidence,
  //   description?, aliases?, subtype? }] }. Auth: MAINTENANCE_SECRET.
  app.post("/hooks/entity-candidates", async (c) => {
    const secret = process.env.MAINTENANCE_SECRET;
    const auth = c.req.header("Authorization");
    if (!secret || auth !== `Bearer ${secret}`) {
      return c.json({ error: "unauthorized" }, 401);
    }
    const body = await c.req.json().catch(() => ({}));
    let uid: string;
    try { uid = resolveUserId(body.userId, cfg); } catch { return c.json({ error: "unauthorized" }, 400); }
    const sessionId = typeof body.sessionId === "string" && body.sessionId.trim() ? body.sessionId.trim() : undefined;
    if (!sessionId) return c.json({ error: "sessionId required" }, 400);
    const rawCandidates = Array.isArray(body.candidates) ? body.candidates : [];
    if (rawCandidates.length === 0) return c.json({ accepted: 0, outcomes: [] });
    const { arbitrateEntity } = await import("../../../entities/entity-arbitrator.js");
    const { coerceConfidence01 } = await import("../../../entities/entity-extractor.js");
    const outcomes: Array<{ name: string; outcome: string }> = [];
    for (const raw of rawCandidates.slice(0, 50)) {
      if (!raw || typeof raw !== "object" || typeof raw.name !== "string" || !raw.name.trim()) continue;
      const mention: EntityMention = {
        name: raw.name.trim(),
        kind: typeof raw.kind === "string" ? raw.kind : "concept",
        context: typeof raw.context === "string" ? raw.context.slice(0, 400) : "",
        confidence: coerceConfidence01(raw.confidence, 0.75),
        aliases: Array.isArray(raw.aliases) ? raw.aliases.filter((a: unknown) => typeof a === "string") : [],
        ...(typeof raw.description === "string" ? { description: raw.description } : {}),
        ...(typeof raw.subtype === "string" ? { subtype: raw.subtype } : {}),
      } as EntityMention;
      try {
        const result = await arbitrateEntity(runtime.db, mention, uid, "session", sessionId, "langextract-sweep");
        outcomes.push({ name: mention.name, outcome: result.outcome });
      } catch (err) {
        outcomes.push({ name: mention.name, outcome: `error: ${String(err).slice(0, 80)}` });
      }
    }
    return c.json({ accepted: outcomes.length, outcomes });
  });

  // S-2 enrollment HTTP upsert — the store-only upsertProjectEnrollment face
  // Leit can call (leit-31p.1.1). Same RUNIR_EVIDENCE_SECRET bearer as
  // /hooks/evidence; same PUBLIC_PATHS exemption. Body is the ratified A-1
  // write; no raw paths/URLs; workspaceId canonicalizes to "-".
  app.post("/hooks/enroll", async (c) => {
    const secret = process.env.RUNIR_EVIDENCE_SECRET;
    const auth = c.req.header("Authorization");
    if (!secret || auth !== `Bearer ${secret}`) {
      return c.json({ error: "unauthorized" }, 401);
    }
    const parsed = await c.req.json().catch(() => ({}));
    const body = parsed && typeof parsed === "object" ? parsed as Record<string, unknown> : {};
    if (typeof body.userId !== "string" || !body.userId.trim()) {
      return c.json({ error: "userId is required" }, 400);
    }
    let uid: string;
    try {
      uid = resolveUserId(body.userId, cfg);
    } catch {
      return c.json({ error: "unauthorized" }, 400);
    }
    const projectKey = typeof body.projectKey === "string" && body.projectKey.trim() ? body.projectKey.trim() : undefined;
    if (!projectKey) return c.json({ error: "projectKey required" }, 400);
    const source = body.source;
    if (source !== "leit" && source !== "manual") {
      return c.json({ error: "source must be leit or manual" }, 400);
    }
    const repoRemote = optionalTrimmedString(body.repoRemote);
    if (repoRemote !== undefined && !isSeamSafeRepoRemote(repoRemote)) {
      return c.json({ error: "repoRemote must be a credential-stripped remote identity" }, 400);
    }
    const repoRootFingerprint = optionalTrimmedString(body.repoRootFingerprint);
    if (repoRootFingerprint !== undefined && !isFp24(repoRootFingerprint)) {
      return c.json({ error: "repoRootFingerprint must be sha256-hex-24" }, 400);
    }
    const workspaceId = canonicalizeWorkspaceId(typeof body.workspaceId === "string" ? body.workspaceId : undefined);
    const projectId = optionalTrimmedString(body.projectId);
    const defaultNamespaceId = optionalTrimmedString(body.defaultNamespaceId);
    const existing = await getProjectEnrollment(runtime.db, uid, workspaceId, projectKey);
    const mergedProjectId = projectId ?? existing?.projectId;
    const mergedNamespaceId = defaultNamespaceId ?? existing?.defaultNamespaceId;
    const mergedRemote = repoRemote ?? existing?.repoRemote;
    const mergedFingerprint = repoRootFingerprint ?? existing?.repoRootFingerprint;
    const enrollment = await upsertProjectEnrollment(runtime.db, {
      userId: uid,
      workspaceId,
      projectKey,
      source,
      ...(mergedProjectId ? { projectId: mergedProjectId } : {}),
      ...(mergedNamespaceId ? { defaultNamespaceId: mergedNamespaceId } : {}),
      ...(mergedRemote ? { repoRemote: mergedRemote } : {}),
      ...(mergedFingerprint ? { repoRootFingerprint: mergedFingerprint } : {}),
      ...(existing?.enrolledAt ? { enrolledAt: existing.enrolledAt } : {}),
    });
    return c.json({
      userId: enrollment.userId,
      workspaceId: enrollment.workspaceId,
      projectKey: enrollment.projectKey,
      ...(enrollment.projectId ? { projectId: enrollment.projectId } : {}),
      ...(enrollment.defaultNamespaceId ? { defaultNamespaceId: enrollment.defaultNamespaceId } : {}),
      ...(enrollment.repoRemote ? { repoRemote: enrollment.repoRemote } : {}),
      ...(enrollment.repoRootFingerprint ? { repoRootFingerprint: enrollment.repoRootFingerprint } : {}),
      source: enrollment.source,
      enrolledAt: enrollment.enrolledAt,
    });
  });

  // S-2 evidence ingestion (Rúnir-78sy.9, Archeion v2 Phase 0/3b). Leit's
  // collector pushes EvidenceRefs here for the 4 collector-blocked continuity
  // gap detectors. Auth: dedicated RUNIR_EVIDENCE_SECRET bearer, MAINTENANCE_
  // SECRET-class posture (fail-closed 401 even when unset — ratified Q4; this
  // secret must NOT double as MAINTENANCE_SECRET, which carries consolidation-
  // forcing + entity-injection powers the collector must not hold). Path is
  // exempted from the RUNIR_API_KEY middleware via PUBLIC_PATHS (auth.ts).
  //
  // The route keeps ONLY auth/HTTP-shape concerns; the ingestion policy
  // (item validation, F3/F7/F8, binding, upserts) lives in
  // src/lifecycle/evidence/evidence-ingest.ts (Codex P3 — mirrors the
  // /hooks/recall → orchestrateRecall thin-shell precedent below).
  //
  // LOGGING RULE: never log raw `ref` content or `excerpt` anywhere on this
  // path — logs may carry only counts, sourceType, sourceId, and ids.
  app.post("/hooks/evidence", async (c) => {
    const secret = process.env.RUNIR_EVIDENCE_SECRET;
    const auth = c.req.header("Authorization");
    if (!secret || auth !== `Bearer ${secret}`) {
      return c.json({ error: "unauthorized" }, 401);
    }
    const body = await c.req.json().catch(() => ({}));
    // Explicit pre-check: without this, resolveUserId falls back to
    // cfg.userId (the default tenant) whenever body.userId is undefined,
    // which the F1 rule requires this endpoint to reject instead of silently
    // applying. The pre-check rejects missing/blank userId BEFORE that
    // fallback can apply; the try/catch below still catches the
    // RUNIR_SINGLE_TENANT mismatch throw for an explicit-but-wrong userId.
    if (typeof body.userId !== "string" || !body.userId.trim()) {
      return c.json({ error: "userId is required" }, 400);
    }
    let uid: string;
    try {
      uid = resolveUserId(body.userId, cfg);
    } catch {
      return c.json({ error: "unauthorized" }, 400);
    }
    const projectKey = typeof body.projectKey === "string" && body.projectKey.trim() ? body.projectKey.trim() : undefined;
    if (!projectKey) return c.json({ error: "projectKey required" }, 400);
    if (!Array.isArray(body.evidence)) return c.json({ error: "evidence must be an array" }, 400);
    const EVIDENCE_MAX_ITEMS = 100;
    if (body.evidence.length > EVIDENCE_MAX_ITEMS) {
      return c.json({ error: `evidence exceeds max item cap (${EVIDENCE_MAX_ITEMS})` }, 400);
    }
    const workspaceId = canonicalizeWorkspaceId(typeof body.workspaceId === "string" ? body.workspaceId : undefined);
    const requestProjectId = typeof body.projectId === "string" && body.projectId.trim() ? body.projectId.trim() : undefined;

    const enrollment = await getProjectEnrollment(runtime.db, uid, workspaceId, projectKey);
    if (!enrollment) {
      return c.json({ error: "project is not enrolled" }, 422);
    }

    const result = await ingestEvidenceBatch(runtime.db, console.warn, {
      userId: uid,
      workspaceId,
      projectKey,
      enrollment,
      requestProjectId,
      evidence: body.evidence as unknown[],
    });
    return c.json(result);
  });

  app.post("/hooks/maintenance", async (c) => {
    const secret = process.env.MAINTENANCE_SECRET;
    const auth = c.req.header("Authorization");
    if (!secret || auth !== `Bearer ${secret}`) {
      return c.json({ error: "unauthorized" }, 401);
    }
    const body = await c.req.json().catch(() => ({}));
    let uid: string;
    try { uid = resolveUserId(body.userId, cfg); } catch { return c.json({ error: "unauthorized" }, 400); }
    const requestedScopes = Array.isArray(body.scopes)
      ? body.scopes
      : body.scope
        ? [body.scope]
        : ["session", "user", "global"];
    const scopes = requestedScopes.filter((scope: unknown): scope is "session" | "user" | "global" =>
      scope === "session" || scope === "user" || scope === "global",
    );
    const apiKey = resolveCaptureApiKey(cfg);
    if (!apiKey) {
      return c.json({ error: "maintenance requires capture API key" }, 400);
    }
    const results = await Promise.all(
      scopes.map(async (scope: "session" | "user" | "global") => ({
        scope,
        ...(await retainWork(runConsolidationForScope(
          runtime.db,
          uid,
          scope,
          (text: string) => provider.embedDocument(text),
          bm25StatsCache,
          apiKey,
          console.warn,
        ))),
      })),
    );
    return c.json({ ok: true, userId: uid, table: "semiote", results });
  });

  app.post("/hooks/recall", async (c) => {
    const auth = getRequestAuth(c.req.raw);
    let scopedAuth = auth?.kind === "scoped" ? auth : undefined;
    // Guard the body parse like /hooks/session-end: malformed bodies degrade
    // to {} (→ empty prompt → the adaptive skip), and the object coercion
    // covers the JSON literal `null` / bare primitives which c.req.json()
    // RESOLVES rather than throws — never an unhandled throw → Hono 500.
    const parsedRecallBody = await c.req.json<unknown>().catch(() => undefined);
    const body = parsedRecallBody && typeof parsedRecallBody === "object" && !Array.isArray(parsedRecallBody)
      ? parsedRecallBody as Record<string, unknown>
      : {};
    let uid: string;
    if (scopedAuth) {
      const check = validateScopedRequestBody(scopedAuth, body);
      if (!check.ok) return c.json({ error: check.error }, check.status);
      scopedAuth = check.auth;
      uid = scopedAuth.userId;
    } else {
      try { uid = resolveUserId(body.userId, cfg); } catch { return c.json({ error: "unauthorized" }, 400); }
    }
    const { prompt } = body;
    if (prompt !== undefined && typeof prompt !== "string") {
      return c.json({ error: "prompt must be a string" }, 400);
    }

    // Orchestration extracted to src/recall/orchestrator/recall-orchestrator.ts
    // (Rúnir-qjn4.2). The route parses the body, resolves the user (the 400
    // unauthorized path stays here, pre-orchestration), then delegates and
    // serializes the returned body 1:1. `statusCode` carries the 403/500 error path.
    const result = await orchestrateRecall(
      {
        db: runtime.db,
        provider,
        overlayRegistry: runtime.overlayRegistry,
        cfg,
        debugLogger,
        retrievalStats,
        resolveActiveHexis,
      },
      { body, prompt: prompt ?? "", uid, scopedAuth, callerKind: "auto_hook" },
    );
    if (scopedAuth && !scopedAuth.checkActive()) {
      return c.json({ error: "forbidden" }, 403);
    }
    return result.statusCode ? c.json(result.body, result.statusCode) : c.json(result.body);
  });

  // Agent-steered THINK surface (Rúnir-b40x.6): explicit question → recall →
  // ONE gateway synthesis call under cite-or-gap hard rules → {answer,
  // claims, citations, gaps}. Empty retrieval returns an honest no-answer WITHOUT an
  // LLM call. Verbatim-content sensitivity: requires an EXPLICIT userId (same
  // rule as the trace endpoints). The ambient hooks stay raw-prepend; this
  // surface exists for deliberate deeper queries (see the runir-search skill).
  registerThinkRoute(app, {
    resolveUserId: (requestedUserId) => resolveUserId(requestedUserId, cfg),
    recall: ({ body, question, userId }) =>
      orchestrateRecall(
        {
          db: runtime.db,
          provider,
          overlayRegistry: runtime.overlayRegistry,
          cfg: { ...cfg, topK: Math.max(cfg.topK, THINK_RETRIEVAL_TOP_K) },
          debugLogger,
          retrievalStats,
          resolveActiveHexis,
        },
        {
          body: { ...body, prompt: question, hexisDebug: false, sourceExcerptsDisabled: true },
          prompt: question,
          uid: userId,
          callerKind: "deliberate",
        },
      ),
    resolveApiKey: () => resolveCaptureApiKey(cfg),
    resolveBaseUrl: () => resolveLlmBaseUrl(),
    resolveTimeoutMs: () => resolveLlmTimeoutMs(),
    persistSynthesis: ({ retrievalTraceId, metadata }) =>
      runtime.db.query(
        `UPDATE type::record('retrieval_trace', $traceId) SET synthesis = $synthesis;`,
        { traceId: retrievalTraceId, synthesis: metadata },
      ),
    warn: (message) => console.warn(message),
  });

  app.post("/hooks/feedback", async (c) => {
    // Guard the body parse like /hooks/session-end: malformed bodies degrade
    // to {} (→ the existing missing retrievalTraceId/answer 400), with object
    // coercion for the JSON literal `null` / bare primitives — never a 500.
    const parsedFeedbackBody = await c.req.json().catch(() => ({}));
    const body = parsedFeedbackBody && typeof parsedFeedbackBody === "object" ? parsedFeedbackBody : {};
    let uid: string;
    try { uid = resolveUserId(body.userId, cfg); } catch { return c.json({ error: "unauthorized" }, 400); }

    const retrievalTraceId = typeof body.retrievalTraceId === "string" ? body.retrievalTraceId : "";
      const answer = typeof body.answer === "string" ? body.answer : "";
    if (!retrievalTraceId || !answer.trim()) {
      return c.json({ error: "retrievalTraceId and answer are required" }, 400);
    }

    const trace = await getRetrievalTrace(runtime.db, retrievalTraceId, uid);
    if (!trace) {
      return c.json({ error: "retrieval trace not found" }, 404);
    }

    const rows = await getPrimaryMemoryRowsByIds(runtime.db, trace.items.map((item) => item.id), "semiote");
    const rowById = new Map(rows.map((row) => [extractId(row.id), row]));
    const correctedIds = new Set<string>(
      (Array.isArray(body.correctedIds) ? body.correctedIds : []).map((id: unknown) => String(id).replace(/^semiote:/, "")),
    );
    // Persist the model answer + feedback metadata onto the trace so the recall
    // receipt is complete (prompt -> recalled items -> answer -> corrections).
    // Single user-scoped UPDATE; last-write-wins on re-POST (sole writer of these fields).
    await patchRetrievalTraceAnswer(runtime.db, retrievalTraceId, uid, {
      answer,
      responseResolution: typeof body.responseResolution === "string" ? body.responseResolution : undefined,
      correctedIds: Array.from(correctedIds),
    });
    let evaluated = 0;
    const promotedIds = new Set<string>();

    for (const item of trace.items) {
      const normalizedId = item.id.replace(/^semiote:/, "");
      const row = rowById.get(normalizedId) ?? rowById.get(item.id);
      if (!row) continue;

      const payload = row.payload ?? {};
      const patch = applyUsefulnessFeedback({
        memoryText: String(payload.l2 ?? payload.data ?? ""),
        answer,
        responseResolution: body.responseResolution,
        corrected: correctedIds.has(normalizedId) || correctedIds.has(item.id),
        crossSession: Boolean(body.sessionId && trace.sessionId && body.sessionId !== trace.sessionId),
        previous: {
          usefulnessAlpha: Number(row.usefulness_alpha ?? payload.usefulnessAlpha ?? 0),
          usefulnessBeta: Number(row.usefulness_beta ?? payload.usefulnessBeta ?? 0),
          usefulnessScore: Number(row.usefulness_score ?? payload.usefulnessScore ?? payload.confidence ?? 0.5),
          retrievedCount: Number(row.retrieved_count ?? payload.retrievedCount ?? 0),
          usedCount: Number(row.used_count ?? payload.usedCount ?? 0),
          successfulUseCount: Number(row.successful_use_count ?? payload.successfulUseCount ?? 0),
          crossSessionUseCount: Number(row.cross_session_use_count ?? payload.crossSessionUseCount ?? 0),
          contradictionCount: Number(row.contradiction_count ?? payload.contradictionCount ?? 0),
          lastRetrievedAt: typeof row.last_retrieved_at === "string" ? row.last_retrieved_at : payload.lastRetrievedAt,
          lastUsedAt: typeof row.last_used_at === "string" ? row.last_used_at : payload.lastUsedAt,
          lastEvaluatedAt: typeof row.last_evaluated_at === "string" ? row.last_evaluated_at : payload.lastEvaluatedAt,
        },
        traceCreatedAt: trace.createdAt,
      });
      patch.hexisId = trace.hexisId;
      patch.hexisVersion = trace.hexisVersion;
      patch.hexisFit = item.hexisFit;
      patch.rankingExplanation = item.rankingExplanation;
      await patchSemioteUsefulness(runtime.db, normalizedId, patch);
      const promotion = await promoteSemioteToNoema(runtime.db, normalizedId);
      if (promotion.promoted && promotion.id) {
        promotedIds.add(promotion.id);
      }
      evaluated++;
    }

    return c.json({ success: true, evaluated, promoted: promotedIds.size, promotedIds: Array.from(promotedIds) });
  });

  // Memory Impact Viewer (A′): user-scoped read access to recall traces.
  // Trace data is the most sensitive projection (verbatim prompt + injected
  // context + model answer), so these endpoints require an EXPLICIT userId
  // rather than falling back to the configured default.
  app.get("/hooks/traces", async (c) => {
    const queryUserId = c.req.query("userId");
    if (queryUserId === undefined) return c.json({ error: "unauthorized" }, 400);
    let uid: string;
    try { uid = resolveUserId(queryUserId, cfg); } catch { return c.json({ error: "unauthorized" }, 400); }
    const limit = Math.min(Math.max(parseInt(c.req.query("limit") ?? "20", 10) || 20, 1), 200);
    try {
      const traces = await listRetrievalTraces(runtime.db, uid, limit);
      return c.json({ traces });
    } catch (err) {
      return c.json({ error: String(err) }, 500);
    }
  });

  app.get("/hooks/traces/:id", async (c) => {
    const queryUserId = c.req.query("userId");
    if (queryUserId === undefined) return c.json({ error: "unauthorized" }, 400);
    let uid: string;
    try { uid = resolveUserId(queryUserId, cfg); } catch { return c.json({ error: "unauthorized" }, 400); }
    const traceId = c.req.param("id").replace(/^retrieval_trace:/, "");
    if (!/^[A-Za-z0-9._-]{1,128}$/.test(traceId)) {
      return c.json({ error: "Invalid traceId format" }, 400);
    }
    try {
      const trace = await getRetrievalTrace(runtime.db, traceId, uid);
      if (!trace) return c.json({ error: "retrieval trace not found" }, 404);
      return c.json({ trace });
    } catch (err) {
      return c.json({ error: String(err) }, 500);
    }
  });

  // THIN human recall-quality label (A′). DELIBERATELY SEPARATE from
  // /hooks/feedback: that endpoint requires a non-empty answer and reinforces
  // per-memory usefulness via lexical overlap; this one records the human's
  // clean verdict on the recall (helped|hurt|unused|missing|stale + note) onto
  // the trace and NEVER enters the usefulness loop. Same explicit-userId
  // posture as the trace reads (the trace is the sensitive projection).
  app.post("/hooks/traces/:id/rate", async (c) => {
    const body = await c.req.json().catch(() => ({} as Record<string, unknown>));
    if (body.userId === undefined) return c.json({ error: "unauthorized" }, 400);
    let uid: string;
    try { uid = resolveUserId(body.userId, cfg); } catch { return c.json({ error: "unauthorized" }, 400); }

    const rating = typeof body.rating === "string" ? body.rating : "";
    if (!TRACE_RATINGS.includes(rating as TraceRating)) {
      return c.json({ error: `rating must be one of: ${TRACE_RATINGS.join(", ")}` }, 400);
    }
    const traceId = c.req.param("id").replace(/^retrieval_trace:/, "");
    if (!/^[A-Za-z0-9._-]{1,128}$/.test(traceId)) {
      return c.json({ error: "Invalid traceId format" }, 400);
    }
    const note = typeof body.note === "string" ? body.note.trim() || undefined : undefined;

    try {
      const trace = await getRetrievalTrace(runtime.db, traceId, uid);
      if (!trace) return c.json({ error: "retrieval trace not found" }, 404);
      await patchRetrievalTraceRating(runtime.db, traceId, uid, { rating: rating as TraceRating, note });
      return c.json({ success: true, id: traceId, rating, rated: true });
    } catch (err) {
      return c.json({ error: String(err) }, 500);
    }
  });

  app.post("/hooks/capture", async (c) => {
    const auth = getRequestAuth(c.req.raw);
    let scopedAuth = auth?.kind === "scoped" ? auth : undefined;
    const timer = createCaptureTimer();
    // Guard the body parse like /hooks/session-end: malformed bodies degrade
    // to {} (→ the "no messages" skip), with object coercion for the JSON
    // literal `null` / bare primitives — never an unhandled throw → Hono 500.
    const parsedCaptureBody = await c.req.json().catch(() => ({}));
    const body = parsedCaptureBody && typeof parsedCaptureBody === "object" && !Array.isArray(parsedCaptureBody)
      ? parsedCaptureBody
      : {};
    timer.mark("parse_body");
    const isCaptureDebug = !scopedAuth && (process.env.RUNIR_DEBUG === "1" || body.hexisDebug === true || body.captureDebug === true);
    const includeCaptureTimings = !scopedAuth && (isCaptureDebug || body.captureTimingDebug === true);
    const debugTimings = () => (includeCaptureTimings ? { _debug: { timings: timer.snapshot() } } : {});
    const redactionDrop = () => {
      recordPipelineDrop("capture", "batch", "redaction_assertion_failed", cfg.extractModel ?? "unknown");
      console.warn("runir-capture: redaction_assertion_failed");
      return c.json({ skipped: false, reason: "redaction_assertion_failed", factsFound: 0,
        outcomes: { create: 0, skip: 0, "merge-update": 0, supersede: 0 }, units: [],
        rejections: { suppressed: 0, rejected_short: 0, rejected_noise: 0 } });
    };
    let uid: string;
    if (scopedAuth) {
      const check = validateScopedRequestBody(scopedAuth, body as Record<string, unknown>);
      if (!check.ok || !check.auth.project) return c.json({ error: "forbidden" }, 403);
      scopedAuth = check.auth;
      uid = scopedAuth.userId;
    } else {
      try { uid = resolveUserId(body.userId, cfg); } catch { return c.json({ error: "unauthorized" }, 400); }
    }
    const messages = body.messages ?? [];
    const capturePath = resolveAttrField(body.path, "RUNIR_SCOPE_PATH");
    const captureClient = scopedAuth ? scopedAuth.client : resolveAttrField(body.client, "RUNIR_SCOPE_CLIENT");
    // G004: accept optional sessionTimestamp from clients (e.g. LoCoMo eval driver)
    // so the extractor anchors relative dates against the conversation's actual
    // wall-clock instead of "now". Falls back to new Date() when absent.
    // IMPORTANT: this timestamp is the source-conversation temporal anchor for
    // extraction only. It must NOT become the stored memory's created_at — the
    // retrieval layer's recency leg depends on operational write time.
    const clientSessionTimestamp = resolveSessionTimestamp(body.sessionTimestamp);
    timer.mark("resolve_request_context");
    if (messages.length === 0) return c.json({ skipped: true, reason: "no messages", ...debugTimings() });

    let releaseCaptureTurns: (() => void) | undefined;
    let extractionCompletionTurns: SourceTurn[] = [];
    let reservedCaptureTurns: SourceTurn[] = [];
    let captureCommitted = false;
    const alreadyExtractedIndices = new Set<number>();
    const contextExcluded = new Set<number>();
    const repeatedIds = new Set<string>();
    try {
      const contextIdentity = scopedAuth
        ? buildScopedCanonicalContext(scopedAuth, body.sessionId, capturePath)
        : resolveBodyCanonicalContext(body, uid, capturePath, body.sessionId);
      timer.mark("resolve_identity");
      const captureReceiptRequested = body.captureReceipt === true;
      let runirSession: RunirSessionRecord | undefined;
      let activeHexis: HexisState | null | undefined;
      const formatted = normalizeCaptureMessages(messages);
      if (formatted.length === 0) return c.json({ skipped: true, reason: "no normalizable messages", ...debugTimings() });
      let safeFormatted: typeof formatted;
      const sourceProofs = new Map<number, ReturnType<typeof redactSourceTurnWithProof>["proof"]>();
      try { safeFormatted = formatted.map((message, index) => {
        const redacted = redactSourceTurnWithProof(message.content);
        sourceProofs.set(index, redacted.proof);
        return { ...message, content: redacted.text };
      }); }
      catch { return redactionDrop(); }
      if (scopedAuth && !scopedAuth.checkActive()) return c.json({ error: "forbidden" }, 403);
      if (!captureReceiptRequested) {
        runirSession = await resolveBodyRunirSession(body, uid, contextIdentity, capturePath, body.sessionId, scopedAuth?.client);
        activeHexis = await resolveBodyHexisContext(body, uid, capturePath, body.sessionId, {
          scopedProject: scopedAuth?.project ?? undefined,
        });
        timer.mark("resolve_session_hexis");
      }
      const retrievalTraceId = typeof body.retrievalTraceId === "string" && body.retrievalTraceId.trim()
        ? (captureReceiptRequested ? body.retrievalTraceId : body.retrievalTraceId.trim())
        : undefined;
      const memoryIds = captureReceiptRequested
        ? parseCaptureReceiptMemoryIds(body.memoryIds)
        : undefined;
      if (captureReceiptRequested && memoryIds === undefined) {
        return c.json({ error: "capture receipt requires memoryIds as a non-empty string array", ...debugTimings() }, 400);
      }
      // Preserve the legacy path's original session/Hexis-before-accrual/context
      // ordering. Receipt mode defers these persistent resolvers until binding.
      if (!captureReceiptRequested) {
        fireUsefulnessAccrual({ userId: uid, sessionId: body.sessionId, messages: safeFormatted });
        timer.mark("normalize_and_schedule_usefulness");
      }
      const captureContextPacket = await buildCaptureContextPacket({
        db: runtime.db,
        userId: uid,
        identity: contextIdentity,
        retrievalTraceId,
        onTiming: (name, durationMs) => timer.markNested("build_capture_context", name, durationMs),
      });
      timer.mark("build_capture_context");
      let validatedCaptureReceipt: ValidatedCaptureReceipt | undefined;
      if (captureReceiptRequested) {
        if (captureContextPacket.debug.identityMatchedFootprint === false) {
          throw new CaptureReceiptRequestError("capture receipt context identity mismatch", 409);
        }
        validatedCaptureReceipt = await validateCaptureTraceReceipt({
          userId: uid,
          retrievalTraceId,
          sessionId: typeof body.sessionId === "string" ? body.sessionId : undefined,
          memoryIds: memoryIds ?? [],
          messages: Array.isArray(messages) ? messages : [],
          client: captureClient,
          path: capturePath,
          requiredProjectKey: scopedAuth?.project ?? undefined,
        });
        // Validation must precede every mutating capture side effect. Keep the
        // established fire-and-forget accrual behavior once the receipt binds.
        fireUsefulnessAccrual({ userId: uid, sessionId: body.sessionId, messages: safeFormatted });
        timer.mark("validate_receipt_and_schedule_usefulness");
      }

      if (captureReceiptRequested) {
        if (scopedAuth && !scopedAuth.checkActive()) return c.json({ error: "forbidden" }, 403);
        // Session and Hexis resolution may persist state. Receipt-enabled
        // requests must establish their exact binding first.
        runirSession = await resolveBodyRunirSession(body, uid, contextIdentity, capturePath, body.sessionId, scopedAuth?.client);
        activeHexis = await resolveBodyHexisContext(body, uid, capturePath, body.sessionId, {
          scopedProject: scopedAuth?.project ?? undefined,
        });
        timer.mark("resolve_session_hexis");
      }
      if (!runirSession || activeHexis === undefined) {
        throw new Error("capture context resolution did not complete");
      }

      // The source store is independent of extraction and of every early
      // capture exit below. Receipt binding has already completed here.
      const sourceSessionId = typeof body.sessionId === "string" && body.sessionId
        ? (scopedAuth?.project ? `${scopedAuth.project}::${body.sessionId}` : body.sessionId)
        : runirSession.id;
      const sourceTurnsByMessage = new Map<number, { turn: SourceTurn; available: boolean }>();
      let compressedWithIndices = sourceStoreEnabled()
        ? compressMessagesWithIndices(formatted, cfg.extractMaxChars) : undefined;
      if (sourceStoreEnabled()) {
        let keyAllowed = false;
        const hmacKey = process.env.RUNIR_SOURCE_HMAC_KEY ?? "";
        const fingerprintStart = performance.now();
        try {
          await assertSourceKeyFingerprint(runtime.db, sourceKeyFingerprint(hmacKey));
          keyAllowed = true;
        } catch (error) {
          if (error instanceof SourceKeyMismatchError) recordSourceKeyRefusal(error, cfg.extractModel ?? "unknown");
          else recordPipelineDrop("capture", "element", "source_spool_unavailable", cfg.extractModel ?? "unknown");
        }
        if (keyAllowed) {
        const prepareStart = performance.now();
        const rawEligible = (Array.isArray(messages) ? messages : [])
          .filter((message: unknown) => normalizeCaptureMessages([message]).length === 1) as Array<Record<string, unknown>>;
        const prepared: Array<{ index: number; turn: SourceTurn }> = [];
        for (let index = 0; index < safeFormatted.length; index++) {
          const message = safeFormatted[index]!;
          const raw = rawEligible[index] ?? {};
          try {
            if (Array.isArray(raw.content) && raw.content.some((part: unknown) =>
              !part || typeof part !== "object" || (part as Record<string, unknown>).type !== "text")) {
              throw new Error("non-text source block");
            }
            const turn = prepareSourceTurn({
              userId: uid,
              client: captureClient ?? "unknown",
              sessionId: sourceSessionId,
              sessionEpoch: typeof raw.sessionEpoch === "string" ? raw.sessionEpoch : undefined,
              turnKey: typeof raw.turnKey === "string" ? raw.turnKey : undefined,
              turnIndex: Number.isSafeInteger(raw.turnIndex) ? raw.turnIndex as number : undefined,
              role: message.role as "user" | "assistant",
              content: message.content,
              redactionProof: sourceProofs.get(index),
              occurredAt: typeof raw.timestamp === "string" && !Number.isNaN(Date.parse(raw.timestamp))
                ? new Date(raw.timestamp).toISOString() : new Date().toISOString(),
              scope: "user",
              projectKey: contextIdentity.projectKey,
              path: capturePath ?? undefined,
            }, hmacKey);
            prepared.push({ index, turn });
          } catch {
            recordPipelineDrop("capture", "element", "source_spool_unavailable", cfg.extractModel ?? "unknown");
          }
        }
        const prepareMs = performance.now() - prepareStart;
        const seenStart = performance.now();
        await sourceTurnSpool.seedKnownIds(async () => {
          const rows = (await runtime.db.query<{
            id: unknown; user_id?: string; content_hmac?: string; key_fingerprint?: string }>(
            "SELECT id, user_id, content_hmac, key_fingerprint FROM session_turn;"))[0] ?? [];
          return rows.map((row) => ({ id: extractId(row.id), userId: row.user_id,
            hmac: row.content_hmac, keyFingerprint: row.key_fingerprint }));
        });
        // Serialize identical prompts even when concurrent runs use different turn IDs.
        releaseCaptureTurns = await lockCaptureTurns(prepared.flatMap(({ turn }) =>
          userExtractionProject(turn)
            ? [turn.id, JSON.stringify([turn.userId, turn.projectKey, turn.contentHmac])] : [turn.id]));
        const candidates = await sourceTurnSpool.seenCandidates(prepared.map(({ turn }) => turn));
        const unresolved = prepared.filter((_, index) => candidates[index]?.known && !candidates[index]?.extracted);
        const rows = unresolved.length ? (await runtime.db.query<{
          id: unknown; user_id?: string; content_hmac?: string; key_fingerprint?: string }>(
          "SELECT id, user_id, content_hmac, key_fingerprint FROM $recordIds;",
          { recordIds: [...new Set(unresolved.map(({ turn }) => turn.id))]
            .map((id) => new RecordId("session_turn", id)) },
        ))[0] ?? [] : [];
        const stored = new Map(rows.map((row) => [extractId(row.id), row]));
        const seen = prepared.map(({ index, turn }, position) => {
          const row = stored.get(turn.id);
          const conflict = row && (row.user_id !== turn.userId || !row.content_hmac
            || row.content_hmac !== turn.contentHmac || row.key_fingerprint !== turn.keyFingerprint);
          if (conflict) return false;
          if (candidates[position]?.forgotten && !row) {
            alreadyExtractedIndices.add(index);
            contextExcluded.add(index);
            return true;
          }
          // A fresh copy still needs a source record. Unlike the same native
          // opener of a growing exchange, it must not re-enter as context.
          if (candidates[position]?.repeated) {
            alreadyExtractedIndices.add(index);
            contextExcluded.add(index);
            if (!candidates[position]?.extracted) repeatedIds.add(turn.id);
            return candidates[position]?.extracted ?? false;
          }
          if (turn.identityQuality === "content_only") return false;
          const complete = candidates[position]?.extracted ?? false;
          if (complete) alreadyExtractedIndices.add(index);
          return complete;
        });
        const unseen = prepared.filter((_, index) => !seen[index]);
        const seenMs = performance.now() - seenStart;
        // A client whose request timed out posts its backlog again with the next
        // turn. Completed turns must not reach a paid model a second time.
        if (alreadyExtractedIndices.size > 0) {
          // Context is cut from redacted text: a cut could split a secret.
          compressedWithIndices = compressIncompleteMessages(
            formatted.map((message, index) => alreadyExtractedIndices.has(index) ? safeFormatted[index]! : message),
            alreadyExtractedIndices, contextExcluded, cfg.extractMaxChars);
        }
        const retainedIndices = new Set(compressedWithIndices?.map(({ originalIndex }) => originalIndex) ?? []);
        const retainedIncomplete = unseen.some(({ index }) => retainedIndices.has(index));
        if (!retainedIncomplete && prepared.length === safeFormatted.length) {
          if (unseen.length) {
            const held = await sourceTurnSpool.reserveCapture(unseen.map(({ turn }) => turn));
            reservedCaptureTurns = unseen.filter((_, index) => held.accepted[index]).map(({ turn }) => turn);
            await sourceTurnSpool.commitCapture(reservedCaptureTurns,
              reservedCaptureTurns.filter((turn) => repeatedIds.has(turn.id)), repeatedIds);
            captureCommitted = true;
            scheduleSourceDrain();
          }
          if (process.env.RUNIR_TEST_MODE === "1") sourceStoreTimings.push({ fingerprintMs: prepareStart - fingerprintStart, prepareMs, seenMs, appendMs: 0 });
          if (validatedCaptureReceipt) await persistCaptureTraceReceipt(uid, validatedCaptureReceipt);
          // Legacy clients expect the outcomes payload even on a content-only repeat.
          return c.json(validatedCaptureReceipt || candidates.some((candidate, i) =>
            candidate.repeated && prepared[i]?.turn.identityQuality === "content_only")
            ? { skipped: false, factsFound: 0, outcomes: { create: 0, skip: 0, "merge-update": 0, supersede: 0 },
              units: [], rejections: { suppressed: 0, rejected_short: 0, rejected_noise: 0 }, ...debugTimings() }
            : { skipped: true, reason: "already captured", seen: seen.length, ...debugTimings() });
        }
        const appendStart = performance.now();
        const appended = await sourceTurnSpool.reserveCapture(unseen.map((entry) => entry.turn));
        reservedCaptureTurns = unseen.filter((_, index) => appended.accepted[index]).map(({ turn }) => turn);
        extractionCompletionTurns = unseen.filter(({ index, turn }, position) => appended.accepted[position]
          && (repeatedIds.has(turn.id) || retainedIndices.has(index))
          && (turn.identityQuality !== "content_only" || userExtractionProject(turn))).map(({ turn }) => turn);
        if (process.env.RUNIR_TEST_MODE === "1") sourceStoreTimings.push({
          fingerprintMs: prepareStart - fingerprintStart, prepareMs, seenMs,
          appendMs: performance.now() - appendStart,
        });
        for (let i = 0; i < unseen.length; i++) {
          const { index, turn } = unseen[i]!;
          const available = appended.accepted[i] ?? false;
          if (!available) recordPipelineDrop("capture", "element", "source_spool_unavailable", cfg.extractModel ?? "unknown");
          sourceTurnsByMessage.set(index, { turn, available });
        }
        for (const { index, turn } of prepared.filter((_, position) => seen[position]))
          sourceTurnsByMessage.set(index, { turn, available: true });
        }
      }

      const salience = await scoreSessionSalience(
        runtime.db,
        safeFormatted,
        safeFormatted.map((m) => m.content).join("\n"),
        { userId: uid, scope: "user", sessionKey: body.sessionId ?? "default", provider },
      );
      debugLogger.salience({
        session: body.sessionId ?? "default",
        score: salience.score,
        hardOverride: salience.hardOverride,
        reason: salience.reason,
      });
      timer.mark("score_salience");

      const compressed = compressedWithIndices
        ? compressedWithIndices.map(({ message }) => message)
        : compressMessages(formatted, cfg.extractMaxChars);
      const apiKey = resolveCaptureApiKey(cfg);
      // Fixture-mode only: prefer a PER-REQUEST body field (so the product-eval
      // lane can drive distinct facts per session — the process-global env blob
      // cannot disambiguate sessions) and fall back to the process env when the
      // body field is absent (existing live ingestion-harness scenarios). The
      // gate stays isHarnessFixtureMode() so production ignores the body field.
      const captureFixtureFacts = isHarnessFixtureMode()
        ? (readHarnessJsonArrayValue<RawExtractedFact>(body.captureFixtureFacts)
            ?? readHarnessJsonArrayEnv<RawExtractedFact>("RUNIR_TEST_CAPTURE_FACTS_JSON"))
        : undefined;
      timer.mark("compress_and_gate_api_key");
      if (!apiKey && !captureFixtureFacts) return c.json({ skipped: true, reason: "no capture API key", retryable: true, ...debugTimings() }, 503);

      if (!salience.hardOverride && salience.score < 0.25 && noiseBank.initialized) {
        let isNoise = false;
        try {
          const fullText = safeFormatted.map((m) => m.content).join("\n");
          const inputEmbedding = await provider.embedDocument(fullText);
          isNoise = noiseBank.isNoise(inputEmbedding);
        } catch {}
        timer.mark("noise_bank_filter");
        if (isNoise) {
          await sourceTurnSpool.commitCapture(reservedCaptureTurns, []);
          captureCommitted = true;
          scheduleSourceDrain();
          return c.json({ skipped: true, reason: "noise-bank", ...debugTimings() });
        }
      }

      const pendingRejections: Array<{ reason: string; candidateText: string; confidence: number }> = [];
      const onReject = (raw: { l2: string; confidence: number }, reason: string) => {
        let candidateText: string;
        try { candidateText = redactFactText(raw.l2); }
        catch { recordPipelineDrop("capture", "element", "redaction_assertion_failed", cfg.extractModel ?? "unknown"); return; }
        pendingRejections.push({ reason, candidateText, confidence: raw.confidence });
      };
      if (process.env.RUNIR_TEST_MODE === "1") {
        captureExtractionInvocations++;
        captureExtractionInputSizes.push(compressed.length);
      }
      const extractedRawFacts = captureFixtureFacts !== undefined
        ? postProcessExtractedFacts(captureFixtureFacts, compressed,
          clientSessionTimestamp ?? new Date().toISOString(), onReject, "fixture", undefined, true)
        : await extractMemories(
        compressed,
        resolveCapturePrompt(cfg.customPrompt),
        apiKey,
        clientSessionTimestamp ?? new Date().toISOString(),
        onReject,
        {
          timeoutMs: cfg.extractTimeoutMs,
          model: cfg.extractModel,
          strict: true,
          onTiming: (name, durationMs) => timer.markNested("extract_memories", name, durationMs),
        },
      );
      timer.mark("extract_memories");
      let rawFacts: ExtractedFact[];
      const sourceIndexByFact = new Map<ExtractedFact, number>();
      // A user turn and its following assistant turns form one exchange. A
      // held assistant release keeps facts from that exchange eligible.
      const exchangeStartByIndex: number[] = [];
      let exchangeStart = 0;
      for (let index = 0; index < formatted.length; index++) {
        if (formatted[index]?.role === "user") exchangeStart = index;
        exchangeStartByIndex[index] = exchangeStart;
      }
      const exchangeFullyExtracted = (originalIndex: number): boolean => {
        const start = exchangeStartByIndex[originalIndex];
        if (start === undefined) return false;
        for (let index = start; index < formatted.length && exchangeStartByIndex[index] === start; index++) {
          if (!alreadyExtractedIndices.has(index)) return false;
        }
        return true;
      };
      try { rawFacts = extractedRawFacts.filter((fact) => {
        if (fact.sourceTurnIndex === undefined) {
          countSourceLink("factsWithoutValidSourceIndex");
          return true;
        }
        countSourceLink("factsWithValidSourceIndex");
        const originalIndex = compressedWithIndices?.[fact.sourceTurnIndex]?.originalIndex;
        const drop = originalIndex !== undefined && alreadyExtractedIndices.has(originalIndex)
          && exchangeFullyExtracted(originalIndex);
        if (drop) countSourceLink("completedTurnDrops");
        return !drop;
      }).map((fact) => {
        const normalized = normalizeExtractedFact(redactFact(fact));
        if (fact.sourceTurnIndex !== undefined)
          sourceIndexByFact.set(normalized, fact.sourceTurnIndex);
        return normalized;
      }); }
      catch {
        await sourceTurnSpool.commitCapture(reservedCaptureTurns, []);
        captureCommitted = true;
        scheduleSourceDrain();
        return redactionDrop();
      }
      for (const rejection of pendingRejections) {
        void logRejection(runtime.db, { ...rejection, sessionId: body.sessionId, userId: uid });
      }

      const outcomes: Record<string, number> = { create: 0, skip: 0, "merge-update": 0, supersede: 0 };
      const rejections: { suppressed: number; rejected_short: number; rejected_noise: number } = {
        suppressed: 0,
        rejected_short: 0,
        rejected_noise: 0,
      };

      if (rawFacts.length === 0) {
        if (validatedCaptureReceipt) {
          await persistCaptureTraceReceipt(uid, validatedCaptureReceipt);
          timer.mark("persist_capture_receipt");
        }
        if (noiseBank.initialized && !salience.hardOverride && salience.score < 0.25) {
          try {
            const fullText = safeFormatted.map((m) => m.content).join("\n");
            const inputEmbedding = await provider.embedDocument(fullText);
            noiseBank.learn(inputEmbedding);
          } catch {}
        }
        timer.mark("handle_empty_facts");
        await sourceTurnSpool.commitCapture(reservedCaptureTurns, extractionCompletionTurns, repeatedIds);
        captureCommitted = true;
        scheduleSourceDrain();
        return c.json({ skipped: false, factsFound: 0, outcomes, units: [], rejections, ...debugTimings() });
      }

      const facts = await batchDedupFacts(rawFacts, (text: string) => provider.embedDocument(text));
      timer.mark("dedup_fact_embeddings");
      let suppressedShownRementionCount = 0;
      let createdDerivedFromCount = 0;
      let filteredFacts = facts;
      let shownRows: any[] = [];
      if (captureContextPacket.retrieval_footprint?.shownMemoryIds.length) {
        shownRows = await getPrimaryMemoryRowsByIds(
          runtime.db,
          captureContextPacket.retrieval_footprint.shownMemoryIds,
          "semiote",
        );
        const shownTexts = new Set<string>();
        for (const row of shownRows) {
          const payload = row?.payload ?? {};
          const text = normalizeComparisonText(payload.l2 ?? payload.data ?? "");
          if (text) shownTexts.add(text);
        }
        filteredFacts = facts.filter((fact) => {
          const isShownRemention = shownTexts.has(normalizeComparisonText(fact.l2));
          if (isShownRemention) {
            suppressedShownRementionCount += 1;
            rejections.suppressed += 1;
            return false;
          }
          return true;
        });
      }
      timer.mark("filter_shown_rementions");
      const rawMessageTimestamps = (Array.isArray(messages) ? messages : [])
        .map((message: any) => {
          const value = typeof message?.timestamp === "string" ? message.timestamp : undefined;
          return value && !Number.isNaN(Date.parse(value)) ? new Date(value).toISOString() : undefined;
        })
        .filter((value): value is string => Boolean(value));
      const batchTimestamp = rawMessageTimestamps.at(-1) ?? new Date().toISOString();
      const perFactResults: Array<{ fact: typeof facts[0]; outcome: string; timestamp: string; order: number; memoryId: string | null }> = [];
      for (const fact of filteredFacts) {
        if (fact.l2.trim().length < 10) {
          rejections.rejected_short += 1;
          continue;
        }
        if (isNoisyFact(fact.l2)) {
          rejections.rejected_noise += 1;
          console.warn("memory-hybrid: noise filter rejected fact");
          logRejection(runtime.db, {
            reason: "noise-filter",
            candidateText: fact.l2,
            confidence: fact.confidence,
            sessionId: body.sessionId,
            userId: uid,
          }).catch(() => {});
          continue;
        }
        const captureRecordedAt = new Date().toISOString();
        const captureOrigin = resolveSemioteOriginContext({
          identity: contextIdentity,
          sourceKind: "capture",
          writeSource: "capture",
          retrievalTraceId,
          runirSessionId: runirSession.id,
          nativeSessionId: body.sessionId,
          sessionId: body.sessionId,
          path: capturePath ?? undefined,
          client: captureClient ?? undefined,
          extraction: {
            mode: "capture",
            model: cfg.extractModel,
            capturedAt: captureRecordedAt,
          },
        });
        const hexisScore = scoreFactHexis({
          text: fact.l2,
          tags: fact.tags,
          memoryRole: classifyRecallMemoryKind({ id: "hexis-capture", text: fact.l2, score: 1 }) as MemoryRole,
          path: captureOrigin.path,
          category: fact.category,
          hexis: activeHexis,
        });
        if (scopedAuth && !scopedAuth.checkActive()) {
          return c.json({ error: "forbidden" }, 403);
        }
        const result = await writeWithArbitration({
          text: fact.l2,
          userId: uid,
          metadata: deriveContinuityMetadata(
            fact.l2,
            factMetadata(fact, captureOrigin.path, captureOrigin.client),
            captureRecordedAt,
          ),
          scope: "user",
          sessionId: captureOrigin.sessionId,
          source: "agent_end",
          writeSource: "capture",
          targetTable: PRIMARY_MEMORY_TABLE,
          hexis: activeHexis,
          hexisFit: hexisScore.fit,
          rankingExplanation: hexisScore.explanation,
          semioteProvenance: captureOrigin.provenance,
          ...(scopedAuth ? { projectKey: scopedAuth.project } : {}),
        });
        if (sourceStoreEnabled() && result.memoryId) {
          const sourceIndex = sourceIndexByFact.get(fact);
          const originalIndex = sourceIndex === undefined
            ? -1 : compressedWithIndices?.[sourceIndex]?.originalIndex ?? -1;
          const source = sourceTurnsByMessage.get(originalIndex);
          try {
            if (source) {
              await markFactSourceLink(runtime.db, result.memoryId, uid, source.turn,
                source.available ? "pending" : "unavailable", result.outcome === "skip");
              countSourceLink(source.available ? "linksPending" : "linksUnavailable");
              if (source.available) void retainWork(reconcileSourceTurnLinks(runtime.db, source.turn)).catch(() => undefined);
            } else if (sourceIndex !== undefined && result.outcome !== "skip") {
              await markFactSourceLink(runtime.db, result.memoryId, uid, undefined, "unavailable");
              countSourceLink("linksUnavailable");
            }
          } catch (error) {
            if (error instanceof SourceKeyMismatchError) recordSourceKeyRefusal(error, cfg.extractModel ?? "unknown");
            else recordPipelineDrop("capture", "element", "source_link_unavailable", cfg.extractModel ?? "unknown");
          }
        }
        outcomes[result.outcome] = (outcomes[result.outcome] ?? 0) + 1;
        const derivedFromSourceId = selectDerivedFromSourceId({
          shownRows,
          fact,
          resultMemoryId: result.memoryId,
          outcome: result.outcome,
        });
        if (derivedFromSourceId && retrievalTraceId) {
          await upsertSemioteRelation(runtime.db, {
            in: result.memoryId!,
            out: derivedFromSourceId,
            kind: "derived_from",
            userId: uid,
            scope: "user",
            sessionId: body.sessionId,
            path: capturePath ?? undefined,
            retrievalTraceId,
            sourceWrite: "capture",
            provenance: "capture-grounded",
          });
          createdDerivedFromCount += 1;
        }
        const order = perFactResults.length;
        perFactResults.push({
          fact,
          outcome: result.outcome,
          timestamp: batchTimestamp,
          order,
          memoryId: result.memoryId ?? null,
        });
      }
      timer.mark("write_arbitration");

      // Finish the summary write before a caller can Forget the returned fact IDs.
      const warmingFacts: WarmingFact[] = perFactResults.map(({ fact, outcome, timestamp, order, memoryId }) => ({
        memoryId: memoryId ?? undefined,
        text: fact.l2,
        category: fact.category,
        confidence: fact.confidence,
        outcome,
        timestamp,
        order,
      }));
      // Only warm project_state from slices that are likely to represent a single turn.
      // Retry-with-accumulation can mix older and newer turns in one batch, and capture
      // extraction does not attribute facts back to specific source messages yet.
      if (warmingFacts.length > 0 && formatted.length <= 2) {
        const existingProjectState = scopedAuth && scopedAuth.project
          ? await getProjectStateByProjectKey(runtime.db, uid, scopedAuth.project)
          : await getProjectState(runtime.db, uid, capturePath ?? undefined, contextIdentity.projectKey);
        const warmedProjectState = buildWarmedProjectState({
          existing: existingProjectState,
          facts: warmingFacts,
          userId: uid,
          projectKey: contextIdentity.projectKey,
          path: capturePath ?? undefined,
          sessionId: sourceSessionId,
        });
        if (warmedProjectState) {
          await upsertProjectState(runtime.db, warmedProjectState)
            .catch(() => console.warn("runir-service: capture warming upsertProjectState failed"));
        }
      }
      timer.mark("project_state_warming");

      const entityLinkArgs = {
        // Only what extraction saw: bounded by extractMaxChars, without completed turns.
        formatted: compressedWithIndices
          ? compressedWithIndices.map(({ message, originalIndex }) =>
            alreadyExtractedIndices.has(originalIndex) ? message : safeFormatted[originalIndex]!)
          : compressMessages(safeFormatted, cfg.extractMaxChars),
        apiKey,
        sessionKey: body.sessionId ?? "default",
        userId: uid,
        sessionTimestamp: clientSessionTimestamp ?? new Date().toISOString(),
        factRecordPairs: perFactResults
          .filter((result): result is typeof result & { memoryId: string } => typeof result.memoryId === "string")
          .map((result) => ({
            text: result.fact.l2,
            confidence: result.fact.confidence,
            replacementMemoryId: result.memoryId,
          })),
        sourceProject: scopedAuth?.project ?? ((cfg as any).sourceProject ?? "runir"),
      };
      let captureEntityLinks: Awaited<ReturnType<typeof linkExtractedEntitiesToFacts>> = { mentions: 0, links: 0 };
      if (isCaptureDebug) {
        captureEntityLinks = await linkExtractedEntitiesToFacts(entityLinkArgs);
      } else {
        void retainWork(linkExtractedEntitiesToFacts(entityLinkArgs)).catch(() =>
          console.warn("runir-service: capture entity linking failed (background)"),
        );
      }
      timer.mark(isCaptureDebug ? "entity_linking" : "schedule_entity_linking");
      const units = perFactResults.map((r) => ({
        id: r.memoryId,
        content: r.fact.l2,
        outcome: r.outcome,
        confidence: r.fact.confidence,
        category: r.fact.category,
        timestamp: r.timestamp,
      }));
      if (scopedAuth && !scopedAuth.checkActive()) {
        return c.json({ error: "forbidden" }, 403);
      }
      if (validatedCaptureReceipt) {
        await persistCaptureTraceReceipt(uid, validatedCaptureReceipt);
        timer.mark("persist_capture_receipt");
      }
      await sourceTurnSpool.commitCapture(reservedCaptureTurns, extractionCompletionTurns, repeatedIds);
      captureCommitted = true;
      scheduleSourceDrain();
      timer.mark("build_response_payload");
      if (scopedAuth && !scopedAuth.checkActive()) {
        return c.json({ error: "forbidden" }, 403);
      }
      return c.json({
        skipped: false,
        factsFound: facts.length,
        outcomes,
        units,
        rejections,
        ...(includeCaptureTimings ? {
          _debug: {
            timings: timer.snapshot(),
            ...(isCaptureDebug ? {
              retrievalTraceId: retrievalTraceId ?? null,
              captureContext: captureContextPacket.debug,
              suppressedShownRementionCount,
              createdDerivedFromCount,
              entityLinks: captureEntityLinks,
              runirSession: {
                id: runirSession.id,
                projectIdentitySource: runirSession.projectIdentitySource,
                status: runirSession.status,
                closeReason: runirSession.closeReason ?? null,
              },
            } : {}),
          },
        } : {}),
      });
    } catch (err) {
      if (err instanceof ExtractionFailure) {
        return c.json({ error: err.message, retryable: true }, 503);
      }
      if (err instanceof CaptureReceiptRequestError) {
        return c.json({ error: err.message, ...debugTimings() }, err.status);
      }
      const error = err instanceof Error ? err : new Error("Unknown capture error");
      console.error(`runir-service: capture failed: ${error.name} (${captureFailureKind(error)}) at ${captureFailureOrigin(error)}`);
      return c.json({ error: "capture failed", ...debugTimings() }, 500);
    } finally {
      if (!captureCommitted && reservedCaptureTurns.length) {
        try {
          await sourceTurnSpool.commitCapture(reservedCaptureTurns, []);
          scheduleSourceDrain();
        } catch { /* The request already failed; its retry remains eligible. */ }
      }
      releaseCaptureTurns?.();
    }
  });

  // /hooks/session-end is extraction-FREE by decision (Rúnir-y5on/Rúnir-sq3s,
  // D1 recorded 2026-07-03): extraction is TURN-BASED ONLY via /hooks/capture
  // — a session may never cleanly end (crash/kill/resume), so end-of-session
  // LLM work was both unreliable and redundant with the per-turn capture path.
  // This handler does exactly: body parse + auth + watermark (skip/trim/
  // advance) + runir_session close. Slice 1 disables raw turn recording.
  // ZERO LLM calls. The retroactive staleness pass relocated to the
  // scheduled maintenance path (runConsolidationForScope, stored-memory mode);
  // session enrichment was DROPPED from all automatic paths.
  app.post("/hooks/session-end", async (c) => {
    const auth = getRequestAuth(c.req.raw);
    let scopedAuth = auth?.kind === "scoped" ? auth : undefined;
    // Guard the body parse like every sibling hook handler in this file: a
    // malformed/truncated request body must degrade to {} (→ "no messages"
    // skip or a 400 from resolveUserId), never an unhandled throw that Hono
    // surfaces as a 500. Clients record any non-2xx as an error trace, so a
    // 500 here only pollutes the inspector's error count. The object coercion
    // covers the JSON literal `null` (and bare primitives), which c.req.json()
    // RESOLVES rather than throws — so .catch() never fires and a raw
    // `body.messages` read would 500 before the pipeline try (Codex MAJOR #3).
    const parsedBody = await c.req.json().catch(() => ({}));
    const body = parsedBody && typeof parsedBody === "object" && !Array.isArray(parsedBody) ? parsedBody : {};
    let uid: string;
    if (scopedAuth) {
      const check = validateScopedRequestBody(scopedAuth, body as Record<string, unknown>);
      if (!check.ok || !check.auth.project) return c.json({ error: "forbidden" }, 403);
      scopedAuth = check.auth;
      uid = scopedAuth.userId;
    } else {
      try { uid = resolveUserId(body.userId, cfg); } catch { return c.json({ error: "unauthorized" }, 400); }
    }
    const messages = body.messages ?? [];
    if (messages.length === 0) return c.json({ skipped: true, reason: "no messages" });

    const sessionKey: string = body.sessionId ?? "default";
    const sessionPath = resolveAttrField(body.path, "RUNIR_SCOPE_PATH");
    const sessionClient = scopedAuth ? scopedAuth.client : resolveAttrField(body.client, "RUNIR_SCOPE_CLIENT");
    const rawTerminationReason =
      typeof body.terminationReason === "string"
        ? body.terminationReason
        : typeof body.reason === "string"
          ? body.reason
          : undefined;
    let sessionTerminationReason: string | undefined;
    try { sessionTerminationReason = rawTerminationReason ? redactFactText(rawTerminationReason) : undefined; }
    catch { sessionTerminationReason = "redacted"; }
    const messageOffset: number | undefined =
      typeof body.messageOffset === "number" ? body.messageOffset : undefined;
    const batchStart: number = messageOffset !== undefined ? messageOffset - messages.length : 0;
    const totalMessageCount: number = messageOffset ?? messages.length;

    try {
      const contextIdentity = scopedAuth
        ? buildScopedCanonicalContext(scopedAuth, sessionKey, sessionPath)
        : resolveBodyCanonicalContext(body, uid, sessionPath, sessionKey);
      if (scopedAuth && !scopedAuth.checkActive()) return c.json({ error: "forbidden" }, 403);
      // Resolve-or-create the runir_session row up front (same row lifecycle
      // as before the extraction removal) so the status:"closed" resolve at
      // the bottom updates an existing row rather than minting one at close.
      await resolveBodyRunirSession(body, uid, contextIdentity, sessionPath, sessionKey, scopedAuth?.client);

      // F2 (Rúnir-78sy.13): closes the runir_session row. Shared by the
      // watermark-skip early-return below AND the tail of the happy path —
      // an end signal is an end signal even when the content is already
      // captured (the common case under turn-based capture; sq3s canon).
      // The row is already resolved above at this point in every call path,
      // so this only ever UPDATEs.
      const closeRunirSession = async (): Promise<Awaited<ReturnType<typeof resolveRunirSession>>> => {
        const sessionTs = new Date().toISOString();
        return resolveRunirSession(runtime.db, {
          userId: uid,
          projectKey: contextIdentity.projectKey,
          projectIdentitySource: contextIdentity.derivation.projectKey.marker ?? "absent",
          clientKind: sessionClient ?? undefined,
          nativeSessionId: sessionKey,
          workspacePath: sessionPath,
          workspaceFingerprint: typeof body.workspaceFingerprint === "string" ? body.workspaceFingerprint : undefined,
          hostId: typeof body.hostId === "string" ? body.hostId : undefined,
          deviceLabel: typeof body.deviceLabel === "string" ? body.deviceLabel : undefined,
          status: "closed",
          closeReason: sessionTerminationReason,
          closedAt: sessionTs,
          now: sessionTs,
        });
      };

      let messagesToProcess = messages;
      // Scoped grants must isolate session_watermarks by granted project so a
      // caller reusing another project's sessionId cannot advance its watermark.
      const watermarkSessionKey = scopedAuth ? `${scopedAuth.project}::${sessionKey}` : sessionKey;
      const watermark = await getLastWatermark(runtime.db, watermarkSessionKey, uid);

      if (watermark && watermark.message_count > 0) {
        if (watermark.message_count >= totalMessageCount) {
          await closeRunirSession();
          return c.json({ skipped: true, reason: "no new messages since last watermark" });
        }
        const overlapCount = Math.max(0, watermark.message_count - batchStart);
        if (overlapCount > 0) {
          messagesToProcess = messages.slice(overlapCount);
        }
      }

      debugLogger.watermark({
        session: sessionKey,
        prior: watermark?.message_count ?? 0,
        incoming: totalMessageCount,
        toProcess: messagesToProcess.length,
      });

      // Session-end raw turn insertion is disabled until Slice 2.

      const formatted = normalizeCaptureMessages(messagesToProcess, messagesToProcess.length);
      if (formatted.length === 0) return c.json({ skipped: true, reason: "no normalizable messages" });

      if (scopedAuth && !scopedAuth.checkActive()) return c.json({ error: "forbidden" }, 403);
      // Watermark advance — extraction-INDEPENDENT (keyed only on
      // totalMessageCount). Hoisted from the tail of the old extraction
      // pipeline: the re-fire skip above and the ≥5-watermark consolidation-
      // eligibility gate keep working exactly as before. Deliberately AFTER
      // the "no normalizable messages" skip so that skip path still leaves
      // the watermark untouched (same semantics as pre-removal).
      await createWatermark(runtime.db, watermarkSessionKey, uid, totalMessageCount);

      // Close the runir_session row (shared closure — F2).
      const closedRunirSession = await closeRunirSession();
      if (scopedAuth && !scopedAuth.checkActive()) return c.json({ error: "forbidden" }, 403);

      // Client compat: the worker (plugins/runir-claudecode/hooks/
      // runir-session-end-worker.sh) advances its write state on the HTTP
      // STATUS only (2xx) and parses no body fields — the shape below is
      // informational. Stay 2xx.
      return c.json({
        skipped: false,
        rawTurnsRecorded: 0,
        extraction: "disabled",
        ...(!scopedAuth && (process.env.RUNIR_DEBUG === "1" || body.hexisDebug === true) ? {
          _debug: {
            runirSession: {
              id: closedRunirSession.id,
              projectIdentitySource: closedRunirSession.projectIdentitySource,
              status: closedRunirSession.status,
              closeReason: closedRunirSession.closeReason ?? null,
            },
          },
        } : {}),
      });
    } catch {
      // Fail open: session-end is best-effort continuity bookkeeping, not a
      // critical write path. An unhandled throw anywhere in the pipeline
      // (watermark read/write, runir_session resolve/close) used to 500,
      // which the Pi client records as an error trace. Returning 200 never
      // loses data vs the old 500 — the client does not retry session-end
      // either way. Two failure regions: (1) BEFORE createWatermark — the
      // watermark stays put, so the tail is reprocessed on the next flush;
      // (2) AFTER createWatermark (runir_session close) — the watermark advanced,
      // so reason "pipeline_error"
      // is reported even though the write succeeded. Log + count either way,
      // then degrade to a clean 200 skip.
      console.error("runir-service: session-end pipeline error");
      recordPipelineDrop("session-end", "batch", "pipeline_error", cfg.extractModel ?? "unknown");
      return c.json({ skipped: true, reason: "pipeline_error" });
    }
  });
}
