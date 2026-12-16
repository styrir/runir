# Correct a value with an explicit save

An agent saves a value with the explicit save tool, then saves a corrected value later.
The correction is stored as its own fact beside the old one, and the response says so
and names the old fact. **Known gap: recall returns both values with nothing marking
which is newer.** Retiring the old value is not part of this recipe. See
[Gotchas](#gotchas).

## Sub-features

- `store-correct-store` stores the correction as a new fact and says both were kept,
  why, and which fact it matched.
- `store-correct-recall` returns the new value. The old value is returned too.
- `store-correct-skip` skips a repeated save, says why and names the fact it matched.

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
  Expect status 200, a new `id`, outcome `create`, a `reason` starting `kept both` and
  the first save's `id` in `matchedId`.
- **Ask.** Wait two seconds.
  `scripts/verify-runir.mjs call "$RUN" version-question POST /hooks/recall $IN/client-version-question.json`.
  Expect a line with client 4.1. A line with 3.2 is also returned (the known gap).
- **List what is stored.**
  `scripts/verify-runir.mjs call "$RUN" list POST /memory/list $IN/store-list.json`.
  Expect two facts, 4.1 and 3.2. This is the second route for the correcting save.
- **Save the first value again.**
  `scripts/verify-runir.mjs call "$RUN" store-3-again POST /memory/store $IN/store-version-3.json`.
  Expect status 200, outcome `skip`, a `reason`, and the first save's `id` in both `id`
  and `matchedId`. Repeat the call and expect the same.

The control is [Correct a recorded value](correct-a-value.md). It sends the same two
sentences through `POST /hooks/capture`, where the old value is retired, and passes.

## Gotchas

- **Known gap: recall cannot tell which value is newer.** It returns both "Northwind
  runs client 3.2." and "Northwind runs client 4.1.", the old one first by a margin of
  0.001, and lineage does not link them. An agent reading that context cannot tell which
  is current. See the [final run](../transcripts/correct-a-value-by-store.md). Before
  this change the save was dropped and reported as a success: see the
  [baseline run](../transcripts/correct-a-value-by-store-baseline.md).
- The route takes bare text. It cannot carry the tags or the subject, predicate and value
  that let the capture route recognize a correction, and clients may not supply them.
  Similar wording alone never retires a fact, so the service keeps both. A save that
  carries a number, version, date, code or path the similar fact lacks is never skipped
  or folded into it. Letting a caller replace a fact by naming its id is planned as
  separate follow-up work.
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
