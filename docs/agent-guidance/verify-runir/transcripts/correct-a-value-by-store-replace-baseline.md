# Baseline run: replace a named fact with an explicit save

Run on 16 December 2026 by following [SKILL.md](../SKILL.md). Revision driven, service and
helper: `90103b4`, before the change described in the
[final run](correct-a-value-by-store-replace.md). Recipe:
[Correct a value with an explicit save](../features/correct-a-value-by-store.md), the
named-replace and kept-both journeys.

**Result: `replaces` is ignored.** A save naming the fact it replaces is treated as any
other save: it is kept beside the old value, recall returns both with nothing marking
either, and lineage does not link them. Both journeys end the same way on this revision,
so one instance covers them. Ids are cut to eight characters and fields that do not bear
on the result are left out.

A fresh instance, pid 19962, with Doctor `"ok": true` at `90103b4`, nothing uncommitted.

```console
$ scripts/verify-runir.mjs call "$RUN" store-3 POST /memory/store $IN/store-version-3.json
POST /memory/store -> 200
{ "success": true, "id": "4dba2fdb", "outcome": "create",
  "reason": "no recent duplicate or merge candidate found" }

$ scripts/verify-runir.mjs call "$RUN" store-4-replaces POST /memory/store -
  "text": "Northwind runs client 4.1.", "replaces": "4dba2fdb"
POST /memory/store -> 200
{ "success": true, "id": "f974a21e", "outcome": "create",
  "reason": "kept both (value-preservation guard: incoming carries a value the matched memory lacks; cosine 0.981)",
  "matchedId": "4dba2fdb" }

$ scripts/verify-runir.mjs call "$RUN" version-question POST /hooks/recall $IN/client-version-question.json
POST /hooks/recall -> 200
  "count": 2
  "selected": [ { "rank": 1, "content": "Northwind runs client 3.2." },
                { "rank": 2, "content": "Northwind runs client 4.1." } ]

$ scripts/verify-runir.mjs call "$RUN" lineage GET "/memory/lineage/f974a21e…?userId=verify-owner"
  "chainLength": 1
  "lineage": [ { "id": "f974a21e", "text": "Northwind runs client 4.1.", "active": true } ]
```

`prependContext` lists "- Northwind runs client 3.2." and then "- Northwind runs client
4.1.", with no date or note on either line. The refusal cases were not driven: with
`replaces` ignored, each would have stored another fact. The instance was stopped with
`down`.
