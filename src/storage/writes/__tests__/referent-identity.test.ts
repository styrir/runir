import { describe, it, expect } from "vitest";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import {
  proveReferentIdentity,
} from "../referent-identity.js";
import type { ReferentKeys } from "../referent-identity.js";

describe("proveReferentIdentity — key equality proofs", () => {
  const base = { candidateText: "unrelated candidate text body", incomingText: "unrelated incoming text body", atomicAuthority: true };

  it("factKey equal -> proven key:factKey", () => {
    const keys: ReferentKeys = { factKey: "same-fact-key" };
    expect(proveReferentIdentity({ ...base, candidateKeys: keys, incomingKeys: keys,
      atomicAuthority: true,
    })).toEqual({
      verdict: "proven",
      proof: "key:factKey",
    });
  });

  it("noemaClaimKey is NOT a ReferentKeys field (Rúnir-pn1l Q4 U0, 2026-07-07): removed from the proof list", () => {
    // Rúnir-pn1l Q4 U0: noemaClaimKey was dropped from ReferentKeys/proveReferentIdentity
    // (never service-populated at write time -> only ever client-injectable via /memory/store
    // metadata -> spoofable proof of identity). The type no longer HAS the field, so a
    // caller passing it through an untyped object must see it silently ignored, not proven.
    const keys = { noemaClaimKey: "same-claim-key" } as unknown as ReferentKeys;
    expect(proveReferentIdentity({ ...base, candidateKeys: keys, incomingKeys: keys,
      atomicAuthority: true,
    })).toEqual({
      verdict: "unproven",
    });
  });

  it("atomicFactIdentity equal -> proven key:atomicFactIdentity", () => {
    const keys: ReferentKeys = { atomicFactIdentity: "subject|predicate" };
    expect(proveReferentIdentity({ ...base, candidateKeys: keys, incomingKeys: keys,
      atomicAuthority: true,
    })).toEqual({
      verdict: "proven",
      proof: "key:atomicFactIdentity",
    });
  });

  it("empty/undefined keys never prove (nonEmptyEqual)", () => {
    const emptyKeys: ReferentKeys = { factKey: "" };
    expect(
      proveReferentIdentity({ ...base, candidateKeys: emptyKeys, incomingKeys: emptyKeys,
      atomicAuthority: true,
    }),
    ).toEqual({ verdict: "unproven" });
    expect(
      proveReferentIdentity({ ...base, candidateKeys: {}, incomingKeys: {},
      atomicAuthority: true,
    }),
    ).toEqual({ verdict: "unproven" });
  });

  it("continuitySubjectKey equality ALONE yields unproven (supporting-only, KTD6)", () => {
    const keys: ReferentKeys = { continuitySubjectKey: "same-subject" };
    expect(proveReferentIdentity({ ...base, candidateKeys: keys, incomingKeys: keys,
      atomicAuthority: true,
    })).toEqual({
      verdict: "unproven",
    });
  });
});

describe("proveReferentIdentity — anchors and precedence", () => {
  it("anchor conflict beats factKey equality", () => {
    const keys: ReferentKeys = { factKey: "same-fact-key" };
    const result = proveReferentIdentity({
      candidateText: "bug at continuity-report.ts:419 needs a fix",
      incomingText: "bug at continuity-report.ts:84 needs a fix",
      candidateKeys: keys,
      incomingKeys: keys,
      atomicAuthority: true,
    });
    expect(result).toEqual({ verdict: "conflict", conflict: "anchor-conflict" });
  });

  it("shared proof-grade anchor -> proven anchor-shared", () => {
    const result = proveReferentIdentity({
      candidateText: "Task kiln4run07: the first firing reached temperature",
      incomingText: "Task kiln4run07: every pot came out without cracks",
      candidateKeys: {},
      incomingKeys: {},
      atomicAuthority: true,
    });
    expect(result).toEqual({ verdict: "proven", proof: "anchor-shared" });
  });

  it("unrelated texts with no keys/anchors -> unproven default", () => {
    const result = proveReferentIdentity({
      candidateText: "completely unrelated statement about weather patterns today",
      incomingText: "an entirely different note about lunch plans tomorrow",
      candidateKeys: {},
      incomingKeys: {},
      atomicAuthority: true,
    });
    expect(result).toEqual({ verdict: "unproven" });
  });

  it("high text overlap with EMPTY keys and NO anchors -> unproven (no text-similarity proof arm, Codex P1)", () => {
    // A symmetric high-overlap reword with no keys and no anchors must NOT prove
    // identity: near-verbatim was removed as a proof arm because it fired on value
    // swaps (staging→production) and retired co-valid facts. Text heuristics may
    // only force keep-both, never positively permit supersession.
    const candidateText =
      "New caution for the glaze room: copper red turns brown when the kiln cools too fast because the surface reoxidises on the way down.";
    const incomingText =
      "New caution for the glaze room: copper red turns brown when the kiln cools too fast because the surface reoxidises on the way down, confirmed.";
    const result = proveReferentIdentity({
      candidateText,
      incomingText,
      candidateKeys: {},
      incomingKeys: {},
      atomicAuthority: true,
    });
    expect(result).toEqual({ verdict: "unproven" });
  });
});

