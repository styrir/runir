import { createHmac } from "node:crypto";
import { RecordId } from "surrealdb";
import { extractId, type SurrealClient } from "./surreal-store.js";
import { sourceKeyFingerprint } from "../../capture/source-turn-identity.js";
import { assertNoSecrets } from "../../shared/source-redaction.js";

export type SourceBoundary = { userId: string; sessionId?: string; project?: string };
export type ProjectPassageBoundary = Readonly<{ userId: string; project: string }>;
export type VerifiedSource = {
  factId: string;
  turnId: string;
  text: string;
  client: string;
  role: "user" | "assistant";
  occurredAt?: string;
  identityQuality: string;
  truncated: boolean;
};

export type VerifiedProjectPassage = VerifiedSource & {
  factText: string;
};

export type ProjectPassageReadResult =
  | { status: "verified"; passage: VerifiedProjectPassage }
  | { status: "missing_link" }
  | { status: "denied" };

type Row = Record<string, any>;
export const SOURCE_FACT_LOOKUP_SQL = `SELECT id, user_id, active, archived, invalid_at, superseded_by,
  processing_lineage, provenance.derivation.projectKey AS provenance_project_key,
  payload.userId AS payload_user_id, payload.active AS payload_active,
  payload.archived AS payload_archived, payload.scope AS payload_scope,
  payload.source AS payload_source, payload.processing_lineage AS payload_processing_lineage,
  payload.provenance.derivation.projectKey AS payload_provenance_project_key,
  payload.invalidAt AS payload_invalid_at, payload.isStale AS payload_is_stale,
  payload.supersededById AS payload_superseded_by_id,
  payload.updatedAt AS payload_updated_at,
  payload.l2 AS payload_l2, payload.data AS payload_data,
  source_turn_id, source_turn_link_state, source_turn_hmac, source_turn_key_fingerprint,
  source_turn_redaction_version, scope, team_id, project_key, path, session_id, updated_at
  FROM $recordIds;`;
export const SOURCE_TURN_LOOKUP_SQL = `SELECT id, user_id, role, scope, team_id, project_key,
  path, session_id, identity_quality, retention_class, key_fingerprint, content_hmac,
  redaction_version, chunk_count, client, occurred_at, truncated FROM $recordIds;`;
export const sourceChunkLookupSql = (i: number) =>
  `SELECT turn_id, chunk_index, content FROM session_turn_chunk WHERE user_id = $userId AND turn_id = $t${i} ORDER BY chunk_index;`;
const DERIVED_SUPPORT_LOOKUP_SQL =
  "SELECT VALUE record::id(out) FROM semiote_relations WHERE in = $factRecord AND kind = 'derived_from' AND user_id = $userId;";
const SAFE_FACT_ID_RE = /^[A-Za-z0-9_-]{1,256}$/;
const MAX_DERIVED_SUPPORT_HOPS = 8;
const idOf = (value: unknown) => value == null ? "" : extractId(value);
const value = (v: unknown) => v === undefined || v === null ? undefined : String(v);
const scopeOf = (v: unknown) => !v || v === "NONE" ? "user" : v;
const absent = (v: unknown) => v === undefined || v === null || v === "NONE";
const factTextOf = (row: Row) => String(row.payload?.l2 ?? row.payload?.data ?? "");

function normalizeFactRow(raw: Row): Row {
  if (raw.__normalized === true) return raw;
  const existingPayload = raw.payload && typeof raw.payload === "object" ? raw.payload : {};
  const payload = {
    ...existingPayload,
    ...(raw.payload_user_id !== undefined ? { userId: raw.payload_user_id } : {}),
    ...(raw.payload_active !== undefined ? { active: raw.payload_active } : {}),
    ...(raw.payload_archived !== undefined ? { archived: raw.payload_archived } : {}),
    ...(raw.payload_scope !== undefined ? { scope: raw.payload_scope } : {}),
    ...(raw.payload_source !== undefined ? { source: raw.payload_source } : {}),
    ...(raw.payload_processing_lineage !== undefined ? { processing_lineage: raw.payload_processing_lineage } : {}),
    ...(raw.payload_invalid_at !== undefined ? { invalidAt: raw.payload_invalid_at } : {}),
    ...(raw.payload_is_stale !== undefined ? { isStale: raw.payload_is_stale } : {}),
    ...(raw.payload_superseded_by_id !== undefined ? { supersededById: raw.payload_superseded_by_id } : {}),
    ...(raw.payload_updated_at !== undefined ? { updatedAt: raw.payload_updated_at } : {}),
    ...(raw.payload_l2 !== undefined ? { l2: raw.payload_l2 } : {}),
    ...(raw.payload_data !== undefined ? { data: raw.payload_data } : {}),
  };
  const provenanceProjectKey = raw.provenance_project_key !== undefined
    ? raw.provenance_project_key
    : raw.provenance?.derivation?.projectKey;
  const payloadProvenanceProjectKey = raw.payload_provenance_project_key !== undefined
    ? raw.payload_provenance_project_key
    : existingPayload.provenance?.derivation?.projectKey;
  return {
    ...raw,
    __normalized: true,
    payload,
    provenance_project_key: provenanceProjectKey,
    payload_provenance_project_key: payloadProvenanceProjectKey,
  };
}

