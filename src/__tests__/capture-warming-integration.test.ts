import { describe, it, expect } from "vitest";
import { selectWarmingCandidates, type WarmingFact } from "../capture/continuity/project-state-warming.js";

describe("capture warming integration", () => {
  it("produces warming candidates from typical capture output", () => {
    const capturedFacts: WarmingFact[] = [
      {
        text: "Implementing incremental capture with watermark for Codex hooks",
        category: "events",
        confidence: 0.88,
        outcome: "create",
        timestamp: new Date().toISOString(),
      },
      {
        text: "SurrealDB supports vector search with KNN index",
        category: "entities",
        confidence: 0.92,
        outcome: "create",
        timestamp: new Date().toISOString(),
      },
    ];

    const result = selectWarmingCandidates(capturedFacts);
    expect(result).not.toBeNull();
    expect(result!.currentFocus).toContain("incremental capture");
    expect(result!.latestProgress).toBeUndefined();
  });

  it("includes supersede outcomes in warming", () => {
    const capturedFacts: WarmingFact[] = [
      {
        text: "switched from Ollama to Nomic API for cloud embeddings",
        category: "cases",
        confidence: 0.90,
        outcome: "supersede",
        timestamp: new Date().toISOString(),
      },
    ];

    const result = selectWarmingCandidates(capturedFacts);
    expect(result).not.toBeNull();
    expect(result!.currentFocus).toContain("switched from Ollama");
  });
});
