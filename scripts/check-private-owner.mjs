// Opt-in only. Node 26.13.1 on Darwin arm64. Uses cached BSL 1.1 native code
// for this private rehearsal; the product manifest and lock stay external-only.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { execFileSync, fork } from "node:child_process";
import { once } from "node:events";
import { syncBuiltinESMExports } from "node:module";
import fs, { cpSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";

async function contend() {
  const child = fork(new URL(import.meta.url), ["contend"], { timeout: 15_000, killSignal: "SIGKILL" });
  assert.deepEqual(await once(child, "exit"), [0, null]);
}

// A real second native connection, not just a successful SDK close() result,
// proves the offline consumer can open the path while the service lock is held.
async function useClosedStore(store, sql) {
  assert.equal(store, resolve(".runir-storage/kv"));
  const { privateEngine } = await import("./src/storage/private-engine.mjs");
  const engine = await privateEngine();
  try {
    await engine.connect(`surrealkv://${store}`, { reconnect: false });
    await engine.use({ namespace: "main", database: "main" });
    return await engine.query(sql);
  } finally { await engine.close(); }
}

async function exerciseJobs(db, offline, createApp) {
  const { startConsolidationScheduler } = await import("./src/lifecycle/semion/consolidation.ts");
  const { sourceTurnSpoolForTesting, stopSourceDrainForTesting } = await import("./src/app/routes/hooks/index.ts");
  const timeout = () => assert.rejects(offline(assert.fail, 10), /storage_drain_timeout/);
  // Hold real SDK work at dispatch, outside any HTTP/job admission. A gate
  // counting only requests would close the engine under either statement.
  const engine = db.surreal;
  const send = engine.query.bind(engine);
  for (const transaction of [true, false]) {
    const held = Promise.withResolvers();
    const entered = Promise.withResolvers();
    engine.query = (sql, vars) => {
      if (!sql.includes("held_probe")) return send(sql, vars);
      entered.resolve();
      return transaction ? { responses: () => held.promise.then(() => send(sql, vars).responses()) }
        : held.promise.then(() => send(sql, vars));
    };
    const pending = transaction ? db.queryTransaction("CREATE held_probe:a;") : db.query("SELECT * FROM held_probe;");
    await entered.promise;
    try { await timeout(); } finally { held.resolve(); await pending; }
  }
  engine.query = send;

  // Pause startup catch-up and a later timer tick *between* DB calls, then
  // prove another tick cannot start during the offline handoff.
  const query = db.query.bind(db);
  const interval = globalThis.setInterval;
  let tick;
  let stop;
  let calls = 0;
  try {
    for (const startup of [true, false]) {
      const entered = Promise.withResolvers();
      const held = Promise.withResolvers();
      db.query = async (...args) => {
        calls++;
        const result = await query(...args);
        entered.resolve();
        await held.promise;
        return result;
      };
      if (startup) globalThis.setInterval = (fn, ms) => { tick = fn; return interval(fn, ms); };
      const pending = startup ? startConsolidationScheduler(db, assert.fail, new Map(), 3_600_000, "synthetic") : tick();
      globalThis.setInterval = interval;
      await entered.promise;
      try { await timeout(); } finally { held.resolve(); if (startup) stop = await pending; else await pending; }
    }
    await offline(async () => {
      const prior = calls;
      await tick();
      assert.equal(calls, prior);
    }, 5000);
    const prior = calls;
    await tick();
    assert.ok(calls > prior);
  } finally {
    globalThis.setInterval = interval;
    stop?.();
    db.query = query;
  }

  process.env.RUNIR_TEST_MODE = "1";
  process.env.RUNIR_SOURCE_STORE = "on";
  const spool = sourceTurnSpoolForTesting();
  const drain = spool.drain.bind(spool);
  const entered = Promise.withResolvers();
  const held = Promise.withResolvers();
  spool.drain = async (...args) => { entered.resolve(); await held.promise; await drain(...args); };
  createApp();
  await entered.promise;
  try { await timeout(); } finally { held.resolve(); await stopSourceDrainForTesting(); }
}

// /context terminates before the ordinary auth/logger middleware. Stop an
// authorized request between its fingerprint and ranking reads.
async function exerciseContext({ db, provider }, offline, createApp) {
  const { setEmbeddingFingerprint } = await import("./src/storage/surreal/embedding-fingerprint-store.ts");
  await setEmbeddingFingerprint(db, provider.fingerprint());
  const token = "rctx_" + "a".repeat(64);
  const project = "project:alpha";
  process.env.RUNIR_CONTEXT_ENABLED = "1";
  process.env.RUNIR_CONTEXT_GRANTS = JSON.stringify([{
    tokenSha256: createHash("sha256").update(token).digest("hex"), userId: "tenant",
    client: "codex", provider: "openai", project, expiresAtMs: Date.now() + 60_000,
  }]);
  const app = createApp();
  const post = () => app.request("/context", {
    method: "POST", headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
    body: JSON.stringify({ task: "cobalt", project, token_budget: 500 }),
  }, { incoming: { socket: { remoteAddress: "127.0.0.1" } } });
  const entered = Promise.withResolvers();
  const release = Promise.withResolvers();
  let requests = 0;
  provider.embedQuery = async task => {
    if (task === "cobalt") { requests++; entered.resolve(); await release.promise; }
    return Array(provider.dimensions).fill(0.1);
  };
  const response = post();
  await Promise.race([entered.promise, response.then(() => assert.fail("context never reached the provider"))]);
  try { await assert.rejects(offline(assert.fail, 10), /storage_drain_timeout/); }
  catch (error) { release.resolve(); throw error; }
  const refuse = async () => {
    const denied = await post();
    assert.equal(denied.status, 503);
    assert.deepEqual(await denied.json(), { ok: false, code: "context_unavailable" });
    assert.equal(requests, 1);
  };
  const handoff = offline(refuse, 5000);
  try { await refuse(); } finally { release.resolve(); }
  assert.equal((await response).status, 200);
  await handoff;
  assert.equal((await post()).status, 200);
}

async function maintenance(action, runtime, report) {
  const { db, provider } = runtime;
  const { runOfflineMaintenance: offline } = await import("./src/app/maintenance.ts");
  const { setBootstrapReadinessReport } = await import("./src/app/readiness.ts");
  const { createApp } = await import("./src/app/server.ts");
  const { retainWork } = await import("./src/storage/service-work.ts");
  setBootstrapReadinessReport(report);
  const app = createApp();
  const request = (path) => app.request(path, { headers: { authorization: "Bearer synthetic" } });
  const blocked = async () => {
    assert.equal((await request("/ready")).status, 503);
    assert.equal((await request("/memory/get/committed?userId=tenant")).status, 503);
    await assert.rejects(db.query("RETURN 1"), /storage_unavailable/);
    await assert.rejects(db.queryTransaction("DELETE owner_probe;"), /storage_unavailable/);
    await assert.rejects(offline(assert.fail, 5000), /storage_unavailable/);
  };
  const ready = async () => {
    assert.equal((await request("/ready")).status, 200);
    assert.equal((await request("/memory/get/committed?userId=tenant")).status, 200);
  };
  provider.embedQuery = async () => Array(768).fill(0.1);
  if (action === "context") return exerciseContext(runtime, offline, createApp);
  if (action === "jobs") return exerciseJobs(db, offline, createApp);
  if (action === "missing-manifest") {
    const path = resolve(".runir-storage/kv/manifest");
    try {
      await assert.rejects(offline(async () => renameSync(path, path + ".held"), 5000), /bound_store_missing/);
      await blocked();
    } finally { renameSync(path + ".held", path); }
    return;
  }
  if (action === "marker-full") {
    const mkdir = fs.mkdirSync;
    fs.mkdirSync = (path, options) => {
      if (path === resolve(".runir-storage/offline-active")) throw Object.assign(Error("marker full"), { code: "ENOSPC" });
      return mkdir(path, options);
    };
    syncBuiltinESMExports();
    try { await assert.rejects(offline(assert.fail, 5000), /marker full/); }
    finally { fs.mkdirSync = mkdir; syncBuiltinESMExports(); }
    return ready();
  }
  if (action === "close-failure") {
    const engine = db.surreal;
    const close = engine.close.bind(engine);
    engine.close = async () => { throw Error("close failed"); };
    try {
      await assert.rejects(offline(assert.fail, 5000), /close failed/);
      await blocked();
      await contend();
    } finally { engine.close = close; }
    return;
  }
  if (action === "strict") {
    provider.embedQuery = async () => { throw Error("probe failed"); };
    await assert.rejects(offline(async () => { throw Error("export failed"); }, 5000), /probe failed/);
    await blocked();
    await contend();
    return;
  }
  if (action === "replace") {
    await assert.rejects(offline(store => useClosedStore(store, "UPDATE runir_binding:owner SET witness = 'other';"), 5000), /bound_store_missing/);
    await blocked();
    return;
  }
  if (action === "shutdown") {
    const entered = Promise.withResolvers();
    const release = Promise.withResolvers();
    const handoff = offline(async () => { entered.resolve(); await release.promise; }, 5000);
    await entered.promise;
    const closing = db.close();
    await contend();
    release.resolve();
    await Promise.all([handoff, closing]);
    await blocked();
    return;
  }

  const entered = Promise.withResolvers();
  const finish = Promise.withResolvers();
  const background = Promise.withResolvers();
  app.get("/probe", async c => {
    await db.query("RETURN 1");
    entered.resolve();
    await finish.promise;
    await db.queryTransaction("CREATE drain_probe:request SET n = 1;");
    retainWork(background.promise.then(() => db.query("CREATE drain_probe:background SET n = 2;")));
    return c.text("done");
  });
  await ready();
  const response = request("/probe");
  await entered.promise;
  const engine = db.surreal;
  let closes = 0;
  const close = engine.close.bind(engine);
  engine.close = async () => { closes++; await close(); };
  await assert.rejects(offline(assert.fail, 10), /storage_drain_timeout/);
  assert.equal(closes, 0);
  await ready();

  const verifying = Promise.withResolvers();
  const verified = Promise.withResolvers();
  provider.embedQuery = async () => { verifying.resolve(); await verified.promise; return Array(768).fill(0.1); };
  const handoff = offline(async store => {
    await blocked();
    await contend();
    const reader = fork(new URL(import.meta.url), ["reader", store], { timeout: 15_000, killSignal: "SIGKILL" });
    assert.deepEqual(await once(reader, "exit"), [0, null]);
    return "exported";
  }, 5000);
  await blocked();
  finish.resolve();
  assert.equal((await response).status, 200);
  await blocked();
  assert.equal(closes, 0);
  background.resolve();
  await Promise.race([verifying.promise, handoff.then(assert.fail)]);
  await blocked();
  verified.resolve();
  assert.equal(await handoff, "exported");
  assert.equal(closes, 1);
  await ready();
  await assert.rejects(offline(async () => { throw Error("export failed"); }, 5000), /export failed/);
  await ready();
}

async function exercise(action) {
  if (action === "reader") {
    assert.deepEqual(await useClosedStore(process.argv[3], "SELECT VALUE n FROM drain_probe ORDER BY n;"), [[1, 2]]);
    return;
  }
  const { startStorage, runtime } = await import("./src/app/runtime.ts");
  if (action === "contend") {
    await assert.rejects(startStorage(), /storage_owner_unavailable/);
    return;
  }
  if (action === "missing" || action === "mismatch") {
    await assert.rejects(startStorage(), /bound_store_missing/);
    return;
  }
  await startStorage();
  const { db } = runtime;
  const { runDeploymentPreflight } = await import("./src/app/readiness.ts");
  const { upsertMemory } = await import("./src/storage/surreal/memory-crud-store.ts");
  const { bm25Search } = await import("./src/recall/query/memory-query.ts");
  const report = await runDeploymentPreflight({ db });
  assert.ok(report.ready);
  if (action !== "recover" && action !== "write") {
    try { await maintenance(action, runtime, report); } finally { await db.close(); }
    return;
  }
  if (action === "write") {
    await upsertMemory(db, "committed", "cobalt compass", "tenant", Array(768).fill(0.1));
    await db.queryTransaction("CREATE owner_probe:a SET n = 1; CREATE owner_probe:b SET n = 1;");
    // Use the very same SDK session to stop between acknowledged writes and COMMIT.
    const tx = await db.surreal.beginTransaction();
    const [changed] = await tx.query("UPDATE owner_probe:a SET n = 2 RETURN AFTER;");
    assert.equal(changed[0].n, 2);
    process.send("in-flight");
    await once(process, "message");
    throw Error("writer should have been killed");
  }
  try {
    const [rows] = await db.query("SELECT VALUE n FROM owner_probe;");
    assert.deepEqual(rows, [1, 1]);
    const hits = await bm25Search(db, "tenant", "cobalt", 5, new Map());
    assert.deepEqual(hits.map(hit => hit.id), ["committed"]);
    assert.ok((await db.query("SELECT VALUE witness FROM runir_binding:owner;"))[0][0]);
  } finally { await db.close(); }
}

async function rehearse() {
  assert.equal(`${process.platform}-${process.arch}-${process.version}`, "darwin-arm64-v26.13.1");
  mkdirSync(".styrir/tmp", { recursive: true });
  const cwd = mkdtempSync(resolve(".styrir/tmp/embedded-"));
  const env = { HOME: cwd, PATH: process.env.PATH, RUNIR_PRIVATE_EMBEDDED: "1", RUNIR_API_KEY: "synthetic" };
  const run = (action, extra) => fork(resolve(cwd, "probe.mjs"), [action], {
    cwd, env: { ...env, ...extra }, execArgv: ["--import", "tsx/esm"], timeout: 45_000, killSignal: "SIGKILL",
  });
  try {
    cpSync("src", resolve(cwd, "src"), { recursive: true });
    cpSync(new URL(import.meta.url), resolve(cwd, "probe.mjs"));
    writeFileSync(resolve(cwd, "package.json"), '{"type":"module","private":true}');
    const cache = execFileSync("npm", ["config", "get", "cache"], { encoding: "utf8" }).trim();
    execFileSync("npm", ["install", "--offline", "--cache", cache, "--ignore-scripts", "--no-audit", "--no-fund", "--save-exact",
      "surrealdb@2.2.2", "@surrealdb/node@3.2.0", "@surrealdb/node-native@4.1.0", "typescript@5.9.3", "tslib@2.8.1"], { cwd, env });
    const writer = run("write", { RUNIR_STORAGE_MODE: "embedded", RUNIR_CONFIRM_FRESH: "1" });
    const exited = once(writer, "exit");
    try {
      assert.deepEqual(await Promise.race([once(writer, "message"), exited]), ["in-flight", undefined]);
      assert.deepEqual(await once(run("contend"), "exit"), [0, null]);
      assert.equal(Number(readFileSync(resolve(cwd, ".runir-storage/owner.lock"), "utf8")), writer.pid);
      assert.ok(writer.kill("SIGKILL"));
      assert.deepEqual(await exited, [null, "SIGKILL"]);
    } finally {
      if (!writer.killed) writer.kill("SIGKILL");
      await exited;
    }
    for (const action of ["recover", "context", "jobs", "maintenance", "marker-full", "close-failure", "strict", "missing-manifest", "shutdown", "replace", "mismatch"]) {
      assert.deepEqual(await once(run(action), "exit"), [0, null], action);
    }
    rmSync(resolve(cwd, ".runir-storage/kv/manifest"), { recursive: true });
    assert.deepEqual(await once(run("missing"), "exit"), [0, null]);
    console.log("PASS: exclusive owner, SIGKILL rollback, shared migrations, BM25, request/context/job drain, offline contention, strict resume, shutdown and witness refusal");
  } finally { rmSync(cwd, { force: true, recursive: true }); }
}

if (process.send) await exercise(process.argv[2]);
else await rehearse();