/** Shared core active/unarchived/unrevoked/unprotected fact predicate. */
function isActiveFactCore(row: Row, userId: string): boolean {
  if (row.user_id !== userId) return false;
  if (row.active !== true || row.archived === true || row.payload?.archived === true) return false;
  if ((row.invalid_at ?? row.payload?.invalidAt) != null) return false;
  if (row.superseded_by != null || row.payload?.supersededById != null) return false;
  if (row.payload?.isStale === true) return false;
  if (!absent(row.processing_lineage) || !absent(row.payload?.processing_lineage)) return false;
  if (row.source_turn_link_state === "revoked") return false;
  return true;
}

/** Shared strict eligibility predicate for exact-project passage and ranked project reads. */
export function isProjectFactEligible(fact: Row, boundary: ProjectPassageBoundary): boolean {
  if (!fact || !boundary.userId || !boundary.project) return false;
  const row = normalizeFactRow(fact);
  if (!isActiveFactCore(row, boundary.userId)) return false;
  if (row.payload?.userId !== boundary.userId || row.payload?.active !== true) return false;
  if (row.project_key !== boundary.project) return false;
  if (!absent(row.provenance_project_key) && row.provenance_project_key !== boundary.project) return false;
  if (!absent(row.payload_provenance_project_key) && row.payload_provenance_project_key !== boundary.project) return false;
  if (row.scope !== "user" || row.payload?.scope !== "user") return false;
  if (row.payload?.source !== "memory-hybrid") return false;
  return true;
}

/**
 * Pre-hydration metadata gate shared by both recall source lookup and strict
 * project passage retrieval. Never hydrate chunks unless this returns true.
 */
export function verifiedSourceMetadataEligible(
  fact: Row,
  turn: Row,
  boundary: SourceBoundary,
  hmacKey: string,
): boolean {
  if (!hmacKey || !fact || !turn || !boundary.userId) return false;
  const row = normalizeFactRow(fact);
  if (!isActiveFactCore(row, boundary.userId)) return false;
  if (row.source_turn_link_state !== "linked" && row.source_turn_link_state !== "legacy") return false;
  if (row.source_turn_link_state === "legacy" && (turn.identity_quality !== "legacy_payload" || turn.retention_class !== "linked")) return false;
  if (!row.source_turn_id || idOf(row.source_turn_id) !== idOf(turn.id)) return false;
  if (turn.user_id !== row.user_id) return false;
  if (turn.role !== "user" && turn.role !== "assistant") return false;
  if (scopeOf(row.scope) !== scopeOf(turn.scope)) return false;
  if (row.team_id != null && row.team_id !== turn.team_id) return false;
  if (boundary.project !== undefined) {
    if (!isProjectFactEligible(row, { userId: boundary.userId, project: boundary.project })) return false;
    if (turn.project_key !== boundary.project || scopeOf(turn.scope) !== "user") return false;
    // Strict project passages require explicit, matching redaction versions >= 1 on both fact and turn.
    const factRedaction = row.source_turn_redaction_version;
    const turnRedaction = turn.redaction_version;
    if (
      !Number.isSafeInteger(factRedaction) || factRedaction < 1
      || !Number.isSafeInteger(turnRedaction) || turnRedaction < 1
      || factRedaction !== turnRedaction
    ) {
      return false;
    }
  } else if (row.project_key != null && row.project_key !== turn.project_key) {
    return false;
  }
  if (turn.path != null && turn.path !== row.path) return false;
  if (scopeOf(turn.scope) === "session" && (!boundary.sessionId || turn.session_id !== boundary.sessionId || turn.session_id !== row.session_id)) return false;
  const fingerprint = sourceKeyFingerprint(hmacKey);
  if (row.source_turn_key_fingerprint !== fingerprint || turn.key_fingerprint !== fingerprint) return false;
  if (typeof row.source_turn_hmac !== "string" || !row.source_turn_hmac || row.source_turn_hmac !== turn.content_hmac) return false;
  return true;
}

