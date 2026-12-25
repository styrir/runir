import type { ScopeFilter } from "./query/scope-predicate.js";
import type { SearchHit } from "../domain/memory/types.js";
import { listKeptBothLinksFrom } from "../storage/surreal/phase2-store.js";
import type { SurrealClient } from "../storage/surreal/surreal-client.js";
import { conflictingSubjects, hasCorrectionMarker, sharesSlotTags } from "../storage/writes/write-signals.js";
import { approximateTokens } from "./policy/preference-packet.js";
import { formatRecallInjectionFromRendered, resolveBudgetTokens } from "./selection/recall-selection.js";

const recordedAt = (hit: SearchHit): number => Date.parse(hit.createdAt ?? "");
const day = (hit: SearchHit): string => new Date(recordedAt(hit)).toISOString().slice(0, 10);

// Only a verified link supplies the newer fact's tags (empty for bare saves).
type KeptLinks = ReadonlyArray<readonly [string, string, string[]?]>;

function bearsOn(early: SearchHit, late: SearchHit, links: KeptLinks | null): boolean {
  const root = late.lineageRootId;
  if (root && root !== late.id) return early.id === root || early.lineageRootId === root;
  // Never guess a sibling when a partner was omitted or the read failed.
  if (!links) return false;
  if (links.some(([from, to, tags]) => tags && from === late.id && to === early.id)) return true;
  if (links.some(([a, b]) => a === late.id || b === late.id || a === early.id || b === early.id)) return false;
  return !conflictingSubjects(early.tags, late.tags) && sharesSlotTags(early.tags, late.tags);
}

/**
 * Marks a change at recall time; nothing is stored or retired. When the
 * selection holds an older fact and a newer one that carries a correction
 * marker and bears on it (see bearsOn), both lines get
 * their recorded date and the older one a neutral note. When both facts of a
 * stored kept-both link are selected, both lines get their date and a note that
 * the other records a different value. A lone endpoint gets a note only
 * with a verified partner. No note says which line holds now.
 * Without such a pair, or when the notes would break the request's token
 * ceiling, the input array is returned untouched.
 */
export function markRecordedChanges(
  selected: SearchHit[],
  renderedText: string[],
  budgetTokens?: unknown,
  keptBothPairs: KeptLinks | null = [],
): string[] {
  const dated = (i: number) => i >= 0 && !!renderedText[i]?.trim() && Number.isFinite(recordedAt(selected[i]));
  const older = new Set<number>();
  const newer = new Set<number>();
  const linked = new Set<number>();
  const lone = new Map<number, string>();
  selected.forEach((late, n) => {
    if (!renderedText[n]?.trim() || !hasCorrectionMarker(late.tags)) return;
    selected.forEach((early, o) => {
      if (!renderedText[o]?.trim() || !(recordedAt(early) < recordedAt(late))) return;
      if (!bearsOn(early, late, keptBothPairs)) return;
      older.add(o);
      newer.add(n);
    });
  });
  for (const [a, b, tags] of keptBothPairs ?? []) {
    if (!tags) continue;
    const i = selected.findIndex((hit) => hit.id === a);
    const j = selected.findIndex((hit) => hit.id === b);
    if (i === j) continue;
    if (i >= 0 && j >= 0) {
      if (!dated(i) || !dated(j)) continue;
      linked.add(i);
      linked.add(j);
      continue;
    }
    const index = Math.max(i, j);
    if (!dated(index)) continue;
    if (hasCorrectionMarker(tags)) {
      lone.set(index, " Another memory records a change that may bear on this.");
    } else if (!lone.has(index)) {
      lone.set(index, " Another memory records a different value.");
    }
  }
  if (!older.size && !linked.size && !lone.size) return renderedText;
  const marked = renderedText.map((line, i) => {
    if (!older.has(i) && !newer.has(i) && !linked.has(i) && !lone.has(i)) return line;
    const notes = [
      older.has(i) ? " A later memory in this list records a change that may bear on this." : "",
      linked.has(i) ? " Another memory in this list records a different value." : lone.get(i) ?? "",
    ].join("");
    return `[Recorded ${day(selected[i])}.${notes}] ${line}`;
  });
  const ceiling = resolveBudgetTokens(budgetTokens);
  const overBudget = ceiling !== undefined
    && approximateTokens(formatRecallInjectionFromRendered(marked) ?? "") > ceiling;
  return overBudget ? renderedText : marked;
}

// Keep hidden endpoints for the slot veto. Null distinguishes a failed read from no links.
export async function readKeptBothPairs(
  db: SurrealClient, userId: string, selected: SearchHit[], scopeFilter: ScopeFilter,
): Promise<KeptLinks | null> {
  const ids = new Set(selected.map((hit) => hit.id));
  try {
    return await listKeptBothLinksFrom(db, userId, [...ids], scopeFilter);
  } catch (err) {
    console.warn("runir-service: kept-both link read failed:", err);
    return null;
  }
}
