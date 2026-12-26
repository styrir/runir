import { createHash } from "node:crypto";
import { RecordId } from "surrealdb";
import type { SurrealClient } from "./surreal-store.js";
import type { SourceTurn } from "../../capture/source-turn-identity.js";
import { FORGET_PROJECT_STATE } from "./project-state-store.js";
import { assertSourceKeyFingerprint } from "./session-turn-store.js";
import type { SourceTurnSpool } from "../../capture/source-turn-spool.js";

export type SourceLinkState = "pending" | "linked" | "unavailable" | "legacy" | "revoked";

export async function ensureSourceTurnLinkSchema(db: SurrealClient): Promise<void> {
  await db.query(`
    DEFINE FIELD IF NOT EXISTS source_turn_id ON TABLE semiote TYPE option<string>;
    DEFINE FIELD IF NOT EXISTS source_turn_link_state ON TABLE semiote TYPE option<string>;
    DEFINE FIELD IF NOT EXISTS source_turn_redaction_version ON TABLE semiote TYPE option<int>;
    DEFINE FIELD IF NOT EXISTS source_turn_hmac ON TABLE semiote TYPE option<string>;
    DEFINE FIELD IF NOT EXISTS source_turn_key_fingerprint ON TABLE semiote TYPE option<string>;
    DEFINE INDEX IF NOT EXISTS idx_semiote_user_source_turn ON TABLE semiote COLUMNS user_id, source_turn_id;
    DEFINE TABLE IF NOT EXISTS source_turn_evidence SCHEMALESS;
    DEFINE FIELD IF NOT EXISTS user_id ON TABLE source_turn_evidence TYPE string;
    DEFINE FIELD IF NOT EXISTS fact_id ON TABLE source_turn_evidence TYPE string;
    DEFINE FIELD IF NOT EXISTS turn_id ON TABLE source_turn_evidence TYPE string;
    DEFINE FIELD IF NOT EXISTS scope ON TABLE source_turn_evidence TYPE string;
    DEFINE FIELD IF NOT EXISTS content_hmac ON TABLE source_turn_evidence TYPE string;
    DEFINE FIELD IF NOT EXISTS key_fingerprint ON TABLE source_turn_evidence TYPE string;
    DEFINE FIELD IF NOT EXISTS link_state ON TABLE source_turn_evidence TYPE string;
    DEFINE FIELD IF NOT EXISTS non_equivalent ON TABLE source_turn_evidence TYPE bool;
    DEFINE FIELD IF NOT EXISTS source_chunk_index ON TABLE source_turn_evidence TYPE option<int>;
    DEFINE INDEX IF NOT EXISTS idx_source_evidence_user_turn ON TABLE source_turn_evidence COLUMNS user_id, turn_id;
    DEFINE INDEX IF NOT EXISTS idx_source_evidence_user_fact ON TABLE source_turn_evidence COLUMNS user_id, fact_id;
  `);
}

export async function markFactSourceLink(
  db: SurrealClient, factId: string, userId: string, turn: SourceTurn | undefined,
  state: "pending" | "unavailable", evidenceOnly = false,
): Promise<void> {
  if (turn) await assertSourceKeyFingerprint(db, turn.keyFingerprint);
  const simpleFactId = factId.replace(/^semiote:/, "");
  if (evidenceOnly) {
    if (!turn || state === "unavailable") return;
    const id = createHash("sha256").update(JSON.stringify([userId, simpleFactId, turn.id])).digest("hex");
    await db.query(
      `UPSERT type::record('source_turn_evidence', $id) CONTENT {
        user_id: $userId, fact_id: $factId, turn_id: $turnId, scope: $scope,
        content_hmac: $hmac, key_fingerprint: $keyFingerprint,
        link_state: 'pending', non_equivalent: true
      };`,
      { id, userId, factId: simpleFactId, turnId: turn.id, scope: turn.scope,
        hmac: turn.contentHmac, keyFingerprint: turn.keyFingerprint },
      "unrelated",
    );
    return;
  }
  await db.query(
    `UPDATE type::record('semiote', $factId) SET
       source_turn_id = $turnId, source_turn_hmac = $hmac,
       source_turn_key_fingerprint = $keyFingerprint,
       source_turn_link_state = $state,
       source_turn_redaction_version = $redactionVersion
     WHERE user_id = $userId;`,
    { factId: simpleFactId, userId, turnId: turn?.id,
      hmac: turn?.contentHmac, keyFingerprint: turn?.keyFingerprint,
      state, redactionVersion: turn?.redactionVersion },
    "unrelated",
  );
}