/** The shared Slice 5 eligibility predicate. Never use evidence-only links. */
export function verifiedSourceEligible(fact: Row, turn: Row, text: string, boundary: SourceBoundary, hmacKey: string): boolean {
  if (!verifiedSourceMetadataEligible(fact, turn, boundary, hmacKey)) return false;
  const actualHmac = createHmac("sha256", hmacKey).update(text).digest("hex");
  return turn.content_hmac === actualHmac;
}

function validChunkCount(turn: Row): boolean {
  return Number.isSafeInteger(turn.chunk_count) && turn.chunk_count >= 1 && turn.chunk_count <= 64;
}

function reassembleChunks(rows: Row[], expectedCount: number): string | null {
  if (rows.length !== expectedCount) return null;
  const sorted = [...rows].sort((a, b) => a.chunk_index - b.chunk_index);
  if (sorted.some((r, i) => r.chunk_index !== i || typeof r.content !== "string")) return null;
  return sorted.map((r) => r.content).join("");
}

function factCandidatePrecheck(fact: Row, boundary: SourceBoundary, fingerprint: string): boolean {
  if (!isActiveFactCore(fact, boundary.userId)) return false;
  if (fact.source_turn_link_state !== "linked" && fact.source_turn_link_state !== "legacy") return false;
  if (fact.source_turn_id == null) return false;
  if (fact.source_turn_key_fingerprint !== fingerprint || typeof fact.source_turn_hmac !== "string" || !fact.source_turn_hmac) return false;
  if (boundary.project !== undefined && !isProjectFactEligible(fact, { userId: boundary.userId, project: boundary.project })) return false;
  return true;
}

function formatVerifiedSource(factId: string, turnId: string, turn: Row, text: string): VerifiedSource {
  return {
    factId,
    turnId,
    text,
    client: String(turn.client ?? ""),
    role: turn.role,
    occurredAt: turn.identity_quality === "content_only" || turn.identity_quality === "legacy_payload" ? undefined : value(turn.occurred_at),
    identityQuality: String(turn.identity_quality ?? ""),
    truncated: turn.truncated === true,
  };
}

/** Point-get selected records; enforce full metadata eligibility before hydrating chunks. */
export async function readVerifiedSourceTurns(
  db: Pick<SurrealClient, "query">, factIds: Array<string | RecordId>, boundary: SourceBoundary,
  hmacKey = process.env.RUNIR_SOURCE_HMAC_KEY ?? "",
): Promise<Map<string, VerifiedSource>> {
  const result = new Map<string, VerifiedSource>();
  const ids = [...new Set(factIds.map(idOf).filter(Boolean))].slice(0, 200);
  if (!ids.length || !hmacKey || !boundary.userId) return result;
  const fingerprint = sourceKeyFingerprint(hmacKey);
  const rawFacts = (await db.query<Row>(
    SOURCE_FACT_LOOKUP_SQL,
    { recordIds: ids.map((id) => new RecordId("semiote", id)) },
    "unrelated",
  ))[0] ?? [];
  const facts = rawFacts.map(normalizeFactRow);
  const candidates = facts.filter((f) => factCandidatePrecheck(f, boundary, fingerprint));
  const turnIds = [...new Set(candidates.map((f) => idOf(f.source_turn_id)).filter(Boolean))];
  if (!turnIds.length) return result;
  const turns = (await db.query<Row>(
    SOURCE_TURN_LOOKUP_SQL,
    { recordIds: turnIds.map((id) => new RecordId("session_turn", id)) },
    "unrelated",
  ))[0] ?? [];
  const turnById = new Map(turns.filter((t) => t.user_id === boundary.userId).map((t) => [idOf(t.id), t]));
  // Apply full metadata eligibility BEFORE querying session_turn_chunk.
  const eligiblePairs = candidates.flatMap((fact) => {
    const turnId = idOf(fact.source_turn_id);
    const turn = turnById.get(turnId);
    if (!turn || !validChunkCount(turn)) return [];
    if (!verifiedSourceMetadataEligible(fact, turn, boundary, hmacKey)) return [];
    return [{ fact, turn, turnId }];
  });
  const boundTurnIds = [...new Set(eligiblePairs.map((pair) => pair.turnId))];
  if (!boundTurnIds.length) return result;
  const params: Record<string, unknown> = { userId: boundary.userId };
  const statements = boundTurnIds.map((id, i) => {
    params[`t${i}`] = id;
    return sourceChunkLookupSql(i);
  });
  const chunks = (await db.query<Row>(statements.join("\n"), params, "unrelated")).flat();
  const chunksById = new Map<string, Row[]>();
  for (const chunk of chunks) {
    const key = value(chunk.turn_id);
    if (!key) continue;
    const list = chunksById.get(key) ?? [];
    list.push(chunk);
    chunksById.set(key, list);
  }
  for (const { fact, turn, turnId } of eligiblePairs) {
    const text = reassembleChunks(chunksById.get(turnId) ?? [], turn.chunk_count);
    if (text === null) continue;
    if (!verifiedSourceEligible(fact, turn, text, boundary, hmacKey)) continue;
    result.set(idOf(fact.id), formatVerifiedSource(idOf(fact.id), turnId, turn, text));
  }
  return result;
}

