# Recall notes a linked kept-both pair

## Change

When recall selects both facts of a stored `kept_both` link (see
[the link](kept-both-link.md)), each line gets its recorded date and a neutral note:

```
- [Recorded 2026-12-25. Another memory in this list records a different value.] Northwind runs client 3.2.
- [Recorded 2026-12-25. Another memory in this list records a different value.] Northwind runs client 4.1.
```

Neither line is called current. Nothing is stored, retired, reordered or rescored.
The note disappears once either fact is retired (a named replace, Forget), because recall
no longer selects both. A pair without a stored link gets no note: recall never infers a
pair from wording, tags, slot or a save's `matchedId`.

If the change notice from [change-notice pairing](change-notice-pairing.md) also applies to
a line, the line carries one bracket: the date once, the change sentence, then the
difference sentence. With no change pair and no linked pair the rendered lines are
returned as they were, byte for byte. When the marks would break the request's token
ceiling, recall returns the lines unmarked.

`orchestrateRecall` calls `readKeptBothPairs` in `src/recall/recorded-change.ts` at both
places it calls `markRecordedChanges` (the continuity path and the main path). It makes
one read per recall, for all the selected ids together, and only when at least two facts
are selected. A pair counts only when both ends are in the selection, which recall has
already limited to the caller's active, authorized facts. A failed read logs a warning
and recall goes on unmarked.

## The read and its cost

The read is `listKeptBothLinksFrom` in `src/storage/surreal/phase2-store.ts`:

```sql
SELECT VALUE <->semiote_relations[WHERE kind = 'kept_both' AND user_id = $userId].{ in, out }
FROM [type::record('semiote', '<id>'), ...];
```

The current read walks both directions and returns each directed pair once via
`array::distinct(array::flatten(...))`. The [change notice](change-notice-pairing.md)
needs to know when either fact has an off-list partner. Only pairs with both
facts selected get a difference note. The earlier measurements below used
outgoing edges only.

With the bidirectional walk, the same benchmark at 20,000 relations per user
returned one pair in 1.70 ms p50 and 3.25 ms p95. The scan took 31.42 and
38.99 ms. The walk's plan still avoided the user-wide scan.

The first version used `listSemioteRelationsForIds`
(`user_id = $userId AND (in IN [...] OR out IN [...])`). Its plan reads every relation of
the user through `idx_semiote_rel_user_scope` and filters them. The `derived_from` source
links make that count grow with the store.

`npx tsx scripts/measure-kept-both-read.ts <relationsPerUser>` builds a throwaway embedded
store (the pinned engine the service uses) with two synthetic users, one fact and one
source per relation, 1 in 100 relations `kept_both`. It times 50 reads of eight selected
ids after 10 warm-up reads and checks each plan. Run on 25 December 2026 at `b6a73df5`:

| Relations per user | Old read p50 / p95 | New read p50 / p95 | Old plan reads the user's relations | New plan does |
| --- | --- | --- | --- | --- |
| 2,000 | 2.9 / 3.1 ms | 0.7 / 0.9 ms | yes | no |
| 20,000 | 30.1 / 44.7 ms | 1.8 / 3.8 ms | yes | no |

Both reads returned the same one pair. The store was not measured at the owner's size,
and the new read still costs about a millisecond or two on every recall that selects two or
more facts, linked or not.

## Turn-by-turn replay release check

`npx tsx scripts/turn-by-turn-replay-harness.ts --source-recall=both`, as
[the source-layer README](../../scripts/source-layer/README.md) describes: throwaway homes,
fresh embedded stores, no model keys. It ran on the starting revision `edfc76b4` and on
`b6a73df5`. Reports are under `.styrir/analysis/replay-harness/` (ignored).

| | `edfc76b4` | `b6a73df5` |
| --- | --- | --- |
| Scenarios passed (off, on, on repeat) | 12 of 12 | 12 of 12 |
| Turns, off against on | 124 | 124 |
| Turns whose selection changed with excerpts on | 12 | 12 |
| Exact detail recovered, off / on | 0 / 6 | 0 / 6 |
| Lines with a `[Recorded` date or note, any mode | 0 | 0 |

At those revisions capture stored no `kept_both` links, so the replay shows
that recall without a link is unchanged, not the note itself (the route test and the
[journey](../agent-guidance/verify-runir/transcripts/correct-a-value-by-store-note.md)
show the note). Between the two revisions, the context of 9 of 124 turns differed with
excerpts off and 18 with them on. These are marginal picks among generated facts. Two
runs of one revision differ the same way: on against its repeat, 18 turns at both
revisions.

## Limits

- The note does not say which value holds. Two saves on the same day show the same date.
- When recall returns only one fact of a pair, that line is unmarked.
- Pairs saved before links were stored, or whose match failed link validation, have no
  link and no note. There is no backfill.