/** Pending links carry no source text. Promote only exact tenant, scope and HMAC matches. */
export async function reconcileSourceTurnLinks(db: SurrealClient, turn: SourceTurn): Promise<void> {
  await assertSourceKeyFingerprint(db, turn.keyFingerprint);
  // Check persisted identity, including on spool replay when the caller's metadata may differ.
  const compatible = `user_id = $userId AND scope = $scope
    AND ($stored.path = NONE OR path = $stored.path)
    AND (project_key = NONE OR project_key = $stored.project_key)
    AND (team_id = NONE OR team_id = $stored.team_id)
    AND ($scope != 'session' OR session_id = $stored.session_id)`;
  await db.queryTransaction(
    `LET $stored = (SELECT id, path, project_key, team_id, session_id FROM type::record('session_turn', $turnId)
       WHERE user_id = $userId AND scope = $scope AND content_hmac = $hmac
         AND key_fingerprint = $keyFingerprint)[0];
     IF $stored.id != NONE {
       UPDATE semiote SET source_turn_link_state = IF ${compatible} THEN 'linked' ELSE 'unavailable' END
         WHERE user_id = $userId AND source_turn_id = $turnId AND source_turn_hmac = $hmac
           AND source_turn_link_state = 'pending' AND source_turn_key_fingerprint = $keyFingerprint;
       LET $pending = SELECT id, fact_id FROM source_turn_evidence
         WHERE user_id = $userId AND turn_id = $turnId AND content_hmac = $hmac
           AND key_fingerprint = $keyFingerprint AND scope = $scope AND link_state = 'pending';
       FOR $edge IN $pending {
         LET $matches = SELECT VALUE id FROM type::record('semiote', $edge.fact_id) WHERE ${compatible};
         UPDATE $edge.id SET link_state = IF array::len($matches) = 1 THEN 'linked' ELSE 'unavailable' END;
       };
       LET $facts = SELECT VALUE id FROM semiote WHERE user_id = $userId
         AND source_turn_id = $turnId AND source_turn_link_state = 'linked';
       LET $evidence = SELECT VALUE id FROM source_turn_evidence WHERE user_id = $userId
         AND turn_id = $turnId AND link_state = 'linked';
       IF array::len($facts) > 0 OR array::len($evidence) > 0 {
         UPDATE type::record('session_turn', $turnId) SET retention_class = 'linked', retain_until = NONE
           WHERE user_id = $userId AND content_hmac = $hmac AND key_fingerprint = $keyFingerprint;
       };
     };`,
    { userId: turn.userId, turnId: turn.id, hmac: turn.contentHmac,
      keyFingerprint: turn.keyFingerprint, scope: turn.scope },
    "unrelated",
  );
}

export async function unlinkFactSource(db: SurrealClient, userId: string, factId: string, nowIso = new Date().toISOString()): Promise<void> {
  const id = factId.replace(/^semiote:/, "");
  const rows = await db.query<any>(
    "SELECT source_turn_id FROM type::record('semiote', $id) WHERE user_id = $userId;", { id, userId },
    "unrelated",
  );
  const turnId = rows[0]?.[0]?.source_turn_id as string | undefined;
  const evidenceRows = await db.query<any>(
    "SELECT VALUE turn_id FROM source_turn_evidence WHERE user_id = $userId AND fact_id = $factId;",
    { userId, factId: id },
    "unrelated",
  );
  const affectedTurnIds = new Set<string>([
    ...(turnId ? [turnId] : []), ...((evidenceRows[0] ?? []) as string[]),
  ]);
  const retainUntil = new Date(Date.parse(nowIso) + 365 * 24 * 3600 * 1000).toISOString();
  await db.query(
    `BEGIN TRANSACTION;
     UPDATE type::record('semiote', $id) SET source_turn_id = NONE,
       source_turn_hmac = NONE, source_turn_link_state = 'unavailable'
       WHERE user_id = $userId;
     DELETE source_turn_evidence WHERE user_id = $userId AND fact_id = $factId;
     FOR $turnId IN $affectedTurnIds {
       LET $facts = SELECT VALUE id FROM semiote WHERE user_id = $userId
         AND source_turn_id = $turnId AND source_turn_link_state = 'linked';
       LET $evidence = SELECT VALUE id FROM source_turn_evidence WHERE user_id = $userId
         AND turn_id = $turnId AND link_state = 'linked';
       IF array::len($facts) = 0 AND array::len($evidence) = 0 {
         UPDATE type::record('session_turn', $turnId) SET retention_class = 'unlinked',
           retain_until = <datetime>$retainUntil WHERE user_id = $userId;
       };
     };
     COMMIT TRANSACTION;`,
    { id, userId, factId: id, affectedTurnIds: [...affectedTurnIds], retainUntil },
    "unrelated",
  );
}

