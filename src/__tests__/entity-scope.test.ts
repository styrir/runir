import { describe, it, expect, vi, beforeEach } from "vitest";

vi.mock("../entities/entity-arbitrator.js", () => ({
  entityIdSlug: vi.fn(() => "mock-slug"),
}));

import { findEntityByName, findEntitiesByNames, findEntitiesByAliases } from "../entities/entity-store.js";

const mockDb = { query: vi.fn() } as any;

describe("findEntityByName scope behavior", () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it("no scope arg → query includes scope = 'user'", async () => {
    mockDb.query.mockResolvedValueOnce([[]]);

    await findEntityByName(mockDb, "alice");

    const sql = mockDb.query.mock.calls[0][0];
    const params = mockDb.query.mock.calls[0][1];
    expect(sql).toContain("scope = $scope");
    expect(params.scope).toBe("user");
  });
});

describe("batched lookups (findEntitiesByNames / findEntitiesByAliases)", () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it("findEntitiesByNames: one IN query, scope defaults to 'user', userId clause when given", async () => {
    mockDb.query.mockResolvedValueOnce([[]]);

    await findEntitiesByNames(mockDb, ["alice", "acme"], "sam");

    expect(mockDb.query).toHaveBeenCalledTimes(1);
    const sql = mockDb.query.mock.calls[0][0];
    const params = mockDb.query.mock.calls[0][1];
    expect(sql).toContain("nameNorm IN $nameNorms");
    expect(sql).toContain("userId = $userId");
    expect(params).toMatchObject({ nameNorms: ["alice", "acme"], scope: "user", userId: "sam" });
  });

  it("findEntitiesByAliases: one CONTAINSANY query over all candidates", async () => {
    mockDb.query.mockResolvedValueOnce([[]]);

    await findEntitiesByAliases(mockDb, ["js", "ts"], "sam", "session");

    expect(mockDb.query).toHaveBeenCalledTimes(1);
    const sql = mockDb.query.mock.calls[0][0];
    expect(sql).toContain("aliasesNorm CONTAINSANY $aliasNorms");
    expect(mockDb.query.mock.calls[0][1]).toMatchObject({ aliasNorms: ["js", "ts"], scope: "session" });
  });

  it("empty candidate list short-circuits without a DB call", async () => {
    expect(await findEntitiesByNames(mockDb, [])).toEqual([]);
    expect(await findEntitiesByAliases(mockDb, [])).toEqual([]);
    expect(mockDb.query).not.toHaveBeenCalled();
  });
});
