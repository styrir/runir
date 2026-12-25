import { spawn, type ChildProcess } from "node:child_process";
import { randomBytes } from "node:crypto";
import { once } from "node:events";
import { mkdtemp, rm } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, beforeAll, expect, it, vi } from "vitest";
import { listSemioteRelationsForIds } from "../storage/surreal/phase2-store.js";
import { SurrealClient } from "../storage/surreal/surreal-client.js";

let home: string;
let server: ChildProcess;
let db: SurrealClient;
const owner = "synthetic-owner";

beforeAll(async () => {
  home = await mkdtemp(join(tmpdir(), "recorded-change-"));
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
  vi.spyOn(await import("../storage/service-storage.js"), "openServiceStorage").mockResolvedValue(db as never);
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

async function createPost() {
  const { createApp } = await import("../app/server.js");
  const app = createApp();
  return async function post(path: string, body: object) {
    const response = await app.request(path, {
      method: "POST", headers: { Authorization: "Bearer " + owner, "Content-Type": "application/json" },
      body: JSON.stringify(body),
    }, { incoming: { socket: { remoteAddress: "127.0.0.1" } } });
    const result = await response.json();
    expect(response.status, JSON.stringify(result)).toBe(200);
    return result;
  };
}

it("puts the change notice on the replaced fact's lineage, not on a same-slot sibling", async () => {
  const post = await createPost();
  const context = { userId: "notice-reader", projectId: "lark", client: "claudecode", path: "/workspace/lark" };
  // Tags as the real extractor gave them in the Q7 capture run.
  const lark = ["speaker:user", "owner:project", "subject:lark"];
  const fact = (l2: string, tags: string[]) => ({
    l2, l0: l2, confidence: 0.95, source_turn_index: 0, category: "entities", tier: "durable", tags,
  });
  // Sentence shapes from the same run. The shared tail only lifts the word-count test
  // embedding of the staging pair into the merge band, as the real embedder did.
  const tail = ", for the weekly rehearsal window that the release team uses before every deploy to check the migration scripts and smoke tests";
  const production = "User recorded the Lark production booking as Heron-R5TB8LQ2NWZ4JX7C on the granite lane.";
  const staging = `User recorded the Lark staging rehearsal booking as Plover-WQ3K7ZN2XH5RBT6M on the amber lane${tail}.`;
  const corrected = `Update: the Lark staging rehearsal booking is now Tern-J4VY2C7PQM6XKD3H on the violet lane${tail}, superseding the prior booking.`;
  const seed = await post("/hooks/capture", {
    ...context, sessionId: "seed", messages: [{ role: "user", content: `${production} ${staging}` }],
    captureFixtureFacts: [
      fact(production, [...lark, "production", "booking", "granite-lane"]),
      fact(staging, [...lark, "staging", "booking", "amber-lane"]),
    ],
  });
  expect(seed.units.map((u: { outcome: string }) => u.outcome)).toEqual(["create", "create"]);
  const fix = await post("/hooks/capture", {
    ...context, sessionId: "fix", messages: [{ role: "user", content: corrected }],
    captureFixtureFacts: [fact(corrected, [...lark, "staging", "booking", "update", "supersedes_prior", "currently_true"])],
  });
  expect(fix.units.map((u: { outcome: string }) => u.outcome), JSON.stringify(fix)).toEqual(["supersede"]);

  const recall = await post("/hooks/recall", { ...context, sessionId: "reader", prompt: "What are the Lark bookings?" });
  const text: string = recall.prependContext;
  expect(text).toContain("Heron-R5TB8LQ2NWZ4JX7C");
  expect(text).toContain("Tern-J4VY2C7PQM6XKD3H");
  expect(text).not.toContain("Plover-WQ3K7ZN2XH5RBT6M");
  const productionLine = text.split("\n").find((line) => line.includes("Heron-R5TB8LQ2NWZ4JX7C"));
  expect(productionLine).not.toContain("may bear on this");
  expect(text).not.toContain("may bear on this");
});

it("links a kept correction once and falls back to slot notices only without the link", async () => {
  const post = await createPost();
  const userId = "kept-reader";
  const context = { userId, projectId: "lark", client: "claudecode", path: "/workspace/lark" };
  const capture = (sessionId: string, l2: string, ...tags: string[]) => post("/hooks/capture", {
    ...context, sessionId, messages: [{ role: "user", content: l2 }],
    captureFixtureFacts: [{
      l2, l0: l2, confidence: 0.95, source_turn_index: 0, category: "entities", tier: "durable",
      tags: ["speaker:user", "owner:project", "subject:lark", ...tags],
    }],
  });
  const recall = async (sessionId: string): Promise<string> => (await post("/hooks/recall", {
    ...context, sessionId, prompt: "What are the Lark bookings?",
  })).prependContext;

  // Same statement key but no proven identity. Arbitration keeps both staging values.
  const production = "The Lark production booking uses Heron on the granite lane.";
  const staging = (value: string) => `The Lark staging booking uses ${value}. This is for the weekly rehearsal before every release to check migration scripts and smoke tests.`;
  const correct = () => capture("fix", staging("Tern on violet"), "staging", "update");
  const prod = await capture("deploy", production, "production");
  const prior = await capture("rehearse", staging("Plover on amber"), "staging");
  const fix = await correct();
  for (const result of [prod, prior, fix]) expect(result.units).toMatchObject([{ outcome: "create" }]);
  const ids = [prod.units[0].id, prior.units[0].id, fix.units[0].id];
  const links = async () => (await listSemioteRelationsForIds(db, userId, ids)).filter(r => r.kind === "kept_both");
  const edge = [{ in: ids[2], out: ids[1] }];
  expect.soft(await links()).toMatchObject(edge);
  const replay = await correct();
  expect(replay.outcomes.create).toBe(0);
  expect.soft(await links()).toMatchObject(edge);

  const linked = (await recall("linked")).split("\n");
  const difference = "Another memory in this list records a different value.";
  const change = "A later memory in this list records a change that may bear on this.";
  expect.soft(linked).toContain(`- ${production}`);
  expect.soft(linked).toContain(`- [Recorded ${prior.units[0].timestamp.slice(0, 10)}. ${change} ${difference}] ${staging("Plover on amber")}`);
  expect(linked).toContain(`- [Recorded ${fix.units[0].timestamp.slice(0, 10)}. ${difference}] ${staging("Tern on violet")}`);

  // Simulate pre-link storage with the very same facts, tags and timestamps.
  await db.query("DELETE semiote_relations WHERE user_id = $userId AND kind = 'kept_both';", { userId });
  const legacy = await recall("legacy");
  expect(legacy).toMatch(/may bear on this.*Heron/);
  expect(legacy).toMatch(/may bear on this.*Plover/);
  expect(await links()).toEqual([]);
});

it("links a correction below the merge band to its only same-slot fact so the pause recalled alone shows the change", async () => {
  const post = await createPost();
  const userId = "paused-reader";
  const context = { userId, client: "claudecode", path: "/workspace/orders-api" };
  const slot = ["speaker:user", "project:orders-api", "subject:northwind"];
  const pause = "The Orders API v2 migration is paused because customer Northwind still runs client 3.2, which needs the XML responses that v2 removes.";
  const upgrade = "Customer Northwind finished upgrading from client 3.2 to client 4.1, which reads JSON.";
  const capture = (sessionId: string, l2: string, tags: string[]) => post("/hooks/capture", {
    ...context, sessionId, messages: [{ role: "user", content: l2 }],
    captureFixtureFacts: [{ l2, l0: l2, confidence: 0.95, source_turn_index: 0, category: "cases", tier: "working", tags }],
  });
  const paused = await capture("session-1", pause, [...slot, "blocker"]);
  const upgradeTags = [...slot, "update", "supersedes_prior"];
  const upgraded = await capture("session-2", upgrade, upgradeTags);
  for (const result of [paused, upgraded]) expect(result.units).toMatchObject([{ outcome: "create" }]);
  const ids = [paused.units[0].id, upgraded.units[0].id];
  const links = async () => (await listSemioteRelationsForIds(db, userId, ids)).filter(r => r.kind === "kept_both");
  const edge = [{ in: ids[1], out: ids[0], provenance: "unique_slot_candidate" }];
  expect(await links()).toMatchObject(edge);
  expect((await capture("session-2", upgrade, upgradeTags)).outcomes.create).toBe(0);
  expect(await links()).toHaveLength(1);

  const alone = await post("/hooks/recall", {
    ...context, sessionId: "session-3", tags: ["blocker"],
    prompt: "Why did the Orders API v2 migration stop, and what has changed since?",
  });
  expect(alone.count).toBe(1);
  const date = paused.units[0].timestamp.slice(0, 10);
  expect(alone.prependContext.split("\n")).toContain(
    `- [Recorded ${date}. Another memory records a change that may bear on this.] ${pause}`);
  expect(alone.prependContext).not.toMatch(/safe to resume|no longer|outdated|wrong/i);
  const [row] = (await db.query("SELECT VALUE active FROM type::record('semiote', $id);", { id: ids[0] }))[0] as boolean[];
  expect(row).toBe(true);
});

it("links a correction to the only same-slot fact even when it names another row, and never with two candidates", async () => {
  const post = await createPost();
  const capture = (userId: string, sessionId: string, l2: string, ...tags: string[]) => post("/hooks/capture", {
    userId, projectId: "lark", client: "claudecode", path: "/workspace/lark", sessionId,
    messages: [{ role: "user", content: l2 }],
    captureFixtureFacts: [{
      l2, l0: l2, confidence: 0.95, source_turn_index: 0, category: "entities", tier: "durable",
      tags: ["speaker:user", "owner:project", "subject:lark", ...tags],
    }],
  });
  const production = "The Lark production booking uses Heron on the granite lane.";
  const correction = "Update: the Lark staging booking now uses Tern on the violet lane.";
  const kept = async (userId: string, ids: string[]) =>
    (await listSemioteRelationsForIds(db, userId, ids)).filter(r => r.kind === "kept_both");

  // Staging was never captured, so production is the only same-slot candidate. The tags
  // name no conflicting subject, so the rule links the staging correction to production.
  const prod = await capture("lone-prod", "deploy", production, "production");
  const fix = await capture("lone-prod", "fix", correction, "staging", "update");
  expect(await kept("lone-prod", [prod.units[0].id, fix.units[0].id]))
    .toMatchObject([{ in: fix.units[0].id, out: prod.units[0].id, provenance: "unique_slot_candidate" }]);

  // A second same-slot row makes the match ambiguous: no link.
  const prod2 = await capture("two-rows", "deploy", production, "production");
  const qa = await capture("two-rows", "qa", "The Lark QA booking uses Wren on the slate lane.", "qa");
  const fix2 = await capture("two-rows", "fix", correction, "staging", "update");
  expect(await kept("two-rows", [prod2.units[0].id, qa.units[0].id, fix2.units[0].id])).toEqual([]);
});
