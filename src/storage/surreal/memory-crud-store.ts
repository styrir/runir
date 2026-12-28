import { RecordId } from "surrealdb";
import { binarySearch } from "./compact-write-index.js";
import { packEmbedding, readEmbedding, storedEmbedding } from "./binary-embedding.js";
import { types as nodeTypes } from "node:util";
import type {
  Bm25CorpusStats,
  MemoryLifecycleState,
  MemoryRecordTable,
  MemoryRole,
  MemoryScope,
  MemoryWriteSource,
  SearchHit,
  SimilarCandidate,
  SupersedeProvenance,
  WriteSource,
} from "../../domain/memory/types";
import { PRIMARY_MEMORY_TABLE } from "../../domain/memory/types";
import type { CanonicalContextIdentity } from "../../identity/canonical-context.js";
import type { ScopeFilter } from "../../recall/query/scope-predicate";
import {
  ProducerPolicyRefusalError,
  runWithMintedProcessingLineage,
  type MintedProcessingLineage,
  type ProducerAuthority,
} from "../../app/processing-policy/authority.js";
import {
  classifyProcessingLineage,
  conservativeJoinProcessingLineage,
  type ProcessingLineageV1,
} from "../../domain/memory/processing-lineage.js";
import { attachSelectedSearchHitLineage, isSearchHitLineageKey } from "../../domain/memory/search-hit-lineage.js";
import { SurrealClient } from "./surreal-client.js";
import { FORGET_PROJECT_STATE } from "./project-state-store.js";
import { extractId, ACTIVE_MEMORY_FILTER, mapMemoryRowToSearchHit } from "./surreal-client.js";

const DEFAULT_ACTIVE_LIFECYCLE: MemoryLifecycleState = {
  active: true,
};

export async function recordRecallAccess(db: SurrealClient, userId: string, tracked: string[], scope: ScopeFilter) {
  const keys = new Set(tracked.map(id => id.replace(/^semiote:/, "")).filter(Boolean));
  if (!keys.size) return;
  const ids = Array.from(keys, key => new RecordId(PRIMARY_MEMORY_TABLE, key));
  await db.query(
    `UPDATE $ids SET payload.accessCount = (payload.accessCount ?? 0) + 1,
       payload.lastAccessedAt = $now, retrieved_count = (retrieved_count ?? 0) + 1,
       last_retrieved_at = <datetime>$now
     WHERE payload.userId = $userId AND (user_id = NONE OR user_id = $userId)
       ${ACTIVE_MEMORY_FILTER} ${scope.whereClause} RETURN NONE;`,
    { ...scope.vars, ids, userId, now: new Date().toISOString() },
    "unrelated",
  );
}

export async function hydrateLatestStateRepresentativeHits(
  db: SurrealClient,
  userId: string,
  args: {
    continuitySubjectKeys?: string[];
    lineageRootIds?: string[];
    scopeFilter?: ScopeFilter;
    tableName?: MemoryRecordTable;
  },
): Promise<SearchHit[]> {
  const continuitySubjectKeys = Array.from(new Set((args.continuitySubjectKeys ?? []).filter(Boolean)));
  const lineageRootIds = Array.from(new Set((args.lineageRootIds ?? []).filter(Boolean)));
  if (continuitySubjectKeys.length === 0 && lineageRootIds.length === 0) {
    return [];
  }

  const tableName = args.tableName ?? PRIMARY_MEMORY_TABLE;
  const sf = args.scopeFilter ?? { whereClause: "", vars: {} };
  const identityClauses: string[] = [];
  if (continuitySubjectKeys.length > 0) {
    identityClauses.push("payload.continuitySubjectKey INSIDE $continuitySubjectKeys");
  }
  if (lineageRootIds.length > 0) {
    identityClauses.push("(lineage_root_id INSIDE $lineageRootIds OR payload.lineageRootId INSIDE $lineageRootIds)");
  }

  const results = await db.query<any>(
    `SELECT * FROM ${tableName}
     WHERE (user_id = $userId OR payload.userId = $userId)
       AND (${identityClauses.join(" OR ")})
       AND (active = NONE OR active = true)
       ${sf.whereClause};`,
    {
      userId,
      continuitySubjectKeys,
      lineageRootIds,
      ...sf.vars,
    },
    "unrelated",
  );

  return (results[0] ?? []).map((row: any) =>
    attachSelectedSearchHitLineage(mapMemoryRowToSearchHit(row), row?.processing_lineage),
  );
}

/**
 * Coerce an embedding for storage. A real vector is stored as-is; an empty or
 * absent vector becomes `null` (→ SurrealDB NONE) so the HNSW DIMENSION index —
 * which rejects 0-dimension vectors — simply skips the row instead of erroring on
 * write. Readers map NONE back to [] (e.g. the memory-query fetch path), so
 * downstream array consumers are unaffected.
 */
export function embeddingForStore(
  embedding: readonly number[] | null | undefined,
): number[] | null {
  return Array.isArray(embedding) && embedding.length > 0 ? (embedding as number[]) : null;
}

/**
 * Builds the `UPSERT … CONTENT` statement + bound vars for a memory row WITHOUT
 * executing it, so the upsert can either run on its own ({@link upsertMemory})
 * or be inlined into a larger transaction (supersedeMemory's fresh-id branch,
 * where the upsert and the previous-row inactivation must commit atomically).
 *
 * Every bound param is namespaced by `paramPrefix` so the fragment composes into
 * another statement's transaction body without collision; the default empty
 * prefix reproduces {@link upsertMemory}'s original param names exactly. DML-only
 * (a single UPSERT, no DDL), so it is safe to concatenate into a BEGIN/COMMIT.
 */
function composeMemoryRecord(
  operation: "UPSERT" | "CREATE ONLY",
  id: string,
  text: string,
  userId: string,
  embedding: number[],
  metadata: Record<string, unknown> | undefined,
  scope: MemoryScope,
  sessionId: string | undefined,
  lifecycle: MemoryLifecycleState,
  tableName: MemoryRecordTable,
  paramPrefix = "",
  processingLineage?: ProcessingLineageV1,
  supersedeProvenance?: SupersedeProvenance,
  nowOverride?: string,
): { statement: string; vars: Record<string, unknown> } {
  if (!text || text.trim() === '') {
    throw new Error('upsertMemory: text must be non-empty');
  }
  const now = nowOverride ?? new Date().toISOString();
  const textNorm = text.toLowerCase().trim();
  const payload: Record<string, unknown> = {
    l2: text,
    userId,
    createdAt: now,
    updatedAt: now,
    source: "memory-hybrid",
    scope,
    sessionId: sessionId ?? undefined,
    active: lifecycle.active,
    inactiveAt: lifecycle.inactiveAt ?? undefined,
    inactiveReason: lifecycle.inactiveReason ?? undefined,
    supersededById: lifecycle.supersededById ?? undefined,
    supersedesId: lifecycle.supersedesId ?? undefined,
    lineageRootId: lifecycle.lineageRootId ?? undefined,
    ...metadata,
  };
  // Caller metadata is never an authority source and cannot place lineage in
  // the payload. Protected creation adds the canonical value at the top level.
  delete payload.processing_lineage;
  if (processingLineage) {
    // Protected content and lifecycle facts are writer arguments, never
    // metadata. Keep unrelated metadata (tags, category, etc.) intact.
    Object.assign(payload, {
      l2: text,
      userId,
      createdAt: now,
      updatedAt: now,
      source: "memory-hybrid",
      scope,
      sessionId: sessionId ?? undefined,
      active: lifecycle.active,
      inactiveAt: lifecycle.inactiveAt ?? undefined,
      inactiveReason: lifecycle.inactiveReason ?? undefined,
      supersededById: lifecycle.supersededById ?? undefined,
      supersedesId: lifecycle.supersedesId ?? undefined,
      lineageRootId: lifecycle.lineageRootId ?? undefined,
    });
  }
  const topLevelPath = typeof payload.path === "string" ? payload.path : undefined;
  const topLevelMemoryRole = typeof payload.memoryRole === "string" ? payload.memoryRole : undefined;
  const topLevelValidAt = typeof payload.validAt === "string" ? payload.validAt : undefined;
  const topLevelInvalidAt = typeof payload.invalidAt === "string" ? payload.invalidAt : undefined;
  const topLevelConfidence = typeof payload.confidence === "number" ? payload.confidence : undefined;
  // MIM-70 guard: if pinnedAt was not explicitly provided in metadata, remove it
  // so UPSERT CONTENT does not overwrite an existing pinnedAt with undefined.
  // Callers must pass pinnedAt in metadata if they want it preserved.
  if (payload['pinnedAt'] === undefined || payload['pinnedAt'] === null) {
    delete payload['pinnedAt'];
  }

  const p = paramPrefix;
  const processingLineageClause = processingLineage
    ? `,\n       processing_lineage: $${p}processingLineage`
    : "";
  const supersedeProvenanceClause = supersedeProvenance
    ? `,\n       supersede_provenance: $${p}supersedeProvenance`
    : "";
  const absentLineageWhere = operation === "UPSERT" ? " WHERE processing_lineage = NONE" : "";
  const statement =
    `${operation} type::record('${tableName}', $${p}recordId) CONTENT {
       embedding: $${p}embedding ?? NONE,
       payload: $${p}payload,
       text_norm: $${p}text_norm,
       created_at: <datetime>$${p}now,
       updated_at: <datetime>$${p}now,
       user_id: $${p}userId,
       scope: $${p}scope,
       session_id: $${p}sessionId,
       path: $${p}path,
       memory_role: $${p}memoryRole,
       valid_at: IF $${p}validAt != NONE THEN <datetime>$${p}validAt ELSE NONE END,
       invalid_at: IF $${p}invalidAt != NONE THEN <datetime>$${p}invalidAt ELSE NONE END,
       confidence: $${p}confidence,
       active: $${p}active,
       inactive_at: $${p}inactiveAt,
       inactive_reason: $${p}inactiveReason,
       superseded_by: $${p}supersededById,
       supersedes: $${p}supersedesId,
       lineage_root_id: $${p}lineageRootId${processingLineageClause}${supersedeProvenanceClause}
     }${absentLineageWhere};`;
  const vars: Record<string, unknown> = {
    [`${p}recordId`]: id,
    [`${p}embedding`]: embeddingForStore(embedding),
    [`${p}payload`]: payload,
    [`${p}text_norm`]: textNorm,
    [`${p}now`]: now,
    [`${p}userId`]: userId,
    [`${p}scope`]: scope,
    [`${p}sessionId`]: sessionId ?? undefined,
    [`${p}path`]: topLevelPath,
    [`${p}memoryRole`]: topLevelMemoryRole,
    [`${p}validAt`]: topLevelValidAt,
    [`${p}invalidAt`]: topLevelInvalidAt,
    [`${p}confidence`]: topLevelConfidence,
    [`${p}active`]: lifecycle.active,
    [`${p}inactiveAt`]: lifecycle.inactiveAt ?? undefined,
    [`${p}inactiveReason`]: lifecycle.inactiveReason ?? undefined,
    [`${p}supersededById`]: lifecycle.supersededById ?? undefined,
    [`${p}supersedesId`]: lifecycle.supersedesId ?? undefined,
    [`${p}lineageRootId`]: lifecycle.lineageRootId ?? undefined,
  };
  if (processingLineage) vars[`${p}processingLineage`] = processingLineage;
  if (supersedeProvenance) vars[`${p}supersedeProvenance`] = supersedeProvenance;
  return { statement, vars };
}

export function composeUpsertMemory(
  id: string,
  text: string,
  userId: string,
  embedding: number[],
  metadata: Record<string, unknown> | undefined,
  scope: MemoryScope,
  sessionId: string | undefined,
  lifecycle: MemoryLifecycleState,
  tableName: MemoryRecordTable,
  paramPrefix = "",
): { statement: string; vars: Record<string, unknown> } {
  return composeMemoryRecord(
    "UPSERT",
    id,
    text,
    userId,
    embedding,
    metadata,
    scope,
    sessionId,
    lifecycle,
    tableName,
    paramPrefix,
  );
}

function composeProtectedCreateMemory(
  id: string,
  text: string,
  userId: string,
  embedding: number[],
  metadata: Record<string, unknown> | undefined,
  scope: MemoryScope,
  sessionId: string | undefined,
  lifecycle: MemoryLifecycleState,
  tableName: MemoryRecordTable,
  lineage: ProcessingLineageV1,
  paramPrefix = "",
  nowOverride?: string,
): { statement: string; vars: Record<string, unknown> } {
  return composeMemoryRecord(
    "CREATE ONLY",
    id,
    text,
    userId,
    embedding,
    metadata,
    scope,
    sessionId,
    lifecycle,
    tableName,
    paramPrefix,
    lineage,
    undefined,
    nowOverride,
  );
}

function composeGenericCreateMemory(
  id: string,
  text: string,
  userId: string,
  embedding: number[],
  metadata: Record<string, unknown> | undefined,
  scope: MemoryScope,
  sessionId: string | undefined,
  lifecycle: MemoryLifecycleState,
  tableName: MemoryRecordTable,
  supersedeProvenance: SupersedeProvenance,
  paramPrefix = "",
  nowOverride?: string,
): { statement: string; vars: Record<string, unknown> } {
  return composeMemoryRecord(
    "CREATE ONLY",
    id,
    text,
    userId,
    embedding,
    metadata,
    scope,
    sessionId,
    lifecycle,
    tableName,
    paramPrefix,
    undefined,
    supersedeProvenance,
    nowOverride,
  );
}

// Composition can namespace several creates in one transaction. Encode
// only the memory write parameters, never unrelated metadata or guards.
function bindMemoryVectors(db: SurrealClient, table: MemoryRecordTable, vars: Record<string, unknown>) {
  if (!db.writeIndex || table !== PRIMARY_MEMORY_TABLE) return;
  for (const [key, value] of Object.entries(vars)) {
    if ((key === "embedding" || key.endsWith("_embedding")) && Array.isArray(value)) vars[key] = packEmbedding(value);
  }
}

/** Inserts or updates a memory row in SurrealDB with explicit id, embedding, and scope metadata. */
export async function upsertMemory(
  db: SurrealClient,
  id: string,
  text: string,
  userId: string,
  embedding: number[],
  metadata?: Record<string, unknown>,
  scope: MemoryScope = "user",
  sessionId?: string,
  lifecycle: MemoryLifecycleState = DEFAULT_ACTIVE_LIFECYCLE,
  // Rúnir-ekos B4: defaults to the current-era table, never the legacy one.
  tableName: MemoryRecordTable = PRIMARY_MEMORY_TABLE,
  keptBoth?: { id: string; text: string; sessionId?: string; provenance?: string },
): Promise<string> {
  const link = tableName === PRIMARY_MEMORY_TABLE && keptBoth;
  const { statement, vars } = composeMemoryRecord(
    link ? "CREATE ONLY" : "UPSERT",
    id,
    text,
    userId,
    embedding,
    metadata,
    scope,
    sessionId,
    lifecycle,
    tableName,
  );
  bindMemoryVectors(db, tableName, vars);
  if (link) {
    // A cached match may have changed or been forgotten. Only link the
    // active version that arbitration compared, in this write's scope.
    await db.queryTransaction(`${statement}
      LET $prior = type::record('${tableName}', $matchedId);
      IF (SELECT VALUE id FROM $prior WHERE user_id = $userId AND payload.userId = $userId
          AND processing_lineage = NONE AND payload.l2 = $matchedText
          AND (scope ?? 'user') = $scope AND session_id = $matchedSessionId
          AND ($path = NONE OR path = NONE OR path = $path)
          ${ACTIVE_MEMORY_FILTER}) != [] {
        LET $saved = type::record('${tableName}', $recordId);
        RELATE $saved->semiote_relations->$prior SET kind = 'kept_both',
          user_id = $userId, scope = $scope, session_id = $sessionId, path = $path,
          ${link.provenance ? "provenance = $linkProvenance," : ""}
          created_at = <datetime>$now, updated_at = <datetime>$now;
      };`, {
      ...vars,
      matchedId: link.id,
      matchedText: link.text,
      matchedSessionId: scope === "user" ? link.sessionId : sessionId,
      // Unset for a merge-band or explicit-save link; names the rule otherwise.
      ...(link.provenance ? { linkProvenance: link.provenance } : {}),
    }, { semiote: id });
    return id;
  }
  const result = await db.query(statement, vars, { semiote: id });
  if (db instanceof SurrealClient && Array.isArray(result[0]) && result[0].length === 0) {
    // The guarded UPSERT matched an existing row with present lineage. The
    // database correctly performed no update; surface that no-op as a
    // content-free refusal so callers do not emit a false commit/overlay.
    throw new ProducerPolicyRefusalError("lineage_present");
  }
  return id;
}

export type ProtectedMemoryCreateInput = Readonly<{
  id: string;
  text: string;
  userId: string;
  embedding: number[];
  metadata?: Record<string, unknown>;
  scope?: MemoryScope;
  sessionId?: string;
  lifecycle?: MemoryLifecycleState;
  tableName?: MemoryRecordTable;
}>;

/**
 * Creates one protected Minni row using the exact private-map mint result.
 * CREATE ONLY makes every id collision a transaction error; it never rewrites
 * an existing row. The canonical lineage is written beside payload/content and
 * lifecycle fields in the same queryTransaction.
 */
export async function createMemoryWithProcessingLineage(
  db: SurrealClient,
  authority: ProducerAuthority,
  minted: MintedProcessingLineage | unknown,
  input: ProtectedMemoryCreateInput,
): Promise<string> {
  const result = await runWithMintedProcessingLineage(
    authority,
    minted,
    async (lineage) => {
      const { statement, vars } = composeProtectedCreateMemory(
        input.id,
        input.text,
        input.userId,
        input.embedding,
        input.metadata,
        input.scope ?? "user",
        input.sessionId,
        input.lifecycle ?? DEFAULT_ACTIVE_LIFECYCLE,
        input.tableName ?? PRIMARY_MEMORY_TABLE,
        lineage,
      );
      bindMemoryVectors(db, input.tableName ?? PRIMARY_MEMORY_TABLE, vars);
      await db.queryTransaction(statement, vars);
    },
    { targetUserId: input.userId },
  );
  if (!result.ok) throw new ProducerPolicyRefusalError(result.reason);
  return input.id;
}

