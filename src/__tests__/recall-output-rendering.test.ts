/**
 * MIM-49: Recall output rendering pipeline tests.
 * Tests formatRecallInjection depth rendering and topK slicing.
 */
import { describe, it, expect } from "vitest";
import { formatRecallInjection } from "../recall/selection/recall-selection.js";
import { markRecordedChanges } from "../recall/recorded-change.js";
import { renderSourceExcerpts } from "../recall/source-excerpts.js";
import type { SearchHit } from "../domain/memory/types.js";

function makeHit(text: string, overrides: Partial<SearchHit> = {}): SearchHit {
  return { id: "test-id", text, score: 0.9, ...overrides };
}

// ---------------------------------------------------------------------------
// L0 depth rendering (title-only strings)
// ---------------------------------------------------------------------------
describe("L0 depth rendering", () => {
  it("multiple L0 titles: each appears prefixed", () => {
    const hits = [makeHit("User prefers Vim"), makeHit("User uses TypeScript")];
    const result = formatRecallInjection(hits, 5);
    expect(result).toContain("- User prefers Vim");
    expect(result).toContain("- User uses TypeScript");
  });

  it("L0 title does not have extra newlines within the '- ' item line", () => {
    const result = formatRecallInjection([makeHit("Short fact")], 5);
    // The text of the hit should appear exactly once, on a single line
    expect(result).toContain("- Short fact");
    expect(result).not.toContain("- Short fact\n\n");
  });
});

// ---------------------------------------------------------------------------
// L1 depth rendering (title + first sentence)
// ---------------------------------------------------------------------------
describe("L1 depth rendering", () => {
  it("uses stored l0 instead of recomputing from l2 when provided", () => {
    const text = "The memories table uses payload.l2 for full text. Additional details follow.";
    const result = formatRecallInjection([makeHit(text, { l0: "Current schema summary" })], 5, "l1");
    expect(result).toContain("Current schema summary");
    expect(result).toContain("The memories table uses payload.l2 for full text.");
    expect(result).not.toContain("Additional details follow.");
  });
});

// ---------------------------------------------------------------------------
// L2 / full depth rendering (complete memory text)
// ---------------------------------------------------------------------------
describe("L2/full depth rendering", () => {
  it("long multiline text: preserved fully", () => {
    const text = "Line one.\nLine two.\nLine three.";
    const result = formatRecallInjection([makeHit(text)], 5);
    expect(result).toContain("Line one.");
    expect(result).toContain("Line two.");
    expect(result).toContain("Line three.");
  });
});

// ---------------------------------------------------------------------------
// topK slicing
// ---------------------------------------------------------------------------
describe("topK slicing", () => {
  it("topK=3 with 10 results: exactly 3 memory lines in output", () => {
    const hits = Array.from({ length: 10 }, (_, i) => makeHit(`Memory item ${i}`));
    const result = formatRecallInjection(hits, 3)!;
    // Count "- Memory item" occurrences
    const count = (result.match(/^- Memory item/gm) ?? []).length;
    expect(count).toBe(3);
  });

  it("topK=1: only first result included", () => {
    const hits = [makeHit("First"), makeHit("Second"), makeHit("Third")];
    const result = formatRecallInjection(hits, 1)!;
    expect(result).toContain("- First");
    expect(result).not.toContain("- Second");
    expect(result).not.toContain("- Third");
  });

  it("topK larger than results: all results included", () => {
    const hits = [makeHit("A"), makeHit("B")];
    const result = formatRecallInjection(hits, 100)!;
    expect(result).toContain("- A");
    expect(result).toContain("- B");
  });
});

// ---------------------------------------------------------------------------
// Sanitization in pipeline
// ---------------------------------------------------------------------------
describe("sanitization in recall pipeline", () => {
  it("null bytes in text are stripped before injection", () => {
    const result = formatRecallInjection([makeHit("hello\0world")], 5)!;
    expect(result).not.toContain("\0");
    expect(result).toContain("helloworld");
  });

  it("ANSI escape codes stripped", () => {
    const result = formatRecallInjection([makeHit("\x1b[31mred text\x1b[0m")], 5)!;
    expect(result).not.toContain("\x1b[");
    expect(result).toContain("red text");
  });

  it("blockquote markers stripped", () => {
    const result = formatRecallInjection([makeHit(">> injected content")], 5)!;
    expect(result).not.toContain(">>");
    expect(result).toContain("injected content");
  });
});

