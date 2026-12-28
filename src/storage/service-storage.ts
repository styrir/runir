import { convertVectors, vectorFormat, type VectorFormat } from "./surreal/vector-format.js";
import { CompactWriteIndex, type IndexEffect } from "./surreal/compact-write-index.js";
import { createHash, randomUUID } from "node:crypto";
import { closeSync, constants, fsyncSync, renameSync, fstatSync, lstatSync, mkdirSync, openSync, readdirSync, readFileSync, realpathSync, rmdirSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { z } from "zod";
import { resolveStorageMode } from "./storage-mode.js";
import { SurrealClient } from "./surreal/surreal-client.js";
import { ServiceWork } from "./service-work.js";
import type { Surreal } from "surrealdb";

type Config = ConstructorParameters<typeof SurrealClient>[0];
const binding = z.strictObject({ mode: z.enum(["external", "embedded"]), target: z.string(), witness: z.uuid(), vectors: z.enum(["f64le", "converting"]).optional() });
const inspect = (path: string) => lstatSync(path, { throwIfNoEntry: false });

// A RocksDB CURRENT file identifies a legacy store. Never let a 4.x open
// implicitly convert it. SurrealKV rotates numbered manifests.
export function hasKvStore(store: string) {
  const dir = join(store, "manifest");
  if (!inspect(store)?.isDirectory() || inspect(join(store, "CURRENT")) || !inspect(dir)?.isDirectory()) return false;
  return readdirSync(dir).some(name => /^\d+\.manifest$/.test(name) && inspect(join(dir, name))?.isFile());
}

// A killed service drops its Darwin lock even if an offline child is still
// alive. Check under that lock, before any SurrealKV open. No PID-based recovery.
const handoff = (root: string) => join(root, "offline-active");
function checkHandoff(root: string) {
  if (inspect(handoff(root))) throw Error("storage_handoff_interrupted");
}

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
    return { release, check() {
      const path = inspect(join(root, "owner.lock"));
      if (!held || path?.ino !== stat.ino || path.dev !== stat.dev || path.nlink !== 1) throw Error("unsafe_owner_lock");
    } };
  } catch (error) {
    release();
    throw error;
  }
}

type Binding = z.infer<typeof binding>;

function readBinding(root: string): Binding | null {
  const existing = inspect(root);
  if (!existing) return null;
  const file = join(root, "binding.json");
  try {
    if (!existing.isDirectory() || (existing.mode & 0o077) || existing.uid !== process.getuid?.() || !inspect(file)?.isFile()) throw Error();
    return binding.parse(JSON.parse(readFileSync(file, "utf8")));
  } catch {
    throw new Error("ambiguous_install: restore the original storage directory and binding before retrying");
  }
}

async function checkWitness(db: SurrealClient, witness: string) {
  const [[observed]] = await db.query("SELECT VALUE witness FROM runir_binding:owner;")
    .catch(() => { throw new Error("storage_binding_unconfirmed"); });
  if (observed !== witness) throw new Error("bound_store_missing");
}

async function connect(engine: Surreal, store: string, config: Config) {
  await engine.connect(`surrealkv://${store}?block_cache_capacity=536870912`, { reconnect: false });
  await engine.use({ namespace: config.namespace, database: config.database });
}

type Verify = (candidate: SurrealClient) => Promise<void>;
type Operation<T> = (store: string, resumeAfterSnapshot: () => Promise<void>) => Promise<T>;

/** The service, scheduler and routes retain one guarded client. Only the native
 * session changes. The OS lock belongs to this owner, not to that session. */
class EmbeddedOwner extends SurrealClient {
  override readonly work = new ServiceWork();
  override readonly writeIndex = new CompactWriteIndex();
  private maintenance?: Promise<unknown>;
  private closing?: Promise<void>;
  private engineClosed = false;

  constructor(private readonly pinned: Config, engine: Surreal, private readonly root: string,
    private readonly store: string, private readonly identity: Binding, private readonly fence: ReturnType<typeof lock>) {
    super(pinned, { engine });
  }

  override query<T = unknown>(sql: string, vars?: Record<string, unknown>, effect?: IndexEffect) {
    return this.work.statement(() => this.writeIndex.statement(effect, () => super.query<T>(sql, vars)));
  }

  override queryTransaction(body: string, vars?: Record<string, unknown>, effect?: IndexEffect) {
    return this.work.statement(() => this.writeIndex.statement(effect, () => super.queryTransaction(body, vars)));
  }

  private checkStore(markerInode?: number) {
    this.fence.check();
    if (markerInode === undefined) checkHandoff(this.root);
    else if (inspect(handoff(this.root))?.ino !== markerInode) throw Error("storage_handoff_interrupted");
    const bound = readBinding(this.root);
    if (bound?.mode !== "embedded" || bound.target !== this.identity.target || bound.witness !== this.identity.witness || bound.vectors !== this.identity.vectors ||
        !hasKvStore(this.store)) throw Error("bound_store_missing");
  }

