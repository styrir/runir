import { describe, it, expect } from "vitest";

// The fast lane skips both probes. The slow lane requires both containers.
const SLOW_LANE_ENABLED = process.env.RUNIR_TEST_SLOW_LANE === "1";
const SURREAL_URL = process.env.RUNIR_TEST_SURREAL_URL ?? "http://127.0.0.1:18000";
const OLLAMA_URL = process.env.RUNIR_TEST_OLLAMA_URL ?? "http://127.0.0.1:21434";

async function reachable(url: string, timeoutMs = 1500): Promise<boolean> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const res = await fetch(url, { signal: controller.signal });
    return res.ok;
  } catch {
    return false;
  } finally {
    clearTimeout(timer);
  }
}

describe.skipIf(!SLOW_LANE_ENABLED)("test:ci:slow containerized deps", () => {
  it("SurrealDB container responds on /health", async () => {
    const ok = await reachable(`${SURREAL_URL}/health`);
    expect(ok).toBe(true);
  });

  it("Ollama container responds on /api/tags", async () => {
    const ok = await reachable(`${OLLAMA_URL}/api/tags`);
    expect(ok).toBe(true);
  });
});
