import { spawn, type ChildProcess } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { once } from "node:events";
import { mkdtemp, readdir, readFile, rm } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, beforeAll, expect, it, vi } from "vitest";
import { PRIMARY_MEMORY_TABLE } from "../domain/memory/types.js";
import { getMemoryLineage } from "../storage/surreal/memory-crud-store.js";
import { buildCaptureContextPacket } from "../capture/capture-context-assembler.js";
import { resolveCanonicalContextIdentity } from "../identity/canonical-context.js";
import { runVaultExport } from "../lifecycle/archive/vault-exporter.js";
import { getProjectContinuityState, upsertProjectEnrollment } from "../storage/surreal/continuity-state-store.js";
import { getProjectStateByProjectKey } from "../storage/surreal/project-state-store.js";
import { SurrealClient } from "../storage/surreal/surreal-client.js";

let home: string;
let server: ChildProcess;
let db: SurrealClient;
let app: ReturnType<typeof import("../app/server.js").createApp>;
const owner = "synthetic-owner";
const hook = "rhk_" + "a".repeat(64);

beforeAll(async () => {
  home = await mkdtemp(join(tmpdir(), "project-forget-"));
  vi.stubEnv("HOME", home);
  vi.stubEnv("RUNIR_SOURCE_SPOOL_DIR", join(home, "spool"));
  vi.stubEnv("RUNIR_SOURCE_HMAC_KEY", randomBytes(32).toString("hex"));
  vi.stubEnv("RUNIR_SOURCE_STORE", "on");
  vi.stubEnv("RUNIR_TEST_MODE", "1");
  vi.stubEnv("RUNIR_TEST_FAKE_EMBEDDINGS", "words");
  vi.stubEnv("RUNIR_API_KEY", owner);
  vi.stubEnv("RUNIR_SINGLE_TENANT", undefined);
  vi.stubEnv("MAINTENANCE_SECRET", "synthetic-maintenance");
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

async function post(path: string, body: object, key = owner) {
  const response = await app.request(path, {
    method: "POST", headers: { Authorization: "Bearer " + key, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  }, { incoming: { socket: { remoteAddress: "127.0.0.1" } } });
  const result = await response.json();
  expect(response.status, JSON.stringify(result)).toBe(200);
  return result;
}

it.each(["session", "memory"])("removes only the forgotten %s from every project summary reader", async (kind) => {
  const userId = "reader-" + kind;
  const projectId = "orders";
  const projectKey = "project:orders";
  const context = { userId, projectId, client: "claudecode", path: "/workspace/orders" };
  const { createApp } = await import("../app/server.js");
  const { createScopedServicePolicy } = await import("../app/scoped-authority.js");
  app = createApp({ scopedPolicy: createScopedServicePolicy([{
    tokenSha256: createHash("sha256").update(hook).digest("hex"), tokenKind: "hook", userId,
    principalRef: "reader", client: context.client, provider: "anthropic", locality: "cloud",
    project: projectKey, projects: [projectKey], operations: ["hook:recall"], expiresAtMs: Date.now() + 60_000,
  }]) });
  await upsertProjectEnrollment(db, { userId, workspaceId: "-", projectId, projectKey, source: "manual" });

  async function capture(sessionId: string, text: string) {
    const result = await post("/hooks/capture", {
      ...context, sessionId, messages: [{ role: "user", content: text }],
      captureFixtureFacts: [{ l2: text, l0: sessionId, confidence: 0.95, source_turn_index: 0,
        category: "events", tier: "working", tags: ["speaker:user"] }],
    });
    expect(result.units).toMatchObject([{ outcome: "create", id: expect.any(String) }]);
    return result.units[0].id;
  }
  async function tick() {
    vi.stubEnv("OPENROUTER_API_KEY", "synthetic");
    try {
      const result = await post("/hooks/maintenance", { userId, scope: "user" }, "synthetic-maintenance");
      expect(result.results).toMatchObject([{ status: "completed" }]);
    } finally {
      vi.stubEnv("OPENROUTER_API_KEY", "");
    }
  }
  const state = () => getProjectContinuityState(db, userId, "-", projectKey);
  const summary = () => getProjectStateByProjectKey(db, userId, projectKey);
  const vault = join(home, userId);
  async function readAll() {
    const recall = { ...context, sessionId: "reader", prompt: "Let's continue where we left off" };
    const compact = { ...recall, sessionKind: "pre_compaction" };
    const opener = await post("/hooks/recall", recall);
    const ownerCompact = await post("/hooks/recall", compact);
    const scopedCompact = await post("/hooks/recall", compact, hook);
    expect((await runVaultExport(db, vault, { userId })).ok).toBe(true);
    const notes = join(vault, "07 Continuity", "projects");
    const files = await readdir(notes);
    expect(files).toHaveLength(1);
    const packet = await buildCaptureContextPacket({ db, userId, identity: resolveCanonicalContextIdentity(recall) });
    return {
      opener: opener.prependContext, owner: ownerCompact.prependContext, scoped: scopedCompact.prependContext,
      vault: await readFile(join(notes, files[0]!), "utf8"), continuity: JSON.stringify(await state()),
      capture: JSON.stringify(packet.state_anchor),
    };
  }
  const focusId = await capture("focus", "Working on the Wren rollout under tracking code Wren-H3K8M2Q7V9X4P6TB.");
  const memoryId = await capture("progress", "Completed the Ibis migration with receipt Ibis-L5R9C2W8N4D7F3JK.");
  await tick();
  const [lost, kept] = kind === "session" ? ["Wren-", "Ibis-"] : ["Ibis-", "Wren-"];
  for (const [reader, text] of Object.entries(await readAll())) {
    expect(text, reader).toContain(kept);
    expect(text, reader).toContain(lost);
  }
  const forget = () => post("/memory/forget", { userId, ...(kind === "session" ? { sourceSessionId: "focus" } : { memoryId }) });
  async function checkSurvivor() {
    for (const [reader, text] of Object.entries(await readAll())) {
      expect.soft(text, reader).not.toContain(lost);
      expect.soft(text, reader).toContain(kept);
    }
  }
  expect((await forget()).success).toBe(true);
  await checkSurvivor();
  const lineage = () => getMemoryLineage(db, kind === "session" ? focusId : memoryId, userId, PRIMARY_MEMORY_TABLE);
  const after = [await summary(), await state(), await lineage()];
  expect(after[2]).toMatchObject(kind === "session" ? [] : [{ active: false, inactiveReason: "forgotten" }]);
  expect((await forget()).success).toBe(true);
  expect.soft([await summary(), await state(), await lineage()]).toEqual(after);
  await tick();
  await checkSurvivor();
});