/**
 * Returns true if `factId` has one or more outgoing `derived_from` relations
 * and zero of those supporting chains reach an active, strictly project-eligible
 * surviving fact (checked transitively up to MAX_DERIVED_SUPPORT_HOPS, cycle-safe).
 */
export async function hasRevokedSoleDerivedSupport(
  db: Pick<SurrealClient, "query">,
  factId: string,
  boundary: ProjectPassageBoundary,
  depth = 0,
  visiting = new Set<string>(),
): Promise<boolean> {
  if (visiting.has(factId)) return true;
  if (depth >= MAX_DERIVED_SUPPORT_HOPS) return false;
  let supportRows: string[] = [];
  try {
    supportRows = (await db.query<string>(DERIVED_SUPPORT_LOOKUP_SQL, {
      factRecord: new RecordId("semiote", factId),
      userId: boundary.userId,
    }, "unrelated"))[0] ?? [];
  } catch (err: unknown) {
    if (String(err).includes("does not exist")) return false;
    throw err;
  }
  if (!supportRows.length) return false;
  const supportIds = [...new Set(supportRows.filter((id): id is string => typeof id === "string" && SAFE_FACT_ID_RE.test(id)))];
  if (!supportIds.length) return true;
  const rawSupporters = (await db.query<Row>(
    SOURCE_FACT_LOOKUP_SQL,
    { recordIds: supportIds.map((id) => new RecordId("semiote", id)) },
    "unrelated",
  ))[0] ?? [];
  const nextVisiting = new Set(visiting);
  nextVisiting.add(factId);
  for (const raw of rawSupporters) {
    const supporter = normalizeFactRow(raw);
    const supporterId = idOf(supporter.id);
    if (!supporterId || !isProjectFactEligible(supporter, boundary)) continue;
    if (!(await hasRevokedSoleDerivedSupport(db, supporterId, boundary, depth + 1, nextVisiting))) {
      return false;
    }
  }
  return true;
}

function isSupportedUnlinkedFact(fact: Row): boolean {
  return absent(fact.source_turn_id)
    && (absent(fact.source_turn_link_state) || fact.source_turn_link_state === "unavailable");
}

function sameRevision(before: unknown, after: unknown): boolean {
  if (before === after) return true;
  if (before == null && after == null) return true;
  if (before == null || after == null) return false;
  return String(before) === String(after);
}

/**
 * Verifies one exact-project linked passage by fact ID locator only.
 * Enforces user, exact project, fact eligibility, sole-support validity,
 * primary link, fingerprint, and redaction version BEFORE hydrating any chunks,
 * then revalidates fact/turn eligibility, revision, and secret safety at delivery.
 */