/** Lists user memories newest-first, optionally filtered by scope. */
export async function listMemories(
  db: SurrealClient,
  userId: string,
  scopeFilter?: ScopeFilter,
  // Rúnir-ekos B4: defaults to the current-era table, never the legacy one.
  tableName: MemoryRecordTable = PRIMARY_MEMORY_TABLE,
): Promise<any[]> {
  const sf = scopeFilter ?? { whereClause: "", vars: {} };
  const results = await db.query<any>(
    `SELECT id, payload, processing_lineage, created_at, updated_at FROM ${tableName} WHERE payload.userId = $userId ${ACTIVE_MEMORY_FILTER} ${sf.whereClause} ORDER BY created_at DESC LIMIT 100;`,
    { userId, ...sf.vars },
    "unrelated",
  );
  return (results[0] ?? []).map((row: any) =>
    attachSelectedSearchHitLineage(row, row?.processing_lineage),
  );
}

/** Fetches a single user-scoped memory row by sanitized record id. */
export async function getMemoryById(
  db: SurrealClient,
  id: string,
  userId: string,
  tableName: MemoryRecordTable,
): Promise<any[]> {
  const results = await db.query<any>(
    `SELECT id, payload, processing_lineage, created_at, updated_at FROM type::record('${tableName}', $id) WHERE payload.userId = $userId ${ACTIVE_MEMORY_FILTER};`,
    { id, userId },
    "unrelated",
  );
  return (results[0] ?? []).map((row: any) =>
    attachSelectedSearchHitLineage(row, row?.processing_lineage),
  );
}

/** Forgets one memory id scoped to user, soft-inactivating by default. */
export async function deleteMemoryById(
  db: SurrealClient,
  id: string,
  userId: string,
  mode: "soft-inactivate" | "hard-delete" = "soft-inactivate",
  // Rúnir-ekos B4: defaults to the current-era table, never the legacy one.
  tableName: MemoryRecordTable = PRIMARY_MEMORY_TABLE,
  suppressedDependents: readonly string[] = [],
): Promise<void> {
  const remove = mode === "hard-delete"
    ? `DELETE type::record('${tableName}', $id) WHERE payload.userId = $userId;`
    : `UPDATE type::record('${tableName}', $id) SET
         active = false,
         inactive_at = <datetime>$now,
         inactive_reason = $inactiveReason,
         payload.active = false,
         payload.inactiveAt = $now,
         payload.inactiveReason = $inactiveReason,
         payload.updatedAt = $now,
         updated_at = <datetime>$now
       WHERE payload.userId = $userId AND (active != false OR inactive_reason != $inactiveReason);`;
  await db.query(
    `BEGIN TRANSACTION;
     ${remove}
     ${tableName === PRIMARY_MEMORY_TABLE ? `${FORGET_PROJECT_STATE}
       IF $tables.semiote_relations != NONE {
         LET $forgotten = type::record('${tableName}', $id);
         DELETE semiote_relations WHERE user_id = $userId AND kind = 'kept_both'
           AND (in = $forgotten OR out = $forgotten);
       };` : ""}
     COMMIT TRANSACTION;`,
    { id, userId, now: new Date().toISOString(), inactiveReason: "forgotten",
      memoryIds: [id, ...suppressedDependents], sessionId: undefined },
    tableName === PRIMARY_MEMORY_TABLE ? { removed: id, userId } : "unrelated",
  );
}

/** Returns recent user memories in a cutoff time window, optionally filtered by scope. */
export async function listRecentMemories(
  db: SurrealClient,
  userId: string,
  cutoff: string,
  limit: number,
  scopeFilter?: ScopeFilter,
  // Rúnir-ekos B4: defaults to the current-era table, never the legacy one.
  tableName: MemoryRecordTable = PRIMARY_MEMORY_TABLE,
): Promise<any[]> {
  const sf = scopeFilter ?? { whereClause: "", vars: {} };
  const results = await db.query<any>(
    `SELECT id, payload, processing_lineage, created_at, updated_at FROM ${tableName} WHERE payload.userId = $userId AND created_at > <datetime>$cutoff ${ACTIVE_MEMORY_FILTER} ${sf.whereClause} ORDER BY created_at DESC LIMIT $limit;`,
    { userId, cutoff, limit, ...sf.vars },
    "unrelated",
  );
  return (results[0] ?? []).map((row: any) =>
    attachSelectedSearchHitLineage(row, row?.processing_lineage),
  );
}

function buildCaptureContextIdentityClauses(identity: CanonicalContextIdentity): {
  clause: string;
  supported: boolean;
  vars: Record<string, unknown>;
} {
  const clauses: string[] = [];
  const vars: Record<string, unknown> = {};

  switch (identity.contextScopeKind) {
    case "session":
      if (!identity.raw.sessionId) {
        return { clause: "", supported: false, vars: {} };
      }
      clauses.push("AND payload.sessionId = $sessionId");
      vars.sessionId = identity.raw.sessionId;
      if (identity.raw.path) {
        clauses.push("AND payload.path = $path");
        vars.path = identity.raw.path;
      }
      break;
    case "project":
      if (!identity.raw.path) {
        return { clause: "", supported: false, vars: {} };
      }
      clauses.push("AND payload.path = $path");
      vars.path = identity.raw.path;
      break;
    case "agent":
    default:
      return { clause: "", supported: false, vars: {} };
  }

  return {
    clause: clauses.join("\n       "),
    supported: true,
    vars,
  };
}

export async function listRecentFactsForCaptureContext(
  db: SurrealClient,
  userId: string,
  identity: CanonicalContextIdentity,
  opts: { limit?: number; maxAgeHours?: number } = {},
  tableName: MemoryRecordTable = PRIMARY_MEMORY_TABLE,
): Promise<SearchHit[]> {
  const limit = Math.max(1, Math.min(opts.limit ?? 5, 10));
  const maxAgeHours = Math.max(1, Math.min(opts.maxAgeHours ?? 72, 24 * 14));
  const cutoff = new Date(Date.now() - maxAgeHours * 3600 * 1000).toISOString();
  const { clause, supported, vars } = buildCaptureContextIdentityClauses(identity);
  if (!supported) return [];
  const results = await db.query<any>(
    `SELECT id, payload, processing_lineage, created_at, updated_at, active, inactive_reason, superseded_by, lineage_root_id, valid_at, invalid_at
     FROM ${tableName}
     WHERE payload.userId = $userId
       ${ACTIVE_MEMORY_FILTER}
       AND (invalid_at = NONE OR invalid_at = NULL OR invalid_at > time::now())
       AND (updated_at > <datetime>$cutoff OR created_at > <datetime>$cutoff)
       ${clause}
     ORDER BY updated_at DESC, created_at DESC
     LIMIT $limit;`,
    { userId, cutoff, limit, ...vars },
    "unrelated",
  );
  return (results[0] ?? []).map((row: any) =>
    attachSelectedSearchHitLineage(mapMemoryRowToSearchHit({ ...row, score: 0 }), row?.processing_lineage),
  );
}

export async function listNearbyExistingForCaptureContext(
  db: SurrealClient,
  userId: string,
  identity: CanonicalContextIdentity,
  opts: { limit?: number } = {},
  tableName: MemoryRecordTable = PRIMARY_MEMORY_TABLE,
): Promise<SearchHit[]> {
  const limit = Math.max(1, Math.min(opts.limit ?? 5, 10));
  const { clause, supported, vars } = buildCaptureContextIdentityClauses(identity);
  if (!supported) return [];
  const results = await db.query<any>(
    `SELECT id, payload, processing_lineage, created_at, updated_at, active, inactive_reason, superseded_by, lineage_root_id, valid_at, invalid_at
     FROM ${tableName}
     WHERE payload.userId = $userId
       ${ACTIVE_MEMORY_FILTER}
       AND (invalid_at = NONE OR invalid_at = NULL OR invalid_at > time::now())
       ${clause}
     ORDER BY updated_at DESC, created_at DESC
     LIMIT $limit;`,
    { userId, limit, ...vars },
    "unrelated",
  );
  return (results[0] ?? []).map((row: any) =>
    attachSelectedSearchHitLineage(mapMemoryRowToSearchHit({ ...row, score: 0 }), row?.processing_lineage),
  );
}

/**
 * Finds similar memories for a user using cosine similarity, filtered to a recent time window.
 * Used by write arbitration to detect near-duplicates and merge candidates.
 *
 * 52e.3: This is the DB-level similarity helper feeding the prefilter stage.
 */
export async function findSimilarMemories(
  db: SurrealClient,
  userId: string,
  embedding: number[],
  windowHours: number,
  limit: number,
  scope?: MemoryScope,
  sessionId?: string,
  // Rúnir-ekos B4: defaults to the current-era table, never the legacy one.
  tableName: MemoryRecordTable = PRIMARY_MEMORY_TABLE,
  // Rúnir-pn1l Q4 U2: optional injected clock for the seeded-replay harness.
  // When omitted (every production caller) this resolves to `Date.now()` at THIS
  // call site — byte-identical to the prior hardcoded `Date.now()`. The seeder
  // passes the replayed row's original `created_at` (ms) so the candidate-pool
  // recency cutoff is anchored to simulated historical time, not the wall clock.
  nowMs?: number,
  // Optional project boundary for scoped writes: `string` confines similarity
  // matching to that exact project_key; `null` confines to projectless records.
  projectKey?: string | null,
): Promise<SimilarCandidate[]> {
  const cutoff = new Date((nowMs ?? Date.now()) - windowHours * 3600 * 1000).toISOString();
  const vectorLiteral = JSON.stringify(embedding);
  let scopeClause = "";
  const vars: Record<string, unknown> = { userId, cutoff, limit };

  if (scope === "session") {
    scopeClause = "AND scope = $scope AND session_id = $sessionId";
    vars.scope = scope;
    vars.sessionId = sessionId ?? undefined;
  } else if (scope === "user") {
    scopeClause = "AND (scope = NONE OR scope = $scope)";
    vars.scope = scope;
  } else if (scope === "global") {
    scopeClause = "AND scope = $scope";
    vars.scope = scope;
  }

  let projectClause = "";
  if (typeof projectKey === "string") {
    projectClause = "AND project_key = $projectKey";
    vars.projectKey = projectKey;
  } else if (projectKey === null) {
    projectClause = "AND project_key = NONE";
  }

  const where = `WHERE payload.userId = $userId
       AND processing_lineage = NONE
       AND embedding != NONE
       ${ACTIVE_MEMORY_FILTER}
       AND (updated_at > <datetime>$cutoff OR created_at > <datetime>$cutoff)
       ${scopeClause}
       ${projectClause}`;
  const fields = "payload, processing_lineage, scope, session_id, memory_role, valid_at, invalid_at, lineage_root_id, created_at, updated_at";
  const search = async (topK: boolean) => (await db.query<any>(
    `SELECT id, ${fields}, vector::similarity::cosine(embedding, ${vectorLiteral}) AS sim
     FROM ${tableName} ${where}
     ${topK ? `AND embedding <|${limit + 1},COSINE|> $qvec` : ""}
     ORDER BY sim DESC, id ASC LIMIT $limit;`,
    topK ? { ...vars, qvec: embedding, limit: limit + 1 } : vars, "unrelated"))[0] ?? [];
  const bounded = db.embedded && tableName === PRIMARY_MEMORY_TABLE && !db.writeIndex
    && Number.isSafeInteger(limit) && limit > 0 && limit < 65535 && embedding.length > 0;
  let rows = db.writeIndex && tableName === PRIMARY_MEMORY_TABLE
    ? await binarySearch<any>(db, where, vars, embedding, limit, fields)
    : await search(bounded);
  if (bounded && rows.length > limit) {
    if (rows[limit - 1].sim > rows[limit].sim) rows.pop();
    else rows = await search(false);
  }
  return rows.map((r: any) => attachSelectedSearchHitLineage({
    id: extractId(r.id),
    l2: r.payload?.l2 ?? r.payload?.data ?? "",
    text: r.payload?.l2 ?? r.payload?.data ?? "",
    similarity: r.sim ?? 0,
    createdAt: r.payload?.createdAt ?? r.created_at ?? "",
    updatedAt: r.payload?.updatedAt ?? r.updated_at,
    scope: r.scope ?? r.payload?.scope,
    sessionId: r.session_id ?? r.payload?.sessionId,
    memoryRole: r.memory_role ?? r.payload?.memoryRole,
    validAt: r.valid_at ?? r.payload?.validAt,
    invalidAt: r.invalid_at ?? r.payload?.invalidAt,
    lineageRootId: r.lineage_root_id ?? r.payload?.lineageRootId,
    continuitySubjectKey: r.payload?.continuitySubjectKey,
    tags: Array.isArray(r.payload?.tags) ? r.payload.tags : undefined,
    // Rúnir-pn1l.2: durability tier for the supersede temporal/durability guard.
    tier: typeof r.payload?.tier === "string" ? r.payload.tier : undefined,
    // Rúnir-pn1l.13.4: referent-identity keys carried through from the stored
    // payload so proveReferentIdentity's key-equality arms have real data (was
    // silently dropped, forcing empty keys). Mirrors mapMemoryRowToSearchHit's
    // payload-access pattern. Absent payload fields → undefined (never crash).
    factKey: r.payload?.factKey,
    noemaClaimKey: r.payload?.noemaClaimKey,
    atomicFact: r.payload?.atomicFact,
  }, r?.processing_lineage));
}

type ProtectedMemoryMergeInput = Readonly<{
  id: string;
  userId: string;
  newText: string;
  embedding: number[];
  writeSource: WriteSource;
  atomicFactAction: "retain" | "clear";
  continuityMetadata?: {
    memoryRole?: MemoryRole;
    validAt?: string;
    continuitySubjectKey?: string;
  };
  tableName?: MemoryRecordTable;
}>;

type ProtectedMemoryMergePreflight = Readonly<{
  expectedUserId: string;
  expectedProcessingLineage: unknown;
  mergedProcessingLineage: ProcessingLineageV1;
}>;

function refusalForStoredLineage(
  storedValue: unknown,
  incomingLineage: ProcessingLineageV1,
): { expectedProcessingLineage: unknown; mergedProcessingLineage: ProcessingLineageV1 } {
  const stored = classifyProcessingLineage(storedValue);
  const joined = conservativeJoinProcessingLineage(
    stored,
    { state: "minni_verified", lineage: incomingLineage },
  );
  if (!joined.ok) throw new ProducerPolicyRefusalError("lineage_invalid");
  return {
    // Keep the exact persisted snapshot for the transaction CAS. The parsed
    // value above is used only for strict compatibility and the monotonic join;
    // a normalized surrogate must not hide a concurrent stored-field change.
    expectedProcessingLineage: storedValue,
    mergedProcessingLineage: joined.lineage,
  };
}

function composeProtectedMergeMemory(
  input: ProtectedMemoryMergeInput,
  preflight: ProtectedMemoryMergePreflight,
): { statement: string; vars: Record<string, unknown> } {
  if (!input.newText || input.newText.trim() === '') {
    throw new Error("mergeMemoryWithProcessingLineage: newText must be non-empty");
  }
  const now = new Date().toISOString();
  const textNorm = input.newText.toLowerCase().trim();
  const atomicFactClearClause = input.atomicFactAction === "clear"
    ? ",\n       payload.atomicFact = NONE"
    : "";
  const statement = `
    LET $mergeRows = (
      UPDATE type::record('${input.tableName ?? PRIMARY_MEMORY_TABLE}', $recordId) SET
        processing_lineage = $mergedProcessingLineage,
        embedding = $embedding ?? NONE,
        payload.l2 = $newText,
        payload.updatedAt = $now,
        payload.writeSource = $writeSource,
        payload.arbitrationOutcome = $arbitrationOutcome,
        payload.active = true,
        payload.inactiveAt = NONE,
        payload.inactiveReason = NONE,
        payload.invalidAt = NONE,
        payload.memoryRole = $memoryRole,
        payload.validAt = $validAt,
        payload.continuitySubjectKey = $continuitySubjectKey,
        text_norm = $textNorm,
        active = true,
        inactive_at = NONE,
        inactive_reason = NONE,
        invalid_at = NONE,
        memory_role = $memoryRole,
        valid_at = IF $validAt != NONE THEN <datetime>$validAt ELSE NONE END,
        updated_at = <datetime>$now${atomicFactClearClause}
      WHERE user_id = $expectedUserId
        AND processing_lineage = $expectedProcessingLineage
      RETURN VALUE id
    );
    IF array::len($mergeRows) != 1 {
      THROW "processing lineage compare-and-set failed";
    };
  `;
  return {
    statement,
    vars: {
      recordId: input.id,
      expectedUserId: preflight.expectedUserId,
      expectedProcessingLineage: preflight.expectedProcessingLineage,
      mergedProcessingLineage: preflight.mergedProcessingLineage,
      embedding: embeddingForStore(input.embedding),
      newText: input.newText,
      now,
      writeSource: input.writeSource,
      arbitrationOutcome: "merge-update",
      textNorm,
      memoryRole: input.continuityMetadata?.memoryRole ?? undefined,
      validAt: input.continuityMetadata?.validAt ?? undefined,
      continuitySubjectKey: input.continuityMetadata?.continuitySubjectKey ?? undefined,
    },
  };
}

/**
 * Merges a known protected row after exact Sourceb-A authority revalidation.
 * The first authority seam admits a lineage-only preflight; the second seam
 * runs immediately before the guarded transaction, so a revoked or changed
 * registration cannot reuse a successful pre-read. No content is selected
 * during preflight.
 */
