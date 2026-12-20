import { describe, it, expect } from "vitest";
import { relevanceGateDrops } from "../recall/selection/relevance-gate.js";

/**
 * Unit coverage for the TURN-path top-hit relevance gate (Rúnir-2i8k). The gate returns EMPTY
 * recall when the top hit's POST-RERANK COSINE score is below the floor — so an off-topic query
 * stops injecting the weak top-K tail. The cosine floor is never compared with an RRF or overlay
 * score (uncalibrated scale); with no reranker score only the automatic-hook lexical rule can drop
 * a turn. It never fires for the (retired) opener intent and is OFF at the default floor 0.
 */
const cosineHit = (score: number) => ({ scoreStages: { reranker: { score, threshold: 0 } } });
const rrfHit = (score: number) => ({ scoreStages: { vector: { score, rank: 1 } } }); // no reranker stage

const NORTH_HITS = [
  {
    text: "The North v2 migration is paused because customer A still runs older client 3.2, which requires the legacy XML payload that v2 removes.",
    tags: ["speaker:user", "project:north", "subject:customer-a", "blocker", "migration:north-v2"],
  },
  {
    text: "Owner correction for North: customer A upgraded to client 4.1 in staging only; production remains on older client 3.2.",
    tags: ["speaker:user", "project:north", "subject:customer-a", "update", "supersedes_prior", "staging-only"],
  },
];

