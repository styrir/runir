import { spawn, type ChildProcess } from "node:child_process";
import { randomBytes } from "node:crypto";
import { once } from "node:events";
import { mkdtemp, readdir, readFile, rm } from "node:fs/promises";
import { createServer as createHttpServer, type Server } from "node:http";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { RecordId } from "surrealdb";
import { afterAll, beforeAll, expect, it, vi } from "vitest";
import { linkEntityToMemory } from "../entities/entity-store.js";
import { runVaultExport } from "../lifecycle/archive/vault-exporter.js";
import { SurrealClient } from "../storage/surreal/surreal-client.js";

let home: string;
let server: ChildProcess;
let model: Server;
let db: SurrealClient;
let app: ReturnType<typeof import("../app/server.js").createApp>;
const owner = "synthetic-owner";
const MARK = /\b[A-Z][a-z]+-[A-Z0-9]{16}\b/g;
const synthesisPrompts: string[] = [];

// Model seam: the only replaced dependency. Entity extraction names the shared
// topic in every fact; synthesis echoes every source mark it was given.
function answer(system: string, user: string): string {
  if (system.includes("Entity Recognition System")) {
    return JSON.stringify({ entities: ["Kestrel", "Harbor"].map((name) => ({ name, kind: "concept", context: user.slice(0, 80), confidence: 0.95, aliases: [] })) });
  }
  if (system.includes("knowledge synthesizer")) {
    synthesisPrompts.push(user);
    const marks = [...new Set(user.match(MARK) ?? [])].join(" ");
    return JSON.stringify({ l0: "Kestrel pipeline notes", l1: "## Key Points\n" + marks, l2: "## Details\n" + marks });
  }
  return JSON.stringify({ facts: [], entities: [] });
}

async function freePort(): Promise<number> {
  const probe = createServer().listen(0, "127.0.0.1");
  await once(probe, "listening");
  const { port } = probe.address() as { port: number };
  await new Promise<void>((resolve) => probe.close(() => resolve()));
  return port;
}

beforeAll(async () => {
  home = await mkdtemp(join(tmpdir(), "synthesis-forget-"));
  model = createHttpServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    const messages = (JSON.parse(body).messages ?? []) as { role: string; content: string }[];
    const system = messages.find((m) => m.role === "system")?.content ?? "";
    const user = messages.filter((m) => m.role === "user").map((m) => m.content).join("\n");
    res.setHeader("Content-Type", "application/json");
    res.end(JSON.stringify({ choices: [{ message: { role: "assistant", content: answer(system, user) } }] }));
  }).listen(0, "127.0.0.1");
  await once(model, "listening");
  vi.stubEnv("HOME", home);
  vi.stubEnv("RUNIR_SOURCE_SPOOL_DIR", join(home, "spool"));
  vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", randomBytes(32).toString("hex"));
  vi.stubEnv("RUNIR_SOURCE_STORE", "on");
  vi.stubEnv("RUNIR_TEST_MODE", "1");
  vi.stubEnv("RUNIR_TEST_FAKE_EMBEDDINGS", "words");
  vi.stubEnv("RUNIR_API_KEY", owner);
  vi.stubEnv("RUNIR_SINGLE_TENANT", undefined);
  vi.stubEnv("OPENROUTER_API_KEY", "synthetic");
  vi.stubEnv("RUNIR_LLM_BASE_URL", `http://127.0.0.1:${(model.address() as { port: number }).port}`);

  const address = `127.0.0.1:${await freePort()}`;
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
  const { createApp } = await import("../app/server.js");
  app = createApp();
});

