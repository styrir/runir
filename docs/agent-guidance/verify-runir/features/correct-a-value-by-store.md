# Correct a value with an explicit save

An agent saves a value with the explicit save tool, then saves a corrected value later.
The correction is stored as its own fact beside the old one, and the response says so
and names the old fact. **Known gap: recall returns both values with nothing marking
which is newer.** A caller who knows the old value no longer holds retires it by naming
it in `replaces`. See [Gotchas](#gotchas).

## Sub-features

- `store-correct-store` stores the correction as a new fact and says both were kept,
  why, and which fact it matched.
- `store-correct-recall` returns the new value. The old value is returned too.
- `store-correct-skip` skips a repeated save, says why and names the fact it matched.
- `store-replace` retires the one fact a save names in `replaces`, links the two in
  lineage and says so. Recall then returns only the new value.
- `store-replace-refuse` refuses a malformed, missing, other-user, other-scope or
  already-retired id with a reason and writes nothing.
- `store-replace-kept` resolves a kept-both pair by naming the old fact: the fact that
  already holds the new value becomes the replacement and no second copy is written.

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

**Named replace.** A fresh instance. `<id>` is the `id` from the first save. The body
is typed in, because it carries that id:

```bash
printf '{"text":"Northwind runs client 4.1.","userId":"verify-owner","client":"claudecode","scope":"user","replaces":"%s"}' "<id>" |
  scripts/verify-runir.mjs call "$RUN" replace POST /memory/store -
```

- **Save the value** as above, then **send each refusal** before the replace. Change one
  thing in the body at a time: `"replaces":"not an id!"` expects 400; an id that does
  not exist expects 404; `"userId":"other-user"` expects 404; `"scope":"session"` with a
  `"sessionId"` expects 409. Each response has `success: false` and an `error` starting
  `replace refused:`. `POST /memory/list` still shows one fact, 3.2.
- **Replace.** Expect 200, a new `id`, outcome `supersede` and the first save's id in
  `replacedId`. Send it again and expect outcome `skip` with the same new `id`. Send a
  different text naming the same fact and expect 409, `already retired`.
- **Ask, read the history, list.** Recall returns only 4.1.
  `GET /memory/lineage/<new id>?userId=verify-owner` shows both, 3.2 inactive with
  `supersededBy` set. `POST /memory/list` shows one fact, 4.1.
- **Save 3.2 again.** Expect a new fact, not a `skip` against the retired one.

**Kept both, then resolved.** A fresh instance. Save the value and the correction as in
the first journey and ask: both lines come back, unmarked (the known gap). Then send the
replace body above, naming the 3.2 fact. Expect outcome `supersede`, `replacedId` naming
3.2, and in `id` the 4.1 fact that was already stored. Recall and list then show 4.1
once, and lineage links the two.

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
  or folded into it. Only a caller naming the old fact in `replaces` retires it. See the
  [named-replace run](../transcripts/correct-a-value-by-store-replace.md) and its
  [baseline](../transcripts/correct-a-value-by-store-replace-baseline.md).
- **A kept-both pair is still shown unmarked at recall.** The two facts are not linked.
  Until a caller names the old one, recall shows both values with no date and no note,
  even when only one of the two is retrieved. Linking the pair and marking it at recall
  as an unresolved difference is separate follow-up work.
- A refused replace is a non-2xx response, so `call` exits 1. The reason is in the body.
- `replaces` names one fact. A fact written by a protected producer cannot be replaced
  this way: the save answers 409 with a reason and writes no fact. Covered by the route
  test, not driven here, because no route here writes such a fact.
- A stored fact becomes the replacement only when it holds the same text, is in the
  save's own scope and session, and has not itself replaced another fact. Otherwise a
  new fact is stored. A merely similar fact is never used.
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
