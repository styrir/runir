# Correct a value with an explicit save

An agent saves a value with the explicit save tool, then saves a corrected value later.
Recall should return the new value, and the old one should remain in the memory's
history. **Today the correction is lost.** See [Gotchas](#gotchas).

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

- **The correcting save is dropped and reported as a success.** It answers 200 with
  `"success": true`, outcome `skip` and no `id`. Recall and the list still return only
  "Northwind runs client 3.2.", and the service log has no failure line. All three
  expectations fail. See the [recorded run](../transcripts/correct-a-value-by-store.md).
- The route takes bare text. It cannot carry the tags or the subject, predicate and value
  that let the capture route recognize a correction, so the service compares the two
  sentences by similarity alone. Sentences that differ only in the value count as
  duplicates. The response does not say why a save was skipped.
- A correction in different words is not retired either. "Correction: Northwind upgraded
  to client 4.1 this morning and no longer runs 3.2." returned `merge-update` with the
  first fact's `id`. Recall then returned one fact holding both sentences. That input is
  not in `inputs/`, and the recipe does not use it.
- The explicit save tool itself is not driven here, only the route it calls.