const ACTIVE_SUPPORTER_PREDICATE = `user_id == $userId AND active == true AND payload.active == true
  AND (archived IS NONE OR archived == false) AND (payload.archived IS NONE OR payload.archived == false)
  AND invalid_at IS NONE AND payload.invalidAt IS NONE
  AND superseded_by IS NONE AND payload.supersededById IS NONE
  AND (payload.isStale IS NONE OR payload.isStale == false)
  AND (source_turn_link_state IS NONE OR source_turn_link_state != 'revoked')`;

const SOURCE_REVOKED_FACT_UPDATE_SQL = `active = false,
  inactive_at = <datetime>$now,
  inactive_reason = 'source_revoked',
  payload.active = false,
  payload.inactiveAt = $now,
  payload.inactiveReason = 'source_revoked',
  updated_at = <datetime>$now,
  payload.updatedAt = $now`;

/**
 * Suppresses any active derived semiote fact whose outgoing `derived_from`
 * relations now have zero surviving active/eligible supporting facts.
 * Cascades iteratively up to 8 hops so transitive sole-support chains clear cleanly.
 */
export async function suppressUnsupportedDerivedFacts(
  db: SurrealClient,
  userId: string,
  removedFactIds: readonly string[],
  nowIso = new Date().toISOString(),
): Promise<string[]> {
  let frontier = [...new Set(removedFactIds.map((id) => id.replace(/^semiote:/, "")).filter(Boolean))];
  const suppressed: string[] = [];
  const seen = new Set<string>(frontier);
  for (let hop = 0; hop < 8 && frontier.length > 0; hop++) {
    let dependentRows: string[] = [];
    try {
      dependentRows = (await db.query<string>(
        "SELECT VALUE record::id(in) FROM semiote_relations WHERE kind == 'derived_from' AND user_id == $userId AND out IN $targets;",
        { userId, targets: frontier.map((id) => new RecordId("semiote", id)) },
        "unrelated",
      ))[0] ?? [];
    } catch (err: unknown) {
      if (String(err).includes("does not exist")) return suppressed;
      throw err;
    }
    const candidates = [...new Set(dependentRows.filter((id) => typeof id === "string" && id && !seen.has(id)))];
    if (!candidates.length) break;
    const supportRows = (await db.query<{ id: string; supported: boolean }>(
      `SELECT record::id(in) AS id,
        (out IN (SELECT VALUE id FROM semiote WHERE ${ACTIVE_SUPPORTER_PREDICATE} AND record::id(id) NOT IN $excludedIds)) AS supported
       FROM semiote_relations
       WHERE kind == 'derived_from' AND user_id == $userId AND in IN $candidates;`,
      { userId, candidates: candidates.map((id) => new RecordId("semiote", id)), excludedIds: [...seen] },
      "unrelated",
    ))[0] ?? [];
    const hasSupport = new Map<string, boolean>();
    for (const row of supportRows) {
      if (typeof row?.id !== "string") continue;
      hasSupport.set(row.id, (hasSupport.get(row.id) ?? false) || row.supported === true);
    }
    const nextFrontier: string[] = [];
    for (const candidateId of candidates) {
      if (hasSupport.get(candidateId) === true) continue;
      await db.query(
        `UPDATE type::record('semiote', $id) SET ${SOURCE_REVOKED_FACT_UPDATE_SQL}
         WHERE user_id = $userId AND active = true;`,
        { id: candidateId, userId, now: nowIso },
        { semiote: candidateId },
      );
      seen.add(candidateId);
      suppressed.push(candidateId);
      nextFrontier.push(candidateId);
    }
    frontier = nextFrontier;
  }
  return suppressed;
}