export async function mergeMemoryWithProcessingLineage(
  db: SurrealClient,
  authority: ProducerAuthority,
  minted: MintedProcessingLineage | unknown,
  input: ProtectedMemoryMergeInput,
): Promise<void> {
  const tableName = input.tableName ?? PRIMARY_MEMORY_TABLE;
  const preflightResult = await runWithMintedProcessingLineage(
    authority,
    minted,
    async (incomingLineage, context): Promise<ProtectedMemoryMergePreflight> => {
      const results = await db.query<{
        id: unknown;
        user_id: unknown;
        processing_lineage: unknown;
      }>(
        `SELECT id, user_id, processing_lineage FROM type::record('${tableName}', $recordId);`,
        { recordId: input.id },
      );
      const rows = results[0] ?? [];
      if (rows.length !== 1) throw new ProducerPolicyRefusalError("lineage_invalid");
      const row = rows[0];
      if (row.user_id !== context.targetUserId || row.user_id !== input.userId) {
        throw new ProducerPolicyRefusalError("lineage_invalid");
      }
      const compatible = refusalForStoredLineage(row.processing_lineage, incomingLineage);
      return {
        expectedUserId: context.targetUserId,
        expectedProcessingLineage: compatible.expectedProcessingLineage,
        mergedProcessingLineage: compatible.mergedProcessingLineage,
      };
    },
    { targetUserId: input.userId },
  );
  if (!preflightResult.ok) throw new ProducerPolicyRefusalError(preflightResult.reason);

  const { statement, vars } = composeProtectedMergeMemory(input, preflightResult.value);
  bindMemoryVectors(db, tableName, vars);
  const transactionResult = await runWithMintedProcessingLineage(
    authority,
    minted,
    async () => db.queryTransaction(statement, vars),
    { targetUserId: input.userId },
  );
  if (!transactionResult.ok) throw new ProducerPolicyRefusalError(transactionResult.reason);
}

type ProtectedSupersedeReplacement = Readonly<{
  id: string;
  l2?: string;
  text?: string;
  userId: string;
  embedding: number[];
  metadata?: Record<string, unknown>;
  scope: MemoryScope;
  sessionId?: string;
  writeSource: WriteSource;
}>;

export type ProtectedMemorySupersedeInput = Readonly<{
  previousId: string;
  replacement: ProtectedSupersedeReplacement;
  supersedeProvenance: SupersedeProvenance;
  inactiveReason?: string;
  tableName?: MemoryRecordTable;
  previousStaleFlags?: { staleSince: string; contradictedBy: string };
}>;

type SupersedeMetadataSnapshot = Readonly<{
  id: unknown;
  user_id: unknown;
  payload_user_id: unknown;
  processing_lineage: unknown;
  active: unknown;
  supersedes: unknown;
  superseded_by: unknown;
  lineage_root_id: unknown;
  inactive_at: unknown;
  inactive_reason: unknown;
  supersede_provenance: unknown;
  updated_at: unknown;
  payload_active: unknown;
  payload_inactive_at: unknown;
  payload_inactive_reason: unknown;
  payload_superseded_by_id: unknown;
  payload_supersedes_id: unknown;
  payload_lineage_root_id: unknown;
  payload_supersede_provenance: unknown;
  payload_updated_at: unknown;
  payload_write_source: unknown;
  payload_arbitration_outcome: unknown;
  payload_is_stale: unknown;
  payload_stale_since: unknown;
  payload_contradicted_by: unknown;
}>;

type ProtectedSupersedePreflight = Readonly<{
  previous: SupersedeMetadataSnapshot;
  replacement?: SupersedeMetadataSnapshot;
  mergedProcessingLineage: ProcessingLineageV1;
  lineageRootId: string;
}>;

function classifyAndJoinSupersedeLineage(
  incomingLineage: ProcessingLineageV1,
  storedValues: readonly unknown[],
): ProcessingLineageV1 {
  let joined: ProcessingLineageV1 = incomingLineage;
  for (const storedValue of storedValues) {
    const result = conservativeJoinProcessingLineage(
      { state: "minni_verified", lineage: joined },
      classifyProcessingLineage(storedValue),
    );
    if (!result.ok) throw new ProducerPolicyRefusalError("lineage_invalid");
    joined = result.lineage;
  }
  return joined;
}

function snapshotPresent(rows: readonly SupersedeMetadataSnapshot[]): SupersedeMetadataSnapshot | undefined {
  return rows.length === 1 ? rows[0] : undefined;
}

function supersedeMetadataSelect(tableName: MemoryRecordTable): string {
  // This projection is deliberately metadata-only. It is used for authority,
  // CAS, and outcome reconciliation; it must never expose payload text or
  // embeddings to the protected supersede control flow.
  return `SELECT id, user_id, payload.userId AS payload_user_id, processing_lineage,
                 active, supersedes, superseded_by, lineage_root_id, inactive_at,
                 inactive_reason, supersede_provenance, updated_at,
                 payload.active AS payload_active,
                 payload.inactiveAt AS payload_inactive_at,
                 payload.inactiveReason AS payload_inactive_reason,
                 payload.supersededById AS payload_superseded_by_id,
                 payload.supersedesId AS payload_supersedes_id,
                 payload.lineageRootId AS payload_lineage_root_id,
                 payload.supersede_provenance AS payload_supersede_provenance,
                 payload.updatedAt AS payload_updated_at,
                 payload.writeSource AS payload_write_source,
                 payload.arbitrationOutcome AS payload_arbitration_outcome,
                 payload.isStale AS payload_is_stale,
                 payload.staleSince AS payload_stale_since,
                 payload.contradictedBy AS payload_contradicted_by
          FROM type::record('${tableName}', $recordId);`;
}

async function readSupersedeMetadata(
  db: SurrealClient,
  tableName: MemoryRecordTable,
  recordId: string,
): Promise<SupersedeMetadataSnapshot | undefined> {
  const result = await db.query<SupersedeMetadataSnapshot>(
    supersedeMetadataSelect(tableName),
    { recordId },
  );
  return snapshotPresent(result[0] ?? []);
}

function sameSupersedeBranchWhere(prefix: string, row: SupersedeMetadataSnapshot): string {
  const expected = (field: string, suffix: string, value: unknown): string =>
    value === undefined ? `${field} = NONE` : `${field} = $${prefix}${suffix}`;
  const payloadExpected = (field: string, suffix: string, value: unknown): string =>
    value === undefined ? `${field} = NONE` : `${field} = $${prefix}${suffix}`;
  return `user_id = $${prefix}UserId
        AND ${payloadExpected("payload.userId", "PayloadUserId", row.payload_user_id)}
        AND processing_lineage = $${prefix}ProcessingLineage
        AND ${expected("active", "Active", row.active)}
        AND ${expected("supersedes", "Supersedes", row.supersedes)}
        AND ${expected("superseded_by", "SupersededBy", row.superseded_by)}
        AND ${expected("lineage_root_id", "LineageRootId", row.lineage_root_id)}
        AND ${expected("inactive_at", "InactiveAt", row.inactive_at)}
        AND ${expected("inactive_reason", "InactiveReason", row.inactive_reason)}
        AND ${expected("supersede_provenance", "SupersedeProvenance", row.supersede_provenance)}
        AND ${expected("updated_at", "UpdatedAt", row.updated_at)}
        AND ${payloadExpected("payload.active", "PayloadActive", row.payload_active)}
        AND ${payloadExpected("payload.inactiveAt", "PayloadInactiveAt", row.payload_inactive_at)}
        AND ${payloadExpected("payload.inactiveReason", "PayloadInactiveReason", row.payload_inactive_reason)}
        AND ${payloadExpected("payload.supersededById", "PayloadSupersededById", row.payload_superseded_by_id)}
        AND ${payloadExpected("payload.supersedesId", "PayloadSupersedesId", row.payload_supersedes_id)}
        AND ${payloadExpected("payload.lineageRootId", "PayloadLineageRootId", row.payload_lineage_root_id)}
        AND ${payloadExpected("payload.supersede_provenance", "PayloadSupersedeProvenance", row.payload_supersede_provenance)}
        AND ${payloadExpected("payload.updatedAt", "PayloadUpdatedAt", row.payload_updated_at)}
        AND ${payloadExpected("payload.writeSource", "PayloadWriteSource", row.payload_write_source)}
        AND ${payloadExpected("payload.arbitrationOutcome", "PayloadArbitrationOutcome", row.payload_arbitration_outcome)}
        AND ${payloadExpected("payload.isStale", "PayloadIsStale", row.payload_is_stale)}
        AND ${payloadExpected("payload.staleSince", "PayloadStaleSince", row.payload_stale_since)}
        AND ${payloadExpected("payload.contradictedBy", "PayloadContradictedBy", row.payload_contradicted_by)}`;
}

function snapshotVars(
  prefix: string,
  row: SupersedeMetadataSnapshot,
): Record<string, unknown> {
  return {
    [`${prefix}UserId`]: row.user_id,
    [`${prefix}PayloadUserId`]: row.payload_user_id,
    [`${prefix}ProcessingLineage`]: row.processing_lineage,
    [`${prefix}Active`]: row.active,
    [`${prefix}Supersedes`]: row.supersedes,
    [`${prefix}SupersededBy`]: row.superseded_by,
    [`${prefix}LineageRootId`]: row.lineage_root_id,
    [`${prefix}InactiveAt`]: row.inactive_at,
    [`${prefix}InactiveReason`]: row.inactive_reason,
    [`${prefix}SupersedeProvenance`]: row.supersede_provenance,
    [`${prefix}UpdatedAt`]: row.updated_at,
    [`${prefix}PayloadActive`]: row.payload_active,
    [`${prefix}PayloadInactiveAt`]: row.payload_inactive_at,
    [`${prefix}PayloadInactiveReason`]: row.payload_inactive_reason,
    [`${prefix}PayloadSupersededById`]: row.payload_superseded_by_id,
    [`${prefix}PayloadSupersedesId`]: row.payload_supersedes_id,
    [`${prefix}PayloadLineageRootId`]: row.payload_lineage_root_id,
    [`${prefix}PayloadSupersedeProvenance`]: row.payload_supersede_provenance,
    [`${prefix}PayloadUpdatedAt`]: row.payload_updated_at,
    [`${prefix}PayloadWriteSource`]: row.payload_write_source,
    [`${prefix}PayloadArbitrationOutcome`]: row.payload_arbitration_outcome,
    [`${prefix}PayloadIsStale`]: row.payload_is_stale,
    [`${prefix}PayloadStaleSince`]: row.payload_stale_since,
    [`${prefix}PayloadContradictedBy`]: row.payload_contradicted_by,
  };
}

function canonicalMetadataValue(value: unknown): string {
  if (value === undefined) return "<NONE>";
  if (value === null) return "<NULL>";
  if (value instanceof Date) return value.toISOString();
  if (typeof value === "object" && value !== null && "toJSON" in value && typeof value.toJSON === "function") {
    return canonicalMetadataValue(value.toJSON());
  }
  if (typeof value === "string") return value;
  if (typeof value === "object") {
    if ("id" in value && (value as { id?: unknown }).id !== undefined) {
      return `<record:${extractId(value)}>`;
    }
    try {
      return JSON.stringify(value, (_key, nested) => {
        if (!nested || typeof nested !== "object" || Array.isArray(nested)) return nested;
        return Object.fromEntries(Object.entries(nested).sort(([left], [right]) => left.localeCompare(right)));
      });
    } catch {
      return String(value);
    }
  }
  return String(value);
}

function sameMetadataValue(left: unknown, right: unknown): boolean {
  const leftCanonical = canonicalMetadataValue(left);
  const rightCanonical = canonicalMetadataValue(right);
  if (leftCanonical === rightCanonical) return true;
  if (left && typeof left === "object" && "id" in left && typeof right === "string") {
    return extractId(left) === extractId(right);
  }
  if (right && typeof right === "object" && "id" in right && typeof left === "string") {
    return extractId(right) === extractId(left);
  }
  return false;
}

function sameSupersedeSnapshot(left: SupersedeMetadataSnapshot | undefined, right: SupersedeMetadataSnapshot | undefined): boolean {
  if (!left || !right) return left === right;
  return sameMetadataValue(left.id, right.id)
    && sameMetadataValue(left.user_id, right.user_id)
    && sameMetadataValue(left.payload_user_id, right.payload_user_id)
    && sameMetadataValue(left.processing_lineage, right.processing_lineage)
    && sameMetadataValue(left.active, right.active)
    && sameMetadataValue(left.supersedes, right.supersedes)
    && sameMetadataValue(left.superseded_by, right.superseded_by)
    && sameMetadataValue(left.lineage_root_id, right.lineage_root_id)
    && sameMetadataValue(left.inactive_at, right.inactive_at)
    && sameMetadataValue(left.inactive_reason, right.inactive_reason)
    && sameMetadataValue(left.supersede_provenance, right.supersede_provenance)
    && sameMetadataValue(left.updated_at, right.updated_at)
    && sameMetadataValue(left.payload_active, right.payload_active)
    && sameMetadataValue(left.payload_inactive_at, right.payload_inactive_at)
    && sameMetadataValue(left.payload_inactive_reason, right.payload_inactive_reason)
    && sameMetadataValue(left.payload_superseded_by_id, right.payload_superseded_by_id)
    && sameMetadataValue(left.payload_supersedes_id, right.payload_supersedes_id)
    && sameMetadataValue(left.payload_lineage_root_id, right.payload_lineage_root_id)
    && sameMetadataValue(left.payload_supersede_provenance, right.payload_supersede_provenance)
    && sameMetadataValue(left.payload_updated_at, right.payload_updated_at)
    && sameMetadataValue(left.payload_write_source, right.payload_write_source)
    && sameMetadataValue(left.payload_arbitration_outcome, right.payload_arbitration_outcome)
    && sameMetadataValue(left.payload_is_stale, right.payload_is_stale)
    && sameMetadataValue(left.payload_stale_since, right.payload_stale_since)
    && sameMetadataValue(left.payload_contradicted_by, right.payload_contradicted_by);
}

function protectedSupersedeExpectedState(
  input: ProtectedMemorySupersedeInput,
  preflight: ProtectedSupersedePreflight,
  now: string,
): { previous: SupersedeMetadataSnapshot; replacement: SupersedeMetadataSnapshot } {
  const inactiveReason = input.inactiveReason ?? "superseded";
  const previous: SupersedeMetadataSnapshot = {
    ...preflight.previous,
    processing_lineage: preflight.mergedProcessingLineage,
    active: false,
    superseded_by: input.replacement.id,
    lineage_root_id: preflight.lineageRootId,
    inactive_at: now,
    inactive_reason: inactiveReason,
    supersede_provenance: input.supersedeProvenance,
    updated_at: now,
    payload_active: false,
    payload_inactive_at: now,
    payload_inactive_reason: inactiveReason,
    payload_superseded_by_id: input.replacement.id,
    payload_lineage_root_id: preflight.lineageRootId,
    payload_supersede_provenance: input.supersedeProvenance,
    payload_updated_at: now,
    ...(input.previousStaleFlags
      ? {
          payload_is_stale: true,
          payload_stale_since: input.previousStaleFlags.staleSince,
          payload_contradicted_by: input.previousStaleFlags.contradictedBy,
        }
      : {}),
  };
  const replacement: SupersedeMetadataSnapshot = preflight.replacement
    ? {
        ...preflight.replacement,
        processing_lineage: preflight.mergedProcessingLineage,
        supersedes: input.previousId,
        lineage_root_id: preflight.lineageRootId,
        supersede_provenance: input.supersedeProvenance,
        updated_at: now,
        payload_supersedes_id: input.previousId,
        payload_lineage_root_id: preflight.lineageRootId,
        payload_updated_at: now,
        payload_write_source: input.replacement.writeSource,
        payload_arbitration_outcome: "supersede",
        payload_supersede_provenance: input.supersedeProvenance,
      }
    : {
        id: input.replacement.id,
        user_id: input.replacement.userId,
        payload_user_id: input.replacement.userId,
        processing_lineage: preflight.mergedProcessingLineage,
        active: true,
        supersedes: input.previousId,
        superseded_by: undefined,
        lineage_root_id: preflight.lineageRootId,
        inactive_at: undefined,
        inactive_reason: undefined,
        supersede_provenance: input.supersedeProvenance,
        updated_at: now,
        payload_active: true,
        payload_inactive_at: undefined,
        payload_inactive_reason: undefined,
        payload_superseded_by_id: undefined,
        payload_supersedes_id: input.previousId,
        payload_lineage_root_id: preflight.lineageRootId,
        payload_supersede_provenance: input.supersedeProvenance,
        payload_updated_at: now,
        payload_write_source: input.replacement.writeSource,
        payload_arbitration_outcome: "supersede",
        payload_is_stale: undefined,
        payload_stale_since: undefined,
        payload_contradicted_by: undefined,
      };
  return { previous, replacement };
}

function supersedeOutcome(
  previous: SupersedeMetadataSnapshot | undefined,
  replacement: SupersedeMetadataSnapshot | undefined,
  input: ProtectedMemorySupersedeInput,
  preflight: ProtectedSupersedePreflight,
  now: string,
): "committed" | "rolled_back" | "inconsistent_or_unresolved" {
  const expected = protectedSupersedeExpectedState(input, preflight, now);
  if (sameSupersedeSnapshot(previous, expected.previous)
    && sameSupersedeSnapshot(replacement, expected.replacement)) return "committed";

  const previousRolledBack = sameSupersedeSnapshot(previous, preflight.previous);
  const replacementRolledBack = input.replacement.id === input.previousId
    ? false
    : preflight.replacement === undefined
      ? replacement === undefined
      : sameSupersedeSnapshot(replacement, preflight.replacement);
  if (previousRolledBack && replacementRolledBack) return "rolled_back";
  return "inconsistent_or_unresolved";
}

/**
 * Supersedes one known protected Minni row through an atomic CREATE/UPDATE
 * transaction. This is intentionally a separate entry point from generic
 * arbitration: protected content never becomes a similarity candidate or a
 * judge input, and the opaque mint is the only authority for the lineage.
 */