// ---------------------------------------------------------------------------
// Rúnir-pn1l Q4 U0 (2026-07-07) — grade-specific rows (brief §4, Codex P2 #4,
// verified correct in prework). These exercise the interaction between
// proof-grade and conflict-only-grade labeled_id/tracker_id values under the
// setsEqual fix: a shared proof-grade value alone is not sufficient to prove
// when the all-grade sets disagree, and a shared conflict-only value alone
// never proves at all.
// ---------------------------------------------------------------------------
describe("proveReferentIdentity — grade-specific rows (Rúnir-pn1l Q4 U0)", () => {
  it("shared proof-grade labeled_id but all-grade sets differ -> conflict (Task bly4ezhko review alphabrief vs betabrief)", () => {
    // Candidate labeled_id anchors: {alphabrief: conflict-only, bly4ezhko: proof}.
    // Incoming labeled_id anchors: {betabrief: conflict-only, bly4ezhko: proof}.
    // All-grade sets {alphabrief, bly4ezhko} vs {betabrief, bly4ezhko} DIFFER despite
    // the shared proof-grade bly4ezhko -> setsEqual fails -> conflict (not shared).
    const result = proveReferentIdentity({
      candidateText: "Task bly4ezhko review alphabrief",
      incomingText: "Task bly4ezhko review betabrief",
      candidateKeys: {},
      incomingKeys: {},
      atomicAuthority: true,
    });
    expect(result).toEqual({ verdict: "conflict", conflict: "anchor-conflict" });
  });

  it("proof on one side only, weak/conflict-only on the other -> unproven ((ID: bidwfprbl) vs Task bidwfprbl)", () => {
    // Both sides extract the SAME labeled_id value "bidwfprbl" (all-grade sets are
    // equal, so setsEqual passes -> not a conflict), but the candidate's is proof-grade
    // (explicit "ID:" label) while the incoming's is conflict-only (bare "Task X" with
    // no digit -> WEAK_LABELED_ID_RE). The proof-grade intersection is empty (only one
    // side has a proof-grade hit for this value) -> unproven, not proven.
    const result = proveReferentIdentity({
      candidateText: "(ID: bidwfprbl)",
      incomingText: "Task bidwfprbl",
      candidateKeys: {},
      incomingKeys: {},
      atomicAuthority: true,
    });
    expect(result).toEqual({ verdict: "unproven" });
  });

  it("equal conflict-only tracker_id, no proof arm -> unproven (Rúnir-h3b.2 vs Rúnir-h3b.2)", () => {
    // tracker_id is CONFLICT-ONLY by design (never proof-grade), so an identical
    // tracker id on both sides yields an equal all-grade set (no conflict) but zero
    // proof-grade intersection -> unproven, never proven from a tracker id alone.
    const result = proveReferentIdentity({
      candidateText: "Rúnir-h3b.2",
      incomingText: "Rúnir-h3b.2",
      candidateKeys: {},
      incomingKeys: {},
      atomicAuthority: true,
    });
    expect(result).toEqual({ verdict: "unproven" });
  });
});

// ---------------------------------------------------------------------------
// Derivation sweep. Runs proveReferentIdentity on every row of
// supersede-derivation.json with EMPTY keys. The rows are invented; each
// classNote names the case it covers.
// ---------------------------------------------------------------------------
interface SupersedeDerivationRow {
  rowId: string;
  incomingText: string;
  candidateText: string;
  wouldSignal: string | null;
  label: "over_supersede" | "correct_supersede";
  expected: "block" | "allow";
  provable: true | false | "key-dependent";
  classNote: string;
}

const FIXTURE_PATH = resolve(
  "src/storage/writes/__tests__/fixtures/referent-identity/supersede-derivation.json",
);
const derivationRows: SupersedeDerivationRow[] = JSON.parse(readFileSync(FIXTURE_PATH, "utf8"));

describe("proveReferentIdentity — derivation sweep (supersede-derivation.json, keyless)", () => {
  it("every expected:block row yields unproven or conflict (0/46 may prove)", () => {
    const blockRows = derivationRows.filter((r) => r.expected === "block");
    expect(blockRows.length).toBe(46);
    const wronglyProven: Array<{ rowId: string; verdict: unknown }> = [];
    for (const row of blockRows) {
      const verdict = proveReferentIdentity({
        candidateText: row.candidateText,
        incomingText: row.incomingText,
        candidateKeys: {},
        incomingKeys: {},
      atomicAuthority: true,
    });
      if (verdict.verdict === "proven") {
        wronglyProven.push({ rowId: row.rowId, verdict });
      }
    }
    expect(wronglyProven).toEqual([]);
  });

  it("no provable:true allow row remains (Rúnir-pn1l Q4 U0, 2026-07-07): every keyless-allow row now needs key fuel", () => {
    // A shared proof-grade id never outweighs a same-kind id that differs: the anchor
    // conflict is decided before any key is compared, so those rows are block rows
    // (block-04 to block-09), not allow rows that text alone could prove.
    const provableTrueRows = derivationRows.filter((r) => r.expected === "allow" && r.provable === true);
    expect(provableTrueRows.map((r) => r.rowId).sort()).toEqual([]);
  });

  it("emits a summary (non-asserting) for provable:key-dependent rows — keyless unproven is expected", () => {
    const keyDependentRows = derivationRows.filter((r) => r.provable === "key-dependent");
    // Correct supersessions that need a shared key or tags; text alone cannot prove them.
    expect(keyDependentRows.length).toBe(5);
    for (const row of keyDependentRows) {
      const verdict = proveReferentIdentity({
        candidateText: row.candidateText,
        incomingText: row.incomingText,
        candidateKeys: {},
        incomingKeys: {},
      atomicAuthority: true,
    });
      console.log(
        JSON.stringify({ step: "key_dependent_summary", rowId: row.rowId, keylessVerdict: verdict.verdict, classNote: row.classNote }),
      );
    }
  });
});
