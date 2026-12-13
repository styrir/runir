/**
 * memory-clusterer.test.ts — Code-70u
 * Tests for memory clustering pipeline.
 */

import { describe, it, expect, vi } from "vitest";
import {
  reconcileWithExisting,
  upsertCluster,
} from "../lifecycle/compaction/memory-clusterer.js";
import type { SurrealClient } from "../storage/surreal/surreal-store.js";

function makeMockDb(queryImpl: (sql: string, vars?: any) => any[][]): SurrealClient {
  return { query: vi.fn(queryImpl) } as unknown as SurrealClient;
}

// reconcileWithExisting
// ---------------------------------------------------------------------------

describe("reconcileWithExisting", () => {
  it("returns null when overlap is below 50%", async () => {
    const existingCluster = {
      id: "memory_clusters:cluster1",
      fingerprintId: "abc123",
      label: "test",
      memoryIds: ["memA", "memB", "memC", "memD"],
      entityIds: [],
      size: 4,
      method: "entity_cooccurrence",
    };
    const db = makeMockDb(() => [[existingCluster]]);
    // only 1 of 4 candidate IDs overlaps -> 25% overlap
    const result = await reconcileWithExisting(db, ["memA", "memX", "memY", "memZ"]);
    expect(result).toBeNull();
  });
});

// ---------------------------------------------------------------------------
// upsertCluster
// ---------------------------------------------------------------------------

describe("upsertCluster", () => {
  it("preserves original fingerprintId on update", async () => {
    const existingCluster = {
      id: "memory_clusters:existing1",
      fingerprintId: "original_fp",
      label: "Original",
      memoryIds: ["mem1", "mem2"],
      entityIds: [],
      size: 2,
      method: "entity_cooccurrence",
    };

    const queryFn = vi.fn((sql: string) => {
      if (sql.includes("CONTAINSANY")) return [[existingCluster]];
      return [[]];
    });
    const db = { query: queryFn } as unknown as SurrealClient;

    const cluster = {
      fingerprintId: "new_different_fp",
      label: "New",
      memoryIds: ["mem1", "mem2", "mem3"],
      entityIds: [],
      size: 3,
      method: "entity_cooccurrence" as const,
    };

    const result = await upsertCluster(db, cluster);
    expect(result.action).toBe("upserted");

    // The UPDATE call should use the existing cluster's ID, not set a new fingerprintId
    const calls = queryFn.mock.calls;
    const updateCall = calls.find((c: any[]) => (c[0] as string).includes("UPDATE"));
    expect(updateCall).toBeDefined();
    // Should NOT include fingerprintId in SET clause
    expect(updateCall![0]).not.toContain("fingerprintId");
  });
});