type PendingSessionCleanup = {
  turnIds: Set<string>;
  factIds: Set<string>;
};

const pendingSessionDbCleanup = new WeakMap<object, Map<string, PendingSessionCleanup>>();

function getOrCreatePendingCleanup(spool: object, scopeKey: string): PendingSessionCleanup {
  let byScope = pendingSessionDbCleanup.get(spool);
  if (!byScope) {
    byScope = new Map<string, PendingSessionCleanup>();
    pendingSessionDbCleanup.set(spool, byScope);
  }
  let entry = byScope.get(scopeKey);
  if (!entry) {
    entry = { turnIds: new Set<string>(), factIds: new Set<string>() };
    byScope.set(scopeKey, entry);
  }
  return entry;
}

function getPendingCleanup(spool: object, scopeKey: string): { turnIds: string[]; factIds: string[] } {
  const entry = pendingSessionDbCleanup.get(spool)?.get(scopeKey);
  return {
    turnIds: entry ? [...entry.turnIds] : [],
    factIds: entry ? [...entry.factIds] : [],
  };
}

function recordPendingCleanup(
  spool: object,
  scopeKey: string,
  turnIds: readonly string[],
  factIds: readonly string[],
): void {
  if (!turnIds.length && !factIds.length) return;
  const entry = getOrCreatePendingCleanup(spool, scopeKey);
  for (const id of turnIds) if (id) entry.turnIds.add(id);
  for (const id of factIds) if (id) entry.factIds.add(id);
}

function clearPendingCleanup(
  spool: object,
  scopeKey: string,
  turnIds: readonly string[],
  factIds: readonly string[],
): void {
  const byScope = pendingSessionDbCleanup.get(spool);
  const entry = byScope?.get(scopeKey);
  if (!entry) return;
  for (const id of turnIds) entry.turnIds.delete(id);
  for (const id of factIds) entry.factIds.delete(id);
  if (entry.turnIds.size === 0 && entry.factIds.size === 0) byScope?.delete(scopeKey);
}

/** Erase bypasses both retention clocks. Tombstone and compact the local spool
 * first so a queued replay cannot recreate a forgotten turn after the DB deletion.
 * Matches only the exact `sessionId` (never wildcards across projects) and
 * permanently deletes matching source turns, chunks, evidence, directly-backed
 * semiote facts, and sole-supported derived facts (while preserving dual-supported
 * and neighboring records). */
