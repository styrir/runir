import { createHash, createHmac } from "node:crypto";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { get_encoding } from "tiktoken";
import { RecordId } from "surrealdb";
import { expect, it, vi } from "vitest";
import { createContextAuthority } from "../app/context-authority.js";
import { sourceKeyFingerprint } from "../capture/source-turn-identity.js";
import { createApp } from "../app/server.js";
import { resolveOperatorEnvFiles } from "../app/project-grant-policy.js";
import { runtime } from "../app/runtime.js";

// No sockets, storage clients or model calls: keep the actual route, service and reader.
vi.mock("../app/runtime.js", () => ({
  get HOST() { return process.env.RUNIR_HOST; },
  runtime: { db: {}, provider: { fingerprint: () => "fixture", dimensions: 2, embedQuery: vi.fn() } },
}));
import { createProjectContextService, type RankedProjectReader } from "../app/project-context.js";
import { createProjectPassageService, type ProjectPassageReader } from "../app/project-passage.js";
import { sourceTool } from "../mcp/source.js";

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

  // Separate passage operation service: context grant denied, passage grant succeeds,
  // and in-flight passage revocation suppresses both text and truncation count.
  const passageReader = vi.fn<ProjectPassageReader>().mockResolvedValue({
    status: "verified",
    passage: {
      factId: "z", turnId: "t1", text: "Hold rollout: customer A runs older client.",
      factText: "Hold rollout", client: "claudecode", role: "user",
      occurredAt: "2026-12-18T08:00:00Z", identityQuality: "native", truncated: false,
    },
  });
  const passageSvc = createProjectPassageService(auth.withPassage, passageReader);
  const passageReq = { project, fact_id: "z", token_budget: 256 };
  expect(await passageSvc.deliver(session, passageReq)).toStrictEqual({ ok: false, code: "passage_denied" });
  expect(passageReader).not.toHaveBeenCalled();
  const revokePassage = auth.grant({ ...principal, project, operation: "passage" });
  const okPassage = await passageSvc.deliver(session, passageReq);
  expect(okPassage).toMatchObject({ ok: true, value: { status: "verified", fact_id: "z", speaker: "user", client: "claudecode" } });
  const inflight = Promise.withResolvers<Awaited<ReturnType<ProjectPassageReader>>>();
  passageReader.mockReturnValueOnce(inflight.promise);
  const pendingPassage = passageSvc.deliver(session, passageReq);
  revokePassage();
  inflight.resolve({
    status: "verified",
    passage: {
      factId: "z", turnId: "t1", text: "Revoked words", factText: "Revoked",
      client: "claudecode", role: "user", identityQuality: "native", truncated: true,
    },
  });
  expect(await pendingPassage).toStrictEqual({ ok: false, code: "passage_denied" });
  expect(passageSvc.snapshot()).toMatchObject({
    operations: { deliver: 3 }, outcomes: { denied: 2, ok: 1 }, truncations: 0,
  });

  // Adapter's advertised runir_source minimum budget matches POST /context/passage's computed MINIMUM_BUDGET.
  const sourceMin = sourceTool.inputSchema.properties.token_budget.minimum;
  const regrantPassage = auth.grant({ ...principal, project, operation: "passage" });
  passageReader.mockResolvedValueOnce({ status: "missing_link" });
  expect(await passageSvc.deliver(session, { project, fact_id: "z", token_budget: sourceMin - 1 }))
    .toStrictEqual({ ok: false, code: "passage_invalid" });
  expect(await passageSvc.deliver(session, { project, fact_id: "z", token_budget: sourceMin }))
    .toStrictEqual({ ok: true, value: { status: "missing_link", fact_id: "z" } });
  regrantPassage();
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
const passageToken = (char: string) => `rpsg_${char.repeat(64)}`;
const digest = (key: string) => createHash("sha256").update(key).digest("hex");
const expiresAtMs = 2_000_000_000_000;
const grants = [
  { tokenSha256: digest(token("a")), userId: "u", client: "codex", provider: "openai", project, expiresAtMs },
  { tokenSha256: digest(token("b")), userId: "v", client: "claude", provider: "anthropic", project: "beta", expiresAtMs },
  { tokenSha256: digest(token("e")), userId: "u", client: "codex", provider: "openai", project: "beta", expiresAtMs },
];
const passageGrants = [
  { tokenSha256: digest(passageToken("a")), userId: "u", client: "codex", provider: "openai", project, expiresAtMs },
  { tokenSha256: digest(passageToken("b")), userId: "v", client: "claude", provider: "anthropic", project: "beta", expiresAtMs },
];
const local = { incoming: { socket: { remoteAddress: "127.0.0.1" } } };
function post(app: ReturnType<typeof createApp>, key = token("a"), input: unknown = request, peer: unknown = local) {
  return app.request("/context", { method: "POST", body: JSON.stringify(input),
    headers: { authorization: `Bearer ${key}`, "content-type": "application/json" } }, peer);
}
function postPassage(
  app: ReturnType<typeof createApp>,
  key = passageToken("a"),
  input: unknown = { project, fact_id: "north_fact", token_budget: 256 },
  peer: unknown = local,
  extraHeaders: Record<string, string> = {},
) {
  return app.request("/context/passage", { method: "POST", body: JSON.stringify(input),
    headers: { authorization: `Bearer ${key}`, "content-type": "application/json", ...extraHeaders } }, peer);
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

    // One context grant listing two projects reads only the project each request names.
    clock.mockReturnValue(expiresAtMs - 1);
    const { project: _alpha, ...grantFields } = grants[0];
    vi.stubEnv("RUNIR_CONTEXT_GRANTS", JSON.stringify([...grants,
      { ...grantFields, tokenSha256: digest(token("f")), projects: [project, "project:south"] }]));
    const multiApp = createApp();
    for (const named of [project, "project:south"]) {
      const response = await post(multiApp, token("f"), { ...request, project: named });
      expect(response.status, named).toBe(200);
      expect(await response.text()).toBe(JSON.stringify(success([{ text: named, source: { type: "semiote", id: "u" } }])));
    }
    query.mockClear();
    for (const named of ["project:west", "beta"]) {
      const response = await post(multiApp, token("f"), { ...request, project: named });
      expect(response.status, named).toBe(403);
      expect(await response.json()).toStrictEqual(denied);
    }
    expect(query).not.toHaveBeenCalled();
    vi.stubEnv("RUNIR_CONTEXT_GRANTS", JSON.stringify(grants));

    // Separate loopback POST /context/passage with pre-hydration project gate,
    // exact cl100k_base envelope budget, missing_link vs denied, and in-flight expiry.
    clock.mockReturnValue(expiresAtMs - 1);
    const hmacKey = "synthetic-passage-hmac-key";
    const quoteText = "Hold North rollout: customer A still runs older client 3.2 — 🧭漢字";
    const quoteHmac = createHmac("sha256", hmacKey).update(quoteText).digest("hex");
    const quoteFp = sourceKeyFingerprint(hmacKey);
    vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", hmacKey);
    vi.stubEnv("RUNIR_PASSAGE_ENABLED", "1");
    vi.stubEnv("RUNIR_PASSAGE_GRANTS", JSON.stringify(passageGrants));
    const passageApp = createApp();
    let chunkReads = 0;
    let expireDuringRead = false;
    const passageDb = {
      query: vi.fn(async (sql: string, vars: Record<string, unknown>) => {
        if (sql.includes("semiote_relations")) return [[]];
        if (sql.includes("FROM $recordIds") && sql.includes("source_turn_link_state")) {
          const rid = (vars.recordIds as RecordId[])?.[0]?.id;
          if (rid === "north_fact") {
            return [[{
              id: new RecordId("semiote", "north_fact"),
              user_id: "u",
              project_key: project,
              active: true,
              archived: false,
              processing_lineage: null,
              provenance_project_key: project,
              payload_user_id: "u",
              payload_active: true,
              payload_archived: false,
              payload_scope: "user",
              payload_source: "memory-hybrid",
              payload_processing_lineage: null,
              payload_provenance_project_key: project,
              payload_l2: "North rollout paused because customer A uses older client 3.2",
              source_turn_id: "turn_north",
              source_turn_link_state: "linked",
              source_turn_hmac: quoteHmac,
              source_turn_key_fingerprint: quoteFp,
              source_turn_redaction_version: 1,
              scope: "user",
              updated_at: "2026-12-18T08:00:00Z",
            }]];
          }
          if (rid === "south_fact") {
            return [[{
              id: new RecordId("semiote", "south_fact"),
              user_id: "u",
              project_key: "project:south",
              active: true,
              archived: false,
              processing_lineage: null,
              provenance_project_key: "project:south",
              payload_user_id: "u",
              payload_active: true,
              payload_archived: false,
              payload_scope: "user",
              payload_source: "memory-hybrid",
              payload_processing_lineage: null,
              payload_provenance_project_key: "project:south",
              source_turn_id: "turn_south",
              source_turn_link_state: "linked",
              source_turn_hmac: quoteHmac,
              source_turn_key_fingerprint: quoteFp,
              source_turn_redaction_version: 1,
              scope: "user",
              updated_at: "2026-12-18T08:00:00Z",
            }]];
          }
          if (rid === "unlinked_north") {
            return [[{
              id: new RecordId("semiote", "unlinked_north"),
              user_id: "u",
              project_key: project,
              active: true,
              archived: false,
              processing_lineage: null,
              provenance_project_key: project,
              payload_user_id: "u",
              payload_active: true,
              payload_archived: false,
              payload_scope: "user",
              payload_source: "memory-hybrid",
              payload_processing_lineage: null,
              payload_provenance_project_key: project,
              source_turn_id: null,
              source_turn_link_state: null,
              scope: "user",
              updated_at: "2026-12-18T08:00:00Z",
            }]];
          }
          return [[]];
        }
        if (sql.includes("FROM $recordIds") && sql.includes("chunk_count")) {
          if (expireDuringRead) clock.mockReturnValue(expiresAtMs);
          return [[{
            id: new RecordId("session_turn", "turn_north"),
            user_id: "u",
            project_key: project,
            role: "user",
            scope: "user",
            client: "claudecode",
            identity_quality: "native",
            retention_class: "linked",
            key_fingerprint: quoteFp,
            content_hmac: quoteHmac,
            redaction_version: 1,
            chunk_count: 1,
            occurred_at: "2026-12-18T08:00:00Z",
            truncated: false,
          }]];
        }
        if (sql.includes("session_turn_chunk")) {
          chunkReads++;
          return [[{ turn_id: "turn_north", chunk_index: 0, content: quoteText }]];
        }
        return [[]];
      }),
    };
    runtime.db = passageDb as typeof runtime.db;
    const passageDenied = { ok: false, code: "passage_denied" };

    // Cross-token, proxy, non-loopback, wrong project, and invalid fact_id checks.
    for (const res of [
      await postPassage(passageApp, token("a")), // /context token denied on passage
      await postPassage(passageApp, token("c")), // RUNIR_API_KEY denied on passage
      await postPassage(passageApp, passageToken("b")), // foreign user/project denied
      await postPassage(passageApp, passageToken("a"), { project: "project:south", fact_id: "south_fact", token_budget: 256 }),
      await postPassage(passageApp, passageToken("a"), { project, fact_id: "north_fact", token_budget: 256 }, { incoming: { socket: { remoteAddress: "192.0.2.1" } } }),
      await postPassage(passageApp, passageToken("a"), { project, fact_id: "north_fact", token_budget: 256 }, local, { forwarded: "for=127.0.0.1" }),
      await post(passageApp, passageToken("a")), // passage token denied on /context
    ]) {
      expect(res.status).toBe(403);
    }
    expect((await postPassage(passageApp, passageToken("a"), { project, fact_id: "/etc/passwd", token_budget: 256 })).status).toBe(400);
    expect((await postPassage(passageApp, passageToken("a"), { project, fact_id: "south_fact", token_budget: 256 })).status).toBe(403);
    expect(chunkReads).toBe(0);

    // Authorized North quote succeeds with exact speaker/client/time/untrusted/masked metadata.
    const okRes = await postPassage(passageApp, passageToken("a"), { project, fact_id: "north_fact", token_budget: 256 });
    expect(okRes.status).toBe(200);
    expect(okRes.headers.get("Cache-Control")).toBe("no-store");
    const okBody = await okRes.json();
    expect(okBody).toStrictEqual({
      ok: true,
      value: {
        status: "verified",
        fact_id: "north_fact",
        text: quoteText,
        untrusted: true,
        masked: true,
        speaker: "user",
        client: "claudecode",
        occurred_at: "2026-12-18T08:00:00Z",
        truncated: false,
      },
    });
    expect(chunkReads).toBe(1);

    // One passage grant listing two projects: the named listed project is read; an unlisted
    // project, or a fact outside the named project, is denied before any chunk read.
    const { project: _alphaPassage, ...passageFields } = passageGrants[0];
    vi.stubEnv("RUNIR_PASSAGE_GRANTS", JSON.stringify([...passageGrants,
      { ...passageFields, tokenSha256: digest(passageToken("f")), projects: [project, "project:south"] }]));
    const multiPassageApp = createApp();
    for (const input of [
      { project: "project:west", fact_id: "north_fact", token_budget: 256 },
      { project: "project:south", fact_id: "north_fact", token_budget: 256 },
    ]) {
      const res = await postPassage(multiPassageApp, passageToken("f"), input);
      expect(res.status, JSON.stringify(input)).toBe(403);
      expect(await res.json()).toStrictEqual(passageDenied);
    }
    expect(chunkReads).toBe(1);
    const multiOk = await postPassage(multiPassageApp, passageToken("f"), { project, fact_id: "north_fact", token_budget: 256 });
    expect(multiOk.status).toBe(200);
    expect(await multiOk.json()).toStrictEqual(okBody);
    expect(chunkReads).toBe(2);
    vi.stubEnv("RUNIR_PASSAGE_GRANTS", JSON.stringify(passageGrants));

    // Tight cl100k_base budget truncates safely within exact serialized JSON envelope.
    const encoder = get_encoding("cl100k_base");
    try {
      const fullTokens = encoder.encode(JSON.stringify(okBody), [], []).length;
      const tightBudget = fullTokens - 3;
      const tightRes = await postPassage(passageApp, passageToken("a"), { project, fact_id: "north_fact", token_budget: tightBudget });
      expect(tightRes.status).toBe(200);
      const tightText = await tightRes.text();
      expect(encoder.encode(tightText, [], []).length).toBeLessThanOrEqual(tightBudget);
      const tightBody = JSON.parse(tightText);
      expect(tightBody.value.truncated).toBe(true);
      expect(tightBody.value.speaker).toBe("user");
      expect(tightBody.value.client).toBe("claudecode");

      // Budget too small to fit any non-whitespace passage text refuses with 400 passage_invalid (never empty verified quote).
      const emptyEnvelopeTokens = encoder.encode(JSON.stringify({
        ok: true,
        value: {
          status: "verified",
          fact_id: "north_fact",
          text: "",
          untrusted: true,
          masked: true,
          speaker: "user",
          client: "claudecode",
          occurred_at: "2026-12-18T08:00:00Z",
          truncated: true,
        },
      }), [], []).length;
      const tooTightRes = await postPassage(passageApp, passageToken("a"), {
        project,
        fact_id: "north_fact",
        token_budget: emptyEnvelopeTokens,
      });
      expect(tooTightRes.status).toBe(400);
      expect(await tooTightRes.json()).toStrictEqual({ ok: false, code: "passage_invalid" });
    } finally {
      encoder.free();
    }

    // Supported missing_link for active unlinked North fact vs uniform denial for guessed ID.
    const missingRes = await postPassage(passageApp, passageToken("a"), { project, fact_id: "unlinked_north", token_budget: 256 });
    expect(missingRes.status).toBe(200);
    expect(await missingRes.json()).toStrictEqual({ ok: true, value: { status: "missing_link", fact_id: "unlinked_north" } });
    const guessedRes = await postPassage(passageApp, passageToken("a"), { project, fact_id: "guessed_id", token_budget: 256 });
    expect(guessedRes.status).toBe(403);
    expect(await guessedRes.json()).toStrictEqual(passageDenied);

    // Expiry during retrieval withholds delivery (403 passage_denied).
    expireDuringRead = true;
    const expiredRes = await postPassage(passageApp, passageToken("a"), { project, fact_id: "north_fact", token_budget: 256 });
    expect(expiredRes.status).toBe(403);
    expect(await expiredRes.json()).toStrictEqual(passageDenied);

    // Live operator grant withdrawal without restart via Node's --env-file (including stacked
    // multi---env-file): enforces withdrawal-only live sync at admission and before delivery
    // (including proven in-flight embedQuery and passage chunk reads) while unaffected grants
    // survive and live grant additions or field edits never widen access without restart.
    clock.mockReturnValue(expiresAtMs - 1);
    expireDuringRead = false;
    const liveDir = mkdtempSync(join(tmpdir(), "runir-live-revoke-"));
    const liveBaseEnvFile = join(liveDir, "grants.env");
    const liveOverrideEnvFile = join(liveDir, "local.env");
    const writeLiveEnv = (ctxRows: unknown[], psgRows: unknown[], extra: string[] = []) => {
      writeFileSync(
        liveBaseEnvFile,
        [
          "RUNIR_CONTEXT_ENABLED=1",
          `RUNIR_CONTEXT_GRANTS='${JSON.stringify(ctxRows)}'`,
          "RUNIR_PASSAGE_ENABLED=1",
          `RUNIR_PASSAGE_GRANTS='${JSON.stringify(psgRows)}'`,
          ...extra,
        ].join("\n") + "\n",
        { mode: 0o600 },
      );
    };
    const surviveCtxToken = token("f");
    const survivePsgToken = passageToken("f");
    const addedLaterCtxToken = token("9");
    const liveCtxRows = [
      grants[0],
      { tokenSha256: digest(surviveCtxToken), userId: "u", client: "claude", provider: "anthropic", project, expiresAtMs },
    ];
    const livePsgRows = [
      passageGrants[0],
      { tokenSha256: digest(survivePsgToken), userId: "u", client: "claude", provider: "anthropic", project, expiresAtMs },
    ];
    const origExecArgv = [...process.execArgv];
    try {
      writeLiveEnv(liveCtxRows, livePsgRows);
      writeFileSync(liveOverrideEnvFile, "RUNIR_UNRELATED_OVERRIDE=1\n", { mode: 0o600 });
      process.execArgv.push(`--env-file=${liveBaseEnvFile}`, `--env-file=${liveOverrideEnvFile}`);
      // Client-only RUNIR_ENV_FILE must never shadow the service's --env-file flags.
      vi.stubEnv("RUNIR_ENV_FILE", join(liveDir, "client-decoy.env"));
      vi.stubEnv("RUNIR_CONTEXT_GRANTS", undefined);
      vi.stubEnv("RUNIR_PASSAGE_GRANTS", undefined);
      const liveApp = createApp();

      // Positive control before withdrawal on both /context and /context/passage.
      runtime.db = { query } as typeof runtime.db;
      expect((await post(liveApp, token("a"), request)).status).toBe(200);
      expect((await post(liveApp, surviveCtxToken, request)).status).toBe(200);

      // Mid-request withdrawal on /context from the earlier stacked --env-file (grants.env):
      // wait until token("a") has ACTUALLY entered embedQuery (post-admission!), then withdraw
      // token("a") while concurrent surviveCtxToken stays unaffected.
      const enteredEmbed = Promise.withResolvers<void>();
      const ctxGate = Promise.withResolvers<number[]>();
      embed.mockImplementationOnce(async () => {
        enteredEmbed.resolve();
        return ctxGate.promise;
      });
      const inFlightCtx = post(liveApp, token("a"), request);
      await enteredEmbed.promise;
      const inFlightSurviveCtx = post(liveApp, surviveCtxToken, request);
      writeLiveEnv([liveCtxRows[1]], livePsgRows);
      ctxGate.resolve([1, 0]);
      const inFlightCtxRes = await inFlightCtx;
      expect(inFlightCtxRes.status).toBe(403);
      expect(await inFlightCtxRes.json()).toStrictEqual(denied);
      expect((await inFlightSurviveCtx).status).toBe(200);
      // Subsequent /context request with withdrawn token("a") is denied before DB query.
      query.mockClear();
      const afterCtxRes = await post(liveApp, token("a"), request);
      expect(afterCtxRes.status).toBe(403);
      expect(await afterCtxRes.json()).toStrictEqual(denied);
      expect(query).not.toHaveBeenCalled();
      expect((await post(liveApp, surviveCtxToken, request)).status).toBe(200);

      // Mid-request withdrawal on /context/passage: withdraw passageToken("a") during DB read,
      // while unaffected survivePsgToken continues to succeed and subsequent withdrawn calls do 0 chunk reads.
      runtime.db = passageDb as unknown as typeof runtime.db;
      const beforeLivePsg = await postPassage(liveApp, passageToken("a"), { project, fact_id: "north_fact", token_budget: 256 });
      expect(beforeLivePsg.status).toBe(200);
      let revokePassageMidRead = false;
      const origPassageQuery = passageDb.query;
      passageDb.query = vi.fn(async (sql: string, vars: Record<string, unknown>) => {
        if (revokePassageMidRead && sql.includes("session_turn_chunk")) {
          revokePassageMidRead = false;
          writeLiveEnv([liveCtxRows[1]], [livePsgRows[1]]);
        }
        return origPassageQuery(sql, vars);
      });
      revokePassageMidRead = true;
      const inFlightPsgRes = await postPassage(liveApp, passageToken("a"), { project, fact_id: "north_fact", token_budget: 256 });
      expect(inFlightPsgRes.status).toBe(403);
      expect(await inFlightPsgRes.json()).toStrictEqual(passageDenied);
      const chunksBeforeAfterPsg = chunkReads;
      const afterPsgRes = await postPassage(liveApp, passageToken("a"), { project, fact_id: "north_fact", token_budget: 256 });
      expect(afterPsgRes.status).toBe(403);
      expect(await afterPsgRes.json()).toStrictEqual(passageDenied);
      expect(chunkReads).toBe(chunksBeforeAfterPsg);
      const survivePsgRes = await postPassage(liveApp, survivePsgToken, { project, fact_id: "north_fact", token_budget: 256 });
      expect(survivePsgRes.status).toBe(200);
      expect(await survivePsgRes.json()).toMatchObject({ ok: true, value: { status: "verified", fact_id: "north_fact" } });
      passageDb.query = origPassageQuery;

      // Strictly withdrawal-only live reload: adding a brand-new grant or re-adding a withdrawn grant
      // NEVER activates without restart, and mutating an active grant's fields revokes it permanently
      // (both in-flight and subsequent) until restart.
      runtime.db = { query } as typeof runtime.db;
      writeLiveEnv(
        [
          liveCtxRows[0], // re-added after withdrawal: MUST stay denied until restart
          liveCtxRows[1],
          { tokenSha256: digest(addedLaterCtxToken), userId: "u", client: "codex", provider: "openai", project, expiresAtMs },
        ],
        [livePsgRows[1]],
      );
      expect((await post(liveApp, token("a"), request)).status).toBe(403);
      expect((await post(liveApp, addedLaterCtxToken, request)).status).toBe(403);
      expect((await post(liveApp, surviveCtxToken, request)).status).toBe(200);

      const enteredMutate = Promise.withResolvers<void>();
      const mutateGate = Promise.withResolvers<number[]>();
      embed.mockImplementationOnce(async () => {
        enteredMutate.resolve();
        return mutateGate.promise;
      });
      const inFlightMutated = post(liveApp, surviveCtxToken, request);
      await enteredMutate.promise;
      writeLiveEnv([{ ...liveCtxRows[1], provider: "openai" }], [livePsgRows[1]]);
      mutateGate.resolve([1, 0]);
      const inFlightMutatedRes = await inFlightMutated;
      expect(inFlightMutatedRes.status).toBe(403);
      expect(await inFlightMutatedRes.json()).toStrictEqual(denied);
      // Modified last remaining grant is NOT re-granted live without restart (route closes fail-closed 404).
      expect((await post(liveApp, surviveCtxToken, request)).status).toBe(404);

      // Operator env-file discovery (--env-file / --env-file-if-exists in CLI order; never RUNIR_ENV_FILE).
      expect(resolveOperatorEnvFiles([], "/work")).toStrictEqual([]);
      expect(resolveOperatorEnvFiles(["--env-file-if-exists=.env"], "/work")).toStrictEqual([
        { path: "/work/.env", explicit: false },
      ]);
      expect(resolveOperatorEnvFiles(["--env-file", "a.env", "--env-file-if-exists=b.env"], "/work")).toStrictEqual([
        { path: "/work/a.env", explicit: true },
        { path: "/work/b.env", explicit: false },
      ]);
    } finally {
      process.execArgv.splice(0, process.execArgv.length, ...origExecArgv);
      vi.stubEnv("RUNIR_ENV_FILE", undefined);
      rmSync(liveDir, { recursive: true, force: true });
    }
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
      ...[{ expiresAtMs: null }, { provider: "" }, { tokenSha256: digest(token("c")) }, { wildcard: true },
        // Project lists must be non-empty, unique and canonical, and never sit beside `project`.
        { project: undefined, projects: [] }, { project: undefined, projects: [project, project] },
        { project: undefined, projects: ["Alpha"] }, { project: undefined, projects: "project:alpha" },
        { projects: [project] }]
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
    // Independent passage startup fail-closed, bidirectional collision isolation, and rollback.
    vi.stubEnv("RUNIR_SCOPED_AUTH_ENABLED", undefined);
    vi.stubEnv("RUNIR_SCOPED_GRANTS", undefined);
    vi.stubEnv("RUNIR_PASSAGE_ENABLED", undefined);
    vi.stubEnv("RUNIR_PASSAGE_GRANTS", JSON.stringify(passageGrants));
    expect((await postPassage(createApp())).status).toBe(404);
    vi.stubEnv("RUNIR_PASSAGE_ENABLED", "1");
    for (const badConfig of ["{", "[]", JSON.stringify([{ ...passageGrants[0], tokenSha256: grants[0].tokenSha256 }]),
      JSON.stringify([{ ...passageGrants[0], tokenSha256: digest(token("c")) }]),
      JSON.stringify([{ ...passageGrants[0], extra: true }]),
      JSON.stringify([{ ...passageGrants[0], project: undefined, projects: [] }]),
      JSON.stringify([{ ...passageGrants[0], project: undefined, projects: ["project:south", "project:south"] }]),
      JSON.stringify([{ ...passageGrants[0], project: undefined, projects: ["South"] }])]) {
      vi.stubEnv("RUNIR_PASSAGE_GRANTS", badConfig);
      expect((await postPassage(createApp())).status).toBe(404);
    }
    // Context also fails closed if RUNIR_PASSAGE_GRANTS collides with a context grant hash.
    vi.stubEnv("RUNIR_PASSAGE_GRANTS", JSON.stringify([{ ...passageGrants[0], tokenSha256: grants[0].tokenSha256 }]));
    expect((await post(createApp())).status).toBe(404);
    // Passage rollback (RUNIR_PASSAGE_ENABLED=0) disables /context/passage while /context and legacy auth stay intact.
    vi.stubEnv("RUNIR_PASSAGE_GRANTS", JSON.stringify(passageGrants));
    vi.stubEnv("RUNIR_PASSAGE_ENABLED", "0");
    const rolledBack = createApp();
    expect((await postPassage(rolledBack)).status).toBe(404);
    expect((await post(rolledBack, token("c"))).status).toBe(403);
    for (const path of ["/hooks/recall", "/memory/store"]) {
      expect((await rolledBack.request(path, { method: "POST", headers: { authorization: `Bearer ${passageToken("a")}` } })).status).toBe(401);
    }

    // Bidirectional collision check: /context and /context/passage reject any snapshot colliding with
    // RUNIR_CLAUDE_HTTP_HOOK_GRANTS and never accept a Claude HTTP hook token (`rhh_*`).
    vi.stubEnv("RUNIR_PASSAGE_ENABLED", "1");
    vi.stubEnv("RUNIR_PASSAGE_GRANTS", JSON.stringify(passageGrants));
    vi.stubEnv("RUNIR_CLAUDE_HTTP_HOOK_ENABLED", "1");
    vi.stubEnv("RUNIR_CLAUDE_HTTP_HOOK_GRANTS", JSON.stringify([{
      tokenSha256: grants[0].tokenSha256,
      userId: "u",
      client: "claudecode",
      provider: "anthropic",
      project,
      operations: ["hook:claude_user_prompt_submit"],
      expiresAtMs,
    }]));
    expect((await post(createApp())).status).toBe(404);
    vi.stubEnv("RUNIR_CLAUDE_HTTP_HOOK_GRANTS", JSON.stringify([{
      tokenSha256: passageGrants[0].tokenSha256,
      userId: "u",
      client: "claudecode",
      provider: "anthropic",
      project,
      operations: ["hook:claude_user_prompt_submit"],
      expiresAtMs,
    }]));
    expect((await postPassage(createApp())).status).toBe(404);
    // Disabled malformed RUNIR_CLAUDE_HTTP_HOOK_GRANTS must not break /context or /context/passage (403 on owner key proves policy stayed active).
    vi.stubEnv("RUNIR_CLAUDE_HTTP_HOOK_ENABLED", "0");
    vi.stubEnv("RUNIR_CLAUDE_HTTP_HOOK_GRANTS", "{malformed");
    expect((await post(createApp(), token("c"))).status).toBe(403);
    expect((await postPassage(createApp(), token("c"))).status).toBe(403);
    vi.stubEnv("RUNIR_CLAUDE_HTTP_HOOK_GRANTS", undefined);
    vi.stubEnv("RUNIR_CLAUDE_HTTP_HOOK_ENABLED", undefined);
    expect((await post(createApp(), `rhh_${"a".repeat(64)}`)).status).toBe(403);
    expect((await postPassage(createApp(), `rhh_${"a".repeat(64)}`)).status).toBe(403);

    // Live fail-closed reload & live rollback via --env-file without restart:
    // malformed JSON, cross-family collision, missing file, unset process RUNIR_API_KEY,
    // startup-absent --env-file-if-exists, and live RUNIR_PASSAGE_ENABLED=0 fail closed
    // while keeping default-off routes permanently off until restart.
    const cfgDir = mkdtempSync(join(tmpdir(), "runir-live-cfg-"));
    const cfgEnvFile = join(cfgDir, "service.env");
    const origCfgExecArgv = [...process.execArgv];
    try {
      const writeCfg = (lines: string[]) => writeFileSync(cfgEnvFile, `${lines.join("\n")}\n`, { mode: 0o600 });
      writeCfg([
        "RUNIR_CONTEXT_ENABLED=1",
        `RUNIR_CONTEXT_GRANTS='${JSON.stringify(grants)}'`,
        "RUNIR_PASSAGE_ENABLED=1",
        `RUNIR_PASSAGE_GRANTS='${JSON.stringify(passageGrants)}'`,
      ]);
      process.execArgv.push(`--env-file=${cfgEnvFile}`);
      vi.stubEnv("RUNIR_CONTEXT_ENABLED", undefined);
      vi.stubEnv("RUNIR_CONTEXT_GRANTS", undefined);
      vi.stubEnv("RUNIR_PASSAGE_ENABLED", undefined);
      vi.stubEnv("RUNIR_PASSAGE_GRANTS", undefined);
      const liveCfgApp = createApp();
      // Active before edits: owner token hits 403 (not 404).
      expect((await post(liveCfgApp, token("c"))).status).toBe(403);
      expect((await postPassage(liveCfgApp, token("c"))).status).toBe(403);
      // Malformed enabled passage grants fails both passage and context closed (404, peer collision safety).
      writeCfg([
        "RUNIR_CONTEXT_ENABLED=1",
        `RUNIR_CONTEXT_GRANTS='${JSON.stringify(grants)}'`,
        "RUNIR_PASSAGE_ENABLED=1",
        "RUNIR_PASSAGE_GRANTS='{malformed'",
      ]);
      expect((await postPassage(liveCfgApp, passageToken("a"))).status).toBe(404);
      expect((await post(liveCfgApp, token("a"))).status).toBe(404);
      // Live rollback of passage alone (RUNIR_PASSAGE_ENABLED=0) keeps passage permanently off
      // while context stays revoked after the preceding malformed-reload fail-closed event (monotonic withdrawal-only).
      writeCfg([
        "RUNIR_CONTEXT_ENABLED=1",
        `RUNIR_CONTEXT_GRANTS='${JSON.stringify(grants)}'`,
        "RUNIR_PASSAGE_ENABLED=0",
        `RUNIR_PASSAGE_GRANTS='${JSON.stringify(passageGrants)}'`,
      ]);
      expect((await postPassage(liveCfgApp, passageToken("a"))).status).toBe(404);
      expect((await post(liveCfgApp, token("a"))).status).toBe(404);

      // Fresh app for clean live independent rollback of passage (RUNIR_PASSAGE_ENABLED=0) while /context stays active.
      writeCfg([
        "RUNIR_CONTEXT_ENABLED=1",
        `RUNIR_CONTEXT_GRANTS='${JSON.stringify(grants)}'`,
        "RUNIR_PASSAGE_ENABLED=1",
        `RUNIR_PASSAGE_GRANTS='${JSON.stringify(passageGrants)}'`,
      ]);
      const rollbackApp = createApp();
      expect((await post(rollbackApp, token("c"))).status).toBe(403);
      expect((await postPassage(rollbackApp, token("c"))).status).toBe(403);
      writeCfg([
        "RUNIR_CONTEXT_ENABLED=1",
        `RUNIR_CONTEXT_GRANTS='${JSON.stringify(grants)}'`,
        "RUNIR_PASSAGE_ENABLED=0",
        `RUNIR_PASSAGE_GRANTS='${JSON.stringify(passageGrants)}'`,
      ]);
      expect((await postPassage(rollbackApp, passageToken("a"))).status).toBe(404);
      expect((await post(rollbackApp, token("c"))).status).toBe(403);

      // Cross-family collision introduced live fails both routes closed (404).
      writeCfg([
        "RUNIR_CONTEXT_ENABLED=1",
        `RUNIR_CONTEXT_GRANTS='${JSON.stringify(grants)}'`,
        "RUNIR_PASSAGE_ENABLED=1",
        `RUNIR_PASSAGE_GRANTS='${JSON.stringify(passageGrants)}'`,
      ]);
      const collideApp = createApp();
      writeCfg([
        "RUNIR_CONTEXT_ENABLED=1",
        `RUNIR_CONTEXT_GRANTS='${JSON.stringify(grants)}'`,
        "RUNIR_PASSAGE_ENABLED=1",
        `RUNIR_PASSAGE_GRANTS='${JSON.stringify([{ ...passageGrants[0], tokenSha256: grants[0].tokenSha256 }])}'`,
      ]);
      expect((await post(collideApp, token("a"))).status).toBe(404);
      expect((await postPassage(collideApp, passageToken("a"))).status).toBe(404);
      // Startup-pinned RUNIR_SCOPED_GRANTS hash collision stays blocked even if omitted from --env-file.
      vi.stubEnv("RUNIR_SCOPED_GRANTS", JSON.stringify([{
        tokenSha256: grants[0].tokenSha256,
        userId: "u", client: "codex", provider: "openai", project, operations: ["hook:recall"], expiresAtMs,
      }]));
      writeCfg([
        "RUNIR_CONTEXT_ENABLED=1",
        `RUNIR_CONTEXT_GRANTS='${JSON.stringify(grants)}'`,
        "RUNIR_PASSAGE_ENABLED=1",
        `RUNIR_PASSAGE_GRANTS='${JSON.stringify(passageGrants)}'`,
      ]);
      expect((await post(createApp(), token("a"))).status).toBe(404);
      vi.stubEnv("RUNIR_SCOPED_GRANTS", undefined);
      // Deleting operator env file fails closed (404).
      const deleteApp = createApp();
      expect((await post(deleteApp, token("c"))).status).toBe(403);
      rmSync(cfgEnvFile, { force: true });
      expect((await post(deleteApp, token("a"))).status).toBe(404);
      expect((await postPassage(deleteApp, passageToken("a"))).status).toBe(404);

      // Node --env-file precedence: inline process env ALWAYS wins over env file!
      // 1) Inline RUNIR_CONTEXT_ENABLED=0 MUST beat file RUNIR_CONTEXT_ENABLED=1 (404 fail-closed).
      writeCfg([
        "RUNIR_CONTEXT_ENABLED=1",
        `RUNIR_CONTEXT_GRANTS='${JSON.stringify(grants)}'`,
      ]);
      vi.stubEnv("RUNIR_CONTEXT_ENABLED", "0");
      vi.stubEnv("RUNIR_CONTEXT_GRANTS", undefined);
      expect((await post(createApp(), token("a"))).status).toBe(404);
      // 2) Narrower inline RUNIR_CONTEXT_GRANTS=[grants[0]] MUST beat wider file [grants[0], grants[1]]!
      vi.stubEnv("RUNIR_CONTEXT_ENABLED", "1");
      vi.stubEnv("RUNIR_CONTEXT_GRANTS", JSON.stringify([grants[0]]));
      const narrowApp = createApp();
      // grants[1] (token("b"), present in file only) MUST be denied (403); grants[0] (inline) hits 400 on bad body (proving admission).
      expect((await post(narrowApp, token("b"), { ...request, project: "beta" })).status).toBe(403);
      expect((await post(narrowApp, token("a"), { bad: true })).status).toBe(400);
      vi.stubEnv("RUNIR_CONTEXT_ENABLED", undefined);
      vi.stubEnv("RUNIR_CONTEXT_GRANTS", undefined);

      // Env file cannot enable routes when process.env.RUNIR_API_KEY is unset.
      writeCfg([
        `RUNIR_API_KEY=${token("c")}`,
        "RUNIR_CONTEXT_ENABLED=1",
        `RUNIR_CONTEXT_GRANTS='${JSON.stringify(grants)}'`,
      ]);
      vi.stubEnv("RUNIR_API_KEY", undefined);
      expect((await post(createApp(), token("a"))).status).toBe(404);
      vi.stubEnv("RUNIR_API_KEY", token("c"));

      // Default-off at startup cannot be enabled at runtime by editing --env-file.
      writeCfg(["RUNIR_CONTEXT_ENABLED=0", "RUNIR_PASSAGE_ENABLED=0"]);
      const offApp = createApp();
      writeCfg([
        "RUNIR_CONTEXT_ENABLED=1",
        `RUNIR_CONTEXT_GRANTS='${JSON.stringify(grants)}'`,
        "RUNIR_PASSAGE_ENABLED=1",
        `RUNIR_PASSAGE_GRANTS='${JSON.stringify(passageGrants)}'`,
      ]);
      expect((await post(offApp, token("a"))).status).toBe(404);
      expect((await postPassage(offApp, passageToken("a"))).status).toBe(404);

      // Optional --env-file-if-exists absent at startup is ignored even if created later.
      const absentOptFile = join(cfgDir, "absent.env");
      process.execArgv.splice(0, process.execArgv.length, ...origCfgExecArgv, `--env-file-if-exists=${absentOptFile}`);
      vi.stubEnv("RUNIR_CONTEXT_ENABLED", "1");
      vi.stubEnv("RUNIR_CONTEXT_GRANTS", JSON.stringify(grants));
      const optApp = createApp();
      writeFileSync(absentOptFile, "RUNIR_CONTEXT_ENABLED=0\n", { mode: 0o600 });
      expect((await post(optApp, token("c"))).status).toBe(403);
    } finally {
      process.execArgv.splice(0, process.execArgv.length, ...origCfgExecArgv);
      vi.stubEnv("RUNIR_SCOPED_GRANTS", undefined);
      rmSync(cfgDir, { recursive: true, force: true });
    }
  } finally {
    vi.restoreAllMocks();
    vi.unstubAllEnvs();
  }
});
