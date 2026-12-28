import { describe, it, expect, afterEach, vi } from "vitest";
import { readFileSync, writeFileSync, mkdtempSync, rmSync } from "node:fs";
import { resolve, join } from "node:path";
import { tmpdir } from "node:os";
import {
  EMPTY_PROFILE,
  parseRankingProfiles,
  loadRankingProfiles,
  resolveRankingProfile,
  resetRankingProfileCacheForTests,
  type RankingProfile,
} from "../recall/policy/ranking-profile";
import { collapseContradictions } from "../recall/selection/recall-selection";
import type { SearchHit } from "../domain/memory/types";

const PROFILE_PATH = resolve(process.cwd(), "config/ranking-profiles.runir.json");

function loadRunirProfile(): RankingProfile {
  return parseRankingProfiles(JSON.parse(readFileSync(PROFILE_PATH, "utf8"))).get("owner")!;
}

afterEach(() => {
  resetRankingProfileCacheForTests();
  vi.unstubAllEnvs();
});

describe("ranking-profile: file loads + compiles", () => {
  it("parses the checked-in runir profile without error", () => {
    const profile = loadRunirProfile();
    expect(profile).toBeDefined();
    expect(Object.keys(profile.staleSignals).sort()).toEqual(
      ["architecture", "current_status", "debugging", "recent_work", "schema", "session_opener"],
    );
  });
});

// ── PROFILE-EQUALITY: intents that shared one hard-coded pattern set still do ──

describe("ranking-profile: equality with the removed constants (behavior-frozen)", () => {
  const profile = loadRunirProfile();

  it("STALE_SIGNALS.current_status === STALE_SIGNALS.session_opener (identical pattern set)", () => {
    const cs = profile.staleSignals.current_status.map((re) => re.source + "|" + re.flags);
    const so = profile.staleSignals.session_opener.map((re) => re.source + "|" + re.flags);
    expect(so).toEqual(cs);
  });
});

// ── FRESH-TENANT: with no profile configured, contradiction collapse runs clean ──

describe("ranking-profile: fresh tenant (EMPTY_PROFILE) = clean behavior", () => {
  it("collapseContradictions does not collapse the rename pair with no profile", () => {
    const hits: SearchHit[] = [
      { id: "old", text: "All memory writes go through writeWithArbitration() for dedup.", score: 0.85, createdAt: "2026-03-10" },
      { id: "new", text: "The core write arbitration function is named arbitrateWrite.", score: 0.87, path: "/x", createdAt: "2026-03-29" },
    ];
    expect(collapseContradictions(hits)).toHaveLength(2);
  });
});

// ── load + resolve cache ──

describe("ranking-profile: load + resolve", () => {
  let tmp: string | undefined;

  afterEach(() => {
    if (tmp) {
      rmSync(tmp, { recursive: true, force: true });
      tmp = undefined;
    }
  });

  it("loadRankingProfiles(path) resolves the owner profile and falls back to EMPTY for others", () => {
    loadRankingProfiles(PROFILE_PATH);
    const owner = resolveRankingProfile("owner");
    expect(owner.knownRenames).toHaveLength(1);
    expect(resolveRankingProfile("stranger")).toBe(EMPTY_PROFILE);
  });

  it("loadRankingProfiles(undefined) returns a quiet empty map (path unset)", () => {
    // undefined takes the default parameter, which reads this variable.
    vi.stubEnv("RUNIR_RANKING_PROFILES", undefined);
    const map = loadRankingProfiles(undefined);
    expect(map.size).toBe(0);
    expect(resolveRankingProfile("owner")).toBe(EMPTY_PROFILE);
  });

  it("path SET but file is schema-invalid THROWS (fail loud)", () => {
    tmp = mkdtempSync(join(tmpdir(), "ranking-profile-"));
    const invalid = join(tmp, "invalid.json");
    // Valid JSON, but a userId-less profile entry fails the zod schema.
    writeFileSync(invalid, JSON.stringify({ profiles: [{ staleSignals: {} }] }), "utf8");
    expect(() => loadRankingProfiles(invalid)).toThrow();
  });

  it("path SET but file is MISSING THROWS (fail loud)", () => {
    tmp = mkdtempSync(join(tmpdir(), "ranking-profile-"));
    const missing = join(tmp, "does-not-exist.json");
    expect(() => loadRankingProfiles(missing)).toThrow();
  });
});