export async function readVerifiedProjectPassage(
  db: Pick<SurrealClient, "query">,
  factId: string,
  boundary: ProjectPassageBoundary,
  hmacKey = process.env.RUNIR_SOURCE_HMAC_KEY ?? "",
): Promise<ProjectPassageReadResult> {
  if (!SAFE_FACT_ID_RE.test(factId) || !boundary.userId || !boundary.project) {
    return { status: "denied" };
  }
  const initialFactRaw = (await db.query<Row>(
    SOURCE_FACT_LOOKUP_SQL,
    { recordIds: [new RecordId("semiote", factId)] },
    "unrelated",
  ))[0]?.[0];
  if (!initialFactRaw) return { status: "denied" };
  const fact = normalizeFactRow(initialFactRaw);
  if (idOf(fact.id) !== factId || !isProjectFactEligible(fact, boundary)) {
    return { status: "denied" };
  }
  if (await hasRevokedSoleDerivedSupport(db, factId, boundary)) {
    return { status: "denied" };
  }

  // Supported missing-link: only when the authorized active fact genuinely has no primary link.
  if (isSupportedUnlinkedFact(fact)) {
    const freshRaw = (await db.query<Row>(
      SOURCE_FACT_LOOKUP_SQL,
      { recordIds: [new RecordId("semiote", factId)] },
      "unrelated",
    ))[0]?.[0];
    if (!freshRaw) return { status: "denied" };
    const fresh = normalizeFactRow(freshRaw);
    if (
      idOf(fresh.id) !== factId
      || !isProjectFactEligible(fresh, boundary)
      || !isSupportedUnlinkedFact(fresh)
      || !sameRevision(fact.updated_at, fresh.updated_at)
      || !sameRevision(fact.payload?.updatedAt, fresh.payload?.updatedAt)
      || factTextOf(fact) !== factTextOf(fresh)
      || await hasRevokedSoleDerivedSupport(db, factId, boundary)
    ) {
      return { status: "denied" };
    }
    return { status: "missing_link" };
  }

  // Linked turn path: require key + primary link state before fetching turn or chunks.
  if (!hmacKey) return { status: "denied" };
  const fingerprint = sourceKeyFingerprint(hmacKey);
  if (!factCandidatePrecheck(fact, boundary, fingerprint)) {
    return { status: "denied" };
  }
  const turnId = idOf(fact.source_turn_id);
  if (!turnId) return { status: "denied" };
  const turn = (await db.query<Row>(
    SOURCE_TURN_LOOKUP_SQL,
    { recordIds: [new RecordId("session_turn", turnId)] },
    "unrelated",
  ))[0]?.[0];
  if (!turn || !validChunkCount(turn)) return { status: "denied" };
  if (!verifiedSourceMetadataEligible(fact, turn, boundary, hmacKey)) {
    return { status: "denied" };
  }

  // Hydrate chunks ONLY after every pre-hydration check has passed.
  const chunks = (await db.query<Row>(sourceChunkLookupSql(0), { userId: boundary.userId, t0: turnId }, "unrelated"))[0] ?? [];
  const text = reassembleChunks(chunks, turn.chunk_count);
  if (text === null) return { status: "denied" };
  if (!verifiedSourceEligible(fact, turn, text, boundary, hmacKey)) {
    return { status: "denied" };
  }
  try {
    assertNoSecrets(text);
  } catch {
    return { status: "denied" };
  }

  // Delivery revalidation: re-read fact, turn, and derived support before releasing words.
  const freshFactRaw = (await db.query<Row>(
    SOURCE_FACT_LOOKUP_SQL,
    { recordIds: [new RecordId("semiote", factId)] },
    "unrelated",
  ))[0]?.[0];
  if (!freshFactRaw) return { status: "denied" };
  const freshFact = normalizeFactRow(freshFactRaw);
  if (
    idOf(freshFact.id) !== factId
    || !sameRevision(fact.updated_at, freshFact.updated_at)
    || !sameRevision(fact.payload?.updatedAt, freshFact.payload?.updatedAt)
    || factTextOf(fact) !== factTextOf(freshFact)
    || idOf(freshFact.source_turn_id) !== turnId
  ) {
    return { status: "denied" };
  }
  const freshTurn = (await db.query<Row>(
    SOURCE_TURN_LOOKUP_SQL,
    { recordIds: [new RecordId("session_turn", turnId)] },
    "unrelated",
  ))[0]?.[0];
  if (!freshTurn || !validChunkCount(freshTurn) || freshTurn.chunk_count !== turn.chunk_count) {
    return { status: "denied" };
  }
  if (
    freshTurn.content_hmac !== turn.content_hmac
    || freshTurn.key_fingerprint !== turn.key_fingerprint
    || freshTurn.redaction_version !== turn.redaction_version
    || freshTurn.role !== turn.role
    || freshTurn.client !== turn.client
    || freshTurn.truncated !== turn.truncated
    || freshTurn.identity_quality !== turn.identity_quality
    || !sameRevision(turn.occurred_at, freshTurn.occurred_at)
    || !verifiedSourceMetadataEligible(freshFact, freshTurn, boundary, hmacKey)
  ) {
    return { status: "denied" };
  }
  if (await hasRevokedSoleDerivedSupport(db, factId, boundary)) {
    return { status: "denied" };
  }

  return {
    status: "verified",
    passage: {
      ...formatVerifiedSource(factId, turnId, freshTurn, text),
      factText: factTextOf(freshFact),
    },
  };
}
