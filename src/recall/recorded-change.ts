import type { SearchHit } from "../domain/memory/types.js";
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
 * their recorded date and the older one a neutral note. The note does not say
 * which line holds now. Without such a pair, or when the notes would break the
 * request's token ceiling, the input array is returned untouched.
 */
export function markRecordedChanges(selected: SearchHit[], renderedText: string[], budgetTokens?: unknown): string[] {
  const older = new Set<number>();
  const newer = new Set<number>();
  selected.forEach((late, n) => {
    if (!renderedText[n]?.trim() || !hasCorrectionMarker(late.tags)) return;
    selected.forEach((early, o) => {
      if (!renderedText[o]?.trim() || !(recordedAt(early) < recordedAt(late))) return;
      if (!bearsOn(early, late)) return;
      older.add(o);
      newer.add(n);
    });
  });
  if (older.size === 0) return renderedText;
  const marked = renderedText.map((line, i) => {
    if (older.has(i)) return `[Recorded ${day(selected[i])}. A later memory in this list records a change that may bear on this.] ${line}`;
    return newer.has(i) ? `[Recorded ${day(selected[i])}.] ${line}` : line;
  });
  const ceiling = resolveBudgetTokens(budgetTokens);
  const overBudget = ceiling !== undefined
    && approximateTokens(formatRecallInjectionFromRendered(marked) ?? "") > ceiling;
  return overBudget ? renderedText : marked;
}
