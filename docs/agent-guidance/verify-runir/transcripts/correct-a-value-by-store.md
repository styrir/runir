# Final run: correct a value with an explicit save

Run on 16 December 2026 by following [SKILL.md](../SKILL.md). Revision driven, service and
helper: `e590e81`. Later commits in this change edit only documentation. Recipe:
[Correct a value with an explicit save](../features/correct-a-value-by-store.md). The
[baseline run](correct-a-value-by-store-baseline.md) drove the recipe as it stood before
this change, when it expected the old value to be retired.

**Result: all three expectations met.** The correcting save is stored beside the old
value, and the response says so and names the old fact. **Known gap:** recall returns
both values with nothing marking which is newer. The route receives bare text and cannot
prove the two sentences describe the same thing, and similar wording alone never retires
a fact.

| Expectation | Baseline at `8e20f95` and `6eae1a8` | Final at `e590e81` |
| --- | --- | --- |
| `store-correct-store` | **Not met.** `skip`, no `id`, no reason; nothing stored | **Met.** New `id`, `create`, reason `kept both…`, the 3.2 fact in `matchedId` |
| `store-correct-recall` | **Not met.** Only "Northwind runs client 3.2." | **Met.** "Northwind runs client 4.1." is returned. So is the 3.2 line, ranked first |
| `store-correct-skip` | Not driven. The one skip named no fact and gave no reason | **Met.** `skip`, a reason, and the 3.2 fact in `id` and `matchedId`, twice |

This is recall context from the service. No agent read it or answered. Ids are cut to
eight characters and fields that do not bear on the result are left out.

## The recipe

A fresh instance, pid 85213, with Doctor `"ok": true` at `e590e81`, nothing uncommitted.

```console
$ scripts/verify-runir.mjs call "$RUN" store-3 POST /memory/store $IN/store-version-3.json
POST /memory/store -> 200
{ "success": true, "id": "64dc35ef", "outcome": "create",
  "reason": "no recent duplicate or merge candidate found" }

$ scripts/verify-runir.mjs call "$RUN" store-4 POST /memory/store $IN/store-version-4.json
POST /memory/store -> 200
{ "success": true, "id": "d6a26387", "outcome": "create",
  "reason": "kept both (value-preservation guard: incoming carries a value the matched memory lacks; cosine 0.981)",
  "matchedId": "64dc35ef" }

$ scripts/verify-runir.mjs call "$RUN" version-question POST /hooks/recall $IN/client-version-question.json
POST /hooks/recall -> 200
  "count": 2
  "selected": [ { "rank": 1, "score": 0.623, "content": "Northwind runs client 3.2." },
                { "rank": 2, "score": 0.622, "content": "Northwind runs client 4.1." } ]

$ scripts/verify-runir.mjs call "$RUN" list POST /memory/list $IN/store-list.json
POST /memory/list -> 200
  "memories": [ { "id": "d6a26387", "memory": "Northwind runs client 4.1." },
                { "id": "64dc35ef", "memory": "Northwind runs client 3.2." } ]

$ scripts/verify-runir.mjs call "$RUN" store-3-again POST /memory/store $IN/store-version-3.json
POST /memory/store -> 200
{ "success": true, "id": "64dc35ef", "outcome": "skip",
  "reason": "matched recent in-memory duplicate", "matchedId": "64dc35ef" }
```

The repeat of the last call returned the same response. `prependContext` lists
"- Northwind runs client 3.2." and then "- Northwind runs client 4.1.". The service log
shows every call as 200 and has no line containing `failed`.

## Other wordings

Driven at `4c79436`, two code commits earlier, after the recipe's two saves. The later
commits do not change these paths. The bodies were typed in and are not in `inputs/`.

```console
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
{ "success": true, "id": "ed9a2f46", "outcome": "skip",
  "reason": "matched recent in-memory duplicate", "matchedId": "ed9a2f46" }
```

A correction in other words is its own fact; on the baseline it returned `merge-update`.
A paraphrase with no new value is skipped. Saving it again, when no stored fact holds
that wording, still names the 3.2 fact.

## Control: the capture route on the same revision

A second fresh instance, pid 89348, with Doctor `"ok": true` at `e590e81`, driving
[Correct a recorded value](../features/correct-a-value.md) unchanged.

```console
$ scripts/verify-runir.mjs call "$RUN" version-3 POST /hooks/capture $IN/client-version-3.json
  "units": [{ "id": "1a741697", "outcome": "create", "content": "Northwind runs client 3.2." }]
$ scripts/verify-runir.mjs call "$RUN" version-4 POST /hooks/capture $IN/client-version-4.json
  "units": [{ "id": "c1779269", "outcome": "supersede", "content": "Northwind runs client 4.1." }]
$ scripts/verify-runir.mjs call "$RUN" version-question POST /hooks/recall $IN/client-version-question.json
  "count": 1
  "selected": [ { "score": 0.889, "content": "Northwind runs client 4.1." } ]
$ scripts/verify-runir.mjs call "$RUN" lineage GET "/memory/lineage/c1779269…?userId=verify-owner"
  "chainLength": 2
  "lineage": [ { "text": "Northwind runs client 3.2.", "active": false },
               { "text": "Northwind runs client 4.1.", "active": true } ]
```

All three of that recipe's expectations are met, as before.

## Cleanup

Each instance was stopped with `down`. `cleanup` first refused: three run folders from
earlier runs recorded a temporary directory this shell no longer used. Those instances
were already down, so their folders were moved out of `.styrir/runs`, and `cleanup` then
removed `src/node_modules`. No service process was left running.

## Not verified here

- The explicit save tool in a plugin. Only the route it calls was driven. The tools print
  the outcome and the `id`, and do not yet print `reason` or `matchedId`.
- A correction saved more than 72 hours after the first value.
- A changed value written as an ordinary word, with no number, version, date, code or path.