export async function supersedeMemoryWithProcessingLineage(
  db: SurrealClient,
  authority: ProducerAuthority,
  minted: MintedProcessingLineage | unknown,
  input: ProtectedMemorySupersedeInput,
): Promise<void> {
  const tableName = input.tableName ?? PRIMARY_MEMORY_TABLE;
  const replacement = input.replacement;
  if (replacement.id === input.previousId) {
    throw new ProducerPolicyRefusalError("lineage_invalid");
  }
  if (replacement.scope === "global") {
    throw new ProducerPolicyRefusalError("lineage_invalid");
  }
  const text = replacement.l2 ?? replacement.text ?? "";
  if (!text || text.trim() === "") {
    throw new Error("supersedeMemoryWithProcessingLineage: text must be non-empty");
  }

  // Exact mint validation runs before any row metadata is read. A structural
  // copy or parsed lineage DTO cannot reach this preflight callback.
  const preflightResult = await runWithMintedProcessingLineage(
    authority,
    minted,
    async (incomingLineage, context): Promise<ProtectedSupersedePreflight> => {
      if (replacement.userId !== context.targetUserId) {
        throw new ProducerPolicyRefusalError("target_user_mismatch");
      }
      const { wouldCreateCycle } = await import("../../lifecycle/semion/dag-guard.js");
      if (await wouldCreateCycle(db as any, replacement.id, input.previousId, replacement.userId, tableName)) {
        throw new ProducerPolicyRefusalError("lineage_invalid");
      }
      const previous = await readSupersedeMetadata(db, tableName, input.previousId);
      if (!previous || previous.user_id !== context.targetUserId || previous.active !== true) {
        throw new ProducerPolicyRefusalError("lineage_invalid");
      }
      const replacementRow = await readSupersedeMetadata(db, tableName, replacement.id);
      if (replacementRow && replacementRow.user_id !== context.targetUserId) {
        throw new ProducerPolicyRefusalError("lineage_invalid");
      }
      const stored = replacementRow
        ? [previous.processing_lineage, replacementRow.processing_lineage]
        : [previous.processing_lineage];
      const mergedProcessingLineage = classifyAndJoinSupersedeLineage(incomingLineage, stored);
      const lineageRootId = typeof previous.lineage_root_id === "string"
        ? previous.lineage_root_id
        : input.previousId;
      return {
        previous,
        replacement: replacementRow,
        mergedProcessingLineage,
        lineageRootId,
      };
    },
    { targetUserId: replacement.userId },
  );
  if (!preflightResult.ok) throw new ProducerPolicyRefusalError(preflightResult.reason);

  const preflight = preflightResult.value;
  const now = new Date().toISOString();
  const vars: Record<string, unknown> = {
    now,
    previousId: input.previousId,
    replacementId: replacement.id,
    mergedProcessingLineage: preflight.mergedProcessingLineage,
    lineageRootId: preflight.lineageRootId,
    supersedeProvenance: input.supersedeProvenance,
    inactiveReason: input.inactiveReason ?? "superseded",
    supersededById: replacement.id,
    writeSource: replacement.writeSource,
    ...snapshotVars("previous", preflight.previous),
    ...(preflight.replacement ? snapshotVars("replacement", preflight.replacement) : {}),
  };
  const statements: string[] = [];

  if (preflight.replacement) {
    statements.push(`
      LET $replacementRows = (
        UPDATE type::record('${tableName}', $replacementId) SET
          processing_lineage = $mergedProcessingLineage,
          supersedes = $previousId,
          lineage_root_id = $lineageRootId,
          supersede_provenance = $supersedeProvenance,
          updated_at = <datetime>$now,
          payload.supersedesId = $previousId,
          payload.lineageRootId = $lineageRootId,
          payload.updatedAt = $now,
          payload.writeSource = $writeSource,
          payload.arbitrationOutcome = 'supersede',
          payload.supersede_provenance = $supersedeProvenance
        WHERE ${sameSupersedeBranchWhere("replacement", preflight.replacement)}
        RETURN VALUE id
      );
      IF array::len($replacementRows) != 1 {
        THROW "protected supersede replacement compare-and-set failed";
      };
    `);
  } else {
    const { statement, vars: createVars } = composeProtectedCreateMemory(
      replacement.id,
      text,
      replacement.userId,
      replacement.embedding,
      {
        ...replacement.metadata,
        writeSource: replacement.writeSource,
        arbitrationOutcome: "supersede",
        supersede_provenance: input.supersedeProvenance,
      },
      replacement.scope,
      replacement.sessionId,
      {
        active: true,
        supersedesId: input.previousId,
        lineageRootId: preflight.lineageRootId,
      },
      tableName,
      preflight.mergedProcessingLineage,
      "protected_supersede_",
      now,
    );
    const createWithReturn = `${statement.replace(/;\s*$/, "")} RETURN VALUE id`;
    statements.push(`
      LET $replacementRows = (${createWithReturn});
      IF $replacementRows = NONE {
        THROW "protected supersede replacement create affected unexpected rows";
      };
    `);
    bindMemoryVectors(db, tableName, createVars);
    Object.assign(vars, createVars);
    statements.push(`
      LET $replacementBookkeepingRows = (
        UPDATE type::record('${tableName}', $replacementId) SET
          supersede_provenance = $supersedeProvenance
        RETURN VALUE id
      );
      IF array::len($replacementBookkeepingRows) != 1 {
        THROW "protected supersede replacement bookkeeping failed";
      };
    `);
  }

  const staleFlagsClause = input.previousStaleFlags
    ? `,
          payload.isStale = true,
          payload.staleSince = $staleSince,
          payload.contradictedBy = $contradictedBy`
    : "";
  if (input.previousStaleFlags) {
    vars.staleSince = input.previousStaleFlags.staleSince;
    vars.contradictedBy = input.previousStaleFlags.contradictedBy;
  }
  statements.push(`
    LET $previousRows = (
      UPDATE type::record('${tableName}', $previousId) SET
        processing_lineage = $mergedProcessingLineage,
        active = false,
        inactive_at = <datetime>$now,
        inactive_reason = $inactiveReason,
        superseded_by = $supersededById,
        lineage_root_id = $lineageRootId,
        supersede_provenance = $supersedeProvenance,
        payload.active = false,
        payload.inactiveAt = $now,
        payload.inactiveReason = $inactiveReason,
        payload.supersededById = $supersededById,
        payload.lineageRootId = $lineageRootId,
        payload.supersede_provenance = $supersedeProvenance,
        payload.updatedAt = $now,
        updated_at = <datetime>$now${staleFlagsClause}
      WHERE ${sameSupersedeBranchWhere("previous", preflight.previous)}
      RETURN VALUE id
    );
    IF array::len($previousRows) != 1 {
      THROW "protected supersede previous compare-and-set failed";
    };
  `);

  // This is the second and immediate opaque-mint check. All awaited metadata
  // reads and lineage joins happen before it; a revoked/changed authority
  // therefore cannot reuse a successful preflight. A returned authority
  // refusal is known before any transaction attempt and is not reconciled.
  let transactionResult: Awaited<ReturnType<typeof runWithMintedProcessingLineage<void>>>;
  try {
    transactionResult = await runWithMintedProcessingLineage(
      authority,
      minted,
      async () => db.queryTransaction(statements.join("\n"), vars),
      { targetUserId: replacement.userId },
    );
  } catch (error) {
    // queryTransaction deliberately treats a post-COMMIT connection failure as
    // ambiguous. Reconcile only bounded metadata and attach the classification;
    // never retry a non-idempotent supersede from an SDK error.
    try {
      const [previousAfter, replacementAfter] = await Promise.all([
        readSupersedeMetadata(db, tableName, input.previousId),
        readSupersedeMetadata(db, tableName, replacement.id),
      ]);
      const outcome = supersedeOutcome(previousAfter, replacementAfter, input, preflight, now);
      if (error instanceof Error) {
        Object.assign(error, {
          protectedSupersedeOutcome: outcome,
          protectedSupersedeMetadataReadback: {
            previousExists: previousAfter !== undefined,
            replacementExists: replacementAfter !== undefined,
          },
        });
      }
    } catch {
      // Preserve the original transaction/authority error when reconciliation
      // itself cannot complete; no stronger outcome claim is safe.
    }
    throw error;
  }
  if (!transactionResult.ok) throw new ProducerPolicyRefusalError(transactionResult.reason);
}

/**
 * Updates an existing memory's text, embedding, and updated_at timestamp.
 * Used by write arbitration merge-update resolution.
 *
 * 52e.3: Preserves the original record's created_at, user_id, scope, and session_id.
 *
 * Rúnir-h435.1 PIN-7 [R1-2, R2-2, R7-3]: `atomicFactAction` is REQUIRED.
 * "clear" appends `payload.atomicFact = NONE` to the SET clause; "retain" leaves
 * the SET clause byte-identical to pre-h435.1 HEAD (never blind-writes the
 * incoming triple onto the merged row).
 */
export async function updateMemoryText(
  db: SurrealClient,
  id: string,
  newText: string,
  embedding: number[],
  writeSource: WriteSource,
  // Rúnir-h435.1 PIN-7: required merge-clear action (computed by mergeAtomicFactAction).
  atomicFactAction: "retain" | "clear",
  continuityMetadata?: {
    memoryRole?: MemoryRole;
    validAt?: string;
    continuitySubjectKey?: string;
  },
  // Rúnir-ekos B4: defaults to the current-era table, never the legacy one.
  tableName: MemoryRecordTable = PRIMARY_MEMORY_TABLE,
): Promise<void> {
  if (!newText || newText.trim() === '') {
    throw new Error('updateMemoryText: newText must be non-empty');
  }
  const now = new Date().toISOString();
  const textNorm = newText.toLowerCase().trim();
  // MIM-70 guard: this function uses SET (not CONTENT), so payload.pinnedAt
  // is never overwritten — it is preserved on the existing record automatically.
  // Rúnir-h435.1 PIN-7: clear appends payload.atomicFact = NONE; retain is byte-identical to HEAD.
  const atomicFactClearClause =
    atomicFactAction === "clear" ? ",\n       payload.atomicFact = NONE" : "";
  const result = await db.query(
    `UPDATE type::record('${tableName}', $recordId) SET
       embedding = $embedding ?? NONE,
       payload.l2 = $newText,
       payload.updatedAt = $now,
       payload.writeSource = $writeSource,
       payload.arbitrationOutcome = $arbitrationOutcome,
       payload.active = true,
       payload.inactiveAt = NONE,
       payload.inactiveReason = NONE,
       payload.invalidAt = NONE,
       payload.memoryRole = $memoryRole,
       payload.validAt = $validAt,
       payload.continuitySubjectKey = $continuitySubjectKey,
       text_norm = $textNorm,
       active = true,
       inactive_at = NONE,
       inactive_reason = NONE,
       invalid_at = NONE,
       memory_role = $memoryRole,
       valid_at = IF $validAt != NONE THEN <datetime>$validAt ELSE NONE END,
       updated_at = <datetime>$now${atomicFactClearClause}
     WHERE processing_lineage = NONE
     RETURN VALUE id;`,
    {
      recordId: id,
      embedding: storedEmbedding(db, tableName, embedding),
      newText,
      now,
      writeSource,
      arbitrationOutcome: "merge-update",
      textNorm,
      memoryRole: continuityMetadata?.memoryRole ?? undefined,
      validAt: continuityMetadata?.validAt ?? undefined,
      continuitySubjectKey: continuityMetadata?.continuitySubjectKey ?? undefined,
    },
    { semiote: id },
  );
  if (db instanceof SurrealClient && Array.isArray(result[0]) && result[0].length === 0) {
    // A guarded no-op must not look like a committed merge. Re-read only the
    // row identity and lineage so the refusal stays content-free; a missing
    // row is also refused, rather than inventing a successful write receipt.
    const presence = await db.query<{ id: unknown; processing_lineage: unknown }>(
      `SELECT id, processing_lineage FROM type::record('${tableName}', $recordId);`,
      { recordId: id },
      "unrelated",
    );
    if ((presence[0] ?? []).length > 0) {
      throw new ProducerPolicyRefusalError("lineage_present");
    }
    throw new ProducerPolicyRefusalError("lineage_invalid");
  }
}

type GenericSupersedeReplacement = Readonly<{
  id: string;
  text: string;
  userId: string;
  embedding: readonly number[];
  metadata?: Readonly<Record<string, unknown>>;
  scope: MemoryScope;
  sessionId?: string;
  writeSource: WriteSource;
}>;

/**
 * Non-content eligibility facts read before any complete-row witness.  The
 * optional values are deliberately reduced to plain strings/booleans by the
 * server projection; stored RecordId/Uuid/DateTime values never cross this
 * boundary as SDK objects.
 */
type GenericSupersedeMetadata = Readonly<{
  id: string;
  user_id: string;
  payload_user_id: string;
  lineage_absent: boolean;
  active?: boolean;
  supersedes?: string;
  superseded_by?: string;
  lineage_root_id?: string;
  inactive_at?: string;
  inactive_reason?: string;
  supersede_provenance?: string;
  scope?: string;
  session_id?: string;
  valid_at?: string;
  invalid_at?: string;
  created_at?: string;
  updated_at: string;
  payload_active?: boolean;
  payload_inactive_at?: string;
  payload_inactive_reason?: string;
  payload_superseded_by_id?: string;
  payload_supersedes_id?: string;
  payload_lineage_root_id?: string;
  payload_supersede_provenance?: string;
  payload_updated_at?: string;
  payload_write_source?: string;
  payload_arbitration_outcome?: string;
  payload_is_stale?: boolean;
  payload_stale_since?: string;
  payload_contradicted_by?: string;
  payload_scope?: string;
  payload_session_id?: string;
  payload_valid_at?: string;
  payload_invalid_at?: string;
  payload_created_at?: string;
}>;

/** Plain server-owned H1 witness; rich stored SDK values never cross this boundary. */
type GenericSupersedeRowWitness = GenericSupersedeMetadata & Readonly<{
  row_digest: string;
}>;

type GenericSupersedePreparedState = Readonly<{
  db: unknown;
  tableName: MemoryRecordTable;
  userId: string;
  previousId: string;
  replacement: GenericSupersedeReplacement;
  replacementExists: boolean;
  previousMetadata?: GenericSupersedeRowWitness;
  replacementMetadata?: GenericSupersedeRowWitness;
  supersedeProvenance: SupersedeProvenance;
  inactiveReason: string;
  previousStaleFlags?: Readonly<{ staleSince: string; contradictedBy: string }>;
  lineageRootId: string;
  payloadClockPresence: Readonly<{
    createdAt: boolean;
    updatedAt: boolean;
  }>;
  /** Compatibility-only clock for non-production controlled mocks. */
  now?: string;
}>;

/** Opaque H1 preparation token. Runtime ownership is checked through the private WeakMap. */
export type PreparedGenericSupersede = Readonly<{
  readonly kind: "prepared-generic-supersede";
}>;

const preparedGenericSupersedes = new WeakMap<object, GenericSupersedePreparedState>();

function rejectProxyValue(value: object, path: string): void {
  if (nodeTypes.isProxy(value)) {
    throw new Error(`supersedeMemory: Proxy values are unsupported at ${path}`);
  }
}

function cloneAndFreezePreparedValue<T>(
  value: T,
  seen = new WeakMap<object, unknown>(),
  visiting = new WeakSet<object>(),
  path = "$",
  // Set only for a similarity-search candidate. Its internal lineage carrier is
  // left out of the copy, at this level only and without being read. Every
  // other symbol key, and the carrier at any other depth, is still rejected.
  dropLineageCarrier = false,
): T {
  if (value === null || value === undefined) return value;
  const valueType = typeof value;
  if (valueType === "function" || valueType === "symbol") {
    throw new Error(`supersedeMemory: executable or symbol value at ${path}`);
  }
  if (valueType !== "object") {
    if (valueType === "number" && !Number.isFinite(value as number)) {
      throw new Error(`supersedeMemory: non-finite number at ${path}`);
    }
    return value;
  }
  rejectProxyValue(value, path);
  if (visiting.has(value)) throw new Error(`supersedeMemory: circular prepared value at ${path}`);
  const existing = seen.get(value);
  if (existing) return existing as T;

  let prototype: object | null;
  try {
    prototype = Object.getPrototypeOf(value);
  } catch (error) {
    throw new Error(`supersedeMemory: unsupported prepared value at ${path}`, { cause: error });
  }
  if (prototype !== null) rejectProxyValue(prototype, `${path} prototype`);

  // Native Date is the sole non-plain input object admitted by this source
  // boundary. Check the immediate intrinsic prototype only: `instanceof Date`
  // walks caller-controlled prototypes and can invoke a Proxy trap. Calling
  // the intrinsic reads the internal slot without invoking caller methods or
  // serializers.
  if (prototype === Date.prototype) {
    let timestamp: number;
    try {
      timestamp = Date.prototype.getTime.call(value);
    } catch (error) {
      throw new Error(`supersedeMemory: unsupported Date value at ${path}`, { cause: error });
    }
    const dateKeys = Reflect.ownKeys(value);
    if (dateKeys.length > 0) {
      throw new Error(`supersedeMemory: decorated Date is unsupported at ${path}`);
    }
    const copied = Object.freeze(new Date(timestamp));
    seen.set(value, copied);
    return copied as T;
  }

  if (Array.isArray(value)) {
    if (prototype !== Array.prototype) {
      throw new Error(`supersedeMemory: unsupported prepared array prototype at ${path}`);
    }
    const keys = Reflect.ownKeys(value);
    const lengthDescriptor = Object.getOwnPropertyDescriptor(value, "length");
    if (!lengthDescriptor || !("value" in lengthDescriptor)
      || typeof lengthDescriptor.value !== "number"
      || !Number.isSafeInteger(lengthDescriptor.value)
      || lengthDescriptor.value < 0) {
      throw new Error(`supersedeMemory: array length is not a data property at ${path}`);
    }
    const copy: unknown[] = new Array(lengthDescriptor.value);
    seen.set(value, copy);
    visiting.add(value);
    try {
      for (const key of keys) {
        if (key === "length") continue;
        if (typeof key !== "string" || !/^0$|^[1-9][0-9]*$/.test(key)) {
          const unsupportedDescriptor = Object.getOwnPropertyDescriptor(value, key);
          if (unsupportedDescriptor && !("value" in unsupportedDescriptor)) {
            throw new Error(`supersedeMemory: accessor properties are unsupported at ${path}[${String(key)}]`);
          }
          throw new Error(`supersedeMemory: unsupported array property at ${path}[${String(key)}]`);
        }
        const index = Number(key);
        if (!Number.isSafeInteger(index) || index < 0 || index >= lengthDescriptor.value) {
          throw new Error(`supersedeMemory: unsupported array index at ${path}[${key}]`);
        }
        const descriptor = Object.getOwnPropertyDescriptor(value, key);
        if (!descriptor || !("value" in descriptor)) {
          throw new Error(`supersedeMemory: accessor properties are unsupported at ${path}[${String(key)}]`);
        }
        Object.defineProperty(copy, key, {
          ...descriptor,
          value: cloneAndFreezePreparedValue(descriptor.value, seen, visiting, `${path}[${String(key)}]`),
        });
      }
      Object.defineProperty(copy, "length", { ...lengthDescriptor, value: lengthDescriptor.value });
      return Object.freeze(copy) as T;
    } finally {
      visiting.delete(value);
    }
  }
  if (prototype !== Object.prototype && prototype !== null) {
    throw new Error(`supersedeMemory: unsupported prepared object prototype at ${path}`);
  }
  const keys = Reflect.ownKeys(value);
  const copy = Object.create(prototype) as Record<PropertyKey, unknown>;
  seen.set(value, copy);
  visiting.add(value);
  try {
    for (const key of keys) {
      if (typeof key === "symbol") {
        if (dropLineageCarrier && isSearchHitLineageKey(key)) continue;
        throw new Error(`supersedeMemory: symbol property is unsupported at ${path}`);
      }
      const descriptor = Object.getOwnPropertyDescriptor(value, key);
      if (!descriptor || !("value" in descriptor)) {
        throw new Error(`supersedeMemory: accessor properties are unsupported at ${path}.${String(key)}`);
      }
      Object.defineProperty(copy, key, {
        ...descriptor,
        value: cloneAndFreezePreparedValue(descriptor.value, seen, visiting, `${path}.${String(key)}`),
      });
    }
    return Object.freeze(copy) as T;
  } finally {
    visiting.delete(value);
  }
}

