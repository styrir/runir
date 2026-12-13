import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  applyHexisToHits,
  hasHexisSignal,
  normalizeHexis,
} from "../hexis/runtime-hexis.js";
import type { SearchHit } from "../domain/memory/types.js";

const SIX_SCALAR_FIELDS = [
  "preHexisScore",
  "postHexisScore",
  "poolRank",
  "boundaryGap",
  "gateValue",
  "hexisMode",
] as const;

function makeHexis() {
  return normalizeHexis({
    userId: "u1",
    hint: {
      label: "bypass taxonomy frame",
      goals: ["recall stabilization"],
      topicBias: { recall: 1 },
    },
  });
}

function makeHits(n: number, baseScore = 1.0, gap = 0.1): SearchHit[] {
  return Array.from({ length: n }, (_, i) => ({
    id: `hit-${i}`,
    text: i === 0 ? "recall stabilization note" : `generic note ${i}`,
    score: baseScore - i * gap,
  }));
}

function assertAudit(hits: SearchHit[], result: SearchHit[]) {
  expect(result.map(hit => hit.id)).toEqual(hits.map(hit => hit.id));
  for (const hit of result) {
    for (const field of SIX_SCALAR_FIELDS) {
      expect(hit[field], field + " on " + hit.id).toBeTypeOf("number");
    }
    for (const [key, value] of Object.entries(hit)) {
      if (typeof value === "string") expect(["id", "text", "hexisId"]).toContain(key);
    }
  }
}

function assertBoosted(result: SearchHit[], mode: 0 | 3 | 4) {
  const matching = result.find(hit => hit.id === "hit-0")!;
  expect(matching.hexisMode).toBe(mode);
  expect(matching.postHexisScore).toBeGreaterThan(matching.preHexisScore!);
  for (const hit of result.filter(hit => hit.hexisMode === mode)) {
    expect(hit.gateValue).toBeGreaterThan(0);
    expect(hit.gateValue).toBeLessThanOrEqual(1);
    expect(hit.scoreStages?.hexis).toBeDefined();
  }
}

function assertUnboosted(result: SearchHit[], mode: 1 | 2 | 5) {
  for (const hit of result) {
    expect(hit.hexisMode).toBe(mode);
    expect(hit.postHexisScore).toBe(hit.preHexisScore);
    expect(hit.gateValue).toBe(0);
    expect(hit.scoreStages?.hexis).toBeUndefined();
  }
}

describe("hexis bypass taxonomy", () => {
  beforeEach(() => {
    vi.stubEnv("HEXIS_DISABLE_GATE", undefined);
    vi.stubEnv("HEXIS_DISABLE_CALIB", undefined);
  });

  afterEach(() => {
    vi.unstubAllEnvs();
  });

  describe("mode 0 — normal (gate>0, signal present, no env disable)", () => {
    it("emits all six scalar audit fields on every hit", () => {
      // At this gap some hits fall outside the reorder window.
      const hits = makeHits(10, 1.0, 0.001);
      assertAudit(hits, applyHexisToHits(hits, makeHexis(), { gateEpsilon: 0.001 }));
    });

    it("postHexisScore = preHexisScore + boost (boost > 0 for matching hit)", () => {
      const hits = makeHits(10, 1.0, 0.0005);
      const result = applyHexisToHits(hits, makeHexis(), { gateEpsilon: 0.001 });
      assertAudit(hits, result);
      assertBoosted(result, 0);
    });
  });

  describe("mode 1 — lane-bypass (laneLambda=0)", () => {
    it("hexisMode is 1 on every hit", () => {
      const hits = makeHits(10, 1.0, 0.0005);
      const result = applyHexisToHits(hits, makeHexis(), { laneLambda: 0, gateEpsilon: 0.001 });
      assertAudit(hits, result);
      assertUnboosted(result, 1);
      for (const hit of result) expect(hit.laneLambda).toBe(0);
    });
  });

  describe("mode 2 — gate-closed (gap ≥ 4·eps)", () => {
    it("postHexisScore equals preHexisScore (no boost)", () => {
      const hits = makeHits(10, 1.0, 0.01);
      const result = applyHexisToHits(hits, makeHexis(), { gateEpsilon: 0.001 });
      assertAudit(hits, result);
      assertUnboosted(result, 2);
    });
  });

  describe("mode 3 — HEXIS_DISABLE_GATE=1", () => {
    it("gateValue is 1 (env-forced) on admissible hits", () => {
      vi.stubEnv("HEXIS_DISABLE_GATE", "1");
      const hits = makeHits(10, 1.0, 0.01);
      const result = applyHexisToHits(hits, makeHexis(), { gateEpsilon: 0.001 });
      assertAudit(hits, result);
      assertBoosted(result, 3);
      for (const hit of result) expect(hit.gateValue).toBe(1);
    });
  });

  describe("mode 4 — HEXIS_DISABLE_CALIB=1", () => {
    it("postHexisScore > preHexisScore for matching hits (calib=identity, boost still applied)", () => {
      vi.stubEnv("HEXIS_DISABLE_CALIB", "1");
      const hits = makeHits(10, 1.0, 0.0005);
      const result = applyHexisToHits(hits, makeHexis(), { gateEpsilon: 0.001 });
      assertAudit(hits, result);
      assertBoosted(result, 4);
    });
  });

  describe("mode 5 — no signal (hexis null or hasHexisSignal=false)", () => {
    it("hexisMode is 5 on all hits", () => {
      const hits = makeHits(5);
      const result = applyHexisToHits(hits, null);
      assertAudit(hits, result);
      assertUnboosted(result, 5);
      for (const hit of result) expect(hit.boundaryGap).toBe(0);
    });

    it("emits all six scalar audit fields when hasHexisSignal is false", () => {
      const emptyHexis = normalizeHexis({ userId: "u1" });
      expect(hasHexisSignal(emptyHexis)).toBe(false);
      const hits = makeHits(5);
      const result = applyHexisToHits(hits, emptyHexis);
      assertAudit(hits, result);
      assertUnboosted(result, 5);
    });
  });
});
