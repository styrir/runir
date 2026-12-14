import { createHash } from "node:crypto";
import { constants } from "node:fs";
import { copyFile, lstat, mkdir, mkdtemp, open, readdir, readFile, realpath, rename, rm, rmdir, unlink, writeFile } from "node:fs/promises";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";
import { hasKvStore } from "./service-storage.js";
import { z } from "zod";
import { digest, runCli, stageExecutable, type Invocation } from "./private-backup-cli.js";

const hex = z.string().regex(/^[0-9a-f]{64}$/);
const binding = z.strictObject({ mode: z.literal("embedded"), target: hex, witness: z.uuid() });
const manifest = z.strictObject({
  format: z.literal(1), generation: z.int().positive(), binding,
  namespace: z.string(), database: z.string(), sha256: hex, bytes: z.int().positive(),
});
const artifact = /^runir-(\d{16})-[0-9a-f]{64}$/;
const sha = (text: string) => createHash("sha256").update(text).digest("hex");
const dump = (dir: string) => join(dir, "data.surql");
const metadata = (dir: string) => join(dir, "manifest.json");

interface Options {
  cli: string;
  namespace: string;
  database: string;
  signal?: AbortSignal;
  timeoutMs?: number;
}

type Identity = Pick<Options, "namespace" | "database"> & { binding: z.infer<typeof binding> };

async function directory(path: string, privateMode = true) {
  const stat = await lstat(path);
  if (!isAbsolute(path) || resolve(path) !== path || /[^\w./-]/.test(path) || await realpath(path) !== path ||
      !stat.isDirectory() || stat.uid !== process.getuid?.() || (privateMode && (stat.mode & 0o077))) {
    throw Error("unsafe_backup_directory");
  }
}

async function regular(path: string, privateMode = true) {
  const stat = await lstat(path);
  if (!stat.isFile() || stat.nlink !== 1 || stat.uid !== process.getuid?.() || (privateMode && (stat.mode & 0o077))) {
    throw Error("unsafe_backup_file");
  }
  return stat.size;
}

async function json(path: string) {
  if (await regular(path) > 4096) throw Error("invalid_backup_metadata");
  return JSON.parse(await readFile(path, "utf8"));
}

async function syncDirectory(path: string) {
  const fd = await open(path, "r");
  try { await fd.sync(); } finally { await fd.close(); }
}

function name(m: z.infer<typeof manifest>) {
  return `runir-${String(m.generation).padStart(16, "0")}-${sha(JSON.stringify(m))}`;
}

// Only a complete, exact two-file artifact for this installation counts toward
// retention. A damaged, foreign or unrecognized entry is not ours to delete.
async function verify(dir: string, expected: Identity, signal: AbortSignal, id = basename(dir)) {
  await directory(dir);
  if (!artifact.test(id) || (await readdir(dir)).length !== 2) throw Error("invalid_backup_layout");
  if (await regular(metadata(dir)) > 4096) throw Error("invalid_backup_metadata");
  const raw = await readFile(metadata(dir), "utf8");
  const m = manifest.parse(JSON.parse(raw));
  if (JSON.stringify(m) !== raw || name(m) !== id || m.binding.target !== expected.binding.target || m.binding.witness !== expected.binding.witness ||
      m.namespace !== expected.namespace || m.database !== expected.database ||
      await regular(dump(dir)) !== m.bytes || await digest(dump(dir), signal) !== m.sha256) {
    throw Error("backup_integrity_failed");
  }
  return m;
}

async function withCli<T>(root: string, options: Options, operation: (cli: Invocation) => Promise<T>) {
  if (![options.namespace, options.database].every(s => /^\w[\w-]{0,127}$/.test(s))) throw Error("invalid_backup_scope");
  const deadline = AbortSignal.timeout(options.timeoutMs ?? 3_600_000);
  const signal = options.signal ? AbortSignal.any([options.signal, deadline]) : deadline;
  signal.throwIfAborted();
  const cwd = await mkdtemp(join(root, ".offline-"));
  try {
    const cli = await stageExecutable(options.cli, cwd, signal);
    const invocation = { cli, cwd, signal };
    if (await runCli(invocation, ["version"]) !== "4.1.0 for macos on aarch64") throw Error("backup_cli_version");
    return await operation(invocation);
  } finally { await rm(cwd, { force: true, recursive: true }); }
}

function args(store: string, { namespace, database }: Identity) {
  return ["--endpoint", `surrealkv://${store}`, "--ns", namespace, "--db", database, "--log", "none"];
}

async function importNew(cli: Invocation, file: string, store: string, identity: Identity) {
  if (resolve(store) !== store || /[^\w./-]/.test(store)) throw Error("unsafe_restore_path");
  await directory(dirname(store));
  // The exclusive mkdir is outside cleanup: never remove a pre-existing store.
  await mkdir(store, { mode: 0o700 });
  try {
    const endpoint = args(store, identity);
    await runCli(cli, ["import", ...endpoint, file]);
    if (!hasKvStore(store)) throw Error("bound_store_missing");
    const result = await runCli(cli, ["sql", ...endpoint, "--json", "--hide-welcome"]);
    if (result !== JSON.stringify([[identity.binding.witness]])) throw Error("restore_witness_mismatch");
  } catch (error) {
    await rm(store, { force: true, recursive: true });
    throw error;
  }
}