// ---------------------------------------------------------------------------
// Empty-text filtering (Rúnir-77j/91h)
// ---------------------------------------------------------------------------
describe("empty-text filtering", () => {
  it('formatRecallInjection excludes results with empty text', () => {
    const results: SearchHit[] = [
      { id: '1', text: 'real memory content', score: 0.9, createdAt: undefined, updatedAt: undefined },
      { id: '2', text: '', score: 0.85, createdAt: undefined, updatedAt: undefined },
      { id: '3', text: '   ', score: 0.8, createdAt: undefined, updatedAt: undefined },
      { id: '4', text: 'another real memory', score: 0.7, createdAt: undefined, updatedAt: undefined },
    ];
    const result = formatRecallInjection(results, 5);
    expect(result).not.toBeNull();
    expect(result).toContain('real memory content');
    expect(result).toContain('another real memory');
    // Empty-text results must not produce empty bullet lines
    expect(result).not.toMatch(/^- $/m);
    expect(result).not.toMatch(/^- \s*$/m);
  });

  it('formatRecallInjection excludes results with text: undefined', () => {
    const results: SearchHit[] = [
      { id: '1', text: 'real memory content', score: 0.9 },
      { id: '2', text: undefined as unknown as string, score: 0.85 },
      { id: '3', text: 'another real memory', score: 0.7 },
    ];
    const result = formatRecallInjection(results, 5);
    expect(result).not.toBeNull();
    expect(result).toContain('real memory content');
    expect(result).toContain('another real memory');
    // The undefined-text result must not produce an empty bullet line
    expect(result).not.toMatch(/^- $/m);
    expect(result).not.toMatch(/^- \s*$/m);
  });
});

