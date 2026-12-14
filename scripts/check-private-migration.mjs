// Run from the disposable pinned private installation. No inherited service settings.
import assert from "node:assert/strict";
import { spawn, spawnSync, execFileSync } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, existsSync, readFileSync, rmSync, cpSync } from "node:fs";
import fs from "node:fs/promises";
import { syncBuiltinESMExports } from "node:module";
import { createServer } from "node:net";
import { join, resolve } from "node:path";
import { stageExecutable } from "../src/storage/private-backup-cli.ts";

async function workload(mode, pid) {
  globalThis.fetch = () => { throw Error("offline"); };
  const { startStorage, runtime, bm25StatsCache } = await import("../src/app/runtime.ts");
  const { createApp } = await import("../src/app/server.ts");
  const { runDeploymentPreflight } = await import("../src/app/readiness.ts");
  const { runConsolidationForScope } = await import("../src/lifecycle/semion/consolidation.ts");
  await startStorage();
  const { db, provider } = runtime;
  try {
    assert.equal(db.embedded, mode === "embedded");
    await runDeploymentPreflight({ db, provider, strict: true });
    const app = createApp(), userId = "fixture";
    const times = { capture: [], recall: [], sweep: [] };
    const call = async (name, body) => {
      const t = performance.now();
      const res = await app.request("/hooks/" + name, { method: "POST",
        headers: { "content-type": "application/json", authorization: "Bearer synthetic" },
        body: JSON.stringify({ userId, sessionId: "study", ...body }) });
      const value = await res.json();
      assert.equal(res.status, 200);
      assert.ok(name === "recall" ? value.prependContext : value.factsFound && value.units?.length);
      times[name].push(performance.now() - t);
    };
    const capture = i => {
      const content = "The research archive stores sample " + i + " under accession number " + (i * 739 + 41);
      return call("capture", { sessionId: "study" + i, client: "pi", messages: [{ role: "user", content }],
        captureFixtureFacts: [{ l2: content, confidence: 0.96, category: "patterns", source_turn_index: 0 }] });
    };
    if (mode === "seed") return await capture(0);
    const sweep = async () => {
      const t = performance.now();
      const task = () => runConsolidationForScope(db, userId, "user", text => provider.embedDocument(text), bm25StatsCache, "");
      assert.equal((await (db.work ? db.work.run(task) : task())).status, "completed");
      times.sweep.push(performance.now() - t);
    };
    let rss = 0;
    for (let i = 1; i <= 20; i++) {
      await Promise.all([capture(i), call("recall", { prompt: "Which accession number identifies the research archive sample?" }),
        i % 4 === 0 && sweep()]);
      const server = pid ? Number(execFileSync("/bin/ps", ["-o", "rss=", "-p", pid])) : 0;
      rss = Math.max(rss, process.resourceUsage().maxRSS + server);
    }
    const p95 = a => Math.ceil(a.sort((a,b) => a-b)[Math.ceil(a.length * 0.95)-1]);
    const result = { mode, capture: p95(times.capture), recall: p95(times.recall), sweep: Math.ceil(Math.max(...times.sweep)), rss };
    console.log("MEASURE", JSON.stringify(result));
    assert(result.capture <= 8000 && result.recall <= 8000 && result.sweep <= 30000 && rss < 4194304);
    await db.query("CREATE proof:committed SET done = true;");
  } finally { await db.close(); }
}

