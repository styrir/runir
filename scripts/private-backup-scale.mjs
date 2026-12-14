// Opt-in only, called by check-private-backup.mjs in its disposable child.
import assert from "node:assert/strict";
import { readdirSync, statfsSync } from "node:fs";
import { resolve } from "node:path";
import { verifyRestoreIdentity } from "./private-restore-identity.mjs";

const GiB = 2 ** 30;
const targetMs = 60_000;
const rows = 16_384;

function available(root) {
  const { bavail, bsize } = statfsSync(root);
  return bavail * bsize / GiB;
}

export function requireSpace(root) {
  if (!(available(root) >= 55)) throw Error("scale_requires_55_GiB_free");
}

// Cancel a real handoff after its first pair of payload pages. Keep
// the SDK interception in this isolated process, out of the service API.
async function interrupt(run, path, signal) {
  const { Surreal } = await import("surrealdb");
  const { query, close, connect } = Surreal.prototype;
  const readers = new Set();
  const closed = new Set();
  const cancel = new AbortController();
  let requested, pages = 0, closedAtReopen;
  Surreal.prototype.close = async function (...args) {
    const result = await close.apply(this, args);
    if (readers.has(this)) closed.add(this);
    return result;
  };
  Surreal.prototype.connect = function (...args) {
    if (requested) closedAtReopen ??= closed.size;
    return connect.apply(this, args);
  };
  Surreal.prototype.query = function (sql, vars) {
    const pending = query.call(this, sql, vars);
    if (vars?.table !== "scale_payload" || !vars.limit) return pending;
    readers.add(this);
    if (++pages !== 2) return pending;
    return Promise.resolve(pending).then(result => {
      requested = performance.now();
      cancel.abort();
      return result;
    });
  };
  const start = performance.now();
  try {
    await assert.rejects(run(AbortSignal.any([signal, cancel.signal])), { name: "AbortError" });
  } finally { Object.assign(Surreal.prototype, { query, close, connect }); }
  const ready = performance.now();
  signal.throwIfAborted();
  assert.ok(requested);
  console.log({ abortedTotalMs: ready - start, abortToReadyMs: ready - requested, pages, closedAtReopen });
  assert.equal(pages, 2);
  assert.equal(closedAtReopen, 2);
  const root = ".runir-storage/backups";
  assert.deepEqual(readdirSync(root).map(id => resolve(root, id)), [path]);
  return ready - start;
}

async function checkRestore({ cli, scope, binding, provider }, path, report, signal) {
  const { restoreBackup } = await import("../src/storage/private-backup.ts");
  const { privateEngine } = await import("../src/storage/private-engine.mjs");
  const { SurrealClient } = await import("../src/storage/surreal/surreal-client.ts");
  const { runDeploymentPreflight } = await import("../src/app/readiness.ts");
  const { cfg } = await import("../src/app/runtime.ts");
  const target = resolve("restored");
  const start = performance.now();
  await restoreBackup(path, target, { cli, ...scope, binding, signal });
  const imported = performance.now();
  const source = await privateEngine();
  try {
    const restored = await privateEngine();
    try {
      for (const [engine, store] of [[source, resolve(".runir-storage/rocks")], [restored, target]]) {
        await engine.connect(`rocksdb://${store}`, { reconnect: false });
        await engine.use(scope);
      }
      assert.deepEqual(await verifyRestoreIdentity(source, restored, 128, signal), report);
      const verified = performance.now();
      const db = new SurrealClient(cfg.surrealdb, { engine: restored });
      const result = await runDeploymentPreflight({ db, provider, strict: true });
      assert.ok(result.ready);
      console.log({ restoreMs: imported - start, openCompareMs: verified - imported,
        strictReadyMs: performance.now() - verified, checks: result.checks.length });
    } finally { await restored.close(); }
  } finally { await source.close(); }
}

export async function qualifyScale(context) {
  assert.ok(process.send && process.cwd() === process.env.HOME && process.cwd() === resolve(import.meta.dirname, ".."));
  assert.match(process.cwd(), /\/\.styrir\/tmp\/backup-[\w-]+$/);
  const { db, cli } = context;
  const { runPrivateBackup } = await import("../src/app/maintenance.ts");
  const { getBootstrapReadinessReport } = await import("../src/app/readiness.ts");
  requireSpace(".");
  const disk = new AbortController();
  const signal = AbortSignal.any([disk.signal, AbortSignal.timeout(900_000)]);
  let minFreeGiB = available(".");
  function sample() {
    try {
      minFreeGiB = Math.min(minFreeGiB, available("."));
      if (!(minFreeGiB > 43)) disk.abort(Error("scale_disk_reserve"));
    } catch (error) { disk.abort(error); }
  }
  const monitor = setInterval(sample, 250);
  try {
    console.log({ targetMs, rows, initialFreeGiB: minFreeGiB });
    const start = performance.now();
    const text = "0123456789abcdef".repeat(8192);
    for (let first = 0; first < rows; first += 32) {
      sample();
      signal.throwIfAborted();
      const batch = Array.from({ length: 32 }, (_, i) => ({ id: first + i, text }));
      await db.query("INSERT INTO scale_payload $batch RETURN NONE;", { batch });
    }
    const check = async () => assert.deepEqual(await db.query("SELECT count() AS n FROM scale_payload GROUP ALL;"), [[{ n: rows }]]);
    await check();
    console.log({ generatedMs: performance.now() - start });
    const run = signal => runPrivateBackup({ cli, retain: 1, signal }, 5000);
    // Time both an empty backup directory and actual retirement of a large
    // generation: retention reads the old dump again while admission is shut.
    async function publish(phase) {
      const { path, ...metrics } = await run(signal);
      console.log({ phase, ...metrics, withinTarget: metrics.totalMs <= targetMs });
      assert.ok(metrics.bytes > 2 * GiB && metrics.report.equivalent && metrics.report.rows >= rows);
      assert.ok(getBootstrapReadinessReport().ready);
      await check();
      return { path, ...metrics };
    }
    const first = await publish("initial");
    const rotated = await publish("rotation");
    assert.notEqual(rotated.path, first.path);
    const interruptedMs = await interrupt(run, rotated.path, signal);
    assert.ok(getBootstrapReadinessReport().ready);
    await check();
    await db.close();
    await checkRestore(context, rotated.path, rotated.report, signal);
    sample();
    signal.throwIfAborted();
    // Collect the recovery evidence even on an overrun, but fail the gate.
    assert.ok(Math.max(first.totalMs, rotated.totalMs, interruptedMs) <= targetMs, "downtime_over_budget");
  } finally {
    clearInterval(monitor);
    console.log({ minFreeGiB, ownerMaxRssKiB: process.resourceUsage().maxRSS });
  }
}
