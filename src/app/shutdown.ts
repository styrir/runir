/**
 * Graceful shutdown for the local service.
 *
 * The old SIGTERM/SIGINT handlers closed the DB but NEVER closed the HTTP
 * server, so the process kept the listening socket open and lingered until
 * launchd's SIGKILL — which, combined with the Volta-shim fork, is how a
 * restart could leave an orphan squatting :7700. This stops accepting
 * connections, releases the port, and exits promptly so launchd can restart
 * cleanly, with a force-exit backstop if close hangs.
 *
 * Dependency-injected so it is unit-testable without booting the app;
 * registerShutdownHandlers (server.ts) wires the real server handle, db.close,
 * consolidation stopper, and process.exit.
 */
export interface ShutdownDeps {
  server?: { close: (cb?: (err?: Error) => void) => void };
  stopConsolidation?: () => void;
  closeDb: () => unknown | Promise<unknown>;
  exit: (code: number) => void;
  log?: (msg: string) => void;
  /** Force-exit if graceful close hasn't completed within this window. */
  timeoutMs?: number;
  stopBackups?: () => void;
  handoff?: Promise<unknown>;
}

export async function performGracefulShutdown(signal: string, deps: ShutdownDeps): Promise<void> {
  deps.log?.(`runir-service: ${signal} received, shutting down`);
  try { deps.stopBackups?.(); } catch { /* best-effort */ }
  try { deps.stopConsolidation?.(); } catch { /* best-effort */ }
  try { deps.server?.close(); } catch { /* best-effort */ }

  // Start owner close synchronously to keep admission closed. It holds the
  // fence until the handoff settles, including child exit on cancellation.
  const closing = (async () => {
    try { await deps.closeDb(); } catch { /* best-effort */ }
  })();
  // Never force exit under an offline user. Restore the normal backstop once
  // safe, including when a failed reopen has left admission closed.
  if (deps.handoff) await deps.handoff.catch(() => {});
  const forceExit = setTimeout(() => {
    deps.log?.("runir-service: shutdown timed out, forcing exit");
    deps.exit(1);
  }, deps.timeoutMs ?? 5000);
  // Don't let the backstop timer keep the event loop alive on its own.
  forceExit?.unref?.();

  await closing;

  clearTimeout(forceExit);
  deps.exit(0);
}
