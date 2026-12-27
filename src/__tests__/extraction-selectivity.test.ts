import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";
import { extractMemories } from "../capture/extraction/capture.js";
import type { RawExtractedFact } from "../domain/memory/types.js";

// ---------------------------------------------------------------------------
// Mocked-LLM gate test: extractMemories with a synthetic LLM response
//
// The per-category threshold gate lives at capture.ts:452-458.
// END-TO-END prompt+threshold behavior (whether the LLM actually emits the
// right categories) is verified by the 6-scenario regression matrix at smoke time
// (harness/scenarios/families/10-explanation-vs-fact/).
// ---------------------------------------------------------------------------

const MIXED_RAW_FACTS: RawExtractedFact[] = [
  // PASS: 0.72 >= max(0.7, 0.7) for preferences
  { l2: "User prefers TypeScript with strict mode", category: "preferences", confidence: 0.72 },
  // FAIL: 0.78 < max(0.7, 0.8) for patterns
  { l2: "TCP uses 3-way handshake", category: "patterns", confidence: 0.78 },
  // PASS: 0.82 >= max(0.7, 0.8) for entities
  { l2: "Project blocked on staging deploy", category: "entities", confidence: 0.82 },
  // PASS: 0.86 >= max(0.7, 0.85) for events
  { l2: "User shipped v2.1 yesterday", category: "events", confidence: 0.86 },
  // FAIL: 0.80 < max(0.7, 0.85) for events
  { l2: "User shipped v2.2 today", category: "events", confidence: 0.80 },
  // FAIL: 0.92 < max(0.7, 0.95) for unrecognized string category
  { l2: "Some weird fact", category: "unknown" as any, confidence: 0.92 },
  // FAIL: 0.84 < max(0.7, 0.85) for cases
  { l2: "Restarting the worker cleared the stuck queue", category: "cases", confidence: 0.84 },
];

function makeLLMResponse(facts: RawExtractedFact[]): Response {
  return new Response(
    JSON.stringify({
      choices: [
        {
          message: {
            content: JSON.stringify({ facts }),
          },
        },
      ],
    }),
    { status: 200, headers: { "Content-Type": "application/json" } },
  );
}

describe("extractMemories — per-category confidence gate (mocked LLM)", () => {
  const fetchMock = vi.fn<typeof fetch>();

  beforeEach(() => {
    vi.stubGlobal("fetch", fetchMock);
    fetchMock.mockResolvedValue(makeLLMResponse(MIXED_RAW_FACTS));
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it("passes only the 3 facts that clear their per-category floor", async () => {
    const rejected: Array<{ raw: RawExtractedFact; reason: string }> = [];
    const results = await extractMemories(
      [{ role: "user", content: "test conversation" }],
      "test-prompt",
      "test-api-key",
      undefined,
      (raw, reason) => rejected.push({ raw, reason }),
    );

    // 3 facts pass the gate
    expect(results).toHaveLength(3);
    const l2s = results.map((f) => f.l2);
    expect(l2s).toContain("User prefers TypeScript with strict mode");
    expect(l2s).toContain("Project blocked on staging deploy");
    // The deterministic temporal resolver appends the resolved absolute date to
    // facts containing a relative phrase, so match on substring, not equality.
    expect(l2s.some((t) => t.includes("User shipped v2.1 yesterday"))).toBe(true);

    // 4 facts are rejected via onReject callback
    expect(rejected).toHaveLength(4);
    expect(rejected.every((r) => r.reason === "low-confidence")).toBe(true);
    const rejectedL2s = rejected.map((r) => r.raw.l2);
    expect(rejectedL2s).toContain("TCP uses 3-way handshake");
    // "today" gets a resolved date appended before onReject fires — substring.
    expect(rejectedL2s.some((t) => t.includes("User shipped v2.2 today"))).toBe(true);
    expect(rejectedL2s).toContain("Some weird fact");
    expect(rejectedL2s).toContain("Restarting the worker cleared the stuck queue");

    // The profile floor equals the global threshold, so only an accepted fact shows it.
    fetchMock.mockResolvedValueOnce(
      makeLLMResponse([{ l2: "User is a backend engineer", category: "profile", confidence: 0.72 }]),
    );
    const profileResults = await extractMemories(
      [{ role: "user", content: "test conversation" }],
      "test-prompt",
      "test-api-key",
    );
    expect(profileResults.map((f) => f.l2)).toEqual(["User is a backend engineer"]);
  });
});
