// Private Darwin rehearsal. Operates on a dedicated, stopped local main/main
// installation only. No endpoint discovery, server control or automatic switch.
import { createHash } from "node:crypto";
import { closeSync, constants, fstatSync, lstatSync, openSync, realpathSync } from "node:fs";
import { mkdtemp, open, readFile, readdir, rename, rm, unlink, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import { checkHandoff, hasKvStore, lock, readBinding } from "../src/storage/service-storage.ts";
import { directory, regular, snapshot, syncDirectory } from "../src/storage/private-backup.ts";
import { digest } from "../src/storage/private-backup-cli.ts";
import { privateEngine } from "../src/storage/private-engine.mjs";
import { SurrealClient } from "../src/storage/surreal/surreal-client.ts";
import { runDeploymentPreflight } from "../src/app/readiness.ts";
import { resolveEmbeddingProvider } from "../src/shared/config.ts";
import { verifyRestoreIdentity } from "./private-restore-identity.mjs";

const scope = { namespace: "main", database: "main" };
const hash = value => createHash("sha256").update(JSON.stringify(value)).digest("hex");
const target = path => hash([path, scope.namespace, scope.database]);
const inspect = path => lstatSync(path, { throwIfNoEntry: false });
const signal = new AbortController().signal;
function requireState(ok) { if (!ok) throw Error("migration_refused"); }

// Check the SurrealKV lock using Darwin O_EXLOCK. Never open the
// original through the engine, which would itself change the WAL and logs.
function offline(path) {
  const file = join(path, "LOCK");
  const fd = openSync(file, constants.O_RDWR | constants.O_NOFOLLOW | constants.O_NONBLOCK | 0x20);
  const check = () => {
    const stat = fstatSync(fd), current = inspect(file);
    requireState(stat.isFile() && stat.nlink === 1 && stat.uid === process.getuid() &&
      current?.ino === stat.ino && current.dev === stat.dev);
  };
  return { check, release: () => closeSync(fd) };
}

// Any change, even opening SurrealKV for maintenance, ends automatic rollback.
async function seal(path, flush = false) {
  const entries = [];
  for (const name of (await readdir(path)).sort()) {
    const file = join(path, name);
    if (inspect(file).isDirectory()) {
      await directory(file, false);
      entries.push([name, await seal(file, flush)]);
    } else {
      await regular(file, false);
      entries.push([name, await digest(file, signal)]);
      if (flush) {
        const handle = await open(file, "r");
        try { await handle.sync(); } finally { await handle.close(); }
      }
    }
  }
  if (flush) await syncDirectory(path);
  return hash(entries);
}

async function verify(frozen, next, witness) {
  const a = await privateEngine(), b = await privateEngine();
  try {
    for (const [engine, path] of [[a, frozen], [b, next]]) {
      await engine.connect("surrealkv://" + path, { reconnect: false });
      await engine.use(scope);
      const [root, ns] = await engine.query("INFO FOR ROOT; INFO FOR NS;");
      requireState(Object.keys(root.namespaces).join() === "main" && Object.keys(ns.databases).join() === "main");
      const [[observed]] = await engine.query("SELECT VALUE witness FROM runir_binding:owner");
      requireState(observed === witness);
    }
    const db = new SurrealClient({ ...scope, url: "", username: "", password: "" }, { engine: b });
    const ready = await runDeploymentPreflight({ db, provider: resolveEmbeddingProvider(), strict: true });
    requireState(ready.ready);
    return { ...await verifyRestoreIdentity(a, b), checks: ready.checks.length };
  } finally { try { await b.close(); } finally { await a.close(); } }
}

async function run(action, source, url, ...extra) {
  requireState(process.platform === "darwin" && process.arch === "arm64" && process.version === "v26.13.1" &&
    process.env.RUNIR_PRIVATE_EMBEDDED === "1" && !process.env.RUNIR_CONFIRM_FRESH &&
    !extra.length && ["migrate", "rollback"].includes(action) &&
    /^https?:\/\/(localhost|127\.0\.0\.1):\d{1,5}$/.test(url) && new URL(url).port);
  requireState(!Object.keys(process.env).some(k => k.startsWith("SURREAL_") || k === "RUNIR_STORAGE_MODE" || k === "RUNIR_TEST_NS"));
  const root = join(realpathSync(homedir()), ".runir-storage");
  const file = join(root, "binding.json"), store = join(root, "kv"), journal = join(root, "migration.json");
  await directory(root);
  await directory(source);
  requireState(!source.startsWith(root + "/") && !root.startsWith(source + "/") && source !== root);
  requireState(hasKvStore(source) && !inspect(join(root, "rocks")));
  const owner = lock(root);
  let external, embedded, work;
  try {
    checkHandoff(root);
    external = offline(source);
    external.check();
    const bound = readBinding(root);
    requireState(bound && await regular(file) < 4096);
    const raw = await readFile(file, "utf8");
    const prior = { mode: "external", target: target(url), witness: bound.witness };
    const next = { mode: "embedded", target: target(store), witness: bound.witness };
    const check = () => {
      owner.check();
      external.check();
      embedded?.check();
      checkHandoff(root);
      requireState(hash(readBinding(root)) === hash(bound));
    };
    work = await mkdtemp(join(root, ".migrate-"));
    const publish = async (name, data) => {
      const tmp = join(work, "publish");
      await writeFile(tmp, data, { mode: 0o600, flag: "wx", flush: true });
      check();
      await rename(tmp, name);
      await syncDirectory(root);
    };
    const original = await seal(source);
    if (action === "rollback") {
      requireState(await regular(journal) < 8192);
      const saved = JSON.parse(await readFile(journal, "utf8"));
      requireState(saved.path === hash(source) && saved.source === original &&
        hash(JSON.parse(saved.binding)) === hash(prior) &&
        (hash(bound) === hash(next) || raw === saved.binding));
      if (inspect(store)) {
        await directory(store);
        embedded = offline(store);
        requireState(await seal(store) === saved.candidate);
      } else requireState(raw === saved.binding);
      check();
      if (bound.mode === "embedded") await publish(file, saved.binding);
      if (embedded) await rename(store, join(work, "retired"));
      await syncDirectory(root);
      await unlink(journal);
      await syncDirectory(root);
      return { mode: "external" };
    }
    requireState(hash(bound) === hash(prior) && !inspect(store) && !inspect(journal));
    const frozen = join(work, "frozen"), candidate = join(work, "candidate");
    await snapshot(source, frozen, signal);
    await snapshot(frozen, candidate, signal);
    const report = await verify(frozen, candidate, bound.witness);
    await rm(frozen, { recursive: true });
    const saved = { binding: raw, path: hash(source), source: original, candidate: await seal(candidate, true) };
    requireState(await seal(source) === original && !inspect(store) && !inspect(journal));
    // The durable journal precedes either rename. A crash with the old
    // binding blocks startup until rollback finishes both halves.
    await publish(journal, JSON.stringify(saved));
    await rename(candidate, store);
    await syncDirectory(root);
    embedded = offline(store);
    requireState(await seal(store) === saved.candidate);
    await publish(file, JSON.stringify(next));
    return { mode: "embedded", ...report };
  } finally {
    embedded?.release();
    external?.release();
    owner.release();
    if (work) await rm(work, { recursive: true, force: true });
  }
}

process.umask(0o077);
try { console.log(JSON.stringify(await run(...process.argv.slice(2)))); }
catch { console.error("migration_refused: preserve both stores and inspect the binding and journal"); process.exitCode = 1; }
