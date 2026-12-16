# Final run: correct a value with an explicit save

Run on 16 December 2026 by following [SKILL.md](../SKILL.md). Revision driven, service and
helper: `4c79436`. One later commit narrows which response field carries the matched id
for other routes; the store route's responses below were driven again on it and are the
same apart from ids. Recipe:
[Correct a value with an explicit save](../features/correct-a-value-by-store.md), driven
unchanged. The same recipe on the starting revision is in the
[baseline run](correct-a-value-by-store-baseline.md).

**Result: the correction is no longer lost, and the recipe still does not pass.** None of
its three expectations is met in full. The correcting save is stored, and the response
says both values were kept and names the fact it matched. The old value is not retired,
so recall returns both values and lineage does not link them. The route receives bare
text and cannot prove that the two sentences describe the same thing, and similar wording
alone never retires a fact.

| Expectation | Baseline at `8e20f95` and `6eae1a8` | Final at `4c79436` |
| --- | --- | --- |
| `store-correct-store` | **Not met.** 200, outcome `skip`, no `id`, no reason | **Not met.** 200, a new `id`, outcome `create` (not `supersede`), a reason starting `kept both`, the 3.2 fact in `matchedId`. 3.2 stays active |
| `store-correct-recall` | **Not met.** Only "Northwind runs client 3.2." | **Not met.** "Northwind runs client 4.1." is returned, and so is the 3.2 line, ranked first |
| `store-correct-history` | **Not met.** One entry, 3.2, still active | **Not met.** The 4.1 fact's lineage holds only itself. 3.2 is active and reachable through the list and `matchedId` |

This is recall context from the service. No agent read it or answered. The store route
takes bare text, so no fixture facts were involved on that side.

Edits made for this page: long ids are cut to eight characters and fields that do not
bear on the result are left out. Nothing else is changed.

## Save, correct, ask

A fresh instance, pid 76572, with Doctor `"ok": true` at `4c79436` and nothing
uncommitted.

```console
$ scripts/verify-runir.mjs call "$RUN" store-3 POST /memory/store $IN/store-version-3.json
POST /memory/store -> 200
{ "success": true, "id": "ed9a2f46", "outcome": "create",
  "reason": "no recent duplicate or merge candidate found" }

$ scripts/verify-runir.mjs call "$RUN" store-4 POST /memory/store $IN/store-version-4.json
POST /memory/store -> 200
{ "success": true, "id": "49cb3cd7", "outcome": "create",
  "reason": "kept both (value-preservation guard: incoming carries a value the matched memory lacks; cosine 0.981)",
  "matchedId": "ed9a2f46" }

$ scripts/verify-runir.mjs call "$RUN" version-question POST /hooks/recall $IN/client-version-question.json
POST /hooks/recall -> 200
  "count": 2
  "selected": [ { "rank": 1, "score": 0.623, "content": "Northwind runs client 3.2." },
                { "rank": 2, "score": 0.622, "content": "Northwind runs client 4.1." } ]
```

`prependContext` lists "- Northwind runs client 3.2." and then "- Northwind runs client
4.1.". An agent reading it cannot tell which value is current.

## History and the list

```console
$ scripts/verify-runir.mjs call "$RUN" lineage GET "/memory/lineage/49cb3cd7…?userId=verify-owner"
GET /memory/lineage/49cb3cd7… -> 200
  "chainLength": 1
  "lineage": [ { "text": "Northwind runs client 4.1.", "active": true } ]

$ scripts/verify-runir.mjs call "$RUN" list POST /memory/list $IN/store-list.json
POST /memory/list -> 200
  "memories": [ { "memory": "Northwind runs client 4.1." }, { "memory": "Northwind runs client 3.2." } ]
```

Two facts are stored and both are active. The service log shows every call as 200 and has
no line containing `failed`.

## Duplicates and other wordings

Four more calls on the same instance, outside the recipe. The last three bodies were
typed in and are not in `inputs/`.

```console
$ scripts/verify-runir.mjs call "$RUN" store-3-again POST /memory/store $IN/store-version-3.json
{ "success": true, "id": "ed9a2f46", "outcome": "skip",
  "reason": "matched recent in-memory duplicate", "matchedId": "ed9a2f46" }

$ scripts/verify-runir.mjs call "$RUN" store-reworded POST /memory/store -
  "text": "Correction: Northwind upgraded to client 4.1 this morning and no longer runs 3.2."
{ "success": true, "id": "07ca4396", "outcome": "create",
  "reason": "kept both (value-preservation guard: incoming carries a value the matched memory lacks; cosine 0.929)",
  "matchedId": "ed9a2f46" }

$ scripts/verify-runir.mjs call "$RUN" store-paraphrase POST /memory/store -
  "text": "Northwind is running client 3.2."
{ "success": true, "id": "ed9a2f46", "outcome": "skip",
  "reason": "matched recent in-memory duplicate (cosine 0.990)", "matchedId": "ed9a2f46" }

$ scripts/verify-runir.mjs call "$RUN" store-paraphrase-again POST /memory/store -
  "text": "Northwind is running client 3.2."
{ "success": true, "id": "ed9a2f46", "outcome": "skip",
  "reason": "matched recent in-memory duplicate", "matchedId": "ed9a2f46" }
```

A genuine duplicate and a paraphrase with no new value are still skipped, and each skip
names the fact it matched. The last call repeats a save that was itself skipped, so no
stored fact holds its wording. It still names the 3.2 fact. A correction in other words
is its own fact. On the baseline it returned `merge-update`.

## Control: the capture route on the same revision

A second fresh instance, pid 79541, with Doctor `"ok": true` at `4c79436`, driving
[Correct a recorded value](../features/correct-a-value.md) unchanged.

```console
$ scripts/verify-runir.mjs call "$RUN" version-3 POST /hooks/capture $IN/client-version-3.json
  "units": [{ "id": "a9eb25e6", "outcome": "create", "content": "Northwind runs client 3.2." }]

$ scripts/verify-runir.mjs call "$RUN" version-4 POST /hooks/capture $IN/client-version-4.json
  "units": [{ "id": "8d28564e", "outcome": "supersede", "content": "Northwind runs client 4.1." }]

$ scripts/verify-runir.mjs call "$RUN" version-question POST /hooks/recall $IN/client-version-question.json
  "count": 1
  "selected": [ { "score": 0.889, "content": "Northwind runs client 4.1." } ]

$ scripts/verify-runir.mjs call "$RUN" lineage GET "/memory/lineage/8d28564e…?userId=verify-owner"
  "chainLength": 2
  "lineage": [ { "text": "Northwind runs client 3.2.", "active": false },
               { "text": "Northwind runs client 4.1.", "active": true } ]
```

All three of that recipe's expectations are met, as before.

## Cleanup

Each instance was stopped with `down`. `up` first reported Doctor not ok because `lsof`
was not on the shell's path; with it added, Doctor passed before any call was driven.
`cleanup` at first refused: four run folders from earlier in the day recorded a temporary
directory this shell no longer used. Those instances were already down, so their folders
were moved out of `.styrir/runs`, and `cleanup` then removed `src/node_modules`. No
service process was left running.

## Not verified here

- The explicit save tool in a plugin. Only the route it calls was driven. The tools print
  the outcome and the `id`, and do not yet print `reason` or `matchedId`.
- A correction saved more than 72 hours after the first value.
- A changed value written as an ordinary word, with no number, version, date, code or path.
