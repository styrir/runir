import { describe, it, expect, vi } from "vitest";
import { makeDebugLogger } from "../shared/debug-logger.js";

describe("makeDebugLogger", () => {
  it("emits factExtraction with up to 3 facts", () => {
    const sink = vi.fn();
    const logger = makeDebugLogger(true, sink);
    logger.factExtraction({
      session: "s1",
      count: 4,
      facts: [
        { conf: 0.95, text: "User likes TypeScript" },
        { conf: 0.80, text: "User prefers dark mode" },
        { conf: 0.75, text: "third" },
        { conf: 0.60, text: "fourth" },
      ],
    });
    expect(sink).toHaveBeenCalledWith(expect.stringContaining("facts"));
    expect(sink).toHaveBeenCalledWith(expect.stringContaining("0.95"));
    expect(sink.mock.calls[0][0]).toContain("third");
    expect(sink.mock.calls[0][0]).not.toContain("fourth");
  });

  it("emits entityOutcome without error", () => {
    const sink = vi.fn();
    const logger = makeDebugLogger(true, sink);
    logger.entityOutcome({ session: "s1", name: "Alice", outcome: "create" });
    expect(sink).toHaveBeenCalledWith(expect.stringContaining("entity"));
    expect(sink).toHaveBeenCalledWith(expect.not.stringContaining("err="));
  });

  it("emits entityOutcome WITH error branch", () => {
    const sink = vi.fn();
    const logger = makeDebugLogger(true, sink);
    logger.entityOutcome({ session: "s1", name: "Bob", outcome: "error", err: "DB timeout" });
    expect(sink).toHaveBeenCalledWith(expect.stringContaining("err="));
    expect(sink).toHaveBeenCalledWith(expect.stringContaining("DB timeout"));
  });

  it("emits retrievalTrace log", () => {
    const sink = vi.fn();
    const logger = makeDebugLogger(true, sink);
    logger.retrievalTrace({ session: "s1", summary: "vec=5 bm25=3" });
    expect(sink).toHaveBeenCalledWith(expect.stringContaining("trace"));
    expect(sink).toHaveBeenCalledWith(expect.stringContaining("vec=5 bm25=3"));
  });

  it("truncates long strings in output", () => {
    const sink = vi.fn();
    const logger = makeDebugLogger(true, sink);
    const longQuery = "x".repeat(200);
    logger.recallResults({ session: "s1", query: longQuery, count: 1, topScore: 0.5 });
    const output = sink.mock.calls[0][0] as string;
    // Should be truncated to 80 chars, not contain full 200-char string
    expect(output).not.toContain("x".repeat(200));
    expect(output).toContain("x".repeat(80));
  });

  it("emits salience log", () => {
    const sink = vi.fn();
    const logger = makeDebugLogger(true, sink);
    logger.salience({ session: "s1", score: 0.42, hardOverride: true, reason: "commit hash detected" });
    expect(sink).toHaveBeenCalledWith(expect.stringContaining("salience"));
    expect(sink).toHaveBeenCalledWith(expect.stringContaining("score=0.42"));
  });
});
