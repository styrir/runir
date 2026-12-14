import { maintainEmbeddedStore } from "../storage/service-storage.js";
import { runDeploymentPreflight, setBootstrapReadinessReport } from "./readiness.js";
import { backupClosedStore } from "../storage/private-backup.js";
import { cfg, db, provider } from "./runtime.js";

/** Private owner handoff. The trusted operation must settle only after its
 * offline users (including any child processes) have exited. */
export function runOfflineMaintenance<T>(operation: (store: string) => Promise<T>, drainMs: number): Promise<T> {
  return maintainEmbeddedStore(db, operation, drainMs, async (candidate) => {
    const report = await runDeploymentPreflight({ db: candidate, provider, strict: true });
    if (!report.ready) throw Error("storage_not_ready");
    setBootstrapReadinessReport(report);
  });
}

/** Private one-shot operation. Not registered with a timer, route or CLI. */
export async function runPrivateBackup(options: { cli: string; retain: number; signal?: AbortSignal; timeoutMs?: number }, drainMs: number) {
  const start = performance.now();
  const result = await runOfflineMaintenance(async store => {
    const closed = performance.now();
    const { namespace, database } = cfg.surrealdb;
    const backup = await backupClosedStore(store, { ...options, namespace, database });
    return { backup, closed, finished: performance.now() };
  }, drainMs);
  const ready = performance.now();
  return { ...result.backup, drainCloseMs: result.closed - start, offlineMs: result.finished - result.closed,
    reopenReadyMs: ready - result.finished, totalMs: ready - start };
}
