import { spawn, type ChildProcess } from "node:child_process";
import { randomBytes } from "node:crypto";
import { once } from "node:events";
import { mkdtemp, rm } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, beforeAll, expect, it, vi } from "vitest";
import { listSemioteRelationsForIds, upsertSemioteRelation } from "../storage/surreal/phase2-store.js";
import { listMemories } from "../storage/surreal/memory-crud-store.js";
import { extractId, SurrealClient } from "../storage/surreal/surreal-client.js";

let home: string;
let server: ChildProcess;
let db: SurrealClient;
const owner = "synthetic-owner";
const NOTE = "Another memory in this list records a different value.";

beforeAll(async () => {
  home = await mkdtemp(join(tmpdir(), "kept-both-"));
  vi.stubEnv("HOME", home);
  vi.stubEnv("RUNIR_SOURCE_SPOOL_DIR", join(home, "spool"));
  vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", randomBytes(32).toString("hex"));
  vi.stubEnv("RUNIR_SOURCE_STORE", "on");
  vi.stubEnv("RUNIR_TEST_MODE", "1");
  vi.stubEnv("RUNIR_TEST_FAKE_EMBEDDINGS", "words");
  vi.stubEnv("RUNIR_API_KEY", owner);
  vi.stubEnv("RUNIR_SINGLE_TENANT", undefined);
  vi.stubEnv("OPENROUTER_API_KEY", "");
  vi.stubEnv("RUNIR_LLM_BASE_URL", "http://127.0.0.1:9");

  const probe = createServer().listen(0, "127.0.0.1");
  await once(probe, "listening");
  const { port } = probe.address() as { port: number };
  await new Promise<void>((resolve) => probe.close(() => resolve()));
  const address = `127.0.0.1:${port}`;
  const password = randomBytes(24).toString("hex");
  server = spawn("surreal", ["start", "--bind", address, "--user", "root", "--pass", password, "--no-banner", "--log", "info", "memory"],
    { env: { PATH: process.env.PATH, HOME: home } });
  await new Promise<void>((resolve, reject) => {
    let log = "";
    const ready = (chunk: Buffer) => {
      log += chunk.toString();
      if (log.includes("Started web server")) resolve();
    };
    server.stdout!.on("data", ready);
    server.stderr!.on("data", ready);
    server.once("error", reject);
    server.once("exit", () => reject(new Error("test database exited during startup")));
  });
  db = new SurrealClient({ url: "http://" + address, username: "root", password, namespace: "main", database: "main" });
  // Bind the service to the owned loopback database. Every query uses the real client.
  vi.spyOn(await import("../storage/service-storage.js"), "openServiceStorage").mockResolvedValue(db);
  const { startStorage, provider } = await import("../app/runtime.js");
  await startStorage();
  const { runDeploymentPreflight } = await import("../app/readiness.js");
  await runDeploymentPreflight({ db, provider });
});

afterAll(async () => {
  try {
    await (await import("../app/routes/hooks/index.js")).stopSourceDrainForTesting();
    await db?.close();
  } finally {
    if (server?.pid && server.exitCode === null && server.signalCode === null) {
      server.kill("SIGKILL");
      await once(server, "exit");
    }
    vi.restoreAllMocks();
    vi.unstubAllEnvs();
    if (home) await rm(home, { recursive: true, force: true });
  }
});

