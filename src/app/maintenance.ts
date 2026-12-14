import { maintainEmbeddedStore } from "../storage/service-storage.js";
import { runDeploymentPreflight, setBootstrapReadinessReport } from "./readiness.js";
import { db, provider } from "./runtime.js";

/** Private owner handoff. The trusted operation must settle only after its
 * offline users (including any child processes) have exited. */
export function runOfflineMaintenance<T>(operation: (store: string) => Promise<T>, drainMs: number): Promise<T> {
  return maintainEmbeddedStore(db, operation, drainMs, async (candidate) => {
    const report = await runDeploymentPreflight({ db: candidate, provider, strict: true });
    if (!report.ready) throw Error("storage_not_ready");
    setBootstrapReadinessReport(report);
  });
}
