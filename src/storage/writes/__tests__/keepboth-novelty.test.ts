import { describe, it, expect, vi, beforeEach, afterEach, type Mock } from "vitest";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";

// Rúnir-pn1l.13.4 U6 (13.5 fold-in) — novelty pre-check on the merge-band keep-both
// guard's `conflicting-subjects` leg.
//
// The change (`mergeKeepBothReason` in write-signals.ts): the `conflicting-subjects`
// leg returns "conflicting-subjects" ONLY when isAdditiveContent(candidate.l2,
// incomingText) is true; otherwise it falls through to the remaining legs / merge.
// The distinct-occasion and ambiguous-slot-change-no-cue legs are UNCHANGED (KTD7);
// U5's unconditional band-level anchor-conflict veto is untouched; the guard stays
// behind RUNIR_MERGE_KEEPBOTH_GUARD (default OFF, not changed here).
//
// mergeKeepBothReason is exported from the write-arbitrator façade (and defined in
// write-signals.ts) but this suite exercises it through arbitrateWrite, with the
// guard flag ON. House pattern mirrors merge-keepboth-guard.test.ts /
// referent-gate-arbitration.test.ts (mocked store + makeCandidate/arb).
//
// FIXTURE NOTE. keepboth-derivation.json holds invented rows shaped like guard rows
// observed after the fact: candidateText is the stored record AFTER an earlier write was
// merged into it, so it usually already contains incomingText. incomingTags is null on every
// row because the shadow table never stored them; the sweep supplies disjoint subject tags,
// the strongest case for a wrongful keep-both.
//
// What each group of rows reaches in the merge band:
//   - most rows: the containment skip, before mergeKeepBothReason;
//   - clean rows whose stored text names a second stable id: the anchor-conflict veto;
//   - clean rows whose merge resolves to the stored text: the merge-resolved skip;
//   - three dup rows that only reorder words: mergeKeepBothReason itself, where the novelty
//     check is the one thing that keeps them from being stored twice.
// Protection of genuinely distinct facts is proven by Groups 1-3 below.

vi.mock("../../lifecycle/semion/dag-guard.js", () => ({
  wouldCreateCycle: vi.fn().mockResolvedValue(false),
}));
vi.mock("../../surreal/surreal-store.js", () => ({
  findSimilarMemories: vi.fn().mockResolvedValue([]),
  updateMemoryText: vi.fn().mockResolvedValue(undefined),
  upsertMemory: vi.fn().mockResolvedValue("new-id"),
  supersedeMemory: vi.fn().mockResolvedValue(undefined),
  logSupersedeShadow: vi.fn().mockResolvedValue(undefined),
  ensureSupersedeShadowTable: vi.fn().mockResolvedValue(undefined),
  SurrealClient: class { query = vi.fn().mockResolvedValue([[]]); },
}));

import { arbitrateWrite } from "../write-arbitrator.js";
import {
  findSimilarMemories,
  supersedeMemory,
  updateMemoryText,
} from "../../surreal/surreal-store.js";
import type { RecentWrite, SimilarCandidate } from "../../../domain/memory/types.js";

function makeDb() { return { query: vi.fn().mockResolvedValue([[]]) } as any; }
function makeVec(seed: number, len = 8): number[] {
  return Array.from({ length: len }, (_, i) => (i === seed % len ? 1 : 0));
}
function makeCandidate(o: Partial<SimilarCandidate> & { l2: string }): SimilarCandidate {
  const now = new Date().toISOString();
  // 0.90 lands in the merge band [mergeThreshold 0.85, skipThreshold 0.95) so pass 5 runs.
  return { id: "seed-id", similarity: 0.90, createdAt: now, updatedAt: now, ...o };
}
async function arb(opts: {
  text: string;
  candidate: SimilarCandidate;
  incomingTags?: string[];
}) {
  (findSimilarMemories as Mock).mockResolvedValue([opts.candidate]);
  const embedding = makeVec(0);
  return arbitrateWrite({
    db: makeDb(),
    text: opts.text,
    userId: "u1",
    embedding,
    scope: "user",
    source: "memory_store",
    recentWrites: new Map<string, RecentWrite[]>(),
    embedText: vi.fn().mockResolvedValue(embedding),
    ...(opts.incomingTags ? { metadata: { tags: opts.incomingTags } } : {}),
  });
}

// Disjoint subject-tag pairs → conflictingSubjects() true → the guard's
// conflicting-subjects leg is ENTERED (so the U6 novelty gate is what decides).
const CAND_SUBJECT_TAGS = ["project:atlas", "person:priya-nair"];
const INC_SUBJECT_TAGS = ["project:bifrost", "subject:marcus-webb"];

beforeEach(() => {
  vi.clearAllMocks();
  delete process.env.RUNIR_MERGE_KEEPBOTH_GUARD;
  delete process.env.RUNIR_SUPERSEDE_CUE_GATE;
  (supersedeMemory as Mock).mockResolvedValue(undefined);
  (updateMemoryText as Mock).mockResolvedValue(undefined);
});
afterEach(() => {
  delete process.env.RUNIR_MERGE_KEEPBOTH_GUARD;
  delete process.env.RUNIR_SUPERSEDE_CUE_GATE;
});

