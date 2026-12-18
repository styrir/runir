import { createHash } from "node:crypto";
import { get_encoding } from "tiktoken";
import { expect, it, vi } from "vitest";
import { createContextAuthority } from "../app/context-authority.js";
import { createApp } from "../app/server.js";
import { runtime } from "../app/runtime.js";

// No sockets, storage clients or model calls: keep the actual route, service and reader.
vi.mock("../app/runtime.js", () => ({
  get HOST() { return process.env.RUNIR_HOST; },
  runtime: { db: {}, provider: { fingerprint: () => "fixture", dimensions: 2, embedQuery: vi.fn() } },
}));
import { createProjectContextService, type RankedProjectReader } from "../app/project-context.js";

const project = "project:alpha";
const principal = { userId: "u", principalRef: "p", client: "codex", provider: "openai" };
const request = { task: "fix indexing", project, token_budget: 500 };
const fact = {
  userId: "u", project, scope: "user", active: true, sourceType: "semiote",
  text: "index by key", id: "z", score: 2, raw_source_text: "private", path: "/private",
} as const;
const item = { text: fact.text, source: { type: "semiote", id: "z" } };
const denied = { ok: false, code: "context_denied" };
const unavailable = { ok: false, code: "context_unavailable" };
const success = (items: unknown[], truncated = false) => ({ ok: true, value: { items, truncated } });

function setup() {
  const auth = createContextAuthority();
  const session = auth.bindSession({}, principal);
  const revoke = auth.grant({ ...principal, project });
  const read = vi.fn<RankedProjectReader>().mockResolvedValue({ hits: [fact], hasMore: false });
  return { auth, session, revoke, read, ...createProjectContextService(auth.withContext, read) };
}

it("binds ranked reads to each recipient and suppresses revoked context and truncation counts", async () => {
  const { auth, session, revoke, read, assemble, snapshot } = setup();
  const other = { ...principal, client: "claude", provider: "anthropic" };
  const second = auth.bindSession({}, other);
  expect(await assemble(second, request)).toStrictEqual(denied);
  expect(await assemble(session, { ...request, project: "project:other" })).toStrictEqual(denied);
  expect(await assemble(session, { ...request, includeActivity: true })).toStrictEqual({ ok: false, code: "context_invalid" });
  expect(read).not.toHaveBeenCalled();

  auth.grant({ ...other, project });
  for (const [handle, recipient] of [[session, principal], [second, other]]) {
    expect(await assemble(handle, request)).toStrictEqual(success([item]));
    expect(read).toHaveBeenLastCalledWith({
      scope: { ...recipient, project }, task: request.task, includeActivity: false,
      expandProjects: false, order: "score-desc,id-asc", limit: 50,
    });
  }
  const gate = Promise.withResolvers<Awaited<ReturnType<RankedProjectReader>>>();
  read.mockReturnValueOnce(gate.promise);
  const pending = assemble(session, request);
  expect(read).toHaveBeenCalledTimes(3);
  revoke();
  gate.resolve({ hits: [fact], hasMore: true });
  expect(await pending).toStrictEqual(denied);
  expect(snapshot()).toMatchObject({
    operations: { assemble: 6 }, outcomes: { denied: 3, ok: 2, invalid: 1 }, truncations: 0,
  });
});

it("fits the serialized Unicode envelope at the exact boundary without reordering or refilling", async () => {
  const { session, read, assemble, snapshot } = setup();
  const encoder = get_encoding("cl100k_base");
  const count = (value: unknown) => encoder.encode(JSON.stringify(value), [], []).length;
  const text = "🧭漢字\n\"\\<|endoftext|>".repeat(3);
  const prefix = [item, { text, source: { type: "semiote", id: "A" } }];
  const full = success([...prefix, { text: "tail", source: { type: "semiote", id: "a" } }]);
  const run = (token_budget: number) => assemble(session, { ...request, token_budget });
  try {
    const floor = count(success([]));
    for (const invalid of [floor - 1, 50.5, Infinity]) {
      expect(await run(invalid)).toStrictEqual({ ok: false, code: "context_invalid" });
    }
    expect(read).not.toHaveBeenCalled();
    read.mockResolvedValue({ hits: [
      { ...fact, id: "a", score: 1, text: "tail" }, { ...fact, id: "A", score: 1, text }, fact,
    ], hasMore: false });
    expect(await run(count(full))).toStrictEqual(full);
    const budget = count(full) - 1;
    const cut = await run(budget);
    expect(count(cut)).toBeLessThanOrEqual(budget);
    expect(cut).toStrictEqual(success(prefix, true));
    expect(await run(count(success(prefix, true)) - 1)).toStrictEqual(success([item], true));
    read.mockResolvedValue({ hits: [{ ...fact, text: text.repeat(1000) }, { ...fact, id: "a", score: 1 }], hasMore: false });
    expect(await run(500)).toStrictEqual(success([], true));
    expect(await run(floor)).toStrictEqual(success([], true));
    expect(snapshot().truncations).toBe(4);
  } finally {
    encoder.free();
  }
});

