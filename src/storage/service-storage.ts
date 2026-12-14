import { createHash, randomUUID } from "node:crypto";
import { closeSync, constants, fstatSync, lstatSync, mkdirSync, openSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { z } from "zod";
import { resolveStorageMode } from "./storage-mode.js";
import { SurrealClient } from "./surreal/surreal-client.js";

type Config = ConstructorParameters<typeof SurrealClient>[0];
const binding = z.strictObject({ mode: z.enum(["external", "embedded"]), target: z.string(), witness: z.uuid() });
const inspect = (path: string) => lstatSync(path, { throwIfNoEntry: false });

// Only qualified on Darwin. O_EXLOCK belongs to the open file description, not
// the diagnostic PID: SIGKILL releases it, and we never unlink a stale lock.
function lock(root: string) {
  const flags = constants.O_RDWR | constants.O_CREAT | constants.O_NOFOLLOW | constants.O_NONBLOCK;
  let fd: number;
  try {
    fd = openSync(join(root, "owner.lock"), flags | 0x20, 0o600);
  } catch {
    throw new Error("storage_owner_unavailable");
  }
  let held = true;
  const release = () => {
    if (held) closeSync(fd);
    held = false;
  };
  try {
    const stat = fstatSync(fd);
    if (!stat.isFile() || stat.nlink !== 1) throw new Error("unsafe_owner_lock");
    writeFileSync(fd, `${String(process.pid).padStart(12)}\n`);
    return release;
  } catch (error) {
    release();
    throw error;
  }
}

async function openEmbedded(config: Config, root: string, store: string, fresh: boolean) {
  const { privateEngine } = await import("./private-engine.mjs");
  const engine = await privateEngine();
  if (fresh) mkdirSync(root, { mode: 0o700 });
  const release = lock(root);
  try {
    await engine.connect(`rocksdb://${store}`, { reconnect: false });
    await engine.use({ namespace: config.namespace, database: config.database });
    return new SurrealClient(config, { engine, release });
  } catch (error) {
    await engine.close();
    release();
    throw error;
  }
}

/** Service bootstrap only. A partial first installation requires recovery,
 * never another initialization. The external client still needs no addon. */
export async function openServiceStorage(config: Config) {
  const env = process.env;
  const explicitMode = env.RUNIR_STORAGE_MODE ?? null;
  if (explicitMode !== null && explicitMode !== "external" && explicitMode !== "embedded") throw new Error("storage_conflict");
  const root = join(realpathSync(homedir()), ".runir-storage");
  const store = join(root, "rocks");
  const file = join(root, "binding.json");
  const existing = inspect(root);
  let bound: z.infer<typeof binding> | null = null;
  if (existing) {
    try {
      if (!existing.isDirectory() || (existing.mode & 0o077) || existing.uid !== process.getuid?.() || !inspect(file)?.isFile()) throw Error();
      bound = binding.parse(JSON.parse(readFileSync(file, "utf8")));
    } catch {
      throw new Error("ambiguous_install");
    }
  }
  const local = inspect(store);
  const privateTest = env.RUNIR_PRIVATE_EMBEDDED === "1" && process.platform === "darwin" &&
    process.arch === "arm64" && process.version === "v26.13.1";
  const legacyExternalConfigured = ["URL", "NS", "DB", "USER", "PASS"].some(key => env[`SURREAL_${key}`] !== undefined);
  const decision = resolveStorageMode({
    explicitMode, binding: bound?.mode ?? null, legacyExternalConfigured,
    confirmedFreshInstall: env.RUNIR_CONFIRM_FRESH === "1",
    freshEmbeddedQualified: privateTest && explicitMode === "embedded",
    priorStore: local ? (bound?.mode === "external" ? "both" : "embedded") : bound?.mode === "external" ? "external" : "none",
  });
  if (decision.status === "stop") throw new Error(decision.code);
  const { mode } = decision;
  const embedded = mode === "embedded";
  if (embedded && (!privateTest || env.RUNIR_TEST_NS || /[^\w./-]/.test(store))) throw new Error("embedded_not_qualified");
  if (local && (!local.isDirectory() || !inspect(join(store, "CURRENT"))?.isFile())) throw new Error("bound_store_missing");
  const target = createHash("sha256").update(JSON.stringify([embedded ? store : config.url, config.namespace, config.database])).digest("hex");
  if (bound && bound.target !== target) throw new Error("storage_conflict");
  // Atomic mkdir elects one initializer even across competing modes.
  const db = embedded ? await openEmbedded(config, root, store, !bound) : new SurrealClient(config);
  try {
    const witness = bound?.witness ?? randomUUID();
    if (!bound) {
      if (!embedded) {
        const [[info]] = await db.query<{ tables: Record<string, unknown> }>("INFO FOR DB;");
        if (!info?.tables || Object.hasOwn(info.tables, "runir_binding")) throw new Error("storage_binding_unconfirmed");
        mkdirSync(root, { mode: 0o700 });
      }
      // No automatic joins: an existing DB witness without its local binding
      // is indistinguishable from lost installation state.
      try {
        await db.queryTransaction("DEFINE TABLE runir_binding SCHEMALESS; CREATE ONLY runir_binding:owner SET witness = $witness;", { witness });
      } catch {
        throw new Error("storage_binding_unconfirmed");
      }
    }
    const [[observed]] = await db.query("SELECT VALUE witness FROM runir_binding:owner;")
      .catch(() => { throw new Error("storage_binding_unconfirmed"); });
    if (observed !== witness) throw new Error("bound_store_missing");
    if (!bound) writeFileSync(file, JSON.stringify({ mode, target, witness }), { mode: 0o600, flag: "wx", flush: true });
    return db;
  } catch (error) {
    await db.close();
    throw error;
  }
}