  async offline<T>(operation: Operation<T>, drainMs: number, verify: Verify): Promise<T> {
    if (!this.work.accepting || this.maintenance || this.closing) throw Error("storage_unavailable");
    if (!Number.isInteger(drainMs) || drainMs < 1 || drainMs > 0x7fffffff) throw Error("invalid_drain_timeout");
    const transition = this.transition(operation, drainMs, verify);
    this.maintenance = transition;
    try { return await transition; }
    finally { this.maintenance = undefined; }
  }

  private async transition<T>(operation: Operation<T>, drainMs: number, verify: Verify): Promise<T> {
    try { await this.work.drain(drainMs); }
    catch (error) {
      this.work.accepting = !this.closing;
      throw error;
    }
    this.writeIndex.clear();
    this.checkStore();
    await checkWitness(new SurrealClient(this.pinned, { engine: this.surreal }), this.identity.witness);
    await super.close();
    this.engineClosed = true;
    const marker = handoff(this.root);
    try { mkdirSync(marker, { mode: 0o700 }); }
    catch (error) {
      // No callback was dispatched. Only resume after proving absence; a
      // competing marker or an ambiguous filesystem error must fail closed.
      if ((error as NodeJS.ErrnoException).code !== "EEXIST" && !inspect(marker)) {
        await this.reopen(undefined, verify);
      }
      throw error;
    }
    // Only the trusted snapshot path may yield the store early. Keep the
    // maintenance promise (and OS fence) through publication and cleanup.
    let resumed: Promise<void> | undefined;
    const markerInode = lstatSync(marker).ino;
    const resume = () => resumed ??= this.reopen(markerInode, verify);
    try { return await operation(this.store, resume); }
    finally {
      try { await resume(); }
      finally {
        try {
          if (lstatSync(marker).ino !== markerInode) throw Error("storage_handoff_interrupted");
          rmdirSync(marker);
        } catch (error) {
          this.work.accepting = false;
          throw error;
        }
      }
    }
  }

  private async reopen(markerInode: number | undefined, verify: Verify) {
    // Do not call startup: no fresh install, external fallback or second lock.
    const { privateEngine } = await import("./private-engine.mjs");
    const engine = await privateEngine();
    this.checkStore(markerInode);
    this.surreal = engine;
    this.engineClosed = false;
    await connect(engine, this.store, this.pinned);
    const candidate = Object.assign(new SurrealClient(this.pinned, { engine }), { writeIndex: new CompactWriteIndex() });
    await checkWitness(candidate, this.identity.witness);
    await verify(candidate);
    this.checkStore(markerInode);
    this.work.accepting = !this.closing;
  }

  get handoffInProgress() { return this.maintenance; }

  override close() {
    return this.closing ??= this.shutdown();
  }

  private async shutdown() {
    this.work.accepting = false;
    await this.maintenance?.catch(() => {});
    await this.work.drain();
    this.writeIndex.clear();
    if (!this.engineClosed) await super.close();
    this.fence.release();
  }
}

/** Unavailable after a failed reopen is not an active offline handoff. */
export function pendingHandoff(db: SurrealClient) {
  return db instanceof EmbeddedOwner ? db.handoffInProgress : undefined;
}

export async function maintainEmbeddedStore<T>(db: SurrealClient, operation: Operation<T>, drainMs: number, verify: Verify) {
  if (!(db instanceof EmbeddedOwner)) throw Error("embedded_owner_required");
  return db.offline(operation, drainMs, verify);
}

async function openEmbedded(config: Config, root: string, store: string, fresh: boolean, identity: Binding) {
  const { privateEngine } = await import("./private-engine.mjs");
  const engine = await privateEngine();
  if (fresh) mkdirSync(root, { mode: 0o700 });
  const fence = lock(root);
  try {
    checkHandoff(root);
    // A rollback may have completed while startup waited to acquire ownership.
    if (!fresh) {
      const current = readBinding(root);
      if (current?.mode !== "embedded" || current.target !== identity.target || current.witness !== identity.witness || current.vectors !== identity.vectors ||
          !hasKvStore(store)) throw Error("bound_store_missing");
    }
    await connect(engine, store, config);
    return new EmbeddedOwner({ ...config }, engine, root, store, identity, fence);
  } catch (error) {
    await engine.close();
    fence.release();
    throw error;
  }
}