function genericSupersedeMetadataSelect(tableName: MemoryRecordTable): string {
  // This first query is deliberately non-content. It must reject lineage,
  // user, lifecycle, scope, provenance, and bookkeeping mismatches before the
  // complete-row witness examines the stored body, payload, embedding, or any
  // other rich value. String casts keep stored SDK values server-owned while
  // boolean branch facts remain primitive.
  return `SELECT <string>id AS id,
                  <string>user_id AS user_id,
                  <string>payload.userId AS payload_user_id,
                  processing_lineage = NONE AS lineage_absent,
                  ${GENERIC_SUPERSEDE_FACTS.map((fact) => fact.kind === "boolean"
                    ? `${fact.field} AS ${fact.key}`
                    : `<string>${fact.field} AS ${fact.key}`).join(",\n                  ")}
           FROM type::record('${tableName}', $recordId);`;
}

type GenericSupersedeFact = Readonly<{
  field: string;
  key: string;
  suffix: string;
  kind: "boolean" | "string";
}>;

// These are the existing generic branch facts that the sourceb protected
// writer already treats as CAS metadata. H1 repeats them in its own plain
// projection; it does not broaden the protected writer's semantics.
const GENERIC_SUPERSEDE_FACTS: readonly GenericSupersedeFact[] = Object.freeze([
  { field: "active", key: "active", suffix: "Active", kind: "boolean" },
  { field: "supersedes", key: "supersedes", suffix: "Supersedes", kind: "string" },
  { field: "superseded_by", key: "superseded_by", suffix: "SupersededBy", kind: "string" },
  { field: "lineage_root_id", key: "lineage_root_id", suffix: "LineageRootId", kind: "string" },
  { field: "inactive_at", key: "inactive_at", suffix: "InactiveAt", kind: "string" },
  { field: "inactive_reason", key: "inactive_reason", suffix: "InactiveReason", kind: "string" },
  { field: "supersede_provenance", key: "supersede_provenance", suffix: "SupersedeProvenance", kind: "string" },
  { field: "scope", key: "scope", suffix: "Scope", kind: "string" },
  { field: "session_id", key: "session_id", suffix: "SessionId", kind: "string" },
  { field: "valid_at", key: "valid_at", suffix: "ValidAt", kind: "string" },
  { field: "invalid_at", key: "invalid_at", suffix: "InvalidAt", kind: "string" },
  { field: "created_at", key: "created_at", suffix: "CreatedAt", kind: "string" },
  { field: "updated_at", key: "updated_at", suffix: "UpdatedAt", kind: "string" },
  { field: "payload.active", key: "payload_active", suffix: "PayloadActive", kind: "boolean" },
  { field: "payload.inactiveAt", key: "payload_inactive_at", suffix: "PayloadInactiveAt", kind: "string" },
  { field: "payload.inactiveReason", key: "payload_inactive_reason", suffix: "PayloadInactiveReason", kind: "string" },
  { field: "payload.supersededById", key: "payload_superseded_by_id", suffix: "PayloadSupersededById", kind: "string" },
  { field: "payload.supersedesId", key: "payload_supersedes_id", suffix: "PayloadSupersedesId", kind: "string" },
  { field: "payload.lineageRootId", key: "payload_lineage_root_id", suffix: "PayloadLineageRootId", kind: "string" },
  { field: "payload.supersede_provenance", key: "payload_supersede_provenance", suffix: "PayloadSupersedeProvenance", kind: "string" },
  { field: "payload.updatedAt", key: "payload_updated_at", suffix: "PayloadUpdatedAt", kind: "string" },
  { field: "payload.writeSource", key: "payload_write_source", suffix: "PayloadWriteSource", kind: "string" },
  { field: "payload.arbitrationOutcome", key: "payload_arbitration_outcome", suffix: "PayloadArbitrationOutcome", kind: "string" },
  { field: "payload.isStale", key: "payload_is_stale", suffix: "PayloadIsStale", kind: "boolean" },
  { field: "payload.staleSince", key: "payload_stale_since", suffix: "PayloadStaleSince", kind: "string" },
  { field: "payload.contradictedBy", key: "payload_contradicted_by", suffix: "PayloadContradictedBy", kind: "string" },
  { field: "payload.scope", key: "payload_scope", suffix: "PayloadScope", kind: "string" },
  { field: "payload.sessionId", key: "payload_session_id", suffix: "PayloadSessionId", kind: "string" },
  { field: "payload.validAt", key: "payload_valid_at", suffix: "PayloadValidAt", kind: "string" },
  { field: "payload.invalidAt", key: "payload_invalid_at", suffix: "PayloadInvalidAt", kind: "string" },
  { field: "payload.createdAt", key: "payload_created_at", suffix: "PayloadCreatedAt", kind: "string" },
]);

function genericSupersedeBranchWhere(
  prefix: string,
  tableName: MemoryRecordTable,
  recordIdVariable: string,
  row: GenericSupersedeMetadata,
): string {
  const predicates = [
    `id = type::record('${tableName}', $${recordIdVariable})`,
    `user_id = $${prefix}UserId`,
    `<string>payload.userId = $${prefix}PayloadUserId`,
    "processing_lineage = NONE",
  ];
  for (const fact of GENERIC_SUPERSEDE_FACTS) {
    const value = (row as Record<string, unknown>)[fact.key];
    predicates.push(value === undefined
      ? `${fact.field} = NONE`
      : `${fact.kind === "string" ? `<string>${fact.field}` : fact.field} = $${prefix}${fact.suffix}`);
  }
  return predicates.join("\n        AND ");
}

function genericSupersedeDigestSelect(
  tableName: MemoryRecordTable,
  row: GenericSupersedeMetadata,
): string {
  // The digest subquery and its outer selector carry the exact same branch
  // predicates. This prevents a body witness from being computed for a row
  // that changed user, lineage, lifecycle, scope, provenance, or version
  // between the metadata and witness reads.
  const branch = (prefix: string): string => genericSupersedeBranchWhere(
    prefix,
    tableName,
    "recordId",
    row,
  );
  return `SELECT crypto::sha256(<string>(SELECT * FROM type::record('${tableName}', $recordId)
                 WHERE ${branch("witness")})[0]) AS row_digest
           FROM type::record('${tableName}', $recordId)
           WHERE ${branch("witness")};`;
}

function validateGenericSupersedeMetadata(
  row: Record<string, unknown>,
): GenericSupersedeMetadata {
  const id = row.id;
  const userId = row.user_id;
  const payloadUserId = row.payload_user_id;
  const lineageAbsent = row.lineage_absent;
  const updatedAt = row.updated_at;
  if (typeof id !== "string"
    || typeof userId !== "string"
    || typeof payloadUserId !== "string"
    || typeof lineageAbsent !== "boolean"
    || typeof updatedAt !== "string") {
    throw new Error("supersedeMemory: server metadata is not a complete plain projection");
  }
  const values: Record<string, unknown> = { id, user_id: userId, payload_user_id: payloadUserId, lineage_absent: lineageAbsent };
  for (const fact of GENERIC_SUPERSEDE_FACTS) {
    const value = row[fact.key];
    if (value === undefined || value === null) continue;
    if ((fact.kind === "boolean" && typeof value !== "boolean")
      || (fact.kind === "string" && typeof value !== "string")) {
      throw new Error(`supersedeMemory: server metadata field ${fact.key} is not a plain value`);
    }
    values[fact.key] = value;
  }
  if (values.updated_at !== updatedAt) {
    throw new Error("supersedeMemory: server metadata updated_at projection is inconsistent");
  }
  return Object.freeze({ ...values, updated_at: updatedAt } as GenericSupersedeMetadata);
}

async function readGenericSupersedeMetadata(
  db: SurrealClient,
  tableName: MemoryRecordTable,
  recordId: string,
): Promise<GenericSupersedeMetadata | undefined> {
  const result = await db.query<Record<string, unknown>>(
    genericSupersedeMetadataSelect(tableName),
    { recordId },
    "unrelated",
  );
  const row = result[0]?.[0];
  return row ? validateGenericSupersedeMetadata(row) : undefined;
}

async function readGenericSupersedeWitness(
  db: SurrealClient,
  tableName: MemoryRecordTable,
  recordId: string,
  metadata: GenericSupersedeMetadata,
): Promise<GenericSupersedeRowWitness> {
  const result = await db.query<Record<string, unknown>>(
    genericSupersedeDigestSelect(tableName, metadata),
    {
      recordId,
      ...genericSupersedeWitnessVars("witness", { ...metadata, row_digest: "" }),
    },
    "unrelated",
  );
  const row = result[0]?.[0];
  const digest = row?.row_digest;
  if (!row || typeof digest !== "string" || !/^[0-9a-f]{64}$/.test(digest)) {
    throw new Error("supersedeMemory: metadata changed before complete-row witness");
  }
  return Object.freeze({ ...metadata, row_digest: digest });
}

function sameGenericSupersedeBranchWhere(
  prefix: string,
  tableName: MemoryRecordTable,
  recordIdVariable: string,
  row: GenericSupersedeRowWitness,
): string {
  return `${genericSupersedeBranchWhere(prefix, tableName, recordIdVariable, row)}
        AND crypto::sha256(<string>(SELECT * FROM type::record('${tableName}', $${recordIdVariable})
          WHERE ${genericSupersedeBranchWhere(prefix, tableName, recordIdVariable, row)})[0]) = $${prefix}RowDigest`;
}

function genericSupersedeWitnessVars(
  prefix: string,
  row: GenericSupersedeRowWitness,
): Record<string, unknown> {
  const vars: Record<string, unknown> = {
    [`${prefix}UserId`]: row.user_id,
    [`${prefix}PayloadUserId`]: row.payload_user_id,
    [`${prefix}UpdatedAt`]: row.updated_at,
    [`${prefix}RowDigest`]: row.row_digest,
  };
  for (const fact of GENERIC_SUPERSEDE_FACTS) {
    const value = (row as Record<string, unknown>)[fact.key];
    if (value !== undefined) vars[`${prefix}${fact.suffix}`] = value;
  }
  return vars;
}

function mintPreparedGenericSupersede(
  state: GenericSupersedePreparedState,
): PreparedGenericSupersede {
  const token = Object.freeze({ kind: "prepared-generic-supersede" as const });
  preparedGenericSupersedes.set(token, state);
  return token;
}

function getPreparedGenericSupersede(
  plan: PreparedGenericSupersede,
): GenericSupersedePreparedState {
  if (!plan || typeof plan !== "object") {
    throw new Error("supersedeMemory: prepared plan is not owned");
  }
  const state = preparedGenericSupersedes.get(plan);
  if (!state) throw new Error("supersedeMemory: prepared plan is not owned");
  return state;
}

function validateGenericTableName(value: unknown): MemoryRecordTable {
  if (value !== "semiote" && value !== "memories") {
    throw new Error("supersedeMemory: unsupported table name");
  }
  return value;
}

function validateGenericString(value: unknown, label: string, allowUndefined = false): string | undefined {
  if (value === undefined && allowUndefined) return undefined;
  if (typeof value !== "string" || value.length === 0) {
    throw new Error(`supersedeMemory: ${label} must be a non-empty string`);
  }
  return value;
}

// `payload.writeSource` holds either vocabulary. Direct callers pass the
// arbitration source. Capture and store requests reach here through the write
// arbitrator, which forwards the runtime's own label from the fact's metadata,
// as it does when it creates a fact.
const GENERIC_SUPERSEDE_WRITE_SOURCES: ReadonlySet<unknown> = new Set<WriteSource | MemoryWriteSource>([
  "memory_store", "agent_end", "session_summary",
  "session-end", "capture", "agent-write",
]);

function validateGenericPreparedInputs(
  previous: SimilarCandidate,
  replacement: GenericSupersedeReplacement,
  previousStaleFlags: Readonly<{ staleSince: string; contradictedBy: string }> | undefined,
  supersedeProvenance: unknown,
  isInternalCaller: unknown,
  inactiveReason: unknown,
): void {
  validateGenericString(previous.id, "previous id");
  validateGenericString(replacement.id, "replacement id");
  validateGenericString(replacement.userId, "replacement user id");
  validateGenericString(previous.lineageRootId, "previous lineage root id", true);
  validateGenericString(replacement.text, "replacement text");
  validateDenseFiniteEmbedding(replacement.embedding);
  if (replacement.scope !== "session" && replacement.scope !== "user"
    && replacement.scope !== "team" && replacement.scope !== "global") {
    throw new Error("supersedeMemory: unsupported replacement scope");
  }
  validateGenericString(replacement.sessionId, "replacement session id", true);
  if (!GENERIC_SUPERSEDE_WRITE_SOURCES.has(replacement.writeSource)) {
    throw new Error("supersedeMemory: unsupported replacement write source");
  }
  if (supersedeProvenance !== "deterministic" && supersedeProvenance !== "llm-generated") {
    throw new Error("supersedeMemory: unsupported supersede provenance");
  }
  if (isInternalCaller !== undefined && typeof isInternalCaller !== "boolean") {
    throw new Error("supersedeMemory: internal caller flag must be boolean");
  }
  validateGenericString(inactiveReason, "inactive reason");
  if (previousStaleFlags) {
    validateGenericString(previousStaleFlags.staleSince, "staleSince");
    validateGenericString(previousStaleFlags.contradictedBy, "contradictedBy");
  }
}

function validateDenseFiniteEmbedding(value: unknown): void {
  if (typeof value !== "object" || value === null) {
    throw new Error("supersedeMemory: replacement embedding must be a dense array");
  }
  rejectProxyValue(value, "replacement embedding");
  if (!Array.isArray(value)) {
    throw new Error("supersedeMemory: replacement embedding must be a dense array");
  }
  const lengthDescriptor = Object.getOwnPropertyDescriptor(value, "length");
  if (!lengthDescriptor || !("value" in lengthDescriptor)
    || typeof lengthDescriptor.value !== "number"
    || !Number.isSafeInteger(lengthDescriptor.value)
    || lengthDescriptor.value < 0) {
    throw new Error("supersedeMemory: replacement embedding length is not a data property");
  }
  for (let index = 0; index < lengthDescriptor.value; index += 1) {
    const descriptor = Object.getOwnPropertyDescriptor(value, String(index));
    if (!descriptor || !("value" in descriptor)) {
      throw new Error(`supersedeMemory: replacement embedding has a hole or accessor at [${index}]`);
    }
    if (typeof descriptor.value !== "number" || !Number.isFinite(descriptor.value)) {
      throw new Error(`supersedeMemory: replacement embedding must contain only finite numbers at [${index}]`);
    }
  }
}

/** Copy a caller collection without consulting its length, iterator, or methods. */
function copyOwnedPreparedPlanCollection(value: unknown): PreparedGenericSupersede[] {
  if (typeof value !== "object" || value === null) {
    throw new Error("supersedeMemory: prepared plans must be an array");
  }
  rejectProxyValue(value, "prepared plans");
  if (!Array.isArray(value)) throw new Error("supersedeMemory: prepared plans must be an array");
  const prototype = Object.getPrototypeOf(value);
  if (prototype !== Array.prototype) throw new Error("supersedeMemory: prepared plans array prototype is not owned");
  const lengthDescriptor = Object.getOwnPropertyDescriptor(value, "length");
  if (!lengthDescriptor || !("value" in lengthDescriptor)
    || typeof lengthDescriptor.value !== "number"
    || !Number.isSafeInteger(lengthDescriptor.value)
    || lengthDescriptor.value <= 0) {
    throw new Error("supersedeMemory: prepared plans length is invalid");
  }
  const keys = Reflect.ownKeys(value);
  const keySet = new Set<string>(["length"]);
  for (const key of keys) {
    if (key === "length") continue;
    if (typeof key !== "string" || !/^0$|^[1-9][0-9]*$/.test(key)) {
      throw new Error("supersedeMemory: prepared plans has unsupported own property");
    }
    const index = Number(key);
    if (!Number.isSafeInteger(index) || index < 0 || index >= lengthDescriptor.value) {
      throw new Error("supersedeMemory: prepared plans has an invalid index");
    }
    keySet.add(key);
  }
  if (keySet.size !== lengthDescriptor.value + 1) {
    throw new Error("supersedeMemory: prepared plans contains a hole");
  }
  const copy: PreparedGenericSupersede[] = new Array(lengthDescriptor.value);
  for (let index = 0; index < lengthDescriptor.value; index += 1) {
    const descriptor = Object.getOwnPropertyDescriptor(value, String(index));
    if (!descriptor || !("value" in descriptor)) {
      throw new Error("supersedeMemory: prepared plan element is an accessor");
    }
    copy[index] = descriptor.value as PreparedGenericSupersede;
  }
  return copy;
}