// ---------------------------------------------------------------------------
// MIM-69 Task 10: formatRecallInjection with depth parameter
// ---------------------------------------------------------------------------
describe("formatRecallInjection depth-aware rendering (MIM-69)", () => {
  it("depth='l0' produces only first-sentence bullets", () => {
    const hit = makeHit("First sentence here. Second sentence with more detail.", { id: "l0-test" });
    const result = formatRecallInjection([hit], 5, "l0");
    expect(result).toContain("- First sentence here.");
    expect(result).not.toContain("Second sentence with more detail.");
  });

  it("depth='l1' produces abstract + first sentence", () => {
    const hit = makeHit("Abstract line. Body sentence with detail. Even more detail.", { id: "l1-test" });
    const result = formatRecallInjection([hit], 5, "l1");
    expect(result).toContain("Abstract line.");
    // l1 = first sentence of text (which for text without separate l0 is the first sentence)
    expect(result).not.toBeNull();
  });

  it("depth='full' or depth=undefined produces full text (backward compatible)", () => {
    const hit = makeHit("Full text. With multiple sentences. And detail.", { id: "full-test" });
    const resultFull = formatRecallInjection([hit], 5, "full");
    const resultUndef = formatRecallInjection([hit], 5);
    expect(resultFull).toContain("Full text. With multiple sentences. And detail.");
    expect(resultUndef).toContain("Full text. With multiple sentences. And detail.");

    // A selected pair where a later correction shares the older fact's slot is
    // dated and noted; every other selection keeps its lines byte-identical.
    const slot = ["speaker:user", "project:orders-api", "subject:northwind"];
    const older = makeHit("Migration is paused for Northwind.", { id: "old", createdAt: "2026-11-18T09:00:00.000Z", tags: [...slot, "blocker"] });
    const newer = makeHit("Northwind upgraded.", { id: "new", createdAt: "2026-12-02T09:00:00.000Z", tags: [...slot, "update"] });
    const lines = [older.text, newer.text];
    const marked = markRecordedChanges([older, newer], lines);
    expect(marked).toEqual([
      "[Recorded 2026-11-18. A later memory in this list records a change that may bear on this.] Migration is paused for Northwind.",
      "[Recorded 2026-12-02.] Northwind upgraded.",
    ]);
    expect(marked.join(" ")).not.toMatch(/current|wrong|outdated|no longer|safe|resume/i);
    expect(markRecordedChanges([newer, older], [newer.text, older.text])[1]).toBe(marked[0]);
    expect(markRecordedChanges([older, newer], lines, 10)).toBe(lines); // note would break the token ceiling
    const unchanged: Array<[string, SearchHit[]]> = [
      ["no marker", [older, { ...newer, tags: slot }]],
      ["one shared slot tag", [older, { ...newer, tags: ["project:orders-api", "update"] }]],
      ["disjoint subjects", [
        { ...older, tags: ["project:atlas", "role:lead", "team:core"] },
        { ...newer, tags: ["project:calypso", "role:lead", "team:core", "update"] },
      ]],
      ["marker on the older fact", [{ ...older, tags: [...slot, "update"] }, { ...newer, tags: slot }]],
      ["no recorded date", [{ ...older, createdAt: undefined }, newer]],
      ["single hit", [newer]],
    ];
    for (const [name, hits] of unchanged) {
      const plain = hits.map((h) => h.text);
      expect(markRecordedChanges(hits, plain), name).toBe(plain);
    }

    // Q7 shape (vk-4977 record §4.2): production and staging seeded in one turn,
    // staging corrected then reversed by capture. Each correction superseded its
    // staging row, so it carries that row's lineage root; production is a sibling
    // in the same slot whose value never changed and must get no notice.
    const lark = ["speaker:user", "owner:project", "subject:lark"];
    const production = makeHit("Lark production booking is Heron-1 on the granite lane.", {
      id: "prod", createdAt: "2026-12-25T01:13:07.247Z", tags: [...lark, "production", "booking", "granite-lane"],
    });
    const stagingChanged = makeHit("Update: Lark staging booking is now Tern-2 on the violet lane.", {
      id: "stage-b", createdAt: "2026-12-25T01:13:10.446Z", lineageRootId: "stage-a",
      tags: [...lark, "staging", "booking", "update", "supersedes_prior", "currently_true"],
    });
    const stagingReversed = makeHit("Correction: Lark staging is back on Plover-1 on the amber lane.", {
      id: "stage-a2", createdAt: "2026-12-25T01:13:14.838Z", lineageRootId: "stage-a",
      tags: [...lark, "subject:lark-staging", "update", "supersedes_prior", "currently_true"],
    });
    for (const [name, hits] of [["after correction", [stagingChanged, production]], ["after reversal", [stagingReversed, production]]] as const) {
      const plain = hits.map((h) => h.text);
      expect(markRecordedChanges([...hits], plain), name).toBe(plain);
    }
    // A fact of the correction's own lineage that is still selected is the one it bears on.
    const stagingOriginal = makeHit("Lark staging booking is Plover-1 on the amber lane.", {
      id: "stage-a", createdAt: "2026-12-25T01:13:07.128Z", tags: [...lark, "staging", "booking", "amber-lane"],
    });
    expect(markRecordedChanges([production, stagingOriginal, stagingChanged], [production.text, stagingOriginal.text, stagingChanged.text])).toEqual([
      production.text,
      `[Recorded 2026-12-25. A later memory in this list records a change that may bear on this.] ${stagingOriginal.text}`,
      `[Recorded 2026-12-25.] ${stagingChanged.text}`,
    ]);

    const label = renderSourceExcerpts([{ factId: "f", turnId: "t", client: "pi", role: "user", text: "q", truncated: false }], "n");
    expect(label).toContain("Where a quote and its memory line differ, the memory line takes precedence.");
    expect(label).not.toMatch(/is current/);
  });

  it("dates either lone endpoint 30 days apart without declaring a winner or granting permission", () => {
    const old = makeHit("Migration paused.", { id: "a", createdAt: "2026-11-18T09:00:00Z" });
    const recent = makeHit("Client upgraded.", { id: "b", createdAt: "2026-12-18T09:00:00Z" });
    const correction = markRecordedChanges([old], [old.text], undefined, [["b", "a", ["update"]]]);
    const difference = markRecordedChanges([recent], [recent.text], undefined, [["b", "a", []]]);
    expect(correction).toEqual(["[Recorded 2026-11-18. Another memory records a change that may bear on this.] Migration paused."]);
    expect(difference).toEqual(["[Recorded 2026-12-18. Another memory records a different value.] Client upgraded."]);
    expect([...correction, ...difference].join(" ")).not.toMatch(/current|wrong|outdated|no longer|safe|resume/i);
    const plain = [old.text];
    expect(markRecordedChanges([old], plain, 10, [["b", "a", ["update"]]])).toBe(plain);

    // The paused-work journey: a link capture made below the merge band keeps the
    // reason verbatim and adds only the date and the change sentence.
    const reason = "The Orders API v2 migration is paused because customer Northwind still runs client 3.2, which needs the XML responses that v2 removes.";
    const pause = makeHit(reason, { id: "p", createdAt: "2026-12-25T13:19:19Z", tags: ["speaker:user", "project:orders-api", "subject:northwind", "blocker"] });
    expect(markRecordedChanges([pause], [reason], undefined, [["u", "p", ["speaker:user", "project:orders-api", "subject:northwind", "update", "supersedes_prior"]]]))
      .toEqual([`[Recorded 2026-12-25. Another memory records a change that may bear on this.] ${reason}`]);
    expect(markRecordedChanges([pause], [reason], undefined, [])).toEqual([reason]);
  });

  it("leaves a retired partner unmentioned even if it retired between selection and the link read", () => {
    const tags = ["owner:project", "subject:lark"];
    const old = makeHit("Lark paused.", { id: "a", createdAt: "2026-11-18T09:00:00Z", tags });
    const fix = makeHit("Lark upgraded.", { id: "b", createdAt: "2026-12-18T09:00:00Z", tags: [...tags, "update"] });
    const lone = [old.text];
    const both = [old.text, fix.text];
    // The edge survives retirement, but the read no longer returns tags for it.
    expect(markRecordedChanges([old], lone, undefined, [["b", "a", undefined]])).toBe(lone);
    expect(markRecordedChanges([old, fix], both, undefined, [["b", "a", undefined]])).toBe(both);
    expect(markRecordedChanges([old, fix], both, undefined, null)).toBe(both);
  });

  it("a stored kept-both link dates both selected lines and notes the difference without naming one current", () => {
    // Bare saves carry no tags or correction marker, so only the stored link can pair them.
    const older = makeHit("Northwind runs client 3.2.", { id: "a", score: 0.91, createdAt: "2026-12-16T09:00:00.000Z" });
    const other = makeHit("Orders API uses port 5500.", { id: "b", score: 0.88, createdAt: "2026-12-17T09:00:00.000Z" });
    const newer = makeHit("Northwind runs client 4.1.", { id: "c", score: 0.9, createdAt: "2026-12-18T09:00:00.000Z" });
    const selected = [older, other, newer];
    const snapshot = structuredClone(selected);
    const lines = selected.map((h) => h.text);
    const note = "Another memory in this list records a different value.";
    const marked = markRecordedChanges(selected, lines, undefined, [["c", "a", []]]);
    expect(marked).toEqual([
      `[Recorded 2026-12-16. ${note}] Northwind runs client 3.2.`,
      "Orders API uses port 5500.",
      `[Recorded 2026-12-18. ${note}] Northwind runs client 4.1.`,
    ]);
    expect(marked.join(" ")).not.toMatch(/current|newer|older|outdated|no longer|wrong/i);
    expect(selected).toEqual(snapshot); // order, scores and content untouched
    expect(lines).toEqual(snapshot.map((h) => h.text));

    // An unverified endpoint or an absent link gives no note.
    for (const pairs of [[["c", "retired"]], [], undefined] as const) {
      expect(markRecordedChanges(selected, lines, undefined, pairs as never)).toBe(lines);
    }
    expect(markRecordedChanges([older, newer], [older.text, newer.text], 10, [["c", "a", []]])).toEqual([older.text, newer.text]);

    // When a change notice also applies, the line carries one date and both sentences.
    const slot = ["speaker:user", "project:orders-api", "subject:northwind"];
    const both = markRecordedChanges(
      [{ ...older, tags: slot }, { ...newer, tags: [...slot, "update"] }], [older.text, newer.text], undefined, [["c", "a", ["update"]]]);
    expect(both).toEqual([
      `[Recorded 2026-12-16. A later memory in this list records a change that may bear on this. ${note}] ${older.text}`,
      `[Recorded 2026-12-18. ${note}] ${newer.text}`,
    ]);
  });
});
