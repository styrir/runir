# The change notice goes only on the fact a correction bears on

How often capture's unique same-slot rule (below) links the wrong fact on real captures
is **not measured**. The replay release check shows only that recall is unchanged when no
link exists. Its corpus has no correction-tagged capture, so neither link rule can fire
there. The known behaviour is the false-link case and the two-candidate guard under
[Below the merge band](#below-the-merge-band).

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

Below the merge band (cosine 0.85) a tagged correction that matched nothing can still
link. Capture looks at the five most similar facts from the last 72 hours. If exactly
one shares two slot tags with the correction and names no different subject, the
correction links to it. Similarity only ranks those candidates. Zero or several
qualifying facts mean no link. The relation's `provenance` is `unique_slot_candidate`
for these links and unset for merge-band and explicit-save links, so they can be
counted or removed on their own. This is what lets the
[paused-work](../agent-guidance/verify-runir/features/resume-paused-work.md) pause,
recalled alone, say a change was recorded: the pause and upgrade sit near 0.75.

Limit: a wrong lone candidate gets linked. If a staging correction arrives when only
the production row of the same project exists, both name the same subject, so the
correction links to production and production recalled alone carries the change
notice. A second fact in the slot prevents this. The route case below shows both.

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

### Below the merge band

`src/__tests__/recorded-change-route.test.ts`, two cases through the real routes:

- The paused-work pause and upgrade (word-count test embeddings, below the merge band).
  Capture creates both, and the upgrade links to the pause with `provenance`
  `unique_slot_candidate`. A replayed capture creates nothing and adds no link. Recall with
  `tags: ["blocker"]` returns only the pause, as
  `[Recorded <date>. Another memory records a change that may bear on this.] The Orders API v2 migration is paused ...`.
  The pause stays active.
- The false-link case. Production is the only Lark row, and a staging correction tagged
  `update` arrives. Both name `subject:lark`, so the correction links to production.
  With a production row and a QA row in the slot, the same correction links to nothing.

With `write-arbitrator.ts` at `c6642437`, both cases failed on the missing link:
`expected [] to match object [{ in, out, provenance: "unique_slot_candidate" }]`.
The [pause-only transcripts](../agent-guidance/verify-runir/transcripts/resume-paused-work-pause-only.md)
show the same change through the isolated service.

### Turn-by-turn replay, off against on

`npx tsx scripts/turn-by-turn-replay-harness.ts --source-recall=both` on 25 December 2026,
with the harness listing each scenario's `kept_both` links by rule. Reports are under
`.styrir/analysis/replay-harness/` (ignored).

| | Rule reverted (`c6642437` arbitration) | With the rule (`8ac97260`) |
| --- | --- | --- |
| Scenarios passed (off, on, on repeat) | 12 of 12 | 12 of 12 |
| Turns whose selection changed, off against on | 21 of 124 | 19 of 124 |
| Turns whose selection changed, on against repeat | 11 | 16 |
| Exact detail recovered, off / on | 0 / 6 | 0 / 6 |
| Positive controls, correction leaks, forbidden fragments | 3 of 3, 0, 0 | 3 of 3, 0, 0 |
| `kept_both` links, merge band / unique slot | 0 / 0 | 0 / 0 |
| Lines with a `[Recorded` prefix, any mode | 0 | 0 |

The selection differences fall within the gap between one run and its repeat. No pair
could be listed for review because neither rule linked anything.
