import { AsyncLocalStorage } from "node:async_hooks";
import { createHash, randomUUID } from "node:crypto";
import { EventEmitter } from "node:events";
import { setTimeout as delay } from "node:timers/promises";
import { closeSync, mkdirSync, mkdtempSync, readdirSync, realpathSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { bootstrap, registerShutdownHandlers } from "../app/server.js";
import { db, noiseBank, cfg } from "../app/runtime.js";
import { runDeploymentPreflight } from "../app/readiness.js";
import { runOfflineMaintenance, startPrivateBackupScheduler } from "../app/maintenance.js";
import { planServiceStorage } from "../storage/service-storage.js";
import { retainWork } from "../storage/service-work.js";
import { backupClosedStore } from "../storage/private-backup.js";
import { runCli } from "../storage/private-backup-cli.js";

// Exercise the real service, owner, admission and signal handlers, without a
// native engine, Darwin lock, network listener, provider or installed home.
let home: string;
const witness = randomUUID();
const engine = { connect: vi.fn(), use: vi.fn(), query: async () => [[witness]], close: vi.fn() };
vi.mock("node:os", async load => ({ ...await load<typeof import("node:os")>(), homedir: () => home }));
vi.mock("node:fs", async load => {
  const fs = await load<typeof import("node:fs")>();
  return { ...fs, openSync: (file: string, flags: number, mode: number) =>
    fs.openSync(file, file === join(home, ".runir-storage/owner.lock") ? "w+" : flags, mode), closeSync: vi.fn(fs.closeSync) };
});
vi.mock("../storage/private-engine.mjs", () => ({ privateEngine: async () => engine }));
vi.mock("node:timers/promises", { spy: true });
vi.mock("../storage/private-backup.js", { spy: true });
vi.mock("../storage/private-backup-cli.js", async load => ({
  ...await load<typeof import("../storage/private-backup-cli.js")>(),
  stageExecutable: async () => "/synthetic/cli",
  runCli: vi.fn(async () => "4.1.0 for macos on aarch64"),
}));
vi.mock("../app/readiness.js", () => ({ runDeploymentPreflight: vi.fn(), setBootstrapReadinessReport: vi.fn() }));
vi.mock("../app/routes/hooks/index.js", () => ({ registerHookRoutes: vi.fn() }));
vi.mock("../capture/continuity/salience-schema.js", () => ({ ensureSalienceSchema: vi.fn() }));
vi.mock("../capture/continuity/salience-prototypes.js", () => ({ deriveCentroids: vi.fn(), upsertSeedPrototypes: vi.fn() }));
vi.mock("@hono/node-server", () => ({ serve: () => Object.assign(new EventEmitter(), { close: vi.fn() }) }));

const ready = { ready: true, checks: [], checkedAt: "synthetic" };
const signals = new EventEmitter();
const exit = vi.fn();
const backup = vi.mocked(backupClosedStore);
let tick: () => Promise<void>;
let inTimer: ReturnType<typeof AsyncLocalStorage.snapshot>;
const timer = { unref: vi.fn() };

beforeEach(() => {
  vi.clearAllMocks();
  home = mkdtempSync(join(realpathSync(tmpdir()), "schedule-"));
  const root = join(home, ".runir-storage");
  const store = join(root, "kv");
  mkdirSync(store, { recursive: true, mode: 0o700 });
  mkdirSync(join(store, "manifest"));
  writeFileSync(join(store, "manifest/0.manifest"), "fixture");
  const target = createHash("sha256").update(JSON.stringify([store, cfg.surrealdb.namespace, cfg.surrealdb.database])).digest("hex");
  writeFileSync(join(root, "binding.json"), JSON.stringify({ mode: "embedded", witness, target, vectors: "f64le" }), { mode: 0o600 });
  vi.stubGlobal("process", Object.create(process, Object.getOwnPropertyDescriptors({
    platform: "darwin", arch: "arm64", version: "v26.15.1", on: signals.on.bind(signals), exit,
    env: { RUNIR_PRIVATE_EMBEDDED: "1", RUNIR_PRIVATE_BACKUP_INTERVAL_MS: "60000",
      RUNIR_PRIVATE_BACKUP_CLI: "/synthetic/cli", RUNIR_PRIVATE_BACKUP_RETAIN: "2" },
  })));
  vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
  vi.stubGlobal("setInterval", vi.fn((fn: () => Promise<void>, ms: number) => {
    expect(ms).toBe(60_000);
    inTimer = AsyncLocalStorage.snapshot();
    tick = () => inTimer(fn);
    return timer;
  }));
  vi.spyOn(globalThis, "clearInterval").mockImplementation(() => {});
  vi.spyOn(noiseBank, "init").mockResolvedValue();
  vi.mocked(runDeploymentPreflight).mockResolvedValue(ready);
  vi.spyOn(console, "warn").mockImplementation(() => {});
  registerShutdownHandlers();
});

afterEach(async () => {
  signals.removeAllListeners();
  if (db.work) await db.close();
  vi.restoreAllMocks();
  vi.useRealTimers();
  vi.unstubAllGlobals();
  rmSync(home, { recursive: true, force: true });
});

async function expectStoppedBeforeExport() {
  await tick();
  expect(vi.mocked(runCli).mock.calls.map(([, args]) => args[0])).toEqual(["version"]);
  expect(readdirSync(join(home, ".runir-storage/backups"))).toEqual([]);
  await expect(db.query("RETURN 1")).rejects.toThrow("storage_unavailable");
  expect(clearInterval).toHaveBeenCalledWith(timer);
  const attempts = backup.mock.calls.length;
  await tick();
  expect(backup).toHaveBeenCalledTimes(attempts);
}

it("schedules outside startup admission and stops after failed strict reopen", async () => {
  for (const value of ["v26.13.1", "v26.15.0", "v26.15.2"]) {
    Object.defineProperty(process, "version", { value });
    expect(planServiceStorage).toThrow("embedded_not_qualified");
  }
  Object.defineProperty(process, "version", { value: "v26.15.1" });
  expect(planServiceStorage().mode).toBe("embedded");
  // The deferred external client has no owner, even with a complete opt-in.
  expect(startPrivateBackupScheduler(true)).toBeUndefined();
  vi.mocked(runDeploymentPreflight).mockImplementationOnce(async () => {
    expect(setInterval).not.toHaveBeenCalled();
    return ready;
  });
  await bootstrap();
  expect(setInterval).toHaveBeenCalledTimes(1);
  expect(backup).not.toHaveBeenCalled();
  await expect(inTimer(() => db.query("RETURN 1"))).resolves.toEqual([[witness]]);
  expect(startPrivateBackupScheduler(false)).toBeUndefined();
  process.env.RUNIR_PRIVATE_BACKUP_INTERVAL_MS = "2147483648";
  expect(startPrivateBackupScheduler(true)).toBeUndefined();
  delete process.env.RUNIR_PRIVATE_BACKUP_INTERVAL_MS;
  delete process.env.RUNIR_PRIVATE_BACKUP_CLI;
  delete process.env.RUNIR_PRIVATE_BACKUP_RETAIN;
  expect(startPrivateBackupScheduler(true)).toBeUndefined();
  expect(setInterval).toHaveBeenCalledTimes(1);

  const retained = Promise.withResolvers<void>();
  let stale: () => Promise<unknown>;
  await db.work!.run(async () => {
    retainWork(retained.promise);
    const context = AsyncLocalStorage.snapshot();
    stale = () => context(() => db.query("RETURN 1"));
  });
  const grace = Promise.withResolvers<void>();
  vi.mocked(delay).mockReturnValueOnce(grace.promise);
  const blocked = tick();
  try {
    await vi.advanceTimersByTimeAsync(30_000);
    expect(db.work!.accepting).toBe(true);
    grace.resolve();
    await vi.advanceTimersByTimeAsync(0);
    expect(db.work!.accepting).toBe(false);
    await vi.advanceTimersByTimeAsync(30_000);
    await blocked;
    expect(engine.close).not.toHaveBeenCalled();
    expect(db.work!.accepting).toBe(true);
  } finally { retained.resolve(); }
  await retained.promise;
  await expect(stale!()).rejects.toThrow("storage_unavailable");
  await runOfflineMaintenance(async () => { await tick(); }, 5000);
  expect(backup).not.toHaveBeenCalled();
  expect(clearInterval).not.toHaveBeenCalledWith(timer);

  backup.mockRejectedValueOnce(Error("secret exporter output"));
  await tick();
  expect(db.work!.accepting).toBe(true);
  expect(console.warn).toHaveBeenLastCalledWith("runir-service: private backup failed");
  vi.mocked(runDeploymentPreflight).mockRejectedValueOnce(Error("secret provider output"));
  await expectStoppedBeforeExport();
  expect(backup).toHaveBeenCalledTimes(2);
  expect(db.work!.accepting).toBe(false);
  expect(JSON.stringify(vi.mocked(console.warn).mock.calls)).not.toContain("secret");
  const hung = Promise.withResolvers<void>();
  engine.close.mockReturnValueOnce(hung.promise);
  try {
    signals.emit("SIGINT");
    await vi.advanceTimersByTimeAsync(5000);
    expect(exit).toHaveBeenCalledWith(1);
  } finally {
    hung.resolve();
    await vi.advanceTimersByTimeAsync(0);
  }
});

it("stops before export if the offline marker is replaced during strict reopen", async () => {
  await bootstrap();
  const marker = join(home, ".runir-storage/offline-active");
  vi.mocked(runDeploymentPreflight).mockImplementationOnce(async () => {
    renameSync(marker, marker + ".original");
    mkdirSync(marker, { mode: 0o700 });
    return ready;
  });
  await expectStoppedBeforeExport();
  expect(readdirSync(marker)).toEqual([]);
});

it("cancels a scheduled export but holds the fence and exit until settlement", async () => {
  await bootstrap();
  const entered = Promise.withResolvers<AbortSignal>();
  const reaped = Promise.withResolvers<void>();
  backup.mockImplementationOnce(async (_, options) => {
    entered.resolve(options.signal!);
    await reaped.promise;
    throw Error("aborted");
  });
  const pending = tick();
  const signal = await entered.promise;
  try {
    expect(backup.mock.calls[0][1]).toMatchObject({ cli: "/synthetic/cli", retain: 2 });
    await tick();
    expect(backup).toHaveBeenCalledTimes(1);
    signals.emit("SIGTERM");
    expect(signal.aborted).toBe(true);
    expect(clearInterval).toHaveBeenCalledWith(timer);
    await tick();
    await vi.advanceTimersByTimeAsync(6000);
    expect(closeSync).not.toHaveBeenCalled();
    expect(exit).not.toHaveBeenCalled();
  } finally {
    reaped.resolve();
    await pending;
    await vi.advanceTimersByTimeAsync(0);
  }
  expect(backup).toHaveBeenCalledTimes(1);
  expect(closeSync).toHaveBeenCalledTimes(1);
  expect(exit).toHaveBeenCalledExactlyOnceWith(0);
});
