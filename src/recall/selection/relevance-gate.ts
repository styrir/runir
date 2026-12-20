import type { ScoreStageAttribution } from "../../domain/memory/retrieval.js";

/** Bounded-float env read in [0,1] with a safe fallback (non-numeric/blank/out-of-range → fallback). */
function boundedFloatEnv(name: string, fallback: number): number {
  const raw = process.env[name];
  if (raw === undefined || raw.trim() === "") return fallback;
  const n = Number(raw);
  return Number.isFinite(n) && n >= 0 && n <= 1 ? n : fallback;
}

/** Resolve the active recall relevance floor dynamically from env, falling back to RECALL_RELEVANCE_FLOOR. */
export function resolveRecallRelevanceFloor(fallback = RECALL_RELEVANCE_FLOOR): number {
  return boundedFloatEnv("RUNIR_RECALL_RELEVANCE_FLOOR", fallback);
}

/**
 * Recall relevance floor (Rúnir-2i8k) — TOP-HIT gate on the TURN path. When > 0, if the top
 * selected memory's POST-RERANK COSINE score is below this floor, /hooks/recall returns an empty
 * result instead of injecting the weak top-K tail (an off-topic query with nothing relevant).
 *
 * Lives HERE (not src/shared/config.ts) on purpose: the orchestrator's many unit/integration tests
 * `vi.mock("../shared/config.js")`, so a new config export would crash those mocks. This module is
 * not mocked, so the orchestrator reads the floor without disturbing them.
 *
 * CODE DEFAULT 0 = OFF (matches the RERANK_CANDIDATE_FLOOR convention: a tuned recall knob is opt-in
 * via env, so the test suite + fresh checkouts are unaffected). The CALIBRATED production value is
 * 0.55; enable it in prod by setting RUNIR_RECALL_RELEVANCE_FLOOR=0.55 in the launchd plist (prod is
 * the local :7700 service). Calibration (2026-06-21) from the conv-26 L2 report: correct golds, when retrieved, score
 * >= 0.5615 (min; p5 0.598; median 0.70) — NONE below 0.55 — while observed off-topic junk scores
 * <= 0.53. 0.55 sits in that gap: simulated 0/40 retrieved golds at risk (zero recall@5 loss on
 * conv-26) while dropping the junk band. Set the env var to 0 for instant rollback.
 * See docs/analysis/2026-06-21-relevance-gate-calibration.md. Cosine scores are in [0,1].
 */
export const RECALL_RELEVANCE_FLOOR = boundedFloatEnv("RUNIR_RECALL_RELEVANCE_FLOOR", 0);

/** Intents that legitimately ask for broad project continuity without repeating a specific topic. */
const CONTINUITY_EXEMPT_INTENTS = new Set([
  "pre_compaction",
  "post_compaction_validation",
  "current_status",
  "recent_work",
  "latest_state",
  "workflow_posture",
]);

/** Mid-band semantic confidence margin above `floor` and minimum pure-semantic ceiling. */
const MID_BAND_SEMANTIC_OFFSET = 0.15;
const MID_BAND_STRONG_FLOOR = 0.70;

/**
 * Closed-class English function words (articles, pronouns, prepositions, conjunctions,
 * auxiliaries, and basic determiners/adverbs) excluded from mid-band topical grounding.
 * Deliberately contains no domain verbs or fixture-specific words.
 */
const RELEVANCE_STOP_WORDS = new Set([
  "a", "about", "after", "all", "an", "and", "any", "are", "as", "at", "be", "because",
  "been", "before", "being", "between", "both", "but", "by", "can", "could", "did", "do",
  "does", "doing", "done", "for", "from", "had", "has", "have", "having", "here", "how",
  "i", "if", "in", "into", "is", "it", "its", "just", "me", "more", "most", "my", "no",
  "not", "now", "of", "off", "on", "one", "only", "or", "other", "our", "out", "over",
  "same", "should", "so", "some", "still", "such", "than", "that", "the", "their", "them",
  "then", "there", "these", "they", "this", "those", "through", "to", "too", "under",
  "up", "us", "very", "was", "we", "were", "what", "when", "where", "which", "while",
  "who", "why", "will", "with", "would", "yet", "you", "your",
]);

/** System/meta tags that do not represent topical domain overlap on their own. */
const META_TAGS = new Set(["update", "supersedes_prior", "invalidation", "no_longer_true"]);

export type RecallCallerKind = "auto_hook" | "deliberate";

export interface RelevanceGateContext {
  callerKind?: RecallCallerKind;
  prompt?: string;
  selected?: ReadonlyArray<{ text: string; tags?: string[] }>;
  projectKey?: string;
  requestedPath?: string;
}

function lightStem(token: string): string {
  if (/^\d+(?:\.\d+)+$/.test(token) || /^[a-z]+\d+$/.test(token)) return token;
  let stem = token;
  if (stem.length > 4 && stem.endsWith("ies")) {
    stem = `${stem.slice(0, -3)}y`;
  } else if (stem.length > 5 && stem.endsWith("ing")) {
    stem = stem.slice(0, -3);
  } else if (stem.length > 4 && stem.endsWith("ed")) {
    stem = stem.slice(0, -2);
  } else if (stem.length > 4 && stem.endsWith("es")) {
    stem = stem.slice(0, -2);
  } else if (stem.length > 3 && stem.endsWith("s") && !stem.endsWith("ss")) {
    stem = stem.slice(0, -1);
  }
  // Collapse doubled trailing consonant after -ed/-ing (e.g. stopped -> stop, running -> run).
  if (stem.length >= 4 && stem[stem.length - 1] === stem[stem.length - 2] && /[bcdfghjklmnpqrstvwxz]/.test(stem[stem.length - 1]!)) {
    stem = stem.slice(0, -1);
  }
  // Normalize trailing silent-e so pause/paused, upgrade/upgraded, write/writes, release/releases match.
  if (stem.length > 4 && stem.endsWith("e")) {
    stem = stem.slice(0, -1);
  }
  return stem;
}

