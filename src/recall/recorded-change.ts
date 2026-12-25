import type { SearchHit } from "../domain/memory/types.js";
import { listKeptBothLinksFrom } from "../storage/surreal/phase2-store.js";
import type { SurrealClient } from "../storage/surreal/surreal-client.js";
import { conflictingSubjects, hasCorrectionMarker, sharesSlotTags } from "../storage/writes/write-signals.js";
import { approximateTokens } from "./policy/preference-packet.js";
import { formatRecallInjectionFromRendered, resolveBudgetTokens } from "./selection/recall-selection.js";

const recordedAt = (hit: SearchHit): number => Date.parse(hit.createdAt ?? "");
const day = (hit: SearchHit): string => new Date(recordedAt(hit)).toISOString().slice(0, 10);

/**
 * Whether a newer correction bears on an older fact. A correction that capture
 * already applied carries the lineage root of the fact it replaced, so it bears
 * only on facts of that lineage, never on a sibling in the same slot. A
 * correction capture did not apply (kept both) has only the slot to go on:
 * shared slot tags and no conflicting subjects.
 */
function bearsOn(early: SearchHit, late: SearchHit): boolean {
  const root = late.lineageRootId;
  if (root && root !== late.id) return early.id === root || early.lineageRootId === root;
  return !conflictingSubjects(early.tags, late.tags) && sharesSlotTags(early.tags, late.tags);
}

/**
 * Marks a change at recall time; nothing is stored or retired. When the
 * selection holds an older fact and a newer one that carries a correction
 * marker and bears on it (see bearsOn), both lines get
 * their recorded date and the older one a neutral note. When both facts of a
 * stored kept-both link are selected, both lines get their date and a note that
 * the other records a different value. No note says which line holds now.
 * Without such a pair, or when the notes would break the request's token
 * ceiling, the input array is returned untouched.
 */
export function markRecordedChanges(
  selected: SearchHit[],
  renderedText: string[],
  budgetTokens?: unknown,
  keptBothPairs: ReadonlyArray<readonly [string, string]> = [],
): string[] {
  const dated = (i: number) => i >= 0 && !!renderedText[i]?.trim() && Number.isFinite(recordedAt(selected[i]));
  const older = new Set<number>();
  const newer = new Set<number>();
  const linked = new Set<number>();
  selected.forEach((late, n) => {
    if (!renderedText[n]?.trim() || !hasCorrectionMarker(late.tags)) return;
    selected.forEach((early, o) => {
      if (!renderedText[o]?.trim() || !(recordedAt(early) < recordedAt(late))) return;
      if (!bearsOn(early, late)) return;
      older.add(o);
      newer.add(n);
    });
  });
  for (const [a, b] of keptBothPairs) {
    const i = selected.findIndex((hit) => hit.id === a);
    const j = selected.findIndex((hit) => hit.id === b);
    if (i === j || !dated(i) || !dated(j)) continue;
    linked.add(i);
    linked.add(j);
  }
  if (older.size === 0 && linked.size === 0) return renderedText;
  const marked = renderedText.map((line, i) => {
    if (!older.has(i) && !newer.has(i) && !linked.has(i)) return line;
    const notes = [
      older.has(i) ? " A later memory in this list records a change that may bear on this." : "",
      linked.has(i) ? " Another memory in this list records a different value." : "",
    ].join("");
    return `[Recorded ${day(selected[i])}.${notes}] ${line}`;
  });
  const ceiling = resolveBudgetTokens(budgetTokens);
  const overBudget = ceiling !== undefined
    && approximateTokens(formatRecallInjectionFromRendered(marked) ?? "") > ceiling;
  return overBudget ? renderedText : marked;
}

/**
 * Reads the stored kept-both links among the selected facts in one batched,
 * user-scoped query that walks the selected facts' outgoing edges. A link runs
 * from the newer fact, so when both ends are selected it starts at one of them.
 * A pair counts only when both ends are selected, which means recall already
 * authorized both and found both active. A failed read yields no pairs, so
 * recall goes on unmarked.
 */
export async function readKeptBothPairs(db: SurrealClient, userId: string, selected: SearchHit[]): Promise<Array<[string, string]>> {
  const ids = new Set(selected.map((hit) => hit.id));
  if (ids.size < 2) return [];
  try {
    return (await listKeptBothLinksFrom(db, userId, [...ids])).filter(([newer, matched]) => ids.has(newer) && ids.has(matched));
  } catch (err) {
    console.warn("runir-service: kept-both link read failed:", err);
    return [];
  }
}