// ─────────────────────────────────────────────────────────────────────────────
// Group 1 — conflicting-subjects STILL fires when the incoming is genuinely novel.
// The U6 gate must not break protection of distinct cross-entity facts.
// ─────────────────────────────────────────────────────────────────────────────
describe("U6 — conflicting-subjects + NOVEL incoming still keeps both (flag ON)", () => {
  beforeEach(() => { process.env.RUNIR_MERGE_KEEPBOTH_GUARD = "1"; });

  it("cross-entity with novel content → CREATE, reason names conflicting-subjects", async () => {
    const candidate = makeCandidate({
      l2: "Priya Nair is the on-call lead for the Atlas platform team.",
      tags: CAND_SUBJECT_TAGS,
    });
    const r = await arb({
      text:
        "Marcus Webb now leads the entire Bifrost infrastructure migration and " +
        "observability rollout across three separate regions.",
      candidate,
      incomingTags: INC_SUBJECT_TAGS,
    });
    expect(r.outcome).toBe("create");
    expect(r.reason).toMatch(/conflicting-subjects/);
    expect(supersedeMemory).not.toHaveBeenCalled();
    expect(updateMemoryText).not.toHaveBeenCalled();
  });
});

// ─────────────────────────────────────────────────────────────────────────────
// Group 2 — the U6 delta: conflicting-subjects + NON-novel same-fact text is now
// SILENT (falls through), whereas pre-U6 it returned "conflicting-subjects".
// ─────────────────────────────────────────────────────────────────────────────
describe("U6 — conflicting-subjects + non-novel same-fact re-capture is SILENT", () => {
  // A synthetic same-fact pair: the two texts are a low-novelty paraphrase (models
  // "tags drifted across re-extractions of the same fact"), isAdditiveContent=false.
  const CAND_TEXT = "The deploy target is the staging cluster in region us-east.";
  const INC_TEXT = "Deploy target is the staging cluster in us-east region.";

  it("guard ON: non-novel + subject-tag conflict → NOT a conflicting-subjects create", async () => {
    process.env.RUNIR_MERGE_KEEPBOTH_GUARD = "1";
    const candidate = makeCandidate({ l2: CAND_TEXT, tags: CAND_SUBJECT_TAGS });
    const r = await arb({ text: INC_TEXT, candidate, incomingTags: INC_SUBJECT_TAGS });
    // The leg is entered (tags conflict) but falls through because content is not novel.
    expect(r.reason ?? "").not.toMatch(/conflicting-subjects/);
    expect(supersedeMemory).not.toHaveBeenCalled();
  });

  it("guard OFF (default): same pair still merge-updates byte-for-byte", async () => {
    const candidate = makeCandidate({ l2: CAND_TEXT, tags: CAND_SUBJECT_TAGS });
    const r = await arb({ text: INC_TEXT, candidate, incomingTags: INC_SUBJECT_TAGS });
    expect(r.outcome).toBe("merge-update");
  });
});

// ─────────────────────────────────────────────────────────────────────────────
// Group 3 — legs U6 did NOT touch are NOT novelty-gated (regression fences).
// ─────────────────────────────────────────────────────────────────────────────
describe("U6 — untouched legs are not pre-checked (flag ON)", () => {
  beforeEach(() => { process.env.RUNIR_MERGE_KEEPBOTH_GUARD = "1"; });

  it("distinct-occasion low-novelty pair still fires distinct-occasion (NOT novelty-gated)", async () => {
    // Shared subject (project:atlas) + different same-type occasion anchor (Q1 vs Q2),
    // low novelty. The distinct-occasion leg must fire regardless of isAdditiveContent.
    const candidate = makeCandidate({
      l2: "Q1 Atlas standup covered the Postgres migration timeline.",
      tags: ["project:atlas"],
    });
    const r = await arb({
      text: "Q2 Atlas standup covered the Postgres migration timeline.",
      candidate,
      incomingTags: ["project:atlas"],
    });
    expect(r.outcome).toBe("create");
    expect(r.reason).toMatch(/distinct-occasion/);
    expect(supersedeMemory).not.toHaveBeenCalled();
  });

  it("ambiguous-slot-change-no-cue low-novelty pair still fires that leg (NOT novelty-gated)", async () => {
    // Shared subject (project:atlas) + shared slot tags (>=2) with a changed subject
    // value, no currentness cue, low novelty → ambiguous-slot-change-no-cue.
    const SLOT_TAGS = ["project:atlas", "role:on-call-lead"];
    const candidate = makeCandidate({
      l2: "Priya Nair is the on-call lead for Atlas.",
      tags: [...SLOT_TAGS, "person:priya-nair"],
    });
    const r = await arb({
      text: "Marcus Webb is the on-call lead for Atlas.",
      candidate,
      incomingTags: [...SLOT_TAGS, "subject:marcus-webb"],
    });
    expect(r.outcome).toBe("create");
    expect(r.reason).toMatch(/ambiguous-slot-change-no-cue/);
    expect(supersedeMemory).not.toHaveBeenCalled();
  });

  it("U5 anchor-conflict veto keeps both even with the guard flag OFF and low novelty", async () => {
    // Conflicting file:line anchors, low novelty. U5's band-level veto (flag-independent)
    // must keep both regardless of U6's novelty gate.
    const candidate = makeCandidate({
      l2: "parser bug: continuity-report.ts:84",
    });
    const r = await arb({ text: "parser bug: continuity-report.ts:419", candidate });
    expect(r.outcome).toBe("create");
    expect(r.reason).toMatch(/referent-anchor-conflict/);
    expect(supersedeMemory).not.toHaveBeenCalled();
    expect(updateMemoryText).not.toHaveBeenCalled();
  });
});