export async function forgetSourceSession(
  db: SurrealClient, userId: string, sessionId: string,
  spool: Pick<SourceTurnSpool, "forgetSession" | "forget">,
  nowIso = new Date().toISOString(),
): Promise<{ forgottenTurns: number; suppressedFacts: string[] }> {
  const scopeKey = JSON.stringify([userId, sessionId]);
  const spooledIds = (await spool.forgetSession(userId, sessionId)) ?? [];
  recordPendingCleanup(spool, scopeKey, spooledIds, []);
  const pendingBeforeDb = getPendingCleanup(spool, scopeKey);
  const rows = await db.query<any>(
    "SELECT VALUE record::id(id) FROM session_turn WHERE user_id = $userId AND session_id = $sessionId;",
    { userId, sessionId },
    "unrelated",
  );
  const dbIds = (rows[0] ?? []) as string[];
  await spool.forget(dbIds);
  const allTurnIds = [...new Set([...dbIds, ...spooledIds, ...pendingBeforeDb.turnIds].filter(Boolean))];
  const affectedFactRows = allTurnIds.length
    ? await db.query<string>(
      "SELECT VALUE record::id(id) FROM semiote WHERE user_id = $userId AND source_turn_id IN $turnIds;",
      { userId, turnIds: allTurnIds },
      "unrelated",
    )
    : [[]];
  const dbDirectlySuppressed = [...new Set((affectedFactRows[0] ?? []).filter((id): id is string => typeof id === "string" && !!id))];
  recordPendingCleanup(spool, scopeKey, dbIds, dbDirectlySuppressed);
  const seedFactIds = [...new Set([...dbDirectlySuppressed, ...pendingBeforeDb.factIds].filter(Boolean))];
  // Compute sole-supported derived dependents BEFORE deleting seed semiote rows so relation edges stay traversable.
  const cascaded = seedFactIds.length
    ? await suppressUnsupportedDerivedFacts(db, userId, seedFactIds, nowIso)
    : [];
  recordPendingCleanup(spool, scopeKey, [], cascaded);
  const allFactIds = [...new Set([...seedFactIds, ...cascaded].filter(Boolean))];
  if (allFactIds.length) {
    try {
      await db.query(
        "DELETE semiote_relations WHERE user_id = $userId AND (in IN $factRecords OR out IN $factRecords);",
        { userId, factRecords: allFactIds.map((id) => new RecordId("semiote", id)) },
        "unrelated",
      );
    } catch (err: unknown) {
      if (!String(err).includes("does not exist")) throw err;
    }
  }
  const params: Record<string, unknown> = { userId, sessionId, memoryIds: allFactIds };
  const turnStatements = allTurnIds.map((id, i) => {
    params[`turn${i}`] = id;
    return `DELETE source_turn_evidence WHERE user_id = $userId AND turn_id = $turn${i};
      DELETE session_turn_chunk WHERE user_id = $userId AND turn_id = $turn${i};
      DELETE type::record('session_turn', $turn${i}) WHERE user_id = $userId;`;
  });
  const factStatements = allFactIds.map((id, i) => {
    params[`fact${i}`] = id;
    return `DELETE type::record('semiote', $fact${i}) WHERE user_id = $userId;`;
  });
  await db.query(`BEGIN TRANSACTION;\n${[...turnStatements, ...factStatements, FORGET_PROJECT_STATE].join("\n")}\nCOMMIT TRANSACTION;`, params, { semiote: allFactIds });
  clearPendingCleanup(spool, scopeKey, allTurnIds, allFactIds);
  return { forgottenTurns: allTurnIds.length, suppressedFacts: allFactIds };
}

export async function forgetSourceUser(
  db: SurrealClient, userId: string, spool: Pick<SourceTurnSpool, "forgetUser" | "forget">,
  nowIso = new Date().toISOString(),
): Promise<{ forgottenTurns: number; suppressedFacts: string[] }> {
  const spooledIds = (await spool.forgetUser(userId)) ?? [];
  const rows = await db.query<any>(
    "SELECT VALUE record::id(id) FROM session_turn WHERE user_id = $userId;", { userId },
  );
  const dbIds = (rows[0] ?? []) as string[];
  await spool.forget(dbIds);
  const allTurnIds = [...new Set([...dbIds, ...spooledIds].filter(Boolean))];
  const affectedFactRows = await db.query<string>(
    "SELECT VALUE record::id(id) FROM semiote WHERE user_id = $userId AND source_turn_id != NONE;",
    { userId },
  );
  const directlySuppressed = [...new Set((affectedFactRows[0] ?? []).filter((id): id is string => typeof id === "string" && !!id))];
  await db.query(
    `BEGIN TRANSACTION;
     UPDATE semiote SET source_turn_id = NONE, source_turn_hmac = NONE,
       source_turn_link_state = 'revoked', ${SOURCE_REVOKED_FACT_UPDATE_SQL}
       WHERE user_id = $userId AND source_turn_id != NONE;
     DELETE source_turn_evidence WHERE user_id = $userId;
     DELETE session_turn_chunk WHERE user_id = $userId;
     DELETE session_turn WHERE user_id = $userId;
     COMMIT TRANSACTION;`, { userId, now: nowIso },
  );
  const cascaded = await suppressUnsupportedDerivedFacts(db, userId, directlySuppressed, nowIso);
  return { forgottenTurns: allTurnIds.length, suppressedFacts: [...directlySuppressed, ...cascaded] };
}