// No bootstrap or migrations on either side of the comparison. Settle
// both native closes before deleting trial files or reopening the service.
async function compareTrial(store: string, trial: string, identity: Identity, signal: AbortSignal) {
  const { verifyRestoreIdentity } = await import("../../scripts/private-restore-identity.mjs");
  const { privateEngine } = await import("./private-engine.mjs");
  const openStore = async (path: string) => {
    const engine = await privateEngine();
    try {
      await engine.connect(`surrealkv://${path}`, { reconnect: false });
      await engine.use({ namespace: identity.namespace, database: identity.database });
      return engine;
    } catch {
      await engine.close();
      throw Error("backup_identity_open_failed");
    }
  };
  const source = await openStore(store);
  try {
    const restored = await openStore(trial);
    try { return await verifyRestoreIdentity(source, restored, undefined, signal); }
    finally { await restored.close(); }
  } finally { await source.close(); }
}

// Only closed local SurrealKV directories. Reject links and special files rather
// than copying data outside the owner. Never hard-link mutable engine files.
async function snapshot(source: string, target: string, signal: AbortSignal) {
  await mkdir(target, { mode: 0o700 });
  for (const entry of await readdir(source)) {
    signal.throwIfAborted();
    const from = join(source, entry), to = join(target, entry);
    if ((await lstat(from)).isDirectory()) {
      await directory(from, false);
      await snapshot(from, to, signal);
      continue;
    }
    const size = await regular(from, false);
    await copyFile(from, to, constants.COPYFILE_EXCL | constants.COPYFILE_FICLONE);
    if (await regular(to, false) !== size || await digest(from, signal) !== await digest(to, signal)) {
      throw Error("snapshot_integrity_failed");
    }
  }
}

/** Internal only. The maintenance owner supplies its closed SurrealKV path and
 * keeps the exclusive OS fence through settlement. No live-store discovery. */
export async function backupClosedStore(store: string, options: Options & { retain: number; resumeAfterSnapshot?: () => Promise<void> }) {
  const began = performance.now();
  const { namespace, database, retain } = options;
  if (!Number.isSafeInteger(retain) || retain < 1) throw Error("invalid_backup_retention");
  const root = dirname(store);
  await directory(root);
  await directory(store, false);
  if (!hasKvStore(store)) throw Error("bound_store_missing");
  const bound = binding.parse(await json(join(root, "binding.json")));
  if (bound.target !== sha(JSON.stringify([store, namespace, database]))) throw Error("backup_binding_mismatch");
  const identity = { namespace, database, binding: bound };
  const backups = join(root, "backups");
  await mkdir(backups, { mode: 0o700 }).catch(error => { if (error.code !== "EEXIST") throw error; });
  await directory(backups);
  await syncDirectory(root);
  const result = await withCli(backups, options, async cli => {
    let source = store;
    if (options.resumeAfterSnapshot) {
      source = join(cli.cwd, "snapshot");
      await snapshot(store, source, cli.signal);
      await options.resumeAfterSnapshot();
      cli.signal.throwIfAborted();
    }
    const prior = (await readdir(backups)).filter(id => artifact.test(id)).sort().reverse();
    const generation = prior.length ? Number(artifact.exec(prior[0])![1]) + 1 : 1;
    const staging = join(cli.cwd, "pending");
    await mkdir(staging, { mode: 0o700 });
    const start = performance.now();
    const sha256 = await runCli(cli, ["export", ...args(source, identity), "-"], dump(staging));
    const exported = performance.now();
    const m = manifest.parse({ format: 1, generation, ...identity, sha256, bytes: await regular(dump(staging)) });
    await writeFile(metadata(staging), JSON.stringify(m), { mode: 0o600, flag: "wx", flush: true });
    await verify(staging, identity, cli.signal, name(m));
    const verified = performance.now();
    const trial = join(cli.cwd, "trial");
    await importNew(cli, dump(staging), trial, identity);
    const imported = performance.now();
    cli.signal.throwIfAborted();
    const report = await compareTrial(source, trial, identity, cli.signal);
    const compared = performance.now();
    await syncDirectory(staging);
    const path = join(backups, name(m));
    cli.signal.throwIfAborted();
    await rename(staging, path);
    await syncDirectory(backups);
    // Publish durably before retiring any older generation. Never recursively
    // delete an existing directory, even if it looks like one of our backups.
    let kept = 1;
    for (const id of prior) {
      const old = join(backups, id);
      try { await verify(old, identity, cli.signal); } catch { cli.signal.throwIfAborted(); continue; }
      if (++kept <= retain) continue;
      cli.signal.throwIfAborted();
      await unlink(dump(old));
      await unlink(metadata(old));
      await rmdir(old);
    }
    const published = performance.now();
    return { published, backup: { path, bytes: m.bytes, report, preparationMs: start - began, exportMs: exported - start,
      verificationMs: verified - exported, trialImportMs: imported - verified, identityMs: compared - imported,
      publicationMs: published - compared } };
  });
  return { ...result.backup, cleanupMs: performance.now() - result.published };
}

/** Supply an independently trusted binding, not one read from the archive.
 * Restores SurrealKV only; no service startup, rebinding or in-place cutover. */
export async function restoreBackup(path: string, destination: string, options: Options & Identity) {
  const identity = { namespace: options.namespace, database: options.database, binding: binding.parse(options.binding) };
  const parent = dirname(destination);
  await directory(parent);
  return withCli(parent, options, async cli => {
    const m = await verify(path, identity, cli.signal);
    // Import the bytes we verified, not a path that rotation could replace.
    const file = dump(cli.cwd);
    await copyFile(dump(path), file, constants.COPYFILE_EXCL | constants.COPYFILE_FICLONE);
    if (await digest(file, cli.signal) !== m.sha256) throw Error("backup_integrity_failed");
    await importNew(cli, file, destination, identity);
  });
}

export { directory, regular, snapshot, syncDirectory };
