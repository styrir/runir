# The change notice goes only on the fact a correction bears on

## Change

`markRecordedChanges` in `src/recall/recorded-change.ts` paired any newer fact with a
correction marker to every older fact sharing two slot tags. In the Q7 real-capture run
(the real-capture correction record in `docs/ops/`, §4.2) the staging correction and its reversal shared
`owner:project` and `subject:lark` with the unchanged production row, so production got
"A later memory in this list records a change that may bear on this."

## How recall chooses the older fact

For a newer fact with a correction marker, `markRecordedChanges` checks these in order.

1. An applied correction carries the lineage root of the fact it replaced. Only the
   root or a fact in that lineage can get the change notice.
2. A correction kept beside its match points to that fact with a
   [kept_both link](kept-both-link.md). Only the target of that outgoing link can
   get the notice. If either fact has a link elsewhere, sharing a slot is insufficient.
   An absent partner gets no line and contributes no text.
3. When neither fact has a link, two shared slot tags and no conflicting subjects
   still qualify. This preserves notices for unlinked pairs captured before links
   existed. There is no backfill. These pairs can still mark a same-slot sibling.
   A failed link read disables this fallback.

## What capture stores

When arbitration keeps a tagged correction, it passes the matched id through the
create path. The correction must have a compatible correction target or share a
slot with the merge or near-duplicate candidate. Conflicting subjects veto a link.
Similarity alone cannot create a link or retire a fact. The slot helpers and
arbitration outcomes are unchanged.

`upsertMemory` creates the fact and relates it to the match in one transaction.
For user-scoped captures, the two sessions can differ. The transaction checks
the prior session against the candidate's session, along with user, scope, path,
active status, absence of protected lineage and the exact stored text. If that
check fails, the new fact stands alone. Explicit saves keep their session check.

Recall walks both directions of the selected facts' edges in the same batched
read. It keeps endpoint ids to exclude false slot matches even if only one end
was selected. A [lone endpoint](kept-both-recall-note.md) can mention a
change only if both facts remain active and readable. With both selected, the
difference note shares a bracket with the change notice. If the marks exceed the token ceiling, recall returns the plain lines.

## Evidence

`src/__tests__/recall-output-rendering.test.ts`, the change-notice case:

- Q7 shape, with the real run's tags: production row, staging correction, staging reversal
  (both carrying the replaced staging row's lineage root). On `2c489ce9` the production
  line came back as `[Recorded 2026-12-25. A later memory in this list records a change
  that may bear on this.] Lark production booking ...`; with the change no line is marked.
- If the replaced staging row is still in the list, it gets the notice and production does
  not.
- The Northwind pair (kept both, no lineage) still gets its notice; the existing unchanged
  cases and the token-ceiling fallback pass.

`src/__tests__/recorded-change-route.test.ts`, through the real capture and recall routes on
an owned in-memory SurrealDB with fixture facts and word-count test embeddings:

- Capture stores the production and staging rows, then a staging correction tagged
  `update`/`supersedes_prior`. Capture supersedes the staging row, so the stored correction
  carries its lineage root; recall reads that root from the stored record.
- Recall returns production and the correction and not the replaced staging value.
- With the `2c489ce9` version of `recorded-change.ts` the production line came back as
  `- [Recorded 2026-12-25. A later memory in this list records a change that may bear on
  this.] User recorded the Lark production booking as Heron-...`. With the change no line
  carries the notice.

### Kept correction and replay

The second case in the same route suite captures production, staging and a
staging correction in three sessions. On both `3b788eb8` and `0dbdb306` all
three writes created facts, there was no link and both older lines carried the
change notice. With the new rule the correction points to staging once, including
after replay. The case checks these whole lines from `prependContext` (order
independent).

```text
- [Recorded 2026-12-25. Another memory in this list records a different value.] The Lark staging booking uses Tern on violet. This is for the weekly rehearsal before every release to check migration scripts and smoke tests.
- [Recorded 2026-12-25. A later memory in this list records a change that may bear on this. Another memory in this list records a different value.] The Lark staging booking uses Plover on amber. This is for the weekly rehearsal before every release to check migration scripts and smoke tests.
- The Lark production booking uses Heron on the granite lane.
```

Removing just the link from the throwaway store makes the same three rows behave
like pre-link records. Both older rows get the change notice again and recall
creates no link. The [paused-work journey](../agent-guidance/verify-runir/transcripts/resume-paused-work-kept-correction.md)
also covers an unlinked pair and a control with no upgrade.