it("links only reciprocal value differences and preserves both facts and their recall on replay", async () => {
  const { createApp } = await import("../app/server.js");
  const app = createApp();
  async function post(path: string, body: object) {
    const response = await app.request(path, {
      method: "POST", headers: { Authorization: "Bearer " + owner, "Content-Type": "application/json" },
      body: JSON.stringify(body),
    }, { incoming: { socket: { remoteAddress: "127.0.0.1" } } });
    const result = await response.json();
    expect(response.status, JSON.stringify(result)).toBe(200);
    return result;
  }

  const userId = "synthetic-reader";
  const store = (text: string, user = userId) => post("/memory/store", { userId: user, sessionId: "writer", text });
  const recall = (sessionId: string) => post("/hooks/recall", {
    userId, sessionId, prompt: "Which Northwind build runs for the weekly rehearsal?",
  });
  const tail = " The release team uses this build for the weekly rehearsal before deploying the client.";
  const original = "Northwind uses build 3100." + tail;
  const changed = "Northwind uses build 4200." + tail;
  const first = await store(original);
  const second = await store(changed);
  expect(second).toMatchObject({ outcome: "create", matchedId: first.id });
  const ids = [second.id, first.id];
  const links = async () => (await listSemioteRelationsForIds(db, userId, ids)).filter(r => r.kind === "kept_both");
  const active = async () => (await listMemories(db, userId)).map(row => extractId(row.id));
  const edge = { in: second.id, out: first.id, kind: "kept_both" as const, userId, scope: "user" as const };
  expect(await active()).toEqual(ids);
  expect(await links()).toMatchObject([edge]);
  expect(await store(changed)).toMatchObject({ outcome: "skip", id: second.id });
  expect(await active()).toEqual(ids);
  expect(await links()).toMatchObject([edge]);

  const linked = await recall("with-link");
  expect(linked.prependContext).toContain("3100");
  expect(linked.prependContext).toContain("4200");
  expect(linked.prependContext.match(new RegExp(NOTE, "g"))).toHaveLength(2);
  // Remove just the edge to hold both ids, contents and timestamps constant.
  await db.query("DELETE semiote_relations WHERE user_id = $userId AND kind = 'kept_both';", { userId });
  expect(await links()).toEqual([]);
  const unlinked = await recall("without-link");
  expect(unlinked.prependContext).toBe(linked.prependContext.replace(/\[Recorded \d{4}-\d{2}-\d{2}\. [^\]]*\] /g, ""));

  for (const [memoryId, survivor] of [[first.id, second.id], [second.id, first.id]]) {
    await upsertSemioteRelation(db, edge);
    expect(await links()).toMatchObject([edge]);
    await post("/memory/forget", { userId, memoryId });
    expect(await links()).toEqual([]);
    expect(await active()).toEqual([survivor]);
    await post("/memory/restore", { userId, memoryId });
  }

  // The new fact adds a port and retains the original build.
  const base = await store(original, "detail");
  const detail = await store("Northwind uses build 3100 on port 5500." + tail, "detail");
  expect(detail).toMatchObject({ outcome: "create", matchedId: base.id });
  expect(await listSemioteRelationsForIds(db, "detail", [base.id, detail.id])).toEqual([]);
});

it("drops the difference note once a named replace retires one fact of the linked pair", async () => {
  const { createApp } = await import("../app/server.js");
  const app = createApp();
  const userId = "synthetic-resolver";
  async function post(path: string, body: object) {
    const response = await app.request(path, {
      method: "POST", headers: { Authorization: "Bearer " + owner, "Content-Type": "application/json" },
      body: JSON.stringify({ userId, ...body }),
    }, { incoming: { socket: { remoteAddress: "127.0.0.1" } } });
    const result = await response.json();
    expect(response.status, JSON.stringify(result)).toBe(200);
    return result;
  }
  const recall = (sessionId: string) => post("/hooks/recall", { sessionId, prompt: "Which Larkspur build runs for the nightly soak?" });
  const tail = " The platform team uses this build for the nightly soak before promoting the gateway.";
  const first = await post("/memory/store", { sessionId: "writer", text: "Larkspur uses build 710." + tail });
  const second = await post("/memory/store", { sessionId: "writer", text: "Larkspur uses build 880." + tail });
  expect(second).toMatchObject({ outcome: "create", matchedId: first.id });

  const before = await recall("pair");
  expect(before.prependContext.match(new RegExp(NOTE, "g"))).toHaveLength(2);
  // Naming the old fact resolves the pair: the fact already holding 880 becomes the replacement.
  const replaced = await post("/memory/store", { sessionId: "writer", text: "Larkspur uses build 880." + tail, replaces: first.id });
  expect(replaced).toMatchObject({ outcome: "supersede", id: second.id, replacedId: first.id });
  const after = await recall("resolved");
  expect(after.prependContext).toContain("880");
  expect(after.prependContext).not.toContain("710");
  expect(after.prependContext).not.toContain(NOTE);
  expect(after.prependContext).not.toContain("[Recorded");
});

