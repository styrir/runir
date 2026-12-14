import { expect, it } from "vitest";
import { createContextDiagnostics } from "../context-diagnostics.js";

it("aggregates context events without admitting caller content or dynamic labels", () => {
  const metrics = createContextDiagnostics();
  const canary = "private-query-7bf5";
  const event = {
    operation: "assemble", outcome: "ok", elapsedMs: 100, truncated: true,
    text: canary, path: "/" + canary, userId: canary, queryHash: canary,
    error: new Error(canary), token: canary, [canary]: canary,
  } as const;
  metrics.observe(event);
  const first = metrics.snapshot();
  for (const bad of [
    { operation: canary }, { outcome: "__proto__" }, { outcome: "constructor" },
    { elapsedMs: -1 }, { elapsedMs: Infinity }, { elapsedMs: NaN }, { truncated: canary },
  ]) {
    // Simulate malformed observations crossing a JS boundary.
    metrics.observe({ ...event, ...bad } as unknown as typeof event);
  }
  expect(metrics.snapshot()).toEqual(first);
  expect(JSON.stringify(first)).not.toContain(canary);
  for (const elapsedMs of [0, 101, 500, 501, 2000, 2001]) {
    metrics.observe({ operation: "deliver", outcome: "denied", elapsedMs, truncated: false });
  }
  expect(metrics.snapshot()).toEqual({
    operations: { assemble: 1, deliver: 6 },
    outcomes: { ok: 1, empty: 0, denied: 6, unavailable: 0, invalid: 0 },
    latencyMs: { upTo100: 2, upTo500: 2, upTo2000: 2, over2000: 1 },
    truncations: 1,
  });
  expect(first.operations.deliver).toBe(0);
});