it("distinguishes no matches from reader failures and rejects mixed or unapproved sources", async () => {
  const { session, read, assemble, snapshot } = setup();
  read.mockResolvedValueOnce({ hits: [], hasMore: false });
  expect(await assemble(session, request)).toStrictEqual(success([]));
  read.mockRejectedValueOnce(Error("private error"));
  expect(await assemble(session, request)).toStrictEqual(unavailable);
  const violations = [
    { project: "project:other" }, { userId: "v" }, { scope: "session" }, { active: false },
    { sourceType: "activity" }, { id: "/private" }, { score: NaN },
  ];
  for (const fields of violations) {
    read.mockResolvedValueOnce({ hits: [fact, { ...fact, id: "b", ...fields }], hasMore: false });
    expect(await assemble(session, request), JSON.stringify(fields)).toStrictEqual(unavailable);
  }
  expect(snapshot().outcomes).toMatchObject({ empty: 1, unavailable: violations.length + 1 });
});

const token = (char: string) => `rctx_${char.repeat(64)}`;
const digest = (key: string) => createHash("sha256").update(key).digest("hex");
const expiresAtMs = 2_000_000_000_000;
const grants = [
  { tokenSha256: digest(token("a")), userId: "u", client: "codex", provider: "openai", project, expiresAtMs },
  { tokenSha256: digest(token("b")), userId: "v", client: "claude", provider: "anthropic", project: "beta", expiresAtMs },
  { tokenSha256: digest(token("e")), userId: "u", client: "codex", provider: "openai", project: "beta", expiresAtMs },
];
const local = { incoming: { socket: { remoteAddress: "127.0.0.1" } } };
function post(app: ReturnType<typeof createApp>, key = token("a"), input: unknown = request, peer: unknown = local) {
  return app.request("/context", { method: "POST", body: JSON.stringify(input),
    headers: { authorization: `Bearer ${key}`, "content-type": "application/json" } }, peer);
}
function configure() {
  vi.stubEnv("RUNIR_API_KEY", token("c"));
  vi.stubEnv("RUNIR_HOST", "127.0.0.1");
  vi.stubEnv("RUNIR_CONTEXT_ENABLED", "1");
  vi.stubEnv("RUNIR_CONTEXT_GRANTS", JSON.stringify(grants));
  return vi.spyOn(Date, "now").mockReturnValue(expiresAtMs - 1);
}