type GenericSupersedeGroup = Readonly<{
  targetId: string;
  states: readonly GenericSupersedePreparedState[];
  first: GenericSupersedePreparedState;
  last: GenericSupersedePreparedState;
  replacementExists: boolean;
  replacementMetadata?: GenericSupersedeRowWitness;
}>;

const GROUPED_PAYLOAD_BOOLEAN_KEYS = new Set(["active", "isStale"]);
const GROUPED_PAYLOAD_STRING_KEYS = new Set([
  "inactiveAt",
  "inactiveReason",
  "supersededById",
  "supersedesId",
  "lineageRootId",
  "supersede_provenance",
  "updatedAt",
  "writeSource",
  "arbitrationOutcome",
  "staleSince",
  "contradictedBy",
  "scope",
  "sessionId",
  "validAt",
  "invalidAt",
  "createdAt",
]);

function ownGroupedMetadataValue(
  metadata: Record<string, unknown> | undefined,
  key: string,
): { present: boolean; value: unknown } {
  if (!metadata || !Object.prototype.hasOwnProperty.call(metadata, key)) {
    return { present: false, value: undefined };
  }
  return { present: true, value: metadata[key] };
}

function validateGroupedCallerPayloadFact(
  metadata: Record<string, unknown> | undefined,
  key: string,
  kind: "boolean" | "string",
): void {
  const fact = ownGroupedMetadataValue(metadata, key);
  if (!fact.present) return;
  if (fact.value === undefined || fact.value === null) {
    throw new Error(`supersedeMemory: grouped caller payload ${key} has no scalar value`);
  }
  if (kind === "boolean" && typeof fact.value !== "boolean") {
    throw new Error(`supersedeMemory: grouped caller payload ${key} must be a boolean`);
  }
  if (kind === "string" && typeof fact.value !== "string") {
    throw new Error(`supersedeMemory: grouped caller payload ${key} must be a string`);
  }
}

/**
 * The ordinary composer deliberately spreads caller metadata over payload
 * defaults. A shared fresh target is safe only when the first serial create's
 * projected eligibility facts are already source-known scalars. This check
 * tracks the caller-owned data before the fixed supersede stamps are applied;
 * it never stringifies, sanitizes, invokes, or otherwise normalizes it.
 */
function validateGroupedFreshPayloadEligibility(
  state: GenericSupersedePreparedState,
  groupUserId: string,
): void {
  const metadata = state.replacement.metadata;
  const userId = ownGroupedMetadataValue(metadata, "userId");
  if (userId.present) {
    if (userId.value === undefined || userId.value === null || typeof userId.value !== "string") {
      throw new Error("supersedeMemory: grouped caller payload userId must be a string");
    }
    if (userId.value !== groupUserId) {
      throw new Error("supersedeMemory: grouped caller payload userId mismatch");
    }
  } else if (state.replacement.userId !== groupUserId) {
    throw new Error("supersedeMemory: grouped replacement user mismatch");
  }

  const l2 = ownGroupedMetadataValue(metadata, "l2");
  if (l2.present && (l2.value === undefined || l2.value === null || typeof l2.value !== "string")) {
    throw new Error("supersedeMemory: grouped caller payload l2 must be a string");
  }
  for (const key of GROUPED_PAYLOAD_BOOLEAN_KEYS) validateGroupedCallerPayloadFact(metadata, key, "boolean");
  for (const key of GROUPED_PAYLOAD_STRING_KEYS) validateGroupedCallerPayloadFact(metadata, key, "string");
}

function sameGenericSupersedeWitness(
  left: GenericSupersedeRowWitness | undefined,
  right: GenericSupersedeRowWitness | undefined,
): boolean {
  if (!left || !right) return left === right;
  const keys = new Set([...Object.keys(left), ...Object.keys(right)]);
  for (const key of keys) {
    if (!sameMetadataValue((left as Record<string, unknown>)[key], (right as Record<string, unknown>)[key])) {
      return false;
    }
  }
  return true;
}

function groupPreparedGenericSupersedes(
  states: readonly GenericSupersedePreparedState[],
  db: SurrealClient,
  tableName: MemoryRecordTable,
  userId: string,
): GenericSupersedeGroup[] {
  const grouped = new Map<string, GenericSupersedePreparedState[]>();
  const previousIds = new Set<string>();
  const targetIds = new Set<string>();
  for (const state of states) {
    if (state.db !== db) throw new Error("supersedeMemory: prepared plan database mismatch");
    if (state.tableName !== tableName) throw new Error("supersedeMemory: prepared plan table mismatch");
    if (state.userId !== userId) throw new Error("supersedeMemory: prepared plan user mismatch");
    if (previousIds.has(state.previousId)) throw new Error("supersedeMemory: prepared plan rows overlap");
    previousIds.add(state.previousId);
    targetIds.add(state.replacement.id);
    const existing = grouped.get(state.replacement.id);
    if (existing) existing.push(state);
    else grouped.set(state.replacement.id, [state]);
  }
  for (const previousId of previousIds) {
    if (targetIds.has(previousId)) throw new Error("supersedeMemory: prepared plan rows overlap");
  }

  return [...grouped.values()].map((groupStates) => {
    const first = groupStates[0]!;
    const last = groupStates[groupStates.length - 1]!;
    const replacementExists = first.replacementExists;
    if (groupStates.some((state) => state.replacementExists !== replacementExists)) {
      throw new Error("supersedeMemory: prepared target existence mismatch");
    }
    const replacementMetadata = first.replacementMetadata;
    const hasReplacementMetadata = replacementMetadata !== undefined;
    if (groupStates.some((state) => (state.replacementMetadata !== undefined) !== hasReplacementMetadata)) {
      throw new Error("supersedeMemory: prepared target metadata presence mismatch");
    }
    if (replacementMetadata !== undefined) {
      for (const state of groupStates.slice(1)) {
        if (!sameGenericSupersedeWitness(replacementMetadata, state.replacementMetadata)) {
          throw new Error("supersedeMemory: prepared target metadata mismatch");
        }
      }
    }
    // The first plan is the only ordinary CREATE payload. Later plans are
    // ordinary existing-target updates and ignore creation-only metadata;
    // validating them here would reject a serially valid provider-order group.
    if (!replacementExists && groupStates.length > 1) {
      validateGroupedFreshPayloadEligibility(first, userId);
    }
    return {
      targetId: first.replacement.id,
      states: groupStates,
      first,
      last,
      replacementExists,
      replacementMetadata,
    };
  });
}

function buildPreparedGenericSupersedePreviousInitialGuard(
  state: GenericSupersedePreparedState,
  prefix: string,
): { statement: string; vars: Record<string, unknown> } {
  const vars: Record<string, unknown> = {};
  if (state.previousMetadata) {
    Object.assign(vars, genericSupersedeWitnessVars(`${prefix}previous`, state.previousMetadata));
    return {
      statement: `
      LET $${prefix}initialPreviousRows = (
        SELECT VALUE id FROM type::record('${state.tableName}', $${prefix}prevRecordId)
        WHERE ${sameGenericSupersedeBranchWhere(`${prefix}previous`, state.tableName, `${prefix}prevRecordId`, state.previousMetadata)}
      );
      IF array::len($${prefix}initialPreviousRows) != 1 {
        THROW "generic supersede initial previous guard failed";
      };`,
      vars,
    };
  }
  return {
    statement: `
      LET $${prefix}initialPreviousRows = (
        SELECT VALUE id FROM type::record('${state.tableName}', $${prefix}prevRecordId)
        WHERE id = type::record('${state.tableName}', $${prefix}prevRecordId)
          AND user_id = $${prefix}userId
          AND <string>payload.userId = $${prefix}userId
          AND processing_lineage = NONE
      );
      IF array::len($${prefix}initialPreviousRows) != 1 {
        THROW "generic supersede initial previous guard failed";
      };`,
    vars,
  };
}

function buildPreparedGenericSupersedeTargetInitialGuard(
  group: GenericSupersedeGroup,
  prefix: string,
): { statement: string; vars: Record<string, unknown> } {
  const vars: Record<string, unknown> = {
    [`${prefix}targetId`]: group.targetId,
  };
  if (group.replacementExists && group.replacementMetadata) {
    Object.assign(vars, genericSupersedeWitnessVars(`${prefix}target`, group.replacementMetadata));
    return {
      statement: `
      LET $${prefix}initialTargetRows = (
        SELECT VALUE id FROM type::record('${group.first.tableName}', $${prefix}targetId)
        WHERE ${sameGenericSupersedeBranchWhere(`${prefix}target`, group.first.tableName, `${prefix}targetId`, group.replacementMetadata)}
      );
      IF array::len($${prefix}initialTargetRows) != 1 {
        THROW "generic supersede initial target guard failed";
      };`,
      vars,
    };
  }
  if (group.replacementExists) {
    return {
      statement: `
      LET $${prefix}initialTargetRows = (
        SELECT VALUE id FROM type::record('${group.first.tableName}', $${prefix}targetId)
        WHERE id = type::record('${group.first.tableName}', $${prefix}targetId)
          AND user_id = $${prefix}userId
          AND payload.userId = $${prefix}userId
          AND processing_lineage = NONE
      );
      IF array::len($${prefix}initialTargetRows) != 1 {
        THROW "generic supersede initial target guard failed";
      };`,
      vars: {
        ...vars,
        [`${prefix}userId`]: group.first.userId,
      },
    };
  }
  return {
    statement: `
      LET $${prefix}initialTargetRows = (
        SELECT VALUE id FROM type::record('${group.first.tableName}', $${prefix}targetId)
        WHERE id = type::record('${group.first.tableName}', $${prefix}targetId)
      );
      IF array::len($${prefix}initialTargetRows) != 0 {
        THROW "generic supersede initial target create-only guard failed";
      };`,
    vars,
  };
}

function buildPreparedGenericSupersedeGroupTargetMutation(
  group: GenericSupersedeGroup,
  prefix: string,
  serverClock: boolean,
): { statement: string; vars: Record<string, unknown> } {
  const first = group.first;
  const last = group.last;
  const targetPrefix = `${prefix}target_`;
  const nowValue = serverClock ? "$h1_batch_now" : `$${targetPrefix}now`;
  const nowStringValue = serverClock ? "$h1_batch_now_string" : `$${targetPrefix}now`;
  const vars: Record<string, unknown> = {
    [`${targetPrefix}id`]: group.targetId,
    [`${targetPrefix}prevId`]: last.previousId,
    [`${targetPrefix}userId`]: last.userId,
    [`${targetPrefix}lineageRootId`]: last.lineageRootId,
    [`${targetPrefix}provenance`]: last.supersedeProvenance,
    [`${targetPrefix}supersede_provenance`]: last.supersedeProvenance,
    [`${targetPrefix}inactiveReason`]: last.inactiveReason,
    [`${targetPrefix}supersededById`]: group.targetId,
  };
  if (!serverClock) vars[`${targetPrefix}now`] = first.now;
  if (group.replacementExists && group.replacementMetadata) {
    Object.assign(vars, genericSupersedeWitnessVars(`${targetPrefix}target`, group.replacementMetadata));
    return {
      statement: `
      LET $${targetPrefix}replacementRows = (
        UPDATE type::record('${first.tableName}', $${targetPrefix}id) SET
           supersedes = $${targetPrefix}prevId,
           lineage_root_id = $${targetPrefix}lineageRootId,
           updated_at = <datetime>${nowValue},
           payload.supersedesId = $${targetPrefix}prevId,
           payload.lineageRootId = $${targetPrefix}lineageRootId,
           payload.updatedAt = ${nowStringValue},
           payload.writeSource = $${targetPrefix}writeSource,
           payload.arbitrationOutcome = 'supersede',
           payload.supersede_provenance = $${targetPrefix}provenance,
           supersede_provenance = $${targetPrefix}provenance
         WHERE ${sameGenericSupersedeBranchWhere(`${targetPrefix}target`, first.tableName, `${targetPrefix}id`, group.replacementMetadata)}
         RETURN VALUE id
       );
       IF array::len($${targetPrefix}replacementRows) != 1 {
         THROW "generic supersede replacement compare-and-set failed";
       };`,
      vars: {
        ...vars,
        [`${targetPrefix}writeSource`]: last.replacement.writeSource,
      },
    };
  }

  if (group.replacementExists) {
    return {
      statement: `
      LET $${targetPrefix}replacementRows = (
        UPDATE type::record('${first.tableName}', $${targetPrefix}id) SET
           supersedes = $${targetPrefix}prevId,
           lineage_root_id = $${targetPrefix}lineageRootId,
           updated_at = <datetime>${nowValue},
           payload.supersedesId = $${targetPrefix}prevId,
           payload.lineageRootId = $${targetPrefix}lineageRootId,
           payload.updatedAt = ${nowStringValue},
           payload.writeSource = $${targetPrefix}writeSource,
           payload.arbitrationOutcome = 'supersede',
           payload.supersede_provenance = $${targetPrefix}provenance,
           supersede_provenance = $${targetPrefix}provenance
         WHERE id = type::record('${first.tableName}', $${targetPrefix}id)
           AND user_id = $${targetPrefix}userId
           AND payload.userId = $${targetPrefix}userId
           AND processing_lineage = NONE
         RETURN VALUE id
       );
       IF array::len($${targetPrefix}replacementRows) != 1 {
         THROW "generic supersede replacement compare-and-set failed";
       };`,
      vars: {
        ...vars,
        [`${targetPrefix}writeSource`]: last.replacement.writeSource,
      },
    };
  }

  const metadata = {
    ...first.replacement.metadata,
    writeSource: last.replacement.writeSource,
    arbitrationOutcome: "supersede",
    supersede_provenance: last.supersedeProvenance,
  };
  const { statement, vars: createVars } = composeGenericCreateMemory(
    first.replacement.id,
    first.replacement.text,
    first.replacement.userId,
    [...first.replacement.embedding],
    metadata,
    first.replacement.scope,
    first.replacement.sessionId,
    {
      active: true,
      supersedesId: last.previousId,
      lineageRootId: last.lineageRootId,
    },
    first.tableName,
    last.supersedeProvenance,
    targetPrefix,
    first.now,
  );
  let createStatement = serverClock
    ? statement
      .replaceAll(`created_at: <datetime>$${targetPrefix}now`, "created_at: <datetime>$h1_batch_now")
      .replaceAll(`updated_at: <datetime>$${targetPrefix}now`, "updated_at: <datetime>$h1_batch_now")
      .replaceAll(`$${targetPrefix}now`, "$h1_batch_now_string")
    : statement;
  if (serverClock) {
    delete createVars[`${targetPrefix}now`];
    const payload = createVars[`${targetPrefix}payload`];
    if (payload && typeof payload === "object" && !Array.isArray(payload)) {
      if (!first.payloadClockPresence.createdAt) delete (payload as Record<string, unknown>).createdAt;
      // A grouped fresh survivor's effective updatedAt is the common batch
      // clock, even when the first ordinary payload supplied a valid value.
      if (group.states.length > 1 || !first.payloadClockPresence.updatedAt) {
        delete (payload as Record<string, unknown>).updatedAt;
      }
    }
    const generatedPayloadFields = [
      !first.payloadClockPresence.createdAt ? "createdAt: $h1_batch_now_string" : undefined,
      group.states.length > 1 || !first.payloadClockPresence.updatedAt
        ? "updatedAt: $h1_batch_now_string"
        : undefined,
    ].filter((field): field is string => field !== undefined);
    if (generatedPayloadFields.length > 0) {
      const payloadBinding = `payload: $${targetPrefix}payload,`;
      const payloadOverlay = `payload: object::extend($${targetPrefix}payload, { ${generatedPayloadFields.join(", ")} }),`;
      createStatement = createStatement.replace(payloadBinding, payloadOverlay);
    }
  }
  const createWithReturn = `${createStatement.replace(/;\s*$/, "")} RETURN VALUE id`;
  return {
    statement: `
      LET $${targetPrefix}replacementRows = (${createWithReturn});
      IF $${targetPrefix}replacementRows = NONE {
        THROW "generic supersede replacement create affected unexpected rows";
      };`,
    vars: { ...vars, ...createVars },
  };
}

