// Opt-in Darwin rehearsal. Only the staged B1 binary and cached private pins.
import assert from "node:assert/strict";
import children, { execFileSync, fork, spawn } from "node:child_process";
import { once } from "node:events";
import { closeSync, cpSync, createReadStream, existsSync, mkdirSync, mkdtempSync, openSync,
  readFileSync, readdirSync, realpathSync, rmdirSync, rmSync, writeFileSync } from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { join, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { stageExecutable } from "../src/storage/private-backup-cli.ts";

const scope = { namespace: "main", database: "main" };
const endpoint = store => ["--endpoint", `surrealkv://${store}`, "--ns", "main", "--db", "main", "--log", "none"];
const sql = (bin, path, statement) => JSON.parse(execFileSync(bin,
  ["sql", ...endpoint(path), "--json", "--hide-welcome"],
  { env: { HOME: process.cwd(), TMPDIR: process.cwd() }, input: `${statement}\n`, timeout: 30_000, killSignal: "SIGKILL" }));

// Change a real import just before the separate CLI reads its witness.
// This never mutates the bound source or the checksummed archive.
async function corrupt(statement, operation, refusal) {
  const original = children.spawn;
  let injected = false;
  children.spawn = (bin, args, options) => {
    if (args[0] === "sql") {
      const target = args[2].slice("surrealkv://".length);
      assert.ok(target.startsWith(resolve(".runir-storage/backups/") + "/.offline-") || target === resolve("absent"));
      sql(bin, target, statement);
      injected = true;
    }
    return original(bin, args, options);
  };
  syncBuiltinESMExports();
  try { await assert.rejects(operation(), refusal); assert.ok(injected); }
  finally { children.spawn = original; syncBuiltinESMExports(); }
}

async function underTraffic(cli, runPrivateBackup) {
  const { createApp } = await import("../src/app/server.ts");
  const app = createApp();
  const hook = (route, body) => app.request(`/hooks/${route}`, {
    method: "POST", headers: { authorization: "Bearer synthetic", "content-type": "application/json" },
    body, duplex: "half",
  });
  // Hold a real admission inside body parsing until the first drain times out
  // and a later request succeeds. New arrivals alone can't prolong a drain.
  const entered = Promise.withResolvers(), release = Promise.withResolvers();
  const first = hook("capture", new ReadableStream({
    async pull(controller) {
      entered.resolve();
      await release.promise;
      controller.enqueue(Buffer.from('{"messages":[]}'));
      controller.close();
    },
  }, { highWaterMark: 0 }));
  await Promise.race([entered.promise, first.then(assert.fail)]);
  let done = false, admitted = 0, blocked = 0;
  const pending = runPrivateBackup({ cli, retain: 1 }, 500).finally(() => { done = true; });
  try {
    const traffic = async () => {
      while (!done) {
        const response = await hook("recall", '{"prompt":"Where was the synthetic migration paused?"}');
        if (response.status === 503) blocked++;
        else {
          assert.equal(response.status, 200);
          admitted++;
          release.resolve();
        }
        await delay(100);
      }
    };
    const [{ path, report }] = await Promise.all([pending, traffic()]);
    assert.ok(blocked > 1 && admitted > 1 && report.equivalent && existsSync(join(path, "manifest.json")));
    console.log("PASS: published during continuing hooks", { blocked, admitted, report });
  } finally {
    release.resolve();
    assert.equal((await first).status, 200);
  }
}

async function exercise(action) {
  assert.equal(process.env.RUNIR_PRIVATE_EMBEDDED, "1");
  assert.match(process.cwd(), /\/\.styrir\/tmp\/backup-[\w-]+$/);
  assert.equal(process.cwd(), process.env.HOME);
  assert.equal(process.cwd(), resolve(import.meta.dirname, ".."));
  const { startStorage, runtime } = await import("../src/app/runtime.ts");
  const { runOfflineMaintenance, runPrivateBackup } = await import("../src/app/maintenance.ts");
  const { restoreBackup } = await import("../src/storage/private-backup.ts");
  const cli = resolve("surreal");
  if (action === "refuse") return assert.rejects(startStorage(), /storage_handoff_interrupted/);
  if (action === "legacy" || action === "witness") globalThis.fetch = () => { throw Error("offline"); };
  await startStorage();
  const { db, provider } = runtime;
  provider.embedQuery = async () => Array(provider.dimensions).fill(0.1);
  const check = async () => assert.deepEqual(await db.query("SELECT VALUE n FROM probe:alpha;"), [[123]]);
  try {
    if (action === "witness") return;
    if (action === "prior") {
      // Populated before the optional focus and progress references existed.
      await db.query(`
        DEFINE TABLE project_state SCHEMAFULL;
        DEFINE FIELD user_id ON project_state TYPE string;
        DEFINE FIELD updated_at ON project_state TYPE datetime;
        DEFINE FIELD confidence ON project_state TYPE float;
        DEFINE FIELD version ON project_state TYPE int;
        CREATE project_state:sample SET user_id='fixture', updated_at=time::now(), confidence=0.5f, version=1;
      `);
      return;
    }
    if (action === "legacy") {
      const { qualifyLegacy } = await import("./private-backup-legacy.mjs");
      return await qualifyLegacy({ db, provider, cli, scope });
    }
    if (action === "recover") return await check();
    if (action === "interrupt") {
      // A blocking FIFO, not a timer: the export cannot finish while the
      // supervisor holds back the reader. It outlives the killed owner.
      await db.query("CREATE padding:large SET value = $padding;", { padding: "x".repeat(4194304) });
      return await runOfflineMaintenance(async store => {
        const fd = openSync("export.fifo", "w");
        const exporter = spawn(cli, ["export", ...endpoint(store), "-"], { stdio: ["ignore", fd, "ignore"] });
        closeSync(fd);
        await once(exporter, "exit");
        assert.fail("exporter returned before owner kill");
      }, 5000);
    }
    const backup = () => runPrivateBackup({ cli, retain: 1 }, 5000);
    const binding = JSON.parse(readFileSync(".runir-storage/binding.json", "utf8"));
    const { runDeploymentPreflight, getBootstrapReadinessReport } = await import("../src/app/readiness.ts");
    assert.ok((await runDeploymentPreflight({ db, provider, strict: true })).ready);
    if (action === "traffic") return await underTraffic(cli, runPrivateBackup);
    if (action === "upgrade") {
      const info = "RETURN (INFO FOR TABLE project_state).migrations;";
      const deadline = AbortSignal.timeout(60_000);
      let state;
      do {
        [state] = await db.surreal.query(info);
        if (state.verification) await delay(250, undefined, { signal: deadline });
      } while (state.verification);
      assert.ok(state.guaranteed.includes("focus_memory_id"));
      await db.query("UPDATE project_state:sample SET focus_memory_id='synthetic';");
      const { path, report } = await backup();
      assert.equal(report.equivalent, true);
      await restoreBackup(path, resolve("restored"), { cli, ...scope, binding });
      assert.deepEqual(sql(cli, resolve("restored"), info)[0].guaranteed, state.guaranteed);
      console.log("PASS: upgraded project_state guarantees survive publication and restore", report);
      return;
    }
    if (action === "scale") {
      const { qualifyScale } = await import("./private-backup-scale.mjs");
      return await qualifyScale({ db, provider, cli, binding, scope });
    }
    const { ensurePhase2Schema } = await import("../src/storage/surreal/phase2-store.ts");
    const { upsertMemory } = await import("../src/storage/surreal/memory-crud-store.ts");
    await ensurePhase2Schema(db);
    const vector = [1 / 3, -2, 0.75];
    await upsertMemory(db, "packed", "synthetic", "fixture", vector);
    await db.query("CREATE ONLY probe:alpha SET n = 123;");
    // Inject a write as export starts. It must succeed before settlement
    // but belong only to the next generation, never to this archive.
    const original = children.spawn;
    let live;
    children.spawn = (bin, args, options) => {
      if (args[0] === "export") {
        assert.match(args[2], /\/\.offline-[\w-]+\/snapshot$/);
        assert.ok(db.work.accepting);
        assert.ok(existsSync(".runir-storage/offline-active"));
        live = Promise.all([
          db.query("CREATE ONLY probe:later SET n = 456;"),
          assert.rejects(backup(), /storage_unavailable/),
        ]);
        live.catch(() => {});
      }
      return original(bin, args, options);
    };
    syncBuiltinESMExports();
    const result = await backup().finally(() => {
      children.spawn = original;
      syncBuiltinESMExports();
    });
    assert.ok(live);
    await live;
    assert.deepEqual(await db.query("SELECT VALUE n FROM probe:later;"), [[456]]);
    assert.ok(!existsSync(".runir-storage/offline-active"));
    const { path, ...metrics } = result;
    assert.ok(metrics.downtimeMs < metrics.totalMs && metrics.downtimeMs < 15_000);
    assert.equal(metrics.report.equivalent, true);
    assert.ok(metrics.report.rows >= 2 && metrics.report.indexes > 0);
    assert.equal(getBootstrapReadinessReport().ready, true);
    await check();
    console.log("PASS: exclusive backup through strict readiness (15 s small-fixture budget)", metrics);
    const restore = target => restoreBackup(path, resolve(target), { cli, ...scope, binding });
    await restore("restored");
    const hex = Buffer.from(new Float64Array(vector).buffer).toString("hex");
    assert.deepEqual(sql(cli, resolve("restored"), `SELECT VALUE embedding = b"${hex}" FROM semiote:packed;`), [[true]]);
    assert.deepEqual(sql(cli, resolve("restored"), "SELECT * FROM probe;"), [[{ id: "probe:alpha", n: 123 }]]);
    const impostor = resolve("impostor");
    writeFileSync(impostor, "#!/bin/sh\necho '4.1.0 for macos on aarch64'\n", { mode: 0o700 });
    await assert.rejects(runPrivateBackup({ cli: impostor, retain: 1 }, 5000), /backup_cli_checksum/);
    const wrong = "UPDATE runir_binding:owner SET witness = 'foreign';";
    for (const [statement, refusal] of [[wrong, /restore_witness_mismatch/],
      ["DELETE probe:alpha;", /restore_identity:count_mismatch/],
      ["UPDATE probe:alpha SET n = 456;", /restore_identity:row_mismatch/]]) {
      await corrupt(statement, backup, refusal);
      await check();
      assert.deepEqual(readdirSync(".runir-storage/backups").map(id => resolve(".runir-storage/backups", id)), [path]);
    }
    await corrupt(wrong, () => restore("absent"), /restore_witness_mismatch/);
    assert.ok(!existsSync("absent"));
    await restore("after-failure");
    assert.deepEqual(sql(cli, resolve("after-failure"), "SELECT VALUE n FROM probe:alpha;"), [[123]]);
    console.log("PASS: pin, witness, missing and changed rows, no publication, last-good recovery");
  } finally { await db.close(); }
}

async function rehearse() {
  assert.equal(`${process.platform}-${process.arch}-${process.version}`, "darwin-arm64-v26.15.1");
  const scale = process.argv[3] === "--scale";
  const legacy = process.argv[3] === "--legacy";
  const upgrade = process.argv[3] === "--upgrade";
  const traffic = process.argv[3] === "--traffic";
  assert.ok(scale || legacy || upgrade || traffic || !process.argv[3]);
  mkdirSync(".styrir/tmp", { recursive: true });
  if (scale || legacy) (await import("./private-backup-scale.mjs")).requireSpace(".styrir/tmp");
  const cwd = mkdtempSync(join(realpathSync(".styrir/tmp"), "backup-"));
  const env = { HOME: cwd, TMPDIR: cwd, PATH: process.env.PATH, RUNIR_PRIVATE_EMBEDDED: "1", RUNIR_API_KEY: "synthetic" };
  const run = (action, extra) => fork(resolve(cwd, "scripts/check-private-backup.mjs"), [action], {
    cwd, env: { ...env, ...extra }, execArgv: ["--import", "tsx/esm"],
    // Scale uses cooperative cancellation: don't orphan a CLI and delete its cwd.
    // The fault suite imports seven stores. Its wall clock is separate from
    // the 15 s admission deadline measured above.
    ...(scale || legacy ? {} : { timeout: action === "backup" ? 600_000 : 180_000, killSignal: "SIGKILL" }),
    ...(legacy ? { stdio: [action === "legacy" ? 0 : "ignore", "ignore", "ignore", "ipc"] } : {}),
  });
  const pass = async (action, extra) => {
    const child = run(action, extra);
    if (legacy) child.on("message", metrics => console.log(JSON.stringify(metrics)));
    assert.deepEqual(await once(child, "exit"), [0, null], action);
  };
  try {
    await stageExecutable(resolve(process.argv[2]), cwd, AbortSignal.timeout(30_000));
    cpSync("src", resolve(cwd, "src"), { recursive: true });
    for (const file of ["scripts/check-private-backup.mjs", "scripts/private-restore-identity.mjs"]) cpSync(file, resolve(cwd, file));
    writeFileSync(resolve(cwd, "package.json"), '{"type":"module","private":true}');
    const cache = execFileSync("npm", ["config", "get", "cache"], { encoding: "utf8", stdio: "pipe" }).trim();
    execFileSync("npm", ["install", "--offline", "--cache", cache, "--ignore-scripts", "--no-audit", "--no-fund", "--save-exact",
      "surrealdb@2.2.2", "@surrealdb/node@3.2.0", "@surrealdb/node-native@4.1.0", "typescript@5.9.3", "tslib@2.8.1"], { cwd, env, timeout: 30_000, stdio: "pipe" });
    const fresh = { RUNIR_STORAGE_MODE: "embedded", RUNIR_CONFIRM_FRESH: "1" };
    if (traffic) return await pass("traffic", fresh);
    if (upgrade) {
      await pass("prior", fresh);
      return await pass("upgrade");
    }
    if (scale || legacy) {
      const file = "scripts/private-backup-scale.mjs";
      cpSync(file, resolve(cwd, file));
      if (legacy) {
        for (const file of ["scripts/private-backup-legacy.mjs", "scripts/repair-schema-integrity.surql"]) cpSync(file, resolve(cwd, file));
        const { importLegacy } = await import("./private-backup-legacy.mjs");
        await importLegacy(cwd, process.argv[4], () => pass("witness", fresh));
        return await pass("legacy");
      }
      return await pass("scale", fresh);
    }
    await pass("backup", fresh);
    const fifo = resolve(cwd, "export.fifo");
    execFileSync("mkfifo", [fifo]);
    // Hold a temporary write end so even an early owner failure cannot
    // leave the reader blocked in open(2). Drop it on first exporter bytes.
    let guard = openSync(fifo, "r+");
    const reader = createReadStream(fifo, { fd: openSync(fifo, "r"), highWaterMark: 4096 });
    const owner = run("interrupt");
    const exited = once(owner, "exit");
    try {
      await Promise.race([once(reader, "readable"), exited.then(() => assert.fail("owner exited before export"))]);
      assert.ok(reader.readableLength > 0);
      closeSync(guard);
      guard = undefined;
      assert.ok(owner.kill("SIGKILL"));
      assert.deepEqual(await exited, [null, "SIGKILL"]);
      await pass("refuse");
      let bytes = 0;
      for await (const chunk of reader) bytes += chunk.length;
      assert.ok(bytes > 4194304);
    } finally {
      if (guard !== undefined) closeSync(guard);
      if (owner.exitCode === null && owner.signalCode === null) owner.kill("SIGKILL");
      await exited;
      reader.destroy();
    }
    await pass("refuse");
    // Disposable simulation only. The exporter has closed its only write end.
    rmdirSync(resolve(cwd, ".runir-storage/offline-active"));
    await pass("recover");
    console.log("PASS: restart refused during surviving export and after EOF; explicit fixture recovery");
  } finally { rmSync(cwd, { force: true, recursive: true }); }
}

if (process.send) await exercise(process.argv[2]);
else if (process.argv[3] === "--legacy") {
  process.umask(0o077);
  try { await rehearse(); }
  catch { console.error("Private recovery qualification failed"); process.exitCode = 1; }
} else await rehearse();