// ─────────────────────────────────────────────────────────────────────────────
// Group 4 — keepboth-derivation fixture sweep (see the fixture note above). It feeds every
// row through arbitrateWrite with disjoint subject tags and the guard on. No row may end as
// a conflicting-subjects keep-both: either an earlier band absorbs it, or the novelty check
// silences the leg.
// ─────────────────────────────────────────────────────────────────────────────
interface KeepBothRow {
  rowId: string;
  incomingText: string;
  candidateText: string;
  incomingTags: string[] | null;
  candidateTags: string[] | null;
  guardLeg: string;
  verdict: "clean_distinct" | "dup_recapture";
  expectedFire: boolean;
  incomingTagsUnavailable: boolean;
  postHocLimited: boolean;
}
const FIXTURE_PATH = resolve(
  "src/storage/writes/__tests__/fixtures/referent-identity/keepboth-derivation.json",
);
const keepBothRows: KeepBothRow[] = JSON.parse(readFileSync(FIXTURE_PATH, "utf8"));

describe("U6 — keepboth-derivation fixture sweep (flag ON)", () => {
  beforeEach(() => { process.env.RUNIR_MERGE_KEEPBOTH_GUARD = "1"; });

  it("fixture shape invariants (KTD7): 9 dup_recapture, all conflicting-subjects; 17 clean_distinct", () => {
    const dup = keepBothRows.filter((r) => r.verdict === "dup_recapture");
    const clean = keepBothRows.filter((r) => r.verdict === "clean_distinct");
    expect(keepBothRows.length).toBe(26);
    expect(dup.length).toBe(9);
    expect(clean.length).toBe(17);
    expect(dup.every((r) => r.guardLeg === "conflicting-subjects")).toBe(true);
    expect(dup.every((r) => r.expectedFire === false)).toBe(true);
    expect(clean.every((r) => r.expectedFire === true)).toBe(true);
    // No row may be trivially identical on both sides.
    expect(keepBothRows.every((r) => r.incomingText !== r.candidateText)).toBe(true);
    // Stored rows carry tags; incoming tags are unavailable by construction.
    expect(keepBothRows.every((r) => Array.isArray(r.candidateTags) && r.candidateTags.length > 0)).toBe(true);
    expect(keepBothRows.every((r) => r.incomingTags === null && r.incomingTagsUnavailable === true)).toBe(true);
  });

  it("all 9 dup_recapture rows → guard SILENT (absorbed upstream, no keep-both create)", async () => {
    const dup = keepBothRows.filter((r) => r.verdict === "dup_recapture");
    expect(dup.length).toBe(9);
    const keptBoth: string[] = [];
    for (const row of dup) {
      (supersedeMemory as Mock).mockClear();
      (updateMemoryText as Mock).mockClear();
      // Disjoint subject tags are the strongest case for a wrongful keep-both. The guard must
      // never store a same-fact re-capture twice.
      const candidate = makeCandidate({ l2: row.candidateText, tags: CAND_SUBJECT_TAGS });
      const r = await arb({
        text: row.incomingText,
        candidate,
        incomingTags: INC_SUBJECT_TAGS,
      });
      if (r.outcome === "create" && /keep-both guard/.test(r.reason ?? "")) {
        keptBoth.push(`${row.rowId}: ${r.reason}`);
      }
      expect(supersedeMemory).not.toHaveBeenCalled();
    }
    expect(keptBoth).toEqual([]);
  });

  it("no fixture row produces a conflicting-subjects keep-both (all absorbed by an earlier band)", async () => {
    const wronglyFired: string[] = [];
    for (const row of keepBothRows) {
      const candidate = makeCandidate({ l2: row.candidateText, tags: CAND_SUBJECT_TAGS });
      const r = await arb({
        text: row.incomingText,
        candidate,
        incomingTags: INC_SUBJECT_TAGS,
      });
      if (/conflicting-subjects/.test(r.reason ?? "")) wronglyFired.push(row.rowId);
    }
    expect(wronglyFired).toEqual([]);
  });
});