/** Inspect the home before opening storage. Setup and startup must agree. */
export function planServiceStorage() {
  const env = process.env;
  const explicitMode = env.RUNIR_STORAGE_MODE ?? null;
  if (explicitMode !== null && explicitMode !== "external" && explicitMode !== "embedded") throw new Error("storage_conflict");
  const root = join(realpathSync(homedir()), ".runir-storage");
  const store = join(root, "kv");
  const bound = readBinding(root);
  if (bound?.mode === "external" && inspect(join(root, "migration.json"))) throw Error("storage_migration_interrupted");
  if (inspect(join(root, "rocks"))) throw Error("legacy_store: keep the original engine and migrate an offline export separately");
  const local = inspect(store);
  const qualified = process.platform === "darwin" && process.arch === "arm64" && process.version === "v26.15.1"
    && !env.RUNIR_TEST_NS && !/[^\w./-]/.test(store);
  const legacyExternalConfigured = ["URL", "NS", "DB", "USER", "PASS"].some(key => env[`SURREAL_${key}`] !== undefined);
  const decision = resolveStorageMode({
    explicitMode, binding: bound?.mode ?? null, legacyExternalConfigured,
    confirmedFreshInstall: env.RUNIR_CONFIRM_FRESH === "1",
    freshEmbeddedQualified: qualified,
    priorStore: local ? (bound?.mode === "external" ? "both" : "embedded") : bound?.mode === "external" ? "external" : "none",
  });
  if (decision.status === "stop") {
    if (bound && env.RUNIR_CONFIRM_FRESH === "1") {
      throw Error("storage_conflict: this home is already bound. Rerun npm run setup without --fresh.");
    }
    if (decision.code === "ambiguous_install") {
      throw Error("ambiguous_install: restore existing settings or use npm run setup -- --fresh only for a new home");
    }
    if (decision.code === "embedded_not_qualified") throw Error("embedded_not_qualified: check Node 26.15.1, Apple silicon and home requirements in docs/ops/storage-binding.md");
    if (legacyExternalConfigured || explicitMode === "external" || bound?.mode === "external") {
      throw Error("storage_conflict: external storage is unsupported. Keep the original service version, home and settings. Setup does not migrate data.");
    }
    throw Error(`${decision.code}: check the original storage home and binding`);
  }
  const { mode } = decision;
  if (!qualified) throw Error("embedded_not_qualified: restore the qualified runtime and original home");
  if (local && !hasKvStore(store)) throw new Error("bound_store_missing");
  return { mode, root, store, bound, source: decision.source };
}

/** Service bootstrap only. A partial first installation requires recovery,
 * never another initialization. */
export async function openServiceStorage(config: Config) {
  const { mode, root, store, bound } = planServiceStorage();
  const file = join(root, "binding.json");
  const target = createHash("sha256").update(JSON.stringify([store, config.namespace, config.database])).digest("hex");
  if (bound && bound.target !== target) throw new Error("storage_conflict");
  const witness = bound?.witness ?? randomUUID();
  if (bound && bound.vectors !== "f64le") throw Error("storage_upgrade_required: stop service and run npm run storage:vectors -- binary");
  const identity = { mode, target, witness, vectors: "f64le" as const };
  const db = await openEmbedded(config, root, store, !bound, identity);
  try {
    if (!bound) {
      // No automatic joins: an existing DB witness without its local binding
      // is indistinguishable from lost installation state.
      try {
        await db.queryTransaction("DEFINE TABLE runir_binding SCHEMALESS; CREATE ONLY runir_binding:owner SET witness = $witness;", { witness });
      } catch {
        throw new Error("storage_binding_unconfirmed");
      }
    }
    await checkWitness(db, witness);
    if (!bound) writeFileSync(file, JSON.stringify(identity), { mode: 0o600, flag: "wx", flush: true });
    return db;
  } catch (error) {
    await db.close();
    throw error;
  }
}

export { checkHandoff, lock, readBinding };

// Keep the old strict binding reader out before changing any rows. Publish
// the old binding again only after every row and the schema are arrays.
export async function convertEmbeddedVectors(config: Config, format: VectorFormat) {
  const { root, store, bound } = planServiceStorage();
  if (!bound || bound.mode !== "embedded" || bound.target !== createHash("sha256")
    .update(JSON.stringify([store, config.namespace, config.database])).digest("hex")) throw Error("storage_conflict");
  const db = await openEmbedded(config, root, store, false, bound);
  const publish = (vectors?: Binding["vectors"]) => {
    const temporary = join(root, "binding-" + randomUUID());
    writeFileSync(temporary, JSON.stringify({ ...bound, vectors }), { mode: 0o600, flag: "wx", flush: true });
    renameSync(temporary, join(root, "binding.json"));
    const directory = openSync(root, constants.O_RDONLY);
    try { fsyncSync(directory); } finally { closeSync(directory); }
  };
  try {
    await checkWitness(db, bound.witness);
    const [[info]] = await db.query<{ tables: Record<string, string> }>("INFO FOR DB;");
    if (!info.tables.semiote) {
      publish(format === "binary" ? "f64le" : undefined);
      return 0;
    }
    if (!await vectorFormat(db)) throw Error("missing_embedding_schema");
    publish("converting");
    const count = await convertVectors(db, format);
    publish(format === "binary" ? "f64le" : undefined);
    return count;
  } finally { await db.close(); }
}
