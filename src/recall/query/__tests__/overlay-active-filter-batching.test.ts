/**
 * Overlay-leg active-filter batching — Rúnir-yod0.3.16.
 *
 * Pins ADR 0009 §Active-filter batching: the overlay leg MUST avoid
 * per-row reads. When all overlay memoryIds are present in the durable
 * RRF projection, the in-memory hash-join handles the active filter with
 * ZERO DB calls. When residual ids exist (overlay entries absent from the
 * durable result), the merge falls through to AT MOST ONE batched
 * `SELECT id, active FROM <table> WHERE id IN $ids` — never a per-id
 * loop.
 */

import { describe, it, expect, vi } from "vitest";
import { RecordId } from "surrealdb";
import type { SearchHit } from "../../../domain/memory/types.js";
import type { SurrealClient } from "../../../storage/surreal/surreal-store.js";
import type { OverlayLockKey } from "../../../storage/writes/overlay-supersession.js";
import {
  createOverlayRegistry,
  type OverlayEntry,
} from "../../../storage/overlay/overlay-store.js";
import { mergeOverlayLeg } from "../overlay-merge.js";

const FIXED_NOW_MS = 1_700_000_000_000;

function seedEntry(memoryId: string, factKey: string): OverlayEntry {
  const lockKey: OverlayLockKey = {
    factKey,
    continuitySubjectKey: "user:user-a",
  };
  return {
    memoryId,
    text: `text-${memoryId}`,
    lockKey,
    userId: "user-a",
    score: 0.5,
    committedAtMs: FIXED_NOW_MS,
    expiresAtMs: FIXED_NOW_MS + 120_000,
    lastAccessedAtMs: FIXED_NOW_MS,
    active: true,
    outcome: "create",
  };
}

