import { createHmac } from "node:crypto";
import { RecordId } from "surrealdb";
import { describe, expect, it } from "vitest";
import { sourceKeyFingerprint } from "../../capture/source-turn-identity.js";
import { readVerifiedProjectPassage, readVerifiedSourceTurns, verifiedSourceEligible } from "./verified-source-turns.js";
import { forgetSourceSession } from "./source-turn-link-store.js";
import { restoreMemoryById } from "./memory-crud-store.js";
import { sourceRecallMode } from "../../recall/source-excerpts.js";

const key = "synthetic-test-key";
const text = "Synthetic identifier ORCHID-42 is valid only on Tuesday.";
const hmac = createHmac("sha256", key).update(text).digest("hex");
const fingerprint = sourceKeyFingerprint(key);
const boundary = { userId: "user-A", sessionId: "session-A" };
const baseFact = { id: "semiote:fact", user_id: "user-A", scope: "user", active: true,
  source_turn_id: "turn", source_turn_link_state: "linked", source_turn_hmac: hmac,
  source_turn_key_fingerprint: fingerprint, payload: {} };
const baseTurn = { id: "session_turn:turn", user_id: "user-A", scope: "user", role: "user",
  content_hmac: hmac, key_fingerprint: fingerprint, identity_quality: "native", retention_class: "linked" };
const eligible = (fact = baseFact as Record<string, any>, turn = baseTurn as Record<string, any>, content = text) =>
  verifiedSourceEligible(fact, turn, content, boundary, key);

