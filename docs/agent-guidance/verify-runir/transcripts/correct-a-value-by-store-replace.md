# Final run: replace a named fact with an explicit save

Run on 16 December 2026 by following [SKILL.md](../SKILL.md). Revision driven, service and
helper: `86a0666`. Later commits in this change edit only documentation. Recipe:
[Correct a value with an explicit save](../features/correct-a-value-by-store.md), the
named-replace and kept-both journeys. The
[baseline run](correct-a-value-by-store-replace-baseline.md) drove the same saves at
`90103b4`, where `replaces` was ignored.

**Result: the three replace expectations are met.** A kept-both pair is still shown
unmarked at recall until a caller names the old fact. Marking such a pair is separate
follow-up work and not part of this change.

| Expectation | Baseline at `90103b4` | Final at `86a0666` |
| --- | --- | --- |
| `store-replace` | **Not met.** Kept both; lineage unlinked | **Met.** `supersede`, `replacedId`; recall returns only 4.1; lineage links both |
| `store-replace-refuse` | Not driven | **Met.** 400, 404, 404, 409, 409, each with a reason; no fact written |
| `store-replace-kept` | **Not met.** Both values stay active | **Met.** The stored 4.1 fact becomes the replacement; one copy |
| Kept-both pair linked and marked at recall | Not marked | **Not part of this change.** Both lines still come back with no date or note. Marking is separate follow-up work |

This is recall context from the service. No agent read it or answered. Ids are cut to
eight characters and fields that do not bear on the result are left out. Every instance
had Doctor `"ok": true` with nothing uncommitted, and no service log has a line
containing `failed`. The two journeys below were driven at `86a0666` (pids 75239 and
79318) with the statuses, outcomes, reasons and recall lines shown. The ids and pids in
the listings are from the run at `e225bd6`, one code commit earlier, which gave the
same responses; only the ids differ. They were first driven at `7dad3f2`.

## Named replace

A fresh instance, pid 6224. Each `replace…` and `refuse…` body is the recipe's body with
the one change shown.

```console
$ scripts/verify-runir.mjs call "$RUN" store-3 POST /memory/store $IN/store-version-3.json
{ "success": true, "id": "5424d89f", "outcome": "create" }

$ … refuse-malformed POST /memory/store -          "replaces": "not an id!"
POST /memory/store -> 400
{ "success": false, "error": "replace refused: replaces must be the id of one stored fact" }
$ … refuse-missing POST /memory/store -            "replaces": "00000000-0000-4000-8000-000000000000"
POST /memory/store -> 404
{ "success": false, "error": "replace refused: no fact 00000000… for this user" }
$ … refuse-other-user POST /memory/store -         "userId": "other-user", "replaces": "5424d89f"
POST /memory/store -> 404
{ "success": false, "error": "replace refused: no fact 5424d89f for this user" }
$ … refuse-other-scope POST /memory/store -        "scope": "session", "sessionId": "s-1", "replaces": "5424d89f"
POST /memory/store -> 409
{ "success": false, "error": "replace refused: fact 5424d89f is in a different scope" }
$ … list-before POST /memory/list $IN/store-list.json
  "memories": [ { "id": "5424d89f", "memory": "Northwind runs client 3.2." } ]

$ … replace POST /memory/store -                   "replaces": "5424d89f"
POST /memory/store -> 200
{ "success": true, "id": "af18ac76", "outcome": "supersede",
  "reason": "replaced the fact the caller named; it is retired and kept in lineage",
  "matchedId": "5424d89f", "replacedId": "5424d89f" }
$ … replace-again POST /memory/store -             the same body
POST /memory/store -> 200
{ "success": true, "id": "af18ac76", "outcome": "skip",
  "reason": "this save already replaced fact 5424d89f", "matchedId": "af18ac76" }
$ … refuse-retired POST /memory/store -            "text": "Northwind runs client 5.0.", "replaces": "5424d89f"
POST /memory/store -> 409
{ "success": false, "error": "replace refused: fact 5424d89f is already retired" }

$ … version-question POST /hooks/recall $IN/client-version-question.json
  "count": 1
  "selected": [ { "id": "af18ac76", "content": "Northwind runs client 4.1." } ]
$ … lineage GET "/memory/lineage/af18ac76…?userId=verify-owner"
  "chainLength": 2
  "lineage": [ { "id": "5424d89f", "text": "Northwind runs client 3.2.", "active": false,
                 "inactiveReason": "superseded", "supersededBy": "af18ac76" },
               { "id": "af18ac76", "text": "Northwind runs client 4.1.", "active": true,
                 "supersedes": "5424d89f" } ]
$ … list POST /memory/list $IN/store-list.json
  "memories": [ { "id": "af18ac76", "memory": "Northwind runs client 4.1." } ]
$ … store-3-after POST /memory/store $IN/store-version-3.json
{ "success": true, "id": "12e3a0bc", "outcome": "create",
  "reason": "kept both (value-preservation guard: …; cosine 0.981)", "matchedId": "af18ac76" }
```