describe("mergeOverlayLeg — active-filter batching (Rúnir-yod0.3.16)", () => {
  it("zero per-row reads when all overlay ids appear in durable RRF projection", async () => {
    const registry = createOverlayRegistry({
      perTenantCap: 256,
      ttlMs: 120_000,
      globalAggregateCap: 5_000,
      now: () => FIXED_NOW_MS,
    });
    // Two overlay entries; both also appear in durable RRF hits below.
    for (const id of ["M1", "M2"]) {
      const entry = seedEntry(id, `fact-${id}`);
      registry.forUser("user-a").put(entry.lockKey, entry);
    }

    const durableHits: SearchHit[] = [
      { id: "M1", text: "durable-M1", score: 0.4, active: true },
      { id: "M2", text: "durable-M2", score: 0.3, active: true },
      { id: "M3", text: "durable-M3", score: 0.2, active: true },
    ];

    const dbQuery = vi.fn();
    const db = { query: dbQuery } as unknown as SurrealClient;

    const merged = await mergeOverlayLeg({
      db,
      userId: "user-a",
      overlay: { registry },
      durableHits,
      tableName: "semiote",
    });

    // ZERO DB calls — hash-join alone resolved every overlay id.
    expect(dbQuery).not.toHaveBeenCalled();
    // M1 and M2 won via overlay; M3 stayed durable.
    expect(merged).toHaveLength(3);
    expect(merged.find((h) => h.id === "M1")?.text).toBe("text-M1");
    expect(merged.find((h) => h.id === "M2")?.text).toBe("text-M2");
    expect(merged.find((h) => h.id === "M3")?.text).toBe("durable-M3");
  });

  it("≤1 batched fallback read when residual ids exist", async () => {
    const registry = createOverlayRegistry({
      perTenantCap: 256,
      ttlMs: 120_000,
      globalAggregateCap: 5_000,
      now: () => FIXED_NOW_MS,
    });
    // Three overlay entries: M1 hits durable; M2, M3 are residual.
    for (const id of ["M1", "M2", "M3"]) {
      const entry = seedEntry(id, `fact-${id}`);
      registry.forUser("user-a").put(entry.lockKey, entry);
    }

    const durableHits: SearchHit[] = [
      { id: "M1", text: "durable-M1", score: 0.4, active: true },
    ];

    // Batched fallback: both rows carry the real projected identities. M2 is
    // active and M3 is inactive (so M3 is dropped).
    const dbQuery = vi.fn().mockResolvedValueOnce([
      [
        { id: new RecordId("semiote", "M2"), user_id: "user-a", payload_user_id: "user-a", active: true },
        { id: new RecordId("semiote", "M3"), user_id: "user-a", payload_user_id: "user-a", active: false },
      ],
    ]);
    const db = { query: dbQuery } as unknown as SurrealClient;

    const merged = await mergeOverlayLeg({
      db,
      userId: "user-a",
      overlay: { registry },
      durableHits,
      tableName: "semiote",
    });

    // EXACTLY ONE batched fallback call — never per-id.
    expect(dbQuery).toHaveBeenCalledTimes(1);
    const [sql, params] = dbQuery.mock.calls[0];
    expect(typeof sql).toBe("string");
    // The bound parameter is the residual id ARRAY (no per-id loop).
    expect(params.requestedUser).toBe("user-a");
    expect(params.ids.map((id: RecordId<string>) => id.toJSON())).toEqual([
      "semiote:M2",
      "semiote:M3",
    ]);

    // M1 (overlay-wins on durable hit), M2 (residual + active) kept;
    // M3 (residual + inactive) dropped.
    expect(merged.find((h) => h.id === "M1")?.text).toBe("text-M1");
    expect(merged.find((h) => h.id === "M2")?.text).toBe("text-M2");
    expect(merged.find((h) => h.id === "M3")).toBeUndefined();

    // Scoped strict project boundary drops foreign and projectless residual overlay entries
    // even when they belong to the same user and lack payload.path.
    const projectRegistry = createOverlayRegistry({
      perTenantCap: 256,
      ttlMs: 120_000,
      globalAggregateCap: 5_000,
      now: () => FIXED_NOW_MS,
    });
    for (const id of ["N1", "S1", "P0"]) {
      const entry = seedEntry(id, `fact-${id}`);
      projectRegistry.forUser("user-a").put(entry.lockKey, entry);
    }
    const projectRows = [[
      { id: new RecordId("semiote", "N1"), user_id: "user-a", payload_user_id: "user-a", active: true, project_key: "project:north", payload_path: "/workspace/north" },
      { id: new RecordId("semiote", "S1"), user_id: "user-a", payload_user_id: "user-a", active: true, project_key: "project:south", payload_path: undefined },
      { id: new RecordId("semiote", "P0"), user_id: "user-a", payload_user_id: "user-a", active: true, project_key: undefined, payload_path: undefined },
    ]];
    const strictDb = { query: vi.fn().mockResolvedValueOnce(projectRows) } as unknown as SurrealClient;
    const strictMerged = await mergeOverlayLeg({
      db: strictDb,
      userId: "user-a",
      overlay: { registry: projectRegistry, projectScope: { projectKey: "project:north", mode: "strict" } },
      durableHits: [],
      tableName: "semiote",
    });
    expect(strictMerged.map((h) => h.id)).toEqual(["N1"]);

    // Owner exclude-other mode excludes South rows lacking payload.path while keeping North and projectless rows.
    const excludeOtherDb = { query: vi.fn().mockResolvedValueOnce(projectRows) } as unknown as SurrealClient;
    const excludeOtherMerged = await mergeOverlayLeg({
      db: excludeOtherDb,
      userId: "user-a",
      overlay: {
        registry: projectRegistry,
        projectScope: { projectKey: "project:north", mode: "exclude-other" },
        requestedPath: "/workspace/north",
      },
      durableHits: [],
      tableName: "semiote",
    });
    expect(excludeOtherMerged.map((h) => h.id).sort()).toEqual(["N1", "P0"]);
  });
});