describe("verified primary source eligibility", () => {
  it("keeps unknown recall flags off", () => {
    expect(sourceRecallMode("on")).toBe("on");
    expect(sourceRecallMode("shadow")).toBe("shadow");
    expect(sourceRecallMode("ON")).toBe("off");
    expect(sourceRecallMode("")).toBe("off");
  });
  it("requires the primary HMAC, latched fingerprint, and reassembled chunk content", () => {
    expect(eligible()).toBe(true);
    expect(eligible({ ...baseFact, source_turn_hmac: "wrong" })).toBe(false);
    expect(eligible({ ...baseFact, source_turn_key_fingerprint: "wrong" })).toBe(false);
    expect(eligible(baseFact, { ...baseTurn, key_fingerprint: "wrong" })).toBe(false);
    expect(eligible(baseFact, baseTurn, text + " altered")).toBe(false);
    expect(eligible({ ...baseFact, source_turn_id: undefined })).toBe(false);
  });

  it("rejects inactive, stale, invalidated, superseded, pending, unavailable and tool rows", () => {
    for (const patch of [{ active: false }, { active: undefined }, { invalid_at: "2026-01-01" },
      { payload: { invalidAt: "2026-01-01" } }, { superseded_by: "new" },
      { payload: { isStale: true } }, { source_turn_link_state: "pending" }, { source_turn_link_state: "unavailable" }])
      expect(eligible({ ...baseFact, ...patch })).toBe(false);
    expect(eligible(baseFact, { ...baseTurn, role: "tool" })).toBe(false);
    expect(eligible(baseFact, { ...baseTurn, role: "assistant" })).toBe(true);
  });

  it("accepts only verified Slice 3 legacy payloads", () => {
    const fact = { ...baseFact, source_turn_link_state: "legacy" };
    expect(eligible(fact, { ...baseTurn, identity_quality: "legacy_payload" })).toBe(true);
    expect(eligible(fact, baseTurn)).toBe(false);
    expect(eligible(fact, { ...baseTurn, identity_quality: "legacy_payload", retention_class: "unlinked" })).toBe(false);
  });

  it("checks the selected fact's scope, session, team, project and path", () => {
    expect(eligible({ ...baseFact, scope: undefined }, baseTurn)).toBe(true);
    expect(eligible({ ...baseFact, scope: "session", session_id: "session-A" },
      { ...baseTurn, scope: "session", session_id: "session-A" })).toBe(true);
    expect(eligible({ ...baseFact, scope: "session", session_id: "session-A" },
      { ...baseTurn, scope: "session", session_id: "other" })).toBe(false);
    expect(verifiedSourceEligible({ ...baseFact, scope: "session", session_id: "session-A" },
      { ...baseTurn, scope: "session", session_id: "session-A" }, text, { userId: "user-A", sessionId: "other" }, key)).toBe(false);
    expect(eligible({ ...baseFact, team_id: "A" }, { ...baseTurn, team_id: "B" })).toBe(false);
    expect(eligible({ ...baseFact, project_key: "A" }, { ...baseTurn, project_key: "B" })).toBe(false);
    expect(eligible(baseFact, { ...baseTurn, project_key: "turn-only" })).toBe(true);
    expect(eligible(baseFact, { ...baseTurn, path: "src/other.ts" })).toBe(false);
    expect(eligible({ ...baseFact, path: "src/own.ts" }, { ...baseTurn, path: "src/own.ts" })).toBe(true);
    expect(eligible({ ...baseFact, path: "src/own.ts" }, baseTurn)).toBe(true);

    // Strict project passage boundary: exact project_key required on both fact and turn,
    // plus full ranked-project-reader eligibility and redaction version alignment.
    const projectBoundary = { userId: "user-A", project: "project:north" };
    const northFact = {
      ...baseFact,
      project_key: "project:north",
      archived: false,
      processing_lineage: null,
      source_turn_redaction_version: 1,
      payload: {
        userId: "user-A",
        active: true,
        scope: "user",
        source: "memory-hybrid",
        archived: false,
        processing_lineage: null,
        provenance: { derivation: { projectKey: "project:north" } },
      },
      provenance: { derivation: { projectKey: "project:north" } },
    };
    const northTurn = { ...baseTurn, project_key: "project:north", redaction_version: 1 };
    expect(verifiedSourceEligible(northFact, northTurn, text, projectBoundary, key)).toBe(true);
    // Rejects null fact.project_key, South, overlapping prefix, archived, protected lineage, wrong payload/provenance/redaction.
    expect(verifiedSourceEligible({ ...northFact, project_key: undefined }, northTurn, text, projectBoundary, key)).toBe(false);
    expect(verifiedSourceEligible(northFact, { ...northTurn, project_key: undefined }, text, projectBoundary, key)).toBe(false);
    expect(verifiedSourceEligible({ ...northFact, project_key: "project:south" }, { ...northTurn, project_key: "project:south" }, text, projectBoundary, key)).toBe(false);
    expect(verifiedSourceEligible({ ...northFact, project_key: "project:north/sub" }, { ...northTurn, project_key: "project:north/sub" }, text, projectBoundary, key)).toBe(false);
    expect(verifiedSourceEligible({ ...northFact, archived: true }, northTurn, text, projectBoundary, key)).toBe(false);
    expect(verifiedSourceEligible({ ...northFact, processing_lineage: { kind: "protected" } }, northTurn, text, projectBoundary, key)).toBe(false);
    expect(verifiedSourceEligible({ ...northFact, payload: { ...northFact.payload, active: false } }, northTurn, text, projectBoundary, key)).toBe(false);
    expect(verifiedSourceEligible({ ...northFact, payload: { ...northFact.payload, source: "other" } }, northTurn, text, projectBoundary, key)).toBe(false);
    expect(verifiedSourceEligible({ ...northFact, provenance: { derivation: { projectKey: "project:south" } } }, northTurn, text, projectBoundary, key)).toBe(false);
    expect(verifiedSourceEligible({ ...northFact, source_turn_redaction_version: 2 }, northTurn, text, projectBoundary, key)).toBe(false);
    expect(verifiedSourceEligible({ ...northFact, source_turn_redaction_version: undefined }, northTurn, text, projectBoundary, key)).toBe(false);
    expect(verifiedSourceEligible(northFact, { ...northTurn, redaction_version: undefined }, text, projectBoundary, key)).toBe(false);
  });

  it("point-gets string and RecordId links and rejects foreign fact rows", async () => {
    for (const sourceTurnId of ["turn", new RecordId("session_turn", "turn")]) {
      const calls: Array<{ sql: string; params: Record<string, unknown> }> = [];
      const db = { query: async (sql: string, params: Record<string, unknown>) => {
        calls.push({ sql, params });
        if (calls.length === 1) return [[{ ...baseFact, id: new RecordId("semiote", "fact"), source_turn_id: sourceTurnId },
          { ...baseFact, id: new RecordId("semiote", "foreign"), user_id: "user-B", source_turn_id: "foreign" }]];
        if (calls.length === 2) return [[{ ...baseTurn, id: new RecordId("session_turn", "turn"), chunk_count: 1 }]];
        return [[{ turn_id: "turn", chunk_index: 0, content: text }]];
      } };
      const result = await readVerifiedSourceTurns(db as any, ["fact", new RecordId("semiote", "foreign")], boundary, key);
      expect([...result.keys()]).toEqual(["fact"]);
      expect(calls).toHaveLength(3);
      expect(calls[0]?.params.recordIds).toEqual([new RecordId("semiote", "fact"), new RecordId("semiote", "foreign")]);
      expect(calls[1]?.params.recordIds).toEqual([new RecordId("session_turn", "turn")]);
      expect(calls[2]?.sql).toContain("turn_id = $t0");
      expect(calls.map((call) => call.sql).join(" ")).not.toContain("SELECT *");
    }

    // Paired North/South pre-hydration zero-chunk-read control & delivery revalidation.
    const northFactRow = {
      ...baseFact,
      id: new RecordId("semiote", "north-fact"),
      project_key: "project:north",
      archived: false,
      processing_lineage: null,
      source_turn_redaction_version: 1,
      payload_user_id: "user-A",
      payload_active: true,
      payload_archived: false,
      payload_scope: "user",
      payload_source: "memory-hybrid",
      payload_processing_lineage: null,
      payload_l2: "North migration paused because customer A uses an older client.",
      provenance_project_key: "project:north",
      payload_provenance_project_key: "project:north",
    };
    const southFactRow = {
      ...northFactRow,
      id: new RecordId("semiote", "south-fact"),
      project_key: "project:south",
      source_turn_id: "south-turn",
      provenance_project_key: "project:south",
      payload_provenance_project_key: "project:south",
    };
    const northTurnRow = {
      ...baseTurn,
      id: new RecordId("session_turn", "turn"),
      project_key: "project:north",
      client: "claudecode",
      redaction_version: 1,
      chunk_count: 1,
    };
    const southTurnRow = {
      ...northTurnRow,
      id: new RecordId("session_turn", "south-turn"),
      project_key: "project:south",
    };

    // 1. South fact under North grant MUST issue zero session_turn_chunk queries.
    const southCalls: string[] = [];
    const southDb = {
      query: async (sql: string) => {
        southCalls.push(sql);
        if (sql.includes("FROM $recordIds") && sql.includes("source_turn_link_state")) return [[southFactRow]];
        if (sql.includes("FROM $recordIds") && sql.includes("chunk_count")) return [[southTurnRow]];
        if (sql.includes("session_turn_chunk")) throw new Error("unauthorized chunk hydration");
        return [[]];
      },
    };
    const deniedSouth = await readVerifiedProjectPassage(
      southDb as any,
      "south-fact",
      { userId: "user-A", project: "project:north" },
      key,
    );
    expect(deniedSouth).toStrictEqual({ status: "denied" });
    expect(southCalls.some((sql) => sql.includes("session_turn_chunk"))).toBe(false);

    // 2. Authorized unlinked North fact returns honest missing_link with zero turn/chunk queries.
    const unlinkedCalls: string[] = [];
    const unlinkedDb = {
      query: async (sql: string) => {
        unlinkedCalls.push(sql);
        if (sql.includes("FROM $recordIds") && sql.includes("source_turn_link_state")) {
          return [[{ ...northFactRow, id: new RecordId("semiote", "manual-north"), source_turn_id: null, source_turn_link_state: null, source_turn_hmac: null, source_turn_key_fingerprint: null }]];
        }
        if (sql.includes("semiote_relations")) return [[]];
        throw new Error(`unexpected query: ${sql}`);
      },
    };
    expect(await readVerifiedProjectPassage(
      unlinkedDb as any,
      "manual-north",
      { userId: "user-A", project: "project:north" },
      key,
    )).toStrictEqual({ status: "missing_link" });
    expect(unlinkedCalls.some((sql) => sql.includes("session_turn"))).toBe(false);

    // 3. Revoked sole-source fact returns uniform denied (never missing_link) with zero chunk queries.
    const revokedDb = {
      query: async (sql: string) => {
        if (sql.includes("FROM $recordIds") && sql.includes("source_turn_link_state")) {
          return [[{ ...northFactRow, active: false, payload_active: false, source_turn_link_state: "revoked" }]];
        }
        return [[]];
      },
    };
    expect(await readVerifiedProjectPassage(
      revokedDb as any,
      "north-fact",
      { userId: "user-A", project: "project:north" },
      key,
    )).toStrictEqual({ status: "denied" });

    // 4. Authorized North fact succeeds when stable, and fails closed if mutated/revoked in flight before delivery.
    let factLookups = 0;
    let mutateOnSecondRead = false;
    const northDb = {
      query: async (sql: string) => {
        if (sql.includes("FROM $recordIds") && sql.includes("source_turn_link_state")) {
          factLookups++;
          if (mutateOnSecondRead && factLookups > 1) {
            return [[{ ...northFactRow, superseded_by: "newer-fact" }]];
          }
          return [[northFactRow]];
        }
        if (sql.includes("FROM $recordIds") && sql.includes("chunk_count")) return [[northTurnRow]];
        if (sql.includes("session_turn_chunk")) return [[{ turn_id: "turn", chunk_index: 0, content: text }]];
        return [[]];
      },
    };
    const verified = await readVerifiedProjectPassage(
      northDb as any,
      "north-fact",
      { userId: "user-A", project: "project:north" },
      key,
    );
    expect(verified).toMatchObject({
      status: "verified",
      passage: { factId: "north-fact", turnId: "turn", text, client: "claudecode", role: "user" },
    });
    expect(factLookups).toBe(2); // Initial check + delivery revalidation.

    factLookups = 0;
    mutateOnSecondRead = true;
    expect(await readVerifiedProjectPassage(
      northDb as any,
      "north-fact",
      { userId: "user-A", project: "project:north" },
      key,
    )).toStrictEqual({ status: "denied" });

    // 5. Broken link, stale, superseded, archived, deleted, and changed updated_at revision
    // all deny with zero unauthorized delivery (and pre-hydration failures never touch chunks).
    for (const badFact of [
      { ...northFactRow, payload_is_stale: true },
      { ...northFactRow, superseded_by: "newer" },
      { ...northFactRow, archived: true },
      { ...northFactRow, active: false, payload_active: false },
      { ...northFactRow, source_turn_link_state: "pending" },
      { ...northFactRow, source_turn_hmac: "0".repeat(64) },
    ]) {
      let touchedChunks = false;
      const badDb = {
        query: async (sql: string) => {
          if (sql.includes("FROM $recordIds") && sql.includes("source_turn_link_state")) return [[badFact]];
          if (sql.includes("FROM $recordIds") && sql.includes("chunk_count")) return [[northTurnRow]];
          if (sql.includes("session_turn_chunk")) { touchedChunks = true; return [[{ turn_id: "turn", chunk_index: 0, content: text }]]; }
          return [[]];
        },
      };
      expect(await readVerifiedProjectPassage(badDb as any, "north-fact", { userId: "user-A", project: "project:north" }, key))
        .toStrictEqual({ status: "denied" });
      expect(touchedChunks).toBe(false);
    }
    // Changed updated_at revision between hydration and delivery is withheld.
    let revReads = 0;
    const revDb = {
      query: async (sql: string) => {
        if (sql.includes("FROM $recordIds") && sql.includes("source_turn_link_state")) {
          revReads++;
          return [[{ ...northFactRow, updated_at: revReads === 1 ? "2026-12-18T08:00:00Z" : "2026-12-18T08:01:00Z" }]];
        }
        if (sql.includes("FROM $recordIds") && sql.includes("chunk_count")) return [[northTurnRow]];
        if (sql.includes("session_turn_chunk")) return [[{ turn_id: "turn", chunk_index: 0, content: text }]];
        return [[]];
      },
    };
    expect(await readVerifiedProjectPassage(revDb as any, "north-fact", { userId: "user-A", project: "project:north" }, key))
      .toStrictEqual({ status: "denied" });

    // 6. Broken link: dangling source_turn_id (missing session_turn) never touches chunks;
    // missing chunk or in-flight payload_l2 / turn.occurred_at drift denies delivery.
    let danglingTouchedChunks = false;
    const danglingTurnDb = {
      query: async (sql: string) => {
        if (sql.includes("FROM $recordIds") && sql.includes("source_turn_link_state")) return [[northFactRow]];
        if (sql.includes("FROM $recordIds") && sql.includes("chunk_count")) return [[]];
        if (sql.includes("session_turn_chunk")) { danglingTouchedChunks = true; return [[]]; }
        return [[]];
      },
    };
    expect(await readVerifiedProjectPassage(danglingTurnDb as any, "north-fact", { userId: "user-A", project: "project:north" }, key))
      .toStrictEqual({ status: "denied" });
    expect(danglingTouchedChunks).toBe(false);

    let turnReads = 0;
    const driftTurnDb = {
      query: async (sql: string) => {
        if (sql.includes("FROM $recordIds") && sql.includes("source_turn_link_state")) return [[northFactRow]];
        if (sql.includes("FROM $recordIds") && sql.includes("chunk_count")) {
          turnReads++;
          return [[{ ...northTurnRow, occurred_at: turnReads === 1 ? "2026-12-18T08:00:00Z" : "2026-12-18T09:00:00Z" }]];
        }
        if (sql.includes("session_turn_chunk")) return [[{ turn_id: "turn", chunk_index: 0, content: text }]];
        return [[]];
      },
    };
    expect(await readVerifiedProjectPassage(driftTurnDb as any, "north-fact", { userId: "user-A", project: "project:north" }, key))
      .toStrictEqual({ status: "denied" });

    // 7. forgetSourceSession retry safety & physical semiote deletion:
    // (a) transient failure before DB lookup preserves pending spool-only turn IDs on retry;
    // (b) transient failure during derived-fact cascade preserves directlySuppressed fact IDs on retry;
    // (c) final transaction physically deletes direct and sole-supported derived semiote rows.
    let spoolCalls = 0;
    let dbFailOnce = true;
    let cascadeFailOnce = true;
    let revokedTurnParam: unknown = null;
    let txSql = "";
    let deletedRelationsSql = "";
    const deletedFactParams: unknown[] = [];
    const retrySpool = {
      forgetSession: async () => (++spoolCalls === 1 ? ["spool-only-turn-1"] : []),
      forget: async () => {},
    };
    const retryDb = {
      query: async (sql: string, params?: Record<string, unknown>) => {
        if (sql.includes("FROM session_turn WHERE")) return [[]];
        if (sql.includes("FROM semiote WHERE user_id = $userId AND source_turn_id IN")) {
          if (dbFailOnce) {
            dbFailOnce = false;
            throw new Error("transient surreal disconnect");
          }
          // Return direct fact on attempt 2; on attempt 3 simulate empty DB match to prove pending fact IDs are retained.
          return cascadeFailOnce ? [["pending-fact-1"]] : [[]];
        }
        if (sql.includes("SELECT VALUE record::id(in) FROM semiote_relations")) {
          if (cascadeFailOnce) {
            cascadeFailOnce = false;
            throw new Error("transient cascade failure");
          }
          const targets = (params?.targets as any[]) ?? [];
          return targets.some((t) => String(t).includes("pending-fact-1")) ? [["derived-sole-1"]] : [[]];
        }
        if (sql.includes("SELECT record::id(in) AS id")) {
          return [[{ id: "derived-sole-1", supported: false }]];
        }
        if (sql.includes("DELETE semiote_relations")) {
          deletedRelationsSql = sql;
          return [[]];
        }
        if (sql.includes("BEGIN TRANSACTION")) {
          txSql = sql;
          revokedTurnParam = params?.turn0;
          for (const [k, v] of Object.entries(params ?? {})) {
            if (k.startsWith("fact")) deletedFactParams.push(v);
          }
          return [[]];
        }
        return [[]];
      },
    };
    await expect(forgetSourceSession(retryDb as any, "user-A", "project:north::retry-sess", retrySpool))
      .rejects.toThrow("transient surreal disconnect");
    await expect(forgetSourceSession(retryDb as any, "user-A", "project:north::retry-sess", retrySpool))
      .rejects.toThrow("transient cascade failure");
    const retried = await forgetSourceSession(retryDb as any, "user-A", "project:north::retry-sess", retrySpool);
    expect(retried).toStrictEqual({ forgottenTurns: 1, suppressedFacts: ["pending-fact-1", "derived-sole-1"] });
    expect(revokedTurnParam).toBe("spool-only-turn-1");
    expect(txSql).toContain("DELETE type::record('semiote'");
    expect(deletedRelationsSql).toContain("DELETE semiote_relations");
    expect(deletedFactParams).toEqual(expect.arrayContaining(["pending-fact-1", "derived-sole-1"]));

    // 8. restoreMemoryById never reactivates permanently source-revoked facts.
    let restoreSql = "";
    const restoreDb = {
      query: async (sql: string) => {
        restoreSql = sql;
        return [[]];
      },
    };
    expect(await restoreMemoryById(restoreDb as any, "pending-fact-1", "user-A", "semiote")).toBe(false);
    expect(restoreSql).toContain("inactive_reason != 'source_revoked'");
    expect(restoreSql).toContain("payload.inactiveReason != 'source_revoked'");
    expect(restoreSql).toContain("source_turn_link_state != 'revoked'");
  });
});
