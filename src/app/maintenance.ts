import { isAbsolute, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { maintainEmbeddedStore, pendingHandoff } from "../storage/service-storage.js";
import { runDeploymentPreflight, setBootstrapReadinessReport } from "./readiness.js";
import { backupClosedStore } from "../storage/private-backup.js";
import { cfg, db, provider, recentWrites } from "./runtime.js";

/** Private owner handoff. The trusted operation must settle only after its
 * offline users (including any child processes) have exited. */
export function runOfflineMaintenance<T>(operation: (store: string) => Promise<T>, drainMs: number): Promise<T> {
  return handoff(store => {
    recentWrites.clear();
    return operation(store);
  }, drainMs);
}

function handoff<T>(operation: (store: string, resumeAfterSnapshot: () => Promise<void>) => Promise<T>, drainMs: number): Promise<T> {
  return maintainEmbeddedStore(db, operation, drainMs, async (candidate) => {
    const report = await runDeploymentPreflight({ db: candidate, provider, strict: true });
    if (!report.ready) throw Error("storage_not_ready");
    setBootstrapReadinessReport(report);
  });
}

/** Shared by the private schedule and isolated one-shot rehearsals. */
export async function runPrivateBackup(options: { cli: string; retain: number; signal?: AbortSignal; timeoutMs?: number }, drainMs: number) {
  const began = performance.now();
  let start = began;
  const attempt = () => handoff(async (store, resume) => {
    const closed = performance.now();
    const { namespace, database } = cfg.surrealdb;
    let finished = 0, ready = 0;
    const backup = await backupClosedStore(store, { ...options, namespace, database,
      resumeAfterSnapshot: async () => {
        finished = performance.now();
        await resume();
        ready = performance.now();
      },
    });
    return { ...backup, drainCloseMs: closed - start, offlineMs: finished - closed,
      reopenReadyMs: ready - finished, downtimeMs: ready - start, totalMs: performance.now() - began };
  }, drainMs);
  try { return await attempt(); }
  catch (error) {
    // A drain timeout reopens admission before the engine closes. Give the
    // admitted work a window to finish with service available, then try once.
    if (!(error instanceof Error) || error.message !== "storage_drain_timeout") throw error;
    await delay(drainMs, undefined, { signal: options.signal });
    start = performance.now();
    return attempt();
  }
}

/** Call after strict startup admission has returned. A tick must not own an
 * admission itself: the handoff would then wait for its own completion. */
export function startPrivateBackupScheduler(ready: boolean) {
  const work = db.work;
  if (!ready || !db.embedded || !work?.accepting) return;
  const { RUNIR_PRIVATE_BACKUP_CLI: cli, RUNIR_PRIVATE_BACKUP_INTERVAL_MS: interval,
    RUNIR_PRIVATE_BACKUP_RETAIN: copies } = process.env;
  if (cli === undefined && interval === undefined && copies === undefined) return;
  const period = Number(interval);
  const retain = Number(copies);
  // In particular, Node coerces overflowing delays to a one-millisecond timer.
  if (!cli || !isAbsolute(cli) || resolve(cli) !== cli ||
      !interval || !/^[1-9]\d*$/.test(interval) || period < 60_000 || period > 0x7fffffff ||
      !copies || !/^[1-9]\d*$/.test(copies) || !Number.isSafeInteger(retain)) {
    console.warn("runir-service: invalid private backup configuration; schedule disabled");
    return;
  }

  let active: AbortController | undefined;
  let stopped = false;
  const stop = () => {
    stopped = true;
    clearInterval(timer);
    active?.abort();
  };
  const timer = setInterval(async () => {
    if (stopped || active || pendingHandoff(db)) return;
    if (!work.accepting) return stop();
    active = new AbortController();
    try {
      await runPrivateBackup({ cli, retain, signal: active.signal }, 30_000);
    } catch {
      // Neither paths nor provider, filesystem or exporter diagnostics are safe.
      if (!stopped) console.warn(work.accepting ? "runir-service: private backup failed" :
        "runir-service: private backup failed; storage unavailable; schedule stopped");
    } finally {
      active = undefined;
      if (!work.accepting) stop();
    }
  }, period);
  timer.unref();
  return stop;
}