function buildPreparedGenericSupersedePreviousTailMutation(
  state: GenericSupersedePreparedState,
  targetId: string,
  prefix: string,
  serverClock: boolean,
): { statement: string; vars: Record<string, unknown> } {
  const nowValue = serverClock ? "$h1_batch_now" : `$${prefix}now`;
  const nowStringValue = serverClock ? "$h1_batch_now_string" : `$${prefix}now`;
  const vars: Record<string, unknown> = {
    [`${prefix}prevRecordId`]: state.previousId,
    [`${prefix}userId`]: state.userId,
    [`${prefix}lineageRootId`]: state.lineageRootId,
    [`${prefix}supersede_provenance`]: state.supersedeProvenance,
    [`${prefix}inactiveReason`]: state.inactiveReason,
    [`${prefix}supersededById`]: targetId,
  };
  if (!serverClock) vars[`${prefix}now`] = state.now;
  const genericPreviousWhere = state.previousMetadata
    ? sameGenericSupersedeBranchWhere(`${prefix}previous`, state.tableName, `${prefix}prevRecordId`, state.previousMetadata)
    : `id = type::record('${state.tableName}', $${prefix}prevRecordId)
       AND user_id = $${prefix}userId
       AND payload.userId = $${prefix}userId
       AND processing_lineage = NONE`;
  if (state.previousMetadata) {
    Object.assign(vars, genericSupersedeWitnessVars(`${prefix}previous`, state.previousMetadata));
  }
  const staleFlagsClause = state.previousStaleFlags
    ? `,\n       payload.isStale = true,\n       payload.staleSince = $${prefix}staleSince,\n       payload.contradictedBy = $${prefix}contradictedBy`
    : "";
  if (state.previousStaleFlags) {
    vars[`${prefix}staleSince`] = state.previousStaleFlags.staleSince;
    vars[`${prefix}contradictedBy`] = state.previousStaleFlags.contradictedBy;
  }
  return {
    statement: `
    LET $${prefix}previousRows = (
      UPDATE type::record('${state.tableName}', $${prefix}prevRecordId) SET
       active = false,
       inactive_at = <datetime>${nowValue},
       inactive_reason = $${prefix}inactiveReason,
       superseded_by = $${prefix}supersededById,
       lineage_root_id = $${prefix}lineageRootId,
       supersede_provenance = $${prefix}supersede_provenance,
       payload.active = false,
       payload.inactiveAt = ${nowStringValue},
       payload.inactiveReason = $${prefix}inactiveReason,
       payload.supersededById = $${prefix}supersededById,
       payload.lineageRootId = $${prefix}lineageRootId,
       payload.supersede_provenance = $${prefix}supersede_provenance,
       payload.updatedAt = ${nowStringValue},
       updated_at = <datetime>${nowValue}${staleFlagsClause}
     WHERE ${genericPreviousWhere}
     RETURN VALUE id
    );
    IF array::len($${prefix}previousRows) != 1 {
      THROW "generic supersede previous compare-and-set failed";
    };`,
    vars,
  };
}

function buildPreparedGenericSupersedeMutation(
  state: GenericSupersedePreparedState,
  prefix: string,
): { statement: string; vars: Record<string, unknown> } {
  const serverClock = state.db instanceof SurrealClient;
  const nowValue = serverClock ? "$h1_batch_now" : `$${prefix}now`;
  const nowStringValue = serverClock ? "$h1_batch_now_string" : `$${prefix}now`;
  const vars: Record<string, unknown> = {
    [`${prefix}id`]: state.replacement.id,
    [`${prefix}prevRecordId`]: state.previousId,
    [`${prefix}userId`]: state.userId,
    [`${prefix}lineageRootId`]: state.lineageRootId,
    [`${prefix}provenance`]: state.supersedeProvenance,
    [`${prefix}supersede_provenance`]: state.supersedeProvenance,
    [`${prefix}inactiveReason`]: state.inactiveReason,
    [`${prefix}supersededById`]: state.replacement.id,
  };
  if (!serverClock) vars[`${prefix}now`] = state.now;
  const genericPreviousWhere = state.previousMetadata
    ? sameGenericSupersedeBranchWhere(`${prefix}previous`, state.tableName, `${prefix}prevRecordId`, state.previousMetadata)
    : `id = type::record('${state.tableName}', $${prefix}prevRecordId)
       AND user_id = $${prefix}userId
       AND payload.userId = $${prefix}userId
       AND processing_lineage = NONE`;
  const genericReplacementWhere = state.replacementMetadata
    ? sameGenericSupersedeBranchWhere(`${prefix}replacement`, state.tableName, `${prefix}id`, state.replacementMetadata)
    : `id = type::record('${state.tableName}', $${prefix}id)
       AND user_id = $${prefix}userId
       AND payload.userId = $${prefix}userId
       AND processing_lineage = NONE`;
  if (state.previousMetadata) Object.assign(
    vars,
    genericSupersedeWitnessVars(`${prefix}previous`, state.previousMetadata),
  );
  if (state.replacementMetadata) Object.assign(
    vars,
    genericSupersedeWitnessVars(`${prefix}replacement`, state.replacementMetadata),
  );

  const statements: string[] = [];
  if (state.replacementExists) {
    statements.push(
      `LET $${prefix}replacementRows = (
         UPDATE type::record('${state.tableName}', $${prefix}id) SET
           supersedes = $${prefix}prevId,
           lineage_root_id = $${prefix}lineageRootId,
           updated_at = <datetime>${nowValue},
           payload.supersedesId = $${prefix}prevId,
           payload.lineageRootId = $${prefix}lineageRootId,
           payload.updatedAt = ${nowStringValue},
           payload.writeSource = $${prefix}writeSource,
           payload.arbitrationOutcome = 'supersede',
           payload.supersede_provenance = $${prefix}provenance,
           supersede_provenance = $${prefix}provenance
         WHERE ${genericReplacementWhere}
         RETURN VALUE id
       );
       IF array::len($${prefix}replacementRows) != 1 {
         THROW "generic supersede replacement compare-and-set failed";
       };`,
    );
    vars[`${prefix}prevId`] = state.previousId;
    vars[`${prefix}writeSource`] = state.replacement.writeSource;
  } else {
    const createPrefix = `${prefix}sup_`;
    const { statement, vars: createVars } = composeGenericCreateMemory(
      state.replacement.id,
      state.replacement.text,
      state.replacement.userId,
      [...state.replacement.embedding],
      {
        ...state.replacement.metadata,
        writeSource: state.replacement.writeSource,
        arbitrationOutcome: "supersede",
        supersede_provenance: state.supersedeProvenance,
      },
      state.replacement.scope,
      state.replacement.sessionId,
      {
        active: true,
        supersedesId: state.previousId,
        lineageRootId: state.lineageRootId,
      },
      state.tableName,
      state.supersedeProvenance,
      createPrefix,
      state.now,
    );
    let createStatement = serverClock
      ? statement
        .replaceAll(`created_at: <datetime>$${createPrefix}now`, "created_at: <datetime>$h1_batch_now")
        .replaceAll(`updated_at: <datetime>$${createPrefix}now`, "updated_at: <datetime>$h1_batch_now")
        .replaceAll(`$${createPrefix}now`, "$h1_batch_now_string")
      : statement;
    if (serverClock) {
      delete createVars[`${createPrefix}now`];
      const payload = createVars[`${createPrefix}payload`];
      if (payload && typeof payload === "object" && !Array.isArray(payload)) {
        if (!state.payloadClockPresence.createdAt) delete (payload as Record<string, unknown>).createdAt;
        if (!state.payloadClockPresence.updatedAt) delete (payload as Record<string, unknown>).updatedAt;
      }
      const generatedPayloadFields = [
        !state.payloadClockPresence.createdAt ? "createdAt: $h1_batch_now_string" : undefined,
        !state.payloadClockPresence.updatedAt ? "updatedAt: $h1_batch_now_string" : undefined,
      ].filter((field): field is string => field !== undefined);
      if (generatedPayloadFields.length > 0) {
        const payloadBinding = `payload: $${createPrefix}payload,`;
        const payloadOverlay = `payload: object::extend($${createPrefix}payload, { ${generatedPayloadFields.join(", ")} }),`;
        createStatement = createStatement.replace(payloadBinding, payloadOverlay);
      }
    }
    const createWithReturn = `${createStatement.replace(/;\s*$/, "")} RETURN VALUE id`;
    statements.push(`
      LET $${prefix}replacementRows = (${createWithReturn});
      IF $${prefix}replacementRows = NONE {
        THROW "generic supersede replacement create affected unexpected rows";
      };
    `);
    Object.assign(vars, createVars);
  }

  const staleFlagsClause = state.previousStaleFlags
    ? `,\n       payload.isStale = true,\n       payload.staleSince = $${prefix}staleSince,\n       payload.contradictedBy = $${prefix}contradictedBy`
    : "";
  if (state.previousStaleFlags) {
    vars[`${prefix}staleSince`] = state.previousStaleFlags.staleSince;
    vars[`${prefix}contradictedBy`] = state.previousStaleFlags.contradictedBy;
  }
  statements.push(
    `LET $${prefix}previousRows = (
      UPDATE type::record('${state.tableName}', $${prefix}prevRecordId) SET
       active = false,
       inactive_at = <datetime>${nowValue},
       inactive_reason = $${prefix}inactiveReason,
       superseded_by = $${prefix}supersededById,
       lineage_root_id = $${prefix}lineageRootId,
       supersede_provenance = $${prefix}supersede_provenance,
       payload.active = false,
       payload.inactiveAt = ${nowStringValue},
       payload.inactiveReason = $${prefix}inactiveReason,
       payload.supersededById = $${prefix}supersededById,
       payload.lineageRootId = $${prefix}lineageRootId,
       payload.supersede_provenance = $${prefix}supersede_provenance,
       payload.updatedAt = ${nowStringValue},
       updated_at = <datetime>${nowValue}${staleFlagsClause}
     WHERE ${genericPreviousWhere}
     RETURN VALUE id
    );
    IF array::len($${prefix}previousRows) != 1 {
      THROW "generic supersede previous compare-and-set failed";
    };`,
  );
  return { statement: statements.join("\n"), vars };
}

/**
 * Reads and freezes one generic supersede mutation without opening a transaction
 * or invoking a provider. The returned token is usable only by the module-owned
 * composer that minted it for the exact db/table/user context.
 */
export async function prepareSupersedeMemory(
  db: SurrealClient,
  previous: SimilarCandidate,
  replacement: {
    id: string;
    l2?: string;
    text?: string;
    userId: string;
    embedding: number[];
    metadata?: Record<string, unknown>;
    scope: MemoryScope;
    sessionId?: string;
    writeSource: WriteSource;
  },
  supersede_provenance: SupersedeProvenance,
  isInternalCaller?: boolean,
  inactiveReason: string = "superseded",
  tableName: MemoryRecordTable = PRIMARY_MEMORY_TABLE,
  previousStaleFlags?: { staleSince: string; contradictedBy: string },
): Promise<PreparedGenericSupersede> {
  const validatedTableName = validateGenericTableName(tableName);
  const previousCopy = cloneAndFreezePreparedValue(
    previous, undefined, undefined, undefined, true,
  ) as SimilarCandidate;
  const replacementInput = cloneAndFreezePreparedValue(replacement);
  const staleFlagsCopy = previousStaleFlags === undefined
    ? undefined
    : cloneAndFreezePreparedValue(previousStaleFlags);
  if (replacementInput.l2 !== undefined && typeof replacementInput.l2 !== "string") {
    throw new Error("supersedeMemory: replacement l2 must be a string");
  }
  if (replacementInput.text !== undefined && typeof replacementInput.text !== "string") {
    throw new Error("supersedeMemory: replacement text must be a string");
  }
  if (replacementInput.scope === "global" && isInternalCaller !== true) {
    throw new Error("supersedeMemory: global scope requires isInternalCaller flag");
  }
  const replacementCopy: GenericSupersedeReplacement = Object.freeze({
    id: replacementInput.id,
    text: replacementInput.l2 ?? replacementInput.text ?? "",
    userId: replacementInput.userId,
    embedding: replacementInput.embedding,
    metadata: replacementInput.metadata,
    scope: replacementInput.scope,
    sessionId: replacementInput.sessionId,
    writeSource: replacementInput.writeSource,
  });
  validateGenericPreparedInputs(
    previousCopy,
    replacementCopy,
    staleFlagsCopy,
    supersede_provenance,
    isInternalCaller,
    inactiveReason,
  );

  let previousMetadata: GenericSupersedeRowWitness | undefined;
  let replacementMetadata: GenericSupersedeRowWitness | undefined;
  let replacementExists: boolean;
  if (db instanceof SurrealClient) {
    // Metadata eligibility is the quarantine boundary. Do both reads before
    // issuing either complete-row/body witness query.
    const [previousEligibility, replacementEligibility] = await Promise.all([
      readGenericSupersedeMetadata(db, validatedTableName, previousCopy.id),
      readGenericSupersedeMetadata(db, validatedTableName, replacementCopy.id),
    ]);
    if (!previousEligibility
      || previousEligibility.user_id !== replacementCopy.userId
      || previousEligibility.payload_user_id !== replacementCopy.userId) {
      throw new Error("supersedeMemory: previous generic snapshot mismatch");
    }
    if (!previousEligibility.lineage_absent
      || (replacementEligibility && !replacementEligibility.lineage_absent)) {
      throw new ProducerPolicyRefusalError("lineage_present");
    }
    if (replacementEligibility
      && (replacementEligibility.user_id !== replacementCopy.userId
        || replacementEligibility.payload_user_id !== replacementCopy.userId)) {
      throw new Error("supersedeMemory: replacement generic snapshot user mismatch");
    }
    // Only eligible rows reach the body/full-row witness query. Each witness
    // query repeats the exact metadata predicates to close the read race.
    [previousMetadata, replacementMetadata] = await Promise.all([
      readGenericSupersedeWitness(db, validatedTableName, previousCopy.id, previousEligibility),
      replacementEligibility
        ? readGenericSupersedeWitness(db, validatedTableName, replacementCopy.id, replacementEligibility)
        : Promise.resolve(undefined),
    ]);
    replacementExists = replacementEligibility !== undefined;
  } else {
    const existsResults = await (db as any).query(
      `SELECT id FROM type::record('${validatedTableName}', $id);`,
      { id: replacementCopy.id },
    );
    replacementExists = (existsResults[0] ?? []).length > 0;
  }

  const { wouldCreateCycle } = await import("../../lifecycle/semion/dag-guard.js");
  const hasCycle = await wouldCreateCycle(db as any, replacementCopy.id, previousCopy.id, replacementCopy.userId, validatedTableName);
  if (hasCycle) {
    throw new Error(`supersedeMemory: cycle detected — ${replacementCopy.id} -> ${previousCopy.id} would form a loop`);
  }

  const state: GenericSupersedePreparedState = Object.freeze({
    db,
    tableName: validatedTableName,
    userId: replacementCopy.userId,
    previousId: previousCopy.id,
    replacement: replacementCopy,
    replacementExists,
    previousMetadata,
    replacementMetadata,
    supersedeProvenance: supersede_provenance,
    inactiveReason,
    previousStaleFlags: staleFlagsCopy,
    lineageRootId: previousCopy.lineageRootId ?? previousCopy.id,
    payloadClockPresence: Object.freeze({
      createdAt: replacementCopy.metadata !== undefined
        && Object.prototype.hasOwnProperty.call(replacementCopy.metadata, "createdAt"),
      updatedAt: replacementCopy.metadata !== undefined
        && Object.prototype.hasOwnProperty.call(replacementCopy.metadata, "updatedAt"),
    }),
    now: db instanceof SurrealClient ? undefined : new Date().toISOString(),
  });
  return mintPreparedGenericSupersede(state);
}

function buildPreparedGenericSupersedeInitialGuard(
  state: GenericSupersedePreparedState,
  prefix: string,
): { statement: string; vars: Record<string, unknown> } {
  const vars: Record<string, unknown> = {};
  const statements: string[] = [];
  if (state.previousMetadata) {
    Object.assign(vars, genericSupersedeWitnessVars(`${prefix}previous`, state.previousMetadata));
    statements.push(`
      LET $${prefix}initialPreviousRows = (
        SELECT VALUE id FROM type::record('${state.tableName}', $${prefix}prevRecordId)
        WHERE ${sameGenericSupersedeBranchWhere(`${prefix}previous`, state.tableName, `${prefix}prevRecordId`, state.previousMetadata)}
      );
      IF array::len($${prefix}initialPreviousRows) != 1 {
        THROW "generic supersede initial previous guard failed";
      };`);
  } else {
    statements.push(`
      LET $${prefix}initialPreviousRows = (
        SELECT VALUE id FROM type::record('${state.tableName}', $${prefix}prevRecordId)
        WHERE id = type::record('${state.tableName}', $${prefix}prevRecordId)
          AND user_id = $${prefix}userId
          AND <string>payload.userId = $${prefix}userId
          AND processing_lineage = NONE
      );
      IF array::len($${prefix}initialPreviousRows) != 1 {
        THROW "generic supersede initial previous guard failed";
      };`);
  }
  if (state.replacementMetadata) {
    Object.assign(vars, genericSupersedeWitnessVars(`${prefix}replacement`, state.replacementMetadata));
    statements.push(`
      LET $${prefix}initialReplacementRows = (
        SELECT VALUE id FROM type::record('${state.tableName}', $${prefix}id)
        WHERE ${sameGenericSupersedeBranchWhere(`${prefix}replacement`, state.tableName, `${prefix}id`, state.replacementMetadata)}
      );
      IF array::len($${prefix}initialReplacementRows) != 1 {
        THROW "generic supersede initial replacement guard failed";
      };`);
  } else {
    statements.push(`
      LET $${prefix}initialReplacementRows = (
        SELECT VALUE id FROM type::record('${state.tableName}', $${prefix}id)
        WHERE id = type::record('${state.tableName}', $${prefix}id)
      );
      IF array::len($${prefix}initialReplacementRows) != 0 {
        THROW "generic supersede initial replacement create-only guard failed";
      };`);
  }
  return { statement: statements.join("\n"), vars };
}