it("reveals a kept correction only while the omitted partner is active, granted and not forgotten", async () => {
  const { createApp } = await import("../app/server.js");
  const { loadScopedServicePolicy, sha256Hex } = await import("../app/scoped-authority.js");
  const userId = "synthetic-grantee";
  const token = "rhk_" + randomBytes(32).toString("hex");
  const scopedPolicy = loadScopedServicePolicy({
    RUNIR_API_KEY: owner, RUNIR_SCOPED_AUTH_ENABLED: "1",
    RUNIR_SCOPED_GRANTS: JSON.stringify([{
      userId, tokenSha256: sha256Hex(token), client: "codex", provider: "openai",
      project: "project:lark", operations: ["hook:recall"], expiresAtMs: Date.now() + 60_000,
    }]),
  }, "127.0.0.1");
  const app = createApp({ scopedPolicy });
  async function post(path: string, body: object, key = owner) {
    const response = await app.request(path, {
      method: "POST", headers: { Authorization: "Bearer " + key, "Content-Type": "application/json" },
      body: JSON.stringify({ userId, ...body }),
    }, { incoming: { socket: { remoteAddress: "127.0.0.1" } } });
    const result = await response.json();
    expect(response.status, JSON.stringify(result)).toBe(200);
    return result;
  }

  const capture = async (sessionId: string, value: string, tag: string) => {
    const l2 = `The Lark staging booking uses ${value}. This is for the weekly rehearsal before every release to check migration scripts and smoke tests.`;
    const result = await post("/hooks/capture", {
      projectId: "lark", sessionId, messages: [{ role: "user", content: l2 }],
      captureFixtureFacts: [{
        l2, l0: l2, confidence: 0.95, source_turn_index: 0, category: "entities", tier: "durable",
        tags: ["speaker:user", "owner:project", "subject:lark", "staging", tag],
      }],
    });
    return result.units[0];
  };
  const prior = await capture("seed", "Plover on amber", "original");
  const fix = await capture("fix", "Tern on violet", "update");
  const recall = (sessionId: string) => post("/hooks/recall", {
    sessionId, prompt: "What are the Lark bookings?", tags: ["original"],
  }, token);
  const visible = await recall("allowed");
  expect(visible.selected).toMatchObject([{ id: prior.id }]);
  expect(visible.prependContext).toContain("Another memory records a change that may bear on this.");
  expect(JSON.stringify(visible)).not.toContain(fix.id);
  expect(JSON.stringify(visible)).not.toContain("Tern");
  const plain = visible.prependContext.replace(/\[Recorded [^\]]+\] /, "");
  const checkHidden = async (session: string) => {
    const result = await recall(session);
    expect(result.prependContext).toBe(plain);
    expect(JSON.stringify(result)).not.toContain(fix.id);
    expect(JSON.stringify(result)).not.toContain("Tern");
  };
  await db.query("UPDATE type::record('semiote', $id) SET project_key = 'project:south';", { id: fix.id });
  await checkHidden("denied");
  await db.query("UPDATE type::record('semiote', $id) SET project_key = 'project:lark';", { id: fix.id });
  expect((await recall("restored-grant")).prependContext).toBe(visible.prependContext);
  await post("/memory/forget", { memoryId: fix.id });
  await checkHidden("forgotten");
});
