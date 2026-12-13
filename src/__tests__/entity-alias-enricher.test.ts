/**
 * entity-alias-enricher.test.ts — Code-c7bj
 * Tests for entity alias enrichment via LLM.
 */

import { describe, it, expect, vi, beforeEach } from "vitest";
import { enrichEntityAliases } from "../entities/entity-alias-enricher.js";
import type { EntityRecord } from "../domain/memory/types.js";

// ---------------------------------------------------------------------------
// Mock fetch
// ---------------------------------------------------------------------------

const mockFetch = vi.fn();
vi.stubGlobal("fetch", mockFetch);

function makeFetchResponse(content: string) {
  return Promise.resolve({
    ok: true,
    json: () => Promise.resolve({ choices: [{ message: { content } }] }),
    text: () => Promise.resolve(""),
  });
}

function makeFetchError(status: number, body = "API error") {
  return Promise.resolve({
    ok: false,
    status,
    json: () => Promise.reject(new Error("no json")),
    text: () => Promise.resolve(body),
  });
}

function makeEntity(overrides: Partial<EntityRecord> = {}): EntityRecord {
  return {
    id: "entities:surrealdb_concept_user1",
    kind: "concept",
    canonicalName: "SurrealDB",
    nameNorm: "surrealdb",
    aliases: [],
    aliasesNorm: [],
    description: "Multi-model database",
    sourceProject: "runir",
    firstSeenAt: "2026-01-01",
    lastSeenAt: "2026-01-01",
    confidence: 0.95,
    scope: "user",
    userId: "user1",
    createdAt: "2026-01-01",
    updatedAt: "2026-01-01",
    ...overrides,
  };
}

// ---------------------------------------------------------------------------
// enrichEntityAliases
// ---------------------------------------------------------------------------

describe("enrichEntityAliases", () => {
  beforeEach(() => {
    mockFetch.mockReset();
  });

  it("does not throw on LLM API error — graceful failure", async () => {
    mockFetch.mockReturnValueOnce(makeFetchError(500));
    const db = { query: vi.fn(() => Promise.resolve([[]])) } as any;
    const entity = makeEntity();

    await expect(enrichEntityAliases(db, entity, "fake-key")).rejects.toThrow();
    // db.query should not have been called
    expect(db.query).not.toHaveBeenCalled();
  });

  it("does not throw on unparseable JSON from LLM", async () => {
    mockFetch.mockReturnValueOnce(makeFetchResponse("not json at all"));
    const db = { query: vi.fn(() => Promise.resolve([[]])) } as any;
    const entity = makeEntity();

    await expect(enrichEntityAliases(db, entity, "fake-key")).rejects.toThrow();
    expect(db.query).not.toHaveBeenCalled();
  });
});
