# Correct a value with an explicit save

An agent saves a value with the explicit save tool, then saves a corrected value later.
Recall should return the new value, and the old one should remain in the memory's
history. **Today both values are kept and the old one is not retired.** See
[Gotchas](#gotchas).

## Sub-features

- `store-correct-store` accepts the correction and retires the old value.
- `store-correct-recall` returns only the new value as current.
- `store-correct-history` keeps the old value reachable through lineage.

## How to get to it (user POV)

- Ask an agent with a Rúnir plugin to remember a value, then to remember its correction.
  The plugin's save tool sends `POST /memory/store` with `text`, `userId`, `client` and
  `scope`, and nothing else.
- Call `POST /memory/store` from any other client.

## Driving it with verify-runir

Preconditions: a fresh instance. The input files have the same four fields the plugin
sends.

- **Save the value.**
  `scripts/verify-runir.mjs call "$RUN" store-3 POST /memory/store $IN/store-version-3.json`.
  Expect status 200, an `id` and outcome `create`.
- **Save the correction.**
  `scripts/verify-runir.mjs call "$RUN" store-4 POST /memory/store $IN/store-version-4.json`.
  Expect status 200, a new `id` and outcome `supersede`.
- **Ask.** Wait two seconds.
  `scripts/verify-runir.mjs call "$RUN" version-question POST /hooks/recall $IN/client-version-question.json`.
  Expect client 4.1 and no line that says Northwind runs 3.2.
- **Read the history.** Take the `id` from the correcting save.
  `scripts/verify-runir.mjs call "$RUN" lineage GET "/memory/lineage/<id>?userId=verify-owner"`.
  Expect both values, with 3.2 inactive.
- **List what is stored.**
  `scripts/verify-runir.mjs call "$RUN" list POST /memory/list $IN/store-list.json`.
  Expect the 4.1 fact. This is the second route when the correcting save returns no `id`.

The control is [Correct a recorded value](correct-a-value.md). It sends the same two
sentences through `POST /hooks/capture` and passes.

## Gotchas

- **The correcting save is kept beside the old value, which is not retired.** It answers
  200 with a new `id`, outcome `create`, a `reason` starting `kept both` and the old
  fact's id in `matchedId`. Recall returns both "Northwind runs client 3.2." and
  "Northwind runs client 4.1." with nothing to mark the current one, and lineage does not
  link them. The expectations of `supersede`, a recall without 3.2 and an inactive 3.2 are
  not met. See the [final run](../transcripts/correct-a-value-by-store.md). Before this,
  the save was dropped and reported as a success: see the
  [baseline run](../transcripts/correct-a-value-by-store-baseline.md).
- The route takes bare text. It cannot carry the tags or the subject, predicate and value
  that let the capture route recognize a correction, and clients may not supply them.
  Similar wording alone never retires a fact, so the service keeps both. A save that
  carries a number, version, date, code or path the similar fact lacks is never skipped
  or folded into it. Whether an explicit save should be able to retire a fact, and on
  what proof, is an open product decision.
- A correction in different words is kept the same way. "Correction: Northwind upgraded
  to client 4.1 this morning and no longer runs 3.2." returned `create` with `kept both`.
  That input is not in `inputs/`, and the recipe does not use it.
- A skipped save says why in `reason` and names the fact it matched in `id` and
  `matchedId`. Saving "Northwind runs client 3.2." twice returns `skip` the second time,
  and so does saving a skipped wording again.
- The guard reads only numbers, versions, dates, codes and paths. A changed value written
  as an ordinary word, such as a different city, is outside it and can still be skipped
  or merged when the two sentences are similar enough. The response then says which and
  names the fact. Not driven here.
- The explicit save tool itself is not driven here, only the route it calls.