/** Composes H1 plans and the private H2 shared-target extension. */
export function composePreparedSupersedeBatch(
  db: SurrealClient,
  tableName: MemoryRecordTable,
  userId: string,
  plans: readonly PreparedGenericSupersede[],
): { statement: string; vars: Record<string, unknown> } {
  const validatedTableName = validateGenericTableName(tableName);
  const validatedUserId = validateGenericString(userId, "user id")!;
  const copiedPlans = copyOwnedPreparedPlanCollection(plans);
  const states: GenericSupersedePreparedState[] = [];
  for (let index = 0; index < copiedPlans.length; index += 1) {
    states.push(getPreparedGenericSupersede(copiedPlans[index]));
  }
  const groups = groupPreparedGenericSupersedes(states, db, validatedTableName, validatedUserId);
  const hasSharedTarget = groups.some((group) => group.states.length > 1);

  // Keep ordinary single and row-disjoint callers byte-compatible. H2 changes
  // only the private duplicate-target composition path.
  if (!hasSharedTarget) {
    const statementParts: string[] = [];
    const vars: Record<string, unknown> = {};
    if (states.some((state) => state.db instanceof SurrealClient)) {
      statementParts.push("LET $h1_batch_now = time::now(); LET $h1_batch_now_string = <string>$h1_batch_now;");
    }
    for (let index = 0; index < states.length; index += 1) {
      const initial = buildPreparedGenericSupersedeInitialGuard(states[index], `h1_${index}_`);
      statementParts.push(initial.statement);
      Object.assign(vars, initial.vars);
    }
    for (let index = 0; index < states.length; index += 1) {
      const mutation = buildPreparedGenericSupersedeMutation(states[index], `h1_${index}_`);
      statementParts.push(mutation.statement);
      Object.assign(vars, mutation.vars);
    }
    bindMemoryVectors(db, tableName, vars);
    return { statement: statementParts.join("\n"), vars };
  }

  const statementParts: string[] = [];
  const vars: Record<string, unknown> = {};
  const serverClock = states.some((state) => state.db instanceof SurrealClient);
  if (serverClock) {
    statementParts.push("LET $h1_batch_now = time::now(); LET $h1_batch_now_string = <string>$h1_batch_now;");
  }
  // Every previous-row guard and one unique target guard precede every effect.
  for (let groupIndex = 0; groupIndex < groups.length; groupIndex += 1) {
    const group = groups[groupIndex]!;
    const groupPrefix = `h2_${groupIndex}_`;
    for (let tailIndex = 0; tailIndex < group.states.length; tailIndex += 1) {
      const initial = buildPreparedGenericSupersedePreviousInitialGuard(
        group.states[tailIndex]!,
        `${groupPrefix}tail_${tailIndex}_`,
      );
      statementParts.push(initial.statement);
      Object.assign(vars, initial.vars);
    }
    const targetInitial = buildPreparedGenericSupersedeTargetInitialGuard(group, `${groupPrefix}target_`);
    statementParts.push(targetInitial.statement);
    Object.assign(vars, targetInitial.vars);
  }
  for (let groupIndex = 0; groupIndex < groups.length; groupIndex += 1) {
    const group = groups[groupIndex]!;
    const groupPrefix = `h2_${groupIndex}_`;
    const target = buildPreparedGenericSupersedeGroupTargetMutation(group, groupPrefix, serverClock);
    statementParts.push(target.statement);
    Object.assign(vars, target.vars);
    for (let tailIndex = 0; tailIndex < group.states.length; tailIndex += 1) {
      const tail = buildPreparedGenericSupersedePreviousTailMutation(
        group.states[tailIndex]!,
        group.targetId,
        `${groupPrefix}tail_${tailIndex}_`,
        serverClock,
      );
      statementParts.push(tail.statement);
      Object.assign(vars, tail.vars);
    }
  }
  bindMemoryVectors(db, tableName, vars);
  return { statement: statementParts.join("\n"), vars };
}

function legacySingleSupersedeComposition(
  composed: { statement: string; vars: Record<string, unknown> },
): { statement: string; vars: Record<string, unknown> } {
  // Keep the historical single-call parameter names byte-compatible while
  // retaining the namespaced H1 composer for direct batch consumers.
  const rename = (value: string): string => value.replaceAll("h1_0_", "");
  return {
    statement: rename(composed.statement),
    vars: Object.fromEntries(Object.entries(composed.vars).map(([key, value]) => [rename(key), value])),
  };
}

export async function supersedeMemory(
  db: SurrealClient,
  previous: SimilarCandidate,
  replacement: {
    id: string;
    l2?: string;
    text?: string;
    userId: string;
    embedding: number[];
    metadata?: Record<string, unknown>;
    scope: MemoryScope;
    sessionId?: string;
    writeSource: WriteSource;
  },
  supersede_provenance: SupersedeProvenance,
  isInternalCaller?: boolean,
  inactiveReason: string = "superseded",
  // Rúnir-ekos B4: defaults to the current-era table, never the legacy one.
  tableName: MemoryRecordTable = PRIMARY_MEMORY_TABLE,
  previousStaleFlags?: { staleSince: string; contradictedBy: string },
): Promise<void> {
  const replacementSnapshot = cloneAndFreezePreparedValue(replacement);
  const prepared = await prepareSupersedeMemory(
    db,
    previous,
    replacementSnapshot,
    supersede_provenance,
    isInternalCaller,
    inactiveReason,
    tableName,
    previousStaleFlags,
  );
  const composed = composePreparedSupersedeBatch(db, tableName, replacementSnapshot.userId, [prepared]);
  const legacy = legacySingleSupersedeComposition(composed);
  await db.queryTransaction(legacy.statement, legacy.vars, { semiote: [getPreparedGenericSupersede(prepared).previousId, replacementSnapshot.id] });
}


export async function restoreMemoryById(
  db: SurrealClient,
  id: string,
  userId: string,
  tableName: MemoryRecordTable,
): Promise<boolean> {
  const now = new Date().toISOString();
  const results = await db.query<any>(
    `UPDATE type::record('${tableName}', $id) SET
       active = true,
       inactive_at = NONE,
       inactive_reason = NONE,
       payload.active = true,
       payload.inactiveAt = NONE,
       payload.inactiveReason = NONE,
       payload.updatedAt = $now,
       updated_at = <datetime>$now
     WHERE payload.userId = $userId AND (active = false OR active = NONE)
       AND (inactive_reason IS NONE OR inactive_reason != 'source_revoked')
       AND (payload.inactiveReason IS NONE OR payload.inactiveReason != 'source_revoked')
       AND (source_turn_link_state IS NONE OR source_turn_link_state != 'revoked');`,
    { id, userId, now },
    { semiote: id },
  );
  const rows = results[0] ?? [];
  return rows.length > 0;
}

/** Walks the supersession chain for a memory, returning the full lineage. */
export async function getMemoryLineage(
  db: SurrealClient,
  id: string,
  userId: string,
  tableName: MemoryRecordTable,
): Promise<any[]> {
  // First, find the record to get its lineage_root_id
  const seedResults = await db.query<any>(
    `SELECT id, payload, project_key, created_at, updated_at, active, inactive_at, inactive_reason, superseded_by, supersedes, lineage_root_id
     FROM type::record('${tableName}', $id)
     WHERE payload.userId = $userId;`,
    { id, userId },
    "unrelated",
  );
  const seedRows = seedResults[0] ?? [];
  if (seedRows.length === 0) {
    return [];
  }

  const seed = seedRows[0];
  const lineageRootId = seed.lineage_root_id ?? extractId(seed.id);

  // Fetch all records sharing the same lineage root
  const chainResults = await db.query<any>(
    `SELECT id, payload, project_key, created_at, updated_at, active, inactive_at, inactive_reason, superseded_by, supersedes, lineage_root_id
     FROM ${tableName}
     WHERE payload.userId = $userId AND (lineage_root_id = $lineageRootId OR id = type::record('${tableName}', $lineageRootId))
     ORDER BY created_at ASC;`,
    { userId, lineageRootId },
    "unrelated",
  );

  const chainRows = chainResults[0] ?? [];
  return chainRows.map((r: any) => ({
    id: extractId(r.id),
    text: r.payload?.l2 ?? r.payload?.data ?? "",
    active: r.active ?? true,
    createdAt: r.payload?.createdAt ?? r.created_at,
    updatedAt: r.payload?.updatedAt ?? r.updated_at,
    inactiveAt: r.inactive_at ?? r.payload?.inactiveAt,
    inactiveReason: r.inactive_reason ?? r.payload?.inactiveReason,
    supersededBy: r.superseded_by ?? r.payload?.supersededById,
    supersedes: r.supersedes ?? r.payload?.supersedesId,
    lineageRootId: r.lineage_root_id ?? r.payload?.lineageRootId,
    scope: r.payload?.scope,
    sessionId: r.payload?.sessionId,
    projectKey: r.project_key ?? r.payload?.provenance?.derivation?.projectKey,
  }));
}

/** Returns health stats for a user's memory store. */
export async function getMemoryHealth(
  db: SurrealClient,
  userId: string,
  tableName: MemoryRecordTable,
): Promise<{
  total: number;
  active: number;
  inactive: number;
  oldest: string | null;
  newest: string | null;
  maintenance: {
    lastRunAt: string | null;
    lastDecayPruned: number | null;
    lastPromoted: number | null;
    lastDeduped: number | null;
  };
}> {
  // Verified against SurrealDB v3: `count(predicate)` counts rows where the
  // predicate is truthy. Legacy rows with `active = NONE` satisfy `active = true
  // OR active = NONE` and are intentionally counted as active (matching the
  // ACTIVE_MEMORY_FILTER used in retrieval queries).
  const results = await db.query<any>(
    `SELECT
       count() AS total,
       count(active = true OR active = NONE) AS active_count,
       count(active = false) AS inactive_count,
       math::min(created_at) AS oldest,
       math::max(created_at) AS newest
     FROM ${tableName}
     WHERE payload.userId = $userId
     GROUP ALL;`,
    { userId },
    "unrelated",
  );
  const row = (results[0] ?? [])[0];

  // MIM-70: Get maintenance stats via sweep_id
  let maintenance: { lastRunAt: string | null; lastDecayPruned: number | null; lastPromoted: number | null; lastDeduped: number | null } = { lastRunAt: null, lastDecayPruned: null, lastPromoted: null, lastDeduped: null };

  try {
    const stateResults = await db.query<any>(
      `SELECT last_sweep_id, last_run_at FROM consolidation_state WHERE user_id = $userId LIMIT 1;`,
      { userId },
      "unrelated",
    );
    const stateRow = (stateResults[0] ?? [])[0];
    const lastSweepId = stateRow?.last_sweep_id ?? null;
    const lastRunAt = stateRow?.last_run_at ?? null;

    if (lastSweepId) {
      const logResults = await db.query<any>(
        `SELECT
           math::sum(deduped_count) AS total_deduped,
           math::sum(decay_pruned_count) AS total_decay_pruned,
           math::sum(promoted_count) AS total_promoted
         FROM consolidation_log
         WHERE user_id = $userId AND sweep_id = $sweepId
         GROUP ALL;`,
        { userId, sweepId: lastSweepId },
        "unrelated",
      );
      const logRow = (logResults[0] ?? [])[0];
      maintenance = {
        lastRunAt: lastRunAt ? String(lastRunAt) : null,
        lastDecayPruned: logRow?.total_decay_pruned != null ? Number(logRow.total_decay_pruned) : null,
        lastPromoted: logRow?.total_promoted != null ? Number(logRow.total_promoted) : null,
        lastDeduped: logRow?.total_deduped != null ? Number(logRow.total_deduped) : null,
      };
    } else if (lastRunAt) {
      maintenance = { lastRunAt: String(lastRunAt), lastDecayPruned: null, lastPromoted: null, lastDeduped: null };
    }
  } catch {
    // Maintenance stats are non-critical, fail gracefully
  }

  if (!row) {
    return { total: 0, active: 0, inactive: 0, oldest: null, newest: null, maintenance };
  }
  return {
    total: Number(row.total ?? 0),
    active: Number(row.active_count ?? 0),
    inactive: Number(row.inactive_count ?? 0),
    oldest: row.oldest ?? undefined,
    newest: row.newest ?? undefined,
    maintenance,
  };
}

/** Loads and caches BM25 corpus statistics for one user. */
export async function getBm25CorpusStats(
  db: SurrealClient,
  userId: string,
  cache: Map<string, Bm25CorpusStats>,
  ttlMs: number,
  tableName: MemoryRecordTable,
): Promise<Bm25CorpusStats> {
  const now = Date.now();
  const cacheKey = `${tableName}:${userId}`;
  const cached = cache.get(cacheKey);
  if (cached && now - cached.refreshedAtMs < ttlMs) {
    return cached;
  }

    const results = await db.query<any>(
      `SELECT count() AS total_docs, math::mean(array::len(string::split(text_norm, ' '))) AS avg_doc_length FROM ${tableName} WHERE payload.userId = $userId AND text_norm != NONE ${ACTIVE_MEMORY_FILTER} GROUP ALL;`,
      { userId },
      "unrelated",
    );
  const row = (results[0] ?? [])[0] ?? {};
  const totalDocs = Number(row.total_docs ?? 0);
  const avgDocLengthRaw = Number(row.avg_doc_length ?? 0);
  const stats: Bm25CorpusStats = {
    totalDocs,
    avgDocLength:
      Number.isFinite(avgDocLengthRaw) && avgDocLengthRaw > 0
        ? avgDocLengthRaw
        : 1,
    refreshedAtMs: now,
  };
  cache.set(cacheKey, stats);
  return stats;
}

/**
 * Fetches a paginated batch of all active memories for a userId/scope pair.
 * Used by the consolidation sweep dedup step.
 * @param limit - batch size (default 50)
 * @param offset - pagination offset (default 0)
 */
export async function fetchAllActiveMemoriesForScope(
  db: SurrealClient,
  userId: string,
  scope: string,
  limit: number = 50,
  offset: number = 0,
  // Rúnir-ekos B4: defaults to the current-era table, never the legacy one.
  tableName: MemoryRecordTable = PRIMARY_MEMORY_TABLE,
): Promise<Array<{ id: string; l2: string; similarity: number; createdAt: string; updatedAt?: string; scope?: string; sessionId?: string; embedding: number[] }>> {
  // embedding rides along so the consolidation dedup sweep compares STORED
  // vectors instead of re-embedding every pair (Rúnir-x46j: the O(n²)
  // embedText loop made user-scope runs unbounded).
  const results = await db.query<{
    id: string;
    embedding?: number[];
    payload: { l2: string; createdAt: string; updatedAt?: string; scope?: string; sessionId?: string };
  }>(
    `SELECT id, payload, embedding FROM ${tableName}
     WHERE payload.userId = $userId
     AND payload.scope = $scope
     AND processing_lineage = NONE
     AND (active = NONE OR active = true)
     LIMIT $limit
     START $offset;`,
    { userId, scope, limit, offset },
  );
  const rows = results[0] ?? [];
  return rows.map((r) => ({
    // extractId, NOT String(): String(RecordId) yields 'semiote:uuid', which
    // supersedeMemory re-prefixes via type::record into a phantom record id.
    id: extractId(r.id),
    l2: r.payload?.l2 ?? (r.payload as any)?.data ?? "",
    similarity: 0,
    createdAt: r.payload?.createdAt ?? new Date().toISOString(),
    updatedAt: r.payload?.updatedAt,
    scope: r.payload?.scope,
    sessionId: r.payload?.sessionId,
    embedding: readEmbedding(r.embedding) ?? [],
  }));
}

/**
 * Soft-archives inactive memories older than the given cutoff ISO timestamp.
 * Sets archived = true on matching records. NO hard-delete — AGENTS.md policy.
 * Returns count of records archived.
 */
export async function softArchiveInactiveOlderThan(
  db: SurrealClient,
  userId: string,
  scope: string,
  cutoffIso: string,
  tableName: MemoryRecordTable,
): Promise<number> {
  // Fetch IDs first to count, then update
  const fetchResults = await db.query<{ id: string }>(
    `SELECT id FROM ${tableName}
     WHERE payload.userId = $userId
     AND payload.scope = $scope
     AND processing_lineage = NONE
     AND active = false
     AND inactive_at < <datetime>$cutoff
     AND (archived = NONE OR archived = false);`,
    { userId, scope, cutoff: cutoffIso },
  );
  const ids = (fetchResults[0] ?? []).map((r) => r.id);
  if (ids.length === 0) return 0;

  const updateResults = await db.query<{ id: unknown }>(
    `UPDATE ${tableName} SET archived = true, updated_at = time::now()
     WHERE payload.userId = $userId
     AND payload.scope = $scope
     AND processing_lineage = NONE
     AND active = false
     AND inactive_at < <datetime>$cutoff
     AND (archived = NONE OR archived = false)
     RETURN VALUE id;`,
    { userId, scope, cutoff: cutoffIso },
  );
  return (updateResults[0] ?? []).length;
}


export async function queryTopMemoriesForNovelty(
  db: SurrealClient,
  userId: string,
  scope: string,
  sessionKey: string,
  embedding: number[],
  K: number = 10,
  // Rúnir-ekos B4: defaults to the current-era table, never the legacy one.
  tableName: MemoryRecordTable = PRIMARY_MEMORY_TABLE,
): Promise<number[]> {
  try {
    if (db.writeIndex && tableName === PRIMARY_MEMORY_TABLE) {
      const rows = await binarySearch(db, `WHERE payload.userId = $userId AND payload.scope = $scope
        AND payload.scope != 'global' AND payload.sessionId != $sessionKey AND payload.active = true
        AND embedding != NONE`, { userId, scope, sessionKey }, embedding, K, "created_at");
      return rows.map(row => row.sim);
    }
    const vectorLiteral = JSON.stringify(embedding);
    const results = await db.query<{ similarity: number }>(
      `SELECT vector::similarity::cosine(embedding, ${vectorLiteral}) AS similarity
       FROM ${tableName}
       WHERE payload.userId = $userId
         AND payload.scope = $scope
         AND payload.scope != 'global'
         AND payload.sessionId != $sessionKey
         AND payload.active = true
       ORDER BY similarity DESC
       LIMIT $K;`,
      { userId, scope, sessionKey, K },
      "unrelated",
    );
    const rows = results[0] ?? [];
    return rows.map((r) => r.similarity ?? 0);
  } catch (err) {
    console.warn("queryTopMemoriesForNovelty: query failed, returning []:", err);
    return [];
  }
}


export async function backfillHasPath(db: SurrealClient): Promise<number> {
  const result = await db.query<any>(
    `UPDATE memories SET payload.hasPath = (payload.path != NONE) WHERE payload.hasPath = NONE RETURN NONE;
     SELECT count() FROM memories WHERE payload.hasPath != NONE GROUP ALL;`,
    {},
  );
  return result[1]?.[0]?.count ?? 0;
}
