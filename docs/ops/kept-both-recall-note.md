# Recall notes a linked kept-both pair

## Change

When recall selects both facts of a stored `kept_both` link (see
[the link](kept-both-link.md)), each line gets its recorded date and a neutral note:

```
- [Recorded 2026-12-25. Another memory in this list records a different value.] Northwind runs client 3.2.
- [Recorded 2026-12-25. Another memory in this list records a different value.] Northwind runs client 4.1.
```

When recall selects just one endpoint, the date belongs to the selected fact.
A correction marker on the newer (`in`) fact gives the first wording below.
A link without that marker gives the second. The partner contributes no text.

```text
- [Recorded 2026-11-18. Another memory records a change that may bear on this.] Migration paused.
- [Recorded 2026-12-25. Another memory records a different value.] Northwind runs client 4.1.
```

Neither wording declares a winner or authorizes action. The note changes no
stored fact, rank or score. A retired or inaccessible endpoint supplies no
note or date. Forget deletes the edge and Restore leaves it deleted.

If the change notice from [change-notice pairing](change-notice-pairing.md) also applies to
a line, the line carries one bracket: the date once, the change sentence, then the
difference sentence. With no change pair and no linked pair the rendered lines are
returned as they were, byte for byte. When the marks would break the request's token
ceiling, recall returns the lines unmarked.

## The read and its cost

Both the continuity and main paths pass the same recall scope filter to
`readKeptBothPairs`. Even for a single selection, `listKeptBothLinksFrom`
walks the selected records' incident edges in both directions, restricted to
the user and `kept_both`. In the same statement it reads the distinct endpoint
records by ID. Both user fields must match, both active flags must be true,
and session, stale, path, client and project restrictions apply as in retrieval.
A scoped grant requires its exact project and no conflicting provenance.
Selection filters like `since` and tags can omit an otherwise readable partner.

Only IDs and tags are projected. A hidden endpoint can still prevent a false
slot match. A failed read logs a warning, suppresses link and slot notices
and leaves independent lineage checks intact.

At `2b2371c9`, `npx tsx scripts/measure-kept-both-read.ts 20000` used two
synthetic users with 20,000 relations each and one omitted partner. Over
50 reads after 10 warmups, eight selected IDs took 1.07 ms p50 and 1.28 ms
p95 including endpoint checks. Edges alone took 0.71 and 0.92 ms, and the
user-wide scan took 26.49 and 27.65 ms. A single ID with a visible partner
took 0.94 and 1.19 ms. The edge walk avoided a user-wide scan.

Timing may reveal a difference. A single scoped lookup with a hidden partner
took 1.37 ms p50 and 6.27 ms p95 versus 1.00 and 1.23 ms without a kept link.
These are database timings from one run. End-to-end distinguishability is unknown.

### Earlier measurements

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

Both reads returned the same one pair.

## One fact through the service

On 25 December 2026 the isolated service stored Northwind clients 3.2 and
4.1 using the [save recipe](../agent-guidance/verify-runir/features/correct-a-value-by-store.md).
Setting `since` between saves returned only 4.1. On `5ec50a3c` its line was
plain. On `2b2371c9` it matched the 4.1 example above. Both facts remained in
`/memory/list`. Without the cutoff the paired lines matched the baseline
byte for byte. After Forget of 3.2 both runs returned the same plain 4.1 line.

## Turn-by-turn replay release check

On 25 December 2026 at `2b2371c9`, the synthetic replay with
`--source-recall=both` passed 12 of 12 scenarios (four each off, on and
on repeat). Of 124 turns, selection differed on 17 off versus on and 24
on versus its repeat. Exact detail recovery rose from zero to six.
All three positive controls passed. No forbidden fragments, ineligible
excerpts (12 cases) or retired excerpts (three cases) appeared.
No replay turn produced a lone note. The isolated service and scoped
route test cover that behavior directly.

### Earlier release check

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
- An in-list difference takes priority over an omitted partner on the same line.
- Pairs saved before links were stored, or whose match failed link validation, have no
  link and no note. There is no backfill.