`prependContext` lists only "- Northwind runs client 4.1.".

## Kept both, then resolved

A second fresh instance, pid 10111.

```console
$ … store-3 POST /memory/store $IN/store-version-3.json
{ "success": true, "id": "5ba0c29d", "outcome": "create" }
$ … store-4 POST /memory/store $IN/store-version-4.json
{ "success": true, "id": "79002945", "outcome": "create",
  "reason": "kept both (value-preservation guard: incoming carries a value the matched memory lacks; cosine 0.981)",
  "matchedId": "5ba0c29d" }
$ … version-question POST /hooks/recall $IN/client-version-question.json
  "count": 2
  "selected": [ { "rank": 1, "content": "Northwind runs client 3.2." },
                { "rank": 2, "content": "Northwind runs client 4.1." } ]
$ … lineage-kept GET "/memory/lineage/79002945…?userId=verify-owner"
  "chainLength": 1

$ … resolve POST /memory/store -                   "text": "Northwind runs client 4.1.", "replaces": "5ba0c29d"
POST /memory/store -> 200
{ "success": true, "id": "79002945", "outcome": "supersede",
  "reason": "retired the fact the caller named in favour of a stored fact that already says this",
  "matchedId": "5ba0c29d", "replacedId": "5ba0c29d" }
$ … version-question-after POST /hooks/recall $IN/client-version-question.json
  "count": 1
  "selected": [ { "id": "79002945", "content": "Northwind runs client 4.1." } ]
$ … lineage GET "/memory/lineage/79002945…?userId=verify-owner"
  "chainLength": 2
  "lineage": [ { "id": "5ba0c29d", "text": "Northwind runs client 3.2.", "active": false,
                 "inactiveReason": "superseded", "supersededBy": "79002945" },
               { "id": "79002945", "text": "Northwind runs client 4.1.", "active": true,
                 "supersedes": "5ba0c29d" } ]
$ … list POST /memory/list $IN/store-list.json
  "memories": [ { "id": "79002945", "memory": "Northwind runs client 4.1." } ]
```

Before the resolving save, `prependContext` lists "- Northwind runs client 3.2." and then
"- Northwind runs client 4.1.", unmarked, as on the baseline. After it, only the 4.1 line.

## Unchanged journeys

Four more fresh instances at `7dad3f2`, each stopped with `down`. They were not driven
again at `e225bd6` or `86a0666`, whose code changes are confined to saves that name a
fact.

- **A save naming no fact.** The kept-both saves above answer as on the baseline. A
  repeated save of 3.2 returned `skip`, `matched recent in-memory duplicate` and the
  first save's id in `id` and `matchedId`, twice.
- **[Correct a recorded value](../features/correct-a-value.md).** Capture outcomes
  `create` then `supersede`; recall `"count": 1`, client 4.1; lineage has both values,
  3.2 inactive.
- **[Pick up paused work](../features/resume-paused-work.md).** Two units, both `create`;
  recall `"count": 2`; the pause line starts `[Recorded 2026-12-16. A later memory in
  this list records a change that may bear on this.]`, the upgrade line `[Recorded
  2026-12-16.]`, and `sourceExcerpts` has an entry for each fact. Control: `"count": 1`,
  the pause line with no prefix and no mention of 4.1.

## Turn-by-turn replay

Run as the [source excerpt recipe](../features/source-excerpts.md) describes, against a
throwaway in-memory database on port 18777. **It gave no result, and it is not required
for this change.** At `7dad3f2` the
harness stopped with `Replay source links did not become linked: turn-26-capture` in
`--source-recall=all`, `off` and `on`. A separate checkout of `90103b4` stopped at the
same step with the same message, so the failure predates this change. No report was
written and no off-versus-on comparison exists for either revision. This change does not
alter what recall returns for facts that are not replaced by name.

## Not verified here

- The save tools in the plugins. Their formatting and the `replaces` argument are covered
  by the adapter tests and the Pi stub harness, not by a running agent.
- The retired fact's source through a route. The replace changes only the retired
  fact's lifecycle fields, so its stored source link is untouched, and lineage returns
  its text and reason. No route returns the source of a retired fact, on main or here:
  the source lookup at recall reads active facts only.
- A fact written by a protected producer. Naming one answers 409 with a reason and no
  fact is written; a session record may be. That is covered by the route test, because
  this service has no route that writes such a fact.
- Two replaces racing for the same fact. The retire step compares the whole stored row
  before it writes, so the loser changes nothing, but it answers 500, not a refusal.
- Another user's fact with two real stores of facts in one test. The 404 above is the
  only run with two users.