async function check(cli) {
  const home = mkdtempSync(resolve(".styrir/tmp/migration-test-"));
  const env = { HOME: home, TMPDIR: home, RUNIR_PRIVATE_EMBEDDED: "1", RUNIR_API_KEY: "synthetic",
    RUNIR_TEST_MODE: "1", RUNIR_TEST_FAKE_EMBEDDINGS: "1", RERANKER_PROVIDER: "off" };
  const root = join(home, ".runir-storage"), source = join(home, "source");
  const binding = () => readFileSync(join(root, "binding.json"), "utf8");
  const port = createServer().listen(0, "127.0.0.1");
  await once(port, "listening");
  const endpoint = "127.0.0.1:" + port.address().port;
  port.close();
  await once(port, "close");
  const external = { SURREAL_URL: "http://" + endpoint, SURREAL_USER: "root", SURREAL_PASS: "synthetic" };
  const run = (action, settings = {}, expected = 0, ...args) => {
    const child = spawnSync(process.execPath, ["--import", "tsx/esm", import.meta.filename, action, ...args],
      { env: { ...env, ...settings }, encoding: "utf8", timeout: 180000 });
    assert.equal(child.signal ?? child.status, expected, action + " " + child.stderr.slice(-500));
    for (const line of child.stdout.split("\n")) if (line.startsWith("MEASURE")) console.log(line);
  };
  const migrate = (action, expected) => run(action, {}, expected, source, external.SURREAL_URL);
  const serve = async (store, action) => {
    const child = spawn(join(home, "surreal"), ["start", "--user", "root", "--pass", "synthetic", "--bind", endpoint,
      "--no-banner", "rocksdb://" + store], { env: { HOME: home, TMPDIR: home }, stdio: ["ignore", "pipe", "ignore"] });
    const exit = once(child, "exit");
    try {
      let log = "";
      for await (const chunk of child.stdout.iterator({ destroyOnReturn: false })) {
        log += chunk;
        if (log.includes("Started web server on " + endpoint)) break;
      }
      assert(log.includes("Started web server on " + endpoint));
      child.stdout.resume();
      action(String(child.pid));
    } finally { child.kill("SIGTERM"); await exit; }
  };
  try {
    await stageExecutable(cli, home, AbortSignal.timeout(30000));
    await serve(source, pid => {
      run("seed", external, 0, pid);
      const old = binding();
      run("upgrade", external);
      assert.equal(binding(), old);
      migrate("migrate", 1);
    });
    const old = binding();
    migrate("corrupt", 1);
    assert.equal(binding(), old);
    assert(!existsSync(join(root, "rocks")));
    migrate("interrupt", "SIGKILL");
    assert.equal(binding(), old);
    run("upgrade", external, 1);
    migrate("rollback");
    assert.equal(binding(), old);
    migrate("migrate");
    await fs.writeFile(join(source, "drift"), "later");
    migrate("rollback", 1);
    await fs.unlink(join(source, "drift"));
    migrate("rollback");
    assert.equal(binding(), old);
    migrate("migrate");
    const switched = binding();
    assert.equal(JSON.parse(switched).mode, "embedded");
    run("upgrade", external, 1);
    const copy = join(home, "external-copy");
    cpSync(source, copy, { recursive: true });
    run("embedded");
    migrate("rollback", 1);
    assert.equal(binding(), switched);
    run("read");
    // Run external last, on a separate copy of the exact same seed.
    const other = join(home, "comparison");
    await fs.mkdir(join(other, ".runir-storage"), { recursive: true, mode: 0o700 });
    await fs.writeFile(join(other, ".runir-storage/binding.json"), old, { mode: 0o600 });
    await serve(copy, pid => run("external", { ...external, HOME: other }, 0, pid));
    console.log("PASS migration, upgrade, interruption, rollback, stale refusal, concurrent work");
  } finally { rmSync(home, { recursive: true, force: true }); }
}

process.umask(0o077);
const [action, ...args] = process.argv.slice(2);
if (action !== "check") assert.match(process.env.HOME, /\/\.styrir\/tmp\/migration-test-[\w-]+(\/comparison)?$/);
if (action === "check") await check(args[0]);
else if (action === "upgrade" || action === "read") {
  const { startStorage, runtime } = await import("../src/app/runtime.ts");
  await startStorage();
  try {
    if (action === "read") assert.deepEqual(await runtime.db.query("SELECT VALUE done FROM proof:committed;"), [[true]]);
    else assert(!runtime.db.embedded);
  } finally { await runtime.db.close(); }
} else if (["migrate", "rollback", "corrupt", "interrupt"].includes(action)) {
  const rename = fs.rename;
  fs.rename = async (from, to) => {
    await rename(from, to);
    if (action === "interrupt" && to.endsWith("/rocks")) process.kill(process.pid, "SIGKILL");
  };
  if (action === "corrupt") process.env.RUNIR_API_KEY = ""; // fail strict readiness before publication
  syncBuiltinESMExports();
  process.argv[2] = action === "rollback" ? action : "migrate";
  await import("./private-migrate.mjs");
} else { assert(["seed", "embedded", "external"].includes(action)); await workload(action, args[0]); }