function extractProjectSlugTokens(projectKey?: string, requestedPath?: string): Set<string> {
  const slugs = new Set<string>();
  const addSlug = (raw?: string) => {
    if (!raw) return;
    const stripped = raw.replace(/^project:/i, "").trim().toLowerCase();
    if (!stripped) return;
    slugs.add(stripped);
    slugs.add(lightStem(stripped));
    // Only split projectKey components (never multi-word directory basenames like north-migration
    // where splitting would strip legitimate topical domain words such as "migration").
    if (raw === projectKey) {
      for (const part of stripped.split(/[^a-z0-9]+/)) {
        if (part.length >= 2) {
          slugs.add(part);
          slugs.add(lightStem(part));
        }
      }
    }
  };
  if (projectKey) {
    addSlug(projectKey);
  } else if (requestedPath) {
    const base = requestedPath.replace(/\/+$/, "").split("/").pop();
    if (base && /^[a-z0-9]+$/i.test(base)) {
      addSlug(base);
    }
  }
  return slugs;
}

function extractTopicalStems(text: string, excluded: ReadonlySet<string>): Set<string> {
  const stems = new Set<string>();
  const matches = text.toLowerCase().match(/\d+(?:\.\d+)+|[\p{L}\p{N}]{3,}|[a-z]+\d+/gu) ?? [];
  for (const raw of matches) {
    if (RELEVANCE_STOP_WORDS.has(raw) || excluded.has(raw)) continue;
    const stemmed = lightStem(raw);
    const minLen = /^[a-z]+\d+$/.test(stemmed) ? 2 : 3;
    if (stemmed.length >= minLen && !RELEVANCE_STOP_WORDS.has(stemmed) && !excluded.has(stemmed)) {
      stems.add(stemmed);
    }
  }
  return stems;
}

function extractHitTopicalStems(
  selected: ReadonlyArray<{ text: string; tags?: string[] }>,
  excluded: ReadonlySet<string>,
): Set<string> {
  const stems = new Set<string>();
  for (const hit of selected) {
    for (const stem of extractTopicalStems(hit.text, excluded)) stems.add(stem);
    for (const tag of hit.tags ?? []) {
      const lower = tag.toLowerCase();
      if (lower.startsWith("speaker:") || lower.startsWith("project:") || META_TAGS.has(lower)) continue;
      const body = lower.includes(":") ? lower.slice(lower.indexOf(":") + 1) : lower;
      for (const stem of extractTopicalStems(body, excluded)) stems.add(stem);
    }
  }
  return stems;
}

/**
 * Relevance gate decision — should the TURN-path recall return EMPTY because the top hit is not
 * relevant enough? Pure + side-effect-free (unit-testable). True iff:
 *   1. the floor is enabled (> 0),
 *   2. there is a top hit,
 *   3. it is NOT the (retired) opener intent (`session_opener`),
 *   4. either:
 *      (a) the top hit carries a POST-RERANK COSINE score (`scoreStages.reranker.score`) strictly
 *          below `floor`. The floor is never compared with an uncalibrated RRF or overlay score
 *          (a hit with no reranker stage), OR
 *      (b) when `context.callerKind === "auto_hook"` (automatic hook turns ONLY — never deliberate
 *          agent-steered routes such as `/memory/think`) and `context` supplies the prompt and
 *          selected hits, the intent is not a broad continuity/status intent, the top hit has
 *          either no reranker score at all or one in the ambiguous mid-band below
 *          `strongSemanticFloor = max(floor + 0.15, 0.70)`, and the prompt shares ZERO non-project
 *          topical stems with any selected hit (preventing unrelated same-project code edits whose
 *          only shared word is the project slug from receiving the project's memories, with or
 *          without a reranker).
 */
export function relevanceGateDrops(
  topHit: { scoreStages?: ScoreStageAttribution } | undefined,
  floor: number,
  intentLabel: string,
  context?: RelevanceGateContext,
): boolean {
  if (floor <= 0 || !topHit || intentLabel === "session_opener") return false;
  const topCosine = topHit.scoreStages?.reranker?.score;
  // No reranker score (reranker off, down, or it scored nothing): the cosine
  // floor never applies to an uncalibrated score. Only the lexical rule below
  // can drop the turn, and only for an automatic hook.
  if (topCosine !== undefined && topCosine < floor) return true;

  if (
    context?.callerKind !== "auto_hook" ||
    !context.prompt ||
    !context.selected?.length ||
    CONTINUITY_EXEMPT_INTENTS.has(intentLabel)
  ) {
    return false;
  }
  const strongSemanticFloor = Math.max(floor + MID_BAND_SEMANTIC_OFFSET, MID_BAND_STRONG_FLOOR);
  if (topCosine !== undefined && topCosine >= strongSemanticFloor) return false;

  const excluded = extractProjectSlugTokens(context.projectKey, context.requestedPath);
  const promptStems = extractTopicalStems(context.prompt, excluded);
  if (promptStems.size === 0) return false;
  const hitStems = extractHitTopicalStems(context.selected, excluded);
  for (const stem of promptStems) {
    if (hitStems.has(stem)) return false;
  }
  return true;
}