describe("relevanceGateDrops (Rúnir-2i8k)", () => {
  it("is OFF at the default floor 0 — never drops, even a weak top hit", () => {
    expect(relevanceGateDrops(cosineHit(0.1), 0, "turn")).toBe(false);
    expect(
      relevanceGateDrops(cosineHit(0.6458), 0, "unknown_mixed", {
        callerKind: "auto_hook",
        prompt: "Rename the local helper variable `tmp` to `formatted` inside north/fmt.ts.",
        selected: NORTH_HITS,
        projectKey: "project:north",
      }),
    ).toBe(false);
  });

  it("DROPS when the top rerank-cosine score is below the floor (off-topic query)", () => {
    expect(relevanceGateDrops(cosineHit(0.47), 0.55, "turn")).toBe(true);
    // Mid-band cosine with zero non-project topical overlap on automatic hook turns (P6, README typo, same-project unrelated)
    expect(
      relevanceGateDrops(cosineHit(0.6458), 0.55, "unknown_mixed", {
        callerKind: "auto_hook",
        prompt: "Rename the local helper variable `tmp` to `formatted` inside north/fmt.ts.",
        selected: NORTH_HITS,
        projectKey: "project:north",
        requestedPath: "/workspace/north",
      }),
    ).toBe(true);
    expect(
      relevanceGateDrops(cosineHit(0.5832), 0.55, "unknown_mixed", {
        callerKind: "auto_hook",
        prompt: "Fix the typo in README formatting.",
        selected: NORTH_HITS,
        projectKey: "project:north",
      }),
    ).toBe(true);
    expect(
      relevanceGateDrops(cosineHit(0.61), 0.55, "unknown_mixed", {
        callerKind: "auto_hook",
        prompt: "Sort helper imports alphabetically in north/fmt.ts.",
        selected: NORTH_HITS,
        projectKey: "project:north",
      }),
    ).toBe(true);
    // 3+ char alphanumeric acronyms must not truncate to 2-char prefixes (b2b != b2c)
    expect(
      relevanceGateDrops(cosineHit(0.62), 0.55, "unknown_mixed", {
        callerKind: "auto_hook",
        prompt: "Refactor b2c button spacing.",
        selected: [{ text: "Frozen b2b contract pricing terms.", tags: ["project:north"] }],
        projectKey: "project:north",
      }),
    ).toBe(true);
  });

  it("KEEPS when the top rerank-cosine score clears the floor (strong primary)", () => {
    expect(relevanceGateDrops(cosineHit(0.99), 0.55, "turn")).toBe(false);
    // Deliberate caller (/memory/think) is NEVER dropped by the automatic-hook mid-band lexical gate,
    // even for a mid-band no-stem-overlap paraphrase (below 0.70)
    expect(
      relevanceGateDrops(cosineHit(0.64), 0.55, "unknown_mixed", {
        callerKind: "deliberate",
        prompt: "Why did we hold off on shipping?",
        selected: NORTH_HITS,
        projectKey: "project:north",
      }),
    ).toBe(false);
    // Mid-band relevant queries with non-project topical overlap (including silent-e / -ies stems and 2-char v2)
    expect(
      relevanceGateDrops(cosineHit(0.6843), 0.55, "unknown_mixed", {
        callerKind: "auto_hook",
        prompt: "Can we resume the North migration in production?",
        selected: NORTH_HITS,
        projectKey: "project:north",
      }),
    ).toBe(false);
    expect(
      relevanceGateDrops(cosineHit(0.64), 0.55, "decision", {
        callerKind: "auto_hook",
        prompt: "Why did we pause North?",
        selected: NORTH_HITS,
        projectKey: "project:north",
      }),
    ).toBe(false);
    expect(
      relevanceGateDrops(cosineHit(0.62), 0.55, "unknown_mixed", {
        callerKind: "auto_hook",
        prompt: "Is North v2 safe to ship?",
        selected: NORTH_HITS,
        projectKey: "project:north",
      }),
    ).toBe(false);
    expect(
      relevanceGateDrops(cosineHit(0.63), 0.55, "unknown_mixed", {
        callerKind: "auto_hook",
        prompt: "Can we retry this write?",
        selected: [{ text: "Rejected unconditional retries for batch writes.", tags: ["project:north"] }],
        projectKey: "project:north",
      }),
    ).toBe(false);
    expect(
      relevanceGateDrops(cosineHit(0.62), 0.55, "unknown_mixed", {
        callerKind: "auto_hook",
        prompt: "What is blocking the migration?",
        selected: NORTH_HITS,
        requestedPath: "/workspace/north-migration",
      }),
    ).toBe(false);
    expect(
      relevanceGateDrops(cosineHit(0.604), 0.55, "unknown_mixed", {
        callerKind: "auto_hook",
        prompt: "Are there any customer blockers holding up the release?",
        selected: NORTH_HITS,
        projectKey: "project:north",
      }),
    ).toBe(false);
    expect(
      relevanceGateDrops(cosineHit(0.6227), 0.55, "unknown_mixed", {
        callerKind: "auto_hook",
        prompt: "What version is staging on vs prod?",
        selected: NORTH_HITS,
        projectKey: "project:north",
      }),
    ).toBe(false);
    // Known lexical-overlap boundary (documented, no fixture-specific domain-noun stop list):
    // a same-project prompt sharing a genuine hit noun ("client") clears the general lexical check
    expect(
      relevanceGateDrops(cosineHit(0.62), 0.55, "unknown_mixed", {
        callerKind: "auto_hook",
        prompt: "Rename the client variable inside north/fmt.ts.",
        selected: NORTH_HITS,
        projectKey: "project:north",
      }),
    ).toBe(false);
    // Strong pure-semantic match (>= 0.70) or explicit continuity/status intent stays kept even without lexical overlap
    expect(
      relevanceGateDrops(cosineHit(0.7144), 0.55, "unknown_mixed", {
        callerKind: "auto_hook",
        prompt: "Why did we hold off on shipping?",
        selected: NORTH_HITS,
        projectKey: "project:north",
      }),
    ).toBe(false);
    expect(
      relevanceGateDrops(cosineHit(0.59), 0.55, "current_status", {
        callerKind: "auto_hook",
        prompt: "What are we working on right now?",
        selected: NORTH_HITS,
        projectKey: "project:north",
      }),
    ).toBe(false);
  });

  it("treats score == floor as KEEP (strictly-below drops)", () => {
    expect(relevanceGateDrops(cosineHit(0.55), 0.55, "turn")).toBe(false);
  });

  it("NEVER fires on the RRF fallback — a hit with no reranker stage is not gated", () => {
    // Even a low RRF score must NOT be gated: the floor is calibrated on the cosine scale only.
    expect(relevanceGateDrops(rrfHit(0.01), 0.55, "turn")).toBe(false);
  });

  it("drops an automatic-hook turn with no reranker score when the prompt shares no topical word with any selected memory", () => {
    const unrelated = {
      callerKind: "auto_hook" as const,
      prompt: "Rename the local helper variable `tmp` to `formatted` inside north/fmt.ts.",
      selected: NORTH_HITS,
      projectKey: "project:north",
    };
    expect(relevanceGateDrops(rrfHit(0.049), 0.55, "turn", unrelated)).toBe(true);
    // A read-your-writes overlay hit carries a constant score and no stages at all.
    expect(relevanceGateDrops({}, 0.55, "turn", unrelated)).toBe(true);
    // Accepted cost: with no reranker score, a related paraphrase that shares no topical word is dropped too.
    expect(relevanceGateDrops(rrfHit(0.049), 0.55, "turn", { ...unrelated, prompt: "Why did we hold off on shipping?" })).toBe(true);
  });

  it("keeps every other unscored turn: a related prompt, a deliberate search, a continuity request, the floor off", () => {
    const hook = { callerKind: "auto_hook" as const, selected: NORTH_HITS, projectKey: "project:north" };
    const unrelated = "Rename the local helper variable `tmp` to `formatted` inside north/fmt.ts.";
    expect(relevanceGateDrops(rrfHit(0.049), 0.55, "turn", { ...hook, prompt: "Why did we pause the North migration?" })).toBe(false);
    expect(relevanceGateDrops(rrfHit(0.049), 0.55, "turn", { ...hook, prompt: "Which client does customer A run in production?" })).toBe(false);
    expect(relevanceGateDrops(rrfHit(0.049), 0.55, "turn", { ...hook, callerKind: "deliberate", prompt: unrelated })).toBe(false);
    expect(relevanceGateDrops(rrfHit(0.049), 0.55, "current_status", { ...hook, prompt: "What are we working on right now?" })).toBe(false);
    expect(relevanceGateDrops(rrfHit(0.049), 0, "turn", { ...hook, prompt: unrelated })).toBe(false);
    expect(relevanceGateDrops(rrfHit(0.049), 0.55, "session_opener", { ...hook, prompt: unrelated })).toBe(false);
  });

  it("EXCLUDES the (retired) opener intent — never gates session_opener", () => {
    expect(relevanceGateDrops(cosineHit(0.1), 0.55, "session_opener")).toBe(false);
  });

  it("returns false when there is no top hit (empty selection)", () => {
    expect(relevanceGateDrops(undefined, 0.55, "turn")).toBe(false);
  });

  it("ignores a non-positive floor (defensive)", () => {
    expect(relevanceGateDrops(cosineHit(0.1), -1, "turn")).toBe(false);
  });
});
