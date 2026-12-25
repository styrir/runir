# Links between facts kept together

An unnamed explicit save can carry a value absent from a similar fact. When
the value-preservation guard keeps both, check the reverse direction too.
Only if the matched fact also has a value absent from the save do we record
a difference. Similarity or extra detail alone is insufficient. Neither a
match nor a link authorizes retirement.

Store one `kept_both` edge in `semiote_relations`, with the new fact as
`in` and its match as `out`. This preserves direction without changing either
fact's payload, lineage or rank. Commit the edge with the new fact. An
identical replay skips the save. The existing unique index on
`(in, out, kind)` also prevents duplicate edges. Startup already ensures
the table, string kind and index with `IF NOT EXISTS`. No schema change,
manual migration or similarity-based backfill of earlier pairs is needed.

Read either end with `listSemioteRelationsForIds(db, userId, ids)` in
`src/storage/surreal/phase2-store.ts` and filter to `kind === "kept_both"`.
The query is user-scoped. Readers must check visibility and active status
of both facts before revealing a difference. Forget by id or query removes
incident links in the same transaction, including soft inactivation.
Restoring a forgotten fact leaves those links deleted.
Source-session erasure already deletes incident relations.

Forget filters both endpoints and may scan a user's relations. For recall,
batch the candidate ids in one read and measure the query on large stores.

Recall does not consume these edges yet. Later, recall can mark a pair
when both facts appear. Capture can reuse the edge for its own kept-both
decision to target a notice without guessing from shared tags. A changed
constraint check can start at the older fact and follow the edge back to
the newer one even when retrieval missed it.
