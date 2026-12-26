import { defineConfig } from "vitest/config";

/**
 * Product-repo vitest profile (written by export-styrir-tree.sh).
 * Excludes suites that import forge-only scripts/, harness/, or lab docs artifacts.
 */
export default defineConfig({
  test: {
    environment: "node",
    testTimeout: 60_000,
    hookTimeout: 60_000,
    setupFiles: ["./test/vitest.setup.ts"],
    include: [
      "src/**/*.{test,spec}.{ts,tsx,js,mjs,cjs}",
      "test/**/*.{test,spec}.{ts,tsx,js,mjs,cjs}",
    ],
    exclude: [
      "**/node_modules/**",
      "**/dist/**",
      // Live / optional lanes
      "src/__tests__/turn-by-turn-replay-harness.live.test.ts",
      "src/__tests__/recall-integration.test.ts",
      "test/integration/ryw-overlay-recall.test.ts",
      // Lab-coupled: scripts / harness / lab docs
      "src/__tests__/migrate-user-ids.test.ts",
      "src/__tests__/cross-scenario-bleed-e2e.test.ts",
      "src/__tests__/extract-raw-source-text.test.ts",
      "src/__tests__/extraction-selectivity.test.ts",
      "src/__tests__/memory-query-splitwindow.test.ts",
      "src/__tests__/ranking-profile.test.ts",
      "src/__tests__/session-opener.test.ts",
      // Unsupported clients / packaging surfaces not in product export
      "test/plugin-packaging.test.ts",
      // Python / g004 lab under test/
      "test/**/*.py",
      "test/g004_*.py",
    ],
  },
});