afterAll(async () => {
  try {
    await (await import("../app/routes/hooks/index.js")).stopSourceDrainForTesting();
    await db?.close();
    model?.close();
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

async function post(path: string, body: object) {
  const response = await app.request(path, {
    method: "POST", headers: { Authorization: "Bearer " + owner, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  }, { incoming: { socket: { remoteAddress: "127.0.0.1" } } });
  const result = await response.json();
  expect(response.status, JSON.stringify(result)).toBe(200);
  return result;
}

it.each(["session", "memory"])("keeps a forgotten %s out of every synthesis note and its export", async (kind) => {
  const userId = "synth-" + kind;
  const context = { userId, projectId: "kestrel", client: "claudecode", path: "/workspace/kestrel" };
  const lost = "Wren-H3K8M2Q7V9X4P6TB";
  const text = `Kestrel rollout freeze agreed with Harbor for Friday, tracking code ${lost}.`;
  // captureDebug makes capture await its entity linking before it responds,
  // the same linkExtractedEntitiesToFacts call it otherwise runs in the
  // background, so the entities read below cannot race it.
  const captured = await post("/hooks/capture", {
    ...context, sessionId: "focus", captureDebug: true, messages: [{ role: "user", content: text }],
    captureFixtureFacts: [{ l2: text, l0: "focus", confidence: 0.95, source_turn_index: 0,
      category: "events", tier: "working", tags: ["speaker:user"] }],
  });
  expect(captured.units).toMatchObject([{ outcome: "create", id: expect.any(String) }]);
  const memoryId: string = captured.units[0].id;
  // Other sources: rows in the legacy memories table, the only table the
  // synthesizer reads. No route writes it any more, so they are seeded here,
  // linked to the same entities the capture produced.
  const entities = (await db.query<{ id: RecordId }>("SELECT id FROM entities WHERE userId = $userId;", { userId }))[0] ?? [];
  expect(entities).toHaveLength(2);
  const kept = ["Ibis-L5R9C2W8N4D7F3JK", "Ibis-M6S1D3X9P5E8G4KL", "Ibis-N7T2F4Y1Q6H9J5LM", "Ibis-P8V3G5Z2R7K1M6NP"];
  for (const [i, mark] of kept.entries()) {
    const id = `${userId}-legacy-${i}`;
    await db.query("CREATE type::record('memories', $id) CONTENT { active: true, payload: { l2: $text, l0: $id, category: 'events', tags: [], createdAt: time::now() } };",
      { id, text: `Kestrel and Harbor legacy note ${i} with receipt ${mark}.` });
    for (const entity of entities) {
      await linkEntityToMemory(db, String(entity.id.id), id, { confidence: 0.9, sourceProject: "kestrel", scope: "user" }, "memories");
    }
  }
  const synthesize = () => post("/admin/enrich", {});
  const ids = [memoryId, ...kept.map((_, i) => `${userId}-legacy-${i}`)];
  const notes = async () => JSON.stringify((await db.query(
    "SELECT l0, l1, l2, memoryIds FROM synthesis_notes WHERE memoryIds CONTAINSANY $ids;", { ids }))[0] ?? []);
  async function exported() {
    const vault = join(home, userId);
    expect((await runVaultExport(db, vault, { userId })).ok).toBe(true);
    const texts: string[] = [];
    async function walk(dir: string) {
      for (const entry of await readdir(dir, { withFileTypes: true })) {
        const path = join(dir, entry.name);
        if (entry.isDirectory()) await walk(path);
        else if (entry.name.endsWith(".md")) texts.push(await readFile(path, "utf8"));
      }
    }
    await walk(vault);
    return texts.join("\n");
  }

  expect(await exported()).toContain(lost);
  await synthesize();
  const before = await notes();
  // The cluster names the captured fact, but the synthesizer reads only the
  // legacy table, so the fact's text never reaches the model or the note.
  expect(before).toContain(memoryId);
  expect(before).not.toContain(lost);
  for (const mark of kept) expect(before).toContain(mark);
  expect(synthesisPrompts.join("\n")).not.toContain(lost);

  const forget = () => post("/memory/forget", { userId, ...(kind === "session" ? { sourceSessionId: "focus" } : { memoryId }) });
  expect((await forget()).success).toBe(true);
  await synthesize();
  const after = await notes();
  for (const [reader, text] of Object.entries({ notes: after, export: await exported(), model: synthesisPrompts.join("\n") })) {
    expect.soft(text, reader).not.toContain(lost);
  }
  for (const mark of kept) expect.soft(after).toContain(mark);

  expect((await forget()).success).toBe(true);
  await synthesize();
  expect(await notes()).toEqual(after);
});
