import { AsyncLocalStorage } from "node:async_hooks";

// A request or job owns its admission across awaits. A timer inheriting its
// async context does not inherit perpetual permission to start new work.
type Admission = { owner: ServiceWork; pending: number; done: () => void };
const current = new AsyncLocalStorage<Admission>();

/** Keep an admitted job alive past an early response or a lost timeout race.
 * Outside embedded service work this returns the original promise unchanged. */
export function retainWork<T>(promise: Promise<T>): Promise<T> {
  const admission = current.getStore();
  if (admission?.pending) {
    admission.pending++;
    void promise.then(admission.done, admission.done);
  }
  return promise;
}

export class ServiceWork {
  private active = 0;
  private idle?: () => void;
  accepting = true;

  /** Independent entry points (including timer ticks) always need admission. */
  async run<T>(job: () => Promise<T>): Promise<T> {
    if (!this.accepting) throw new Error("storage_unavailable");
    const admission: Admission = {
      owner: this, pending: 1,
      done: () => {
        if (--admission.pending > 0) return;
        if (--this.active === 0) this.idle?.();
      },
    };
    this.active++;
    try { return await current.run(admission, job); }
    finally { admission.done(); }
  }

  /** Count even a detached query; admitted jobs may finish between statements. */
  async statement<T>(execute: () => Promise<T>): Promise<T> {
    const admission = current.getStore();
    if (admission?.owner !== this) return this.run(execute);
    if (!admission.pending) throw new Error("storage_unavailable");
    return retainWork(execute());
  }

  /** One lifecycle transition at a time. A timeout never cancels admitted work. */
  async drain(timeoutMs?: number): Promise<void> {
    this.accepting = false;
    if (!this.active) return;
    const started = performance.now();
    const timeout = () => new Error("storage_drain_timeout");
    let timer: NodeJS.Timeout | undefined;
    try {
      await new Promise<void>((resolve, reject) => {
        this.idle = resolve;
        if (timeoutMs !== undefined) timer = setTimeout(() => reject(timeout()), timeoutMs);
      });
      // A busy event loop can dispatch the last completion before an overdue timer.
      if (timeoutMs !== undefined && performance.now() - started >= timeoutMs) throw timeout();
    } finally {
      clearTimeout(timer);
      this.idle = undefined;
    }
  }
}