it("binds loopback HTTP reads to separate credentials and withholds results expiring during retrieval", async () => {
  const clock = configure();
  const logs = (["log", "warn", "error"] as const).map(name => vi.spyOn(console, name).mockImplementation(() => {}));
  const original = runtime.db;
  try {
    const app = createApp();
    const query = vi.fn(async (sql: string, vars: Record<string, string>) => {
      if (sql.includes("embedding_metadata")) return [[{ fingerprint: "fixture" }]];
      if (sql.includes("vector::similarity")) return [[{ id: vars.userId, similarity: 1, terms: [] }]];
      if (sql.includes("FROM $ids")) return [[{ id: vars.userId, text: vars.project }]];
      return [[]];
    });
    runtime.db = { query } as typeof runtime.db; // Installed after app construction.
    const embed = vi.mocked(runtime.provider.embedQuery).mockResolvedValue([1, 0]);
    for (const response of [await post(app, token("c")), await post(app, token("d")),
      await post(app, token("b")), await post(app, token("e")), await post(app, token("a"), request, {}),
      await post(app, token("a"), request, { incoming: { socket: { remoteAddress: "192.0.2.1" } } })]) {
      expect(response.status).toBe(403);
      expect(await response.json()).toStrictEqual(denied);
    }
    expect((await post(app, token("a"), { ...request, provider: "anthropic" })).status).toBe(400);
    expect(query).not.toHaveBeenCalled();
    for (const [i, { userId, project }] of grants.entries()) {
      const response = await post(app, token("abe"[i]), { ...request, project });
      expect(response.status).toBe(200);
      expect(await response.text()).toBe(JSON.stringify(success([{ text: project, source: { type: "semiote", id: userId } }])));
    }
    expect(embed).toHaveBeenCalledWith(request.task);
    query.mockRejectedValueOnce(Error(token("a")));
    expect(await (await post(app)).json()).toStrictEqual(unavailable);
    embed.mockClear();
    runtime.db = { query: vi.fn().mockResolvedValue([[{ fingerprint: "other" }]]) } as typeof runtime.db;
    expect(await (await post(app)).json()).toStrictEqual(unavailable);
    expect(embed).not.toHaveBeenCalled();
    runtime.db = { query } as typeof runtime.db;
    embed.mockImplementationOnce(async () => { clock.mockReturnValue(expiresAtMs); return [1, 0]; });
    expect(await (await post(app)).json()).toStrictEqual(denied);
    query.mockClear();
    expect(await (await post(app)).json()).toStrictEqual(denied);
    expect(query).not.toHaveBeenCalled();
    expect(logs.flatMap(log => log.mock.calls)).toEqual([]);
  } finally {
    runtime.db = original;
    vi.restoreAllMocks();
    vi.unstubAllEnvs();
  }
});

it("disables context on ambiguous startup policy, nonlocal binding or rollback without weakening legacy auth", async () => {
  configure();
  try {
    vi.stubEnv("RUNIR_CONTEXT_ENABLED", undefined);
    expect((await post(createApp())).status).toBe(404);
    vi.stubEnv("RUNIR_CONTEXT_ENABLED", "1");
    for (const config of ["{", "[]", JSON.stringify([...grants, { ...grants[1], tokenSha256: grants[0].tokenSha256 }]),
      ...[{ expiresAtMs: null }, { provider: "" }, { tokenSha256: digest(token("c")) }, { wildcard: true }]
        .map(fields => JSON.stringify([grants[0], { ...grants[1], ...fields }]))]) {
      vi.stubEnv("RUNIR_CONTEXT_GRANTS", config);
      expect((await post(createApp())).status).toBe(404);
    }
    vi.stubEnv("RUNIR_CONTEXT_GRANTS", JSON.stringify(grants));
    vi.stubEnv("RUNIR_HOST", "0.0.0.0");
    expect((await post(createApp())).status).toBe(404);
    vi.stubEnv("RUNIR_HOST", "127.0.0.1");
    vi.stubEnv("RUNIR_API_KEY", undefined);
    expect((await post(createApp())).status).toBe(404);
    vi.stubEnv("RUNIR_API_KEY", token("c"));
    for (const enabled of ["1", "0"]) {
      vi.stubEnv("RUNIR_CONTEXT_ENABLED", enabled);
      const app = createApp();
      expect((await post(app, token("c"))).status).toBe(enabled === "1" ? 403 : 404);
      for (const path of ["/hooks/recall", "/memory/store"]) {
        expect((await app.request(path, { method: "POST", headers: { authorization: `Bearer ${token("a")}` } })).status).toBe(401);
      }
    }
    // Bidirectional collision check: /context rejects any snapshot colliding with RUNIR_SCOPED_GRANTS.
    vi.stubEnv("RUNIR_CONTEXT_ENABLED", "1");
    vi.stubEnv("RUNIR_SCOPED_AUTH_ENABLED", "1");
    vi.stubEnv("RUNIR_SCOPED_GRANTS", JSON.stringify([{
      tokenSha256: grants[0].tokenSha256,
      userId: "u",
      client: "codex",
      provider: "openai",
      project,
      operations: ["hook:recall"],
      expiresAtMs,
    }]));
    expect((await post(createApp())).status).toBe(404);
  } finally {
    vi.restoreAllMocks();
    vi.unstubAllEnvs();
  }
});
