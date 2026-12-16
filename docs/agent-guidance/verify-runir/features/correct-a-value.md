# Correct a recorded value

A user states a value, then corrects it in a later session. Recall should return the new
value, and the old one should remain in the memory's history.

## Sub-features

- `correct-store` accepts the correction and retires the old value.
- `correct-recall` returns only the new value as current.
- `correct-history` keeps the old value reachable through lineage.

## How to get to it (user POV)

- Tell an agent with a Rúnir plugin that an earlier value changed.
- Call `POST /hooks/capture` from any other client.

## Driving it with verify-runir

Preconditions: a fresh instance.

- **Record the value.**
  `scripts/verify-runir.mjs call "$RUN" version-3 POST /hooks/capture $IN/client-version-3.json`.
  One unit with outcome `create`.
- **Correct it.**
  `scripts/verify-runir.mjs call "$RUN" version-4 POST /hooks/capture $IN/client-version-4.json`.
  Expect status 200 and one unit with outcome `supersede`.
- **Ask.** Wait two seconds.
  `scripts/verify-runir.mjs call "$RUN" version-question POST /hooks/recall $IN/client-version-question.json`.
  Expect client 4.1 and no line that says Northwind runs 3.2.
- **Read the history.** Take the `id` from the correcting capture.
  `scripts/verify-runir.mjs call "$RUN" lineage GET "/memory/lineage/<id>?userId=verify-owner"`.
  Expect both values, with 3.2 inactive.

## Gotchas

- **The correcting capture returns 500 `{"error":"capture failed"}` at f4fb863.** The new
  value is lost, and recall still answers "Northwind runs client 3.2." The log names only
  the error type. The underlying error is `supersedeMemory: symbol property is unsupported
  at $`. `findSimilarMemories` attaches a symbol-keyed lineage carrier to each candidate,
  and `cloneAndFreezePreparedValue` in `memory-crud-store.ts` rejects objects with symbol
  keys. Any capture that reaches that supersede call with such a candidate fails this way.
  So `correct-store` and `correct-recall` are not met. The maintainers' contract for the
  fix is "A correcting capture is saved instead of failing with 500 and losing the new
  fact".
- The lineage step has not been driven, because no correction has succeeded.
- Supersession depends on the fact's tags and similarity, not only its meaning. Keep the
  tags in the input file.
