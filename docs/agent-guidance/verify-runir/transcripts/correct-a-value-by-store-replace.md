# Final run: replace a named fact with an explicit save

Run on 16 December 2026 by following [SKILL.md](../SKILL.md). Revision driven, service and
helper: `7dad3f2`. Later commits in this change edit only documentation. Recipe:
[Correct a value with an explicit save](../features/correct-a-value-by-store.md), the
named-replace and kept-both journeys. The
[baseline run](correct-a-value-by-store-replace-baseline.md) drove the same saves at
`90103b4`, where `replaces` was ignored.

**Result: the three replace expectations are met. The recall marking is not built.**

| Expectation | Baseline at `90103b4` | Final at `7dad3f2` |
| --- | --- | --- |
| `store-replace` | **Not met.** Kept both; lineage unlinked | **Met.** `supersede`, `replacedId`; recall returns only 4.1; lineage links both |
| `store-replace-refuse` | Not driven | **Met.** 400, 404, 404, 409, 409, each with a reason; nothing written |
| `store-replace-kept` | **Not met.** Both values stay active | **Met.** The stored 4.1 fact becomes the replacement; one copy |
| Kept-both pair linked and marked at recall | Not marked | **Not built.** Both lines come back with no date or note |

This is recall context from the service. No agent read it or answered. Ids are cut to
eight characters and fields that do not bear on the result are left out. Every instance
had Doctor `"ok": true` at `7dad3f2` with nothing uncommitted, and no service log has a
line containing `failed`.

## Named replace

A fresh instance, pid 58943. Each `replace…` and `refuse…` body is the recipe's body with
the one change shown.

```console
$ scripts/verify-runir.mjs call "$RUN" store-3 POST /memory/store $IN/store-version-3.json
{ "success": true, "id": "3952f3ec", "outcome": "create" }

$ … refuse-malformed POST /memory/store -          "replaces": "not an id!"
POST /memory/store -> 400
{ "success": false, "error": "replace refused: replaces must be the id of one stored fact" }
$ … refuse-missing POST /memory/store -            "replaces": "00000000-0000-4000-8000-000000000000"
POST /memory/store -> 404
{ "success": false, "error": "replace refused: no fact 00000000… for this user" }
$ … refuse-other-user POST /memory/store -         "userId": "other-user", "replaces": "3952f3ec"
POST /memory/store -> 404
{ "success": false, "error": "replace refused: no fact 3952f3ec for this user" }
$ … refuse-other-scope POST /memory/store -        "scope": "session", "sessionId": "s-1", "replaces": "3952f3ec"
POST /memory/store -> 409
{ "success": false, "error": "replace refused: fact 3952f3ec is in a different scope" }
$ … list-before POST /memory/list $IN/store-list.json
  "memories": [ { "id": "3952f3ec", "memory": "Northwind runs client 3.2." } ]

$ … replace POST /memory/store -                   "replaces": "3952f3ec"
POST /memory/store -> 200
{ "success": true, "id": "1e3ca5b0", "outcome": "supersede",
  "reason": "replaced the fact the caller named; it is retired and kept in lineage",
  "matchedId": "3952f3ec", "replacedId": "3952f3ec" }
$ … replace-again POST /memory/store -             the same body
POST /memory/store -> 200
{ "success": true, "id": "1e3ca5b0", "outcome": "skip",
  "reason": "this save already replaced fact 3952f3ec", "matchedId": "1e3ca5b0" }
$ … refuse-retired POST /memory/store -            "text": "Northwind runs client 5.0.", "replaces": "3952f3ec"
POST /memory/store -> 409
{ "success": false, "error": "replace refused: fact 3952f3ec is already retired" }

$ … version-question POST /hooks/recall $IN/client-version-question.json
  "count": 1
  "selected": [ { "id": "1e3ca5b0", "content": "Northwind runs client 4.1." } ]
$ … lineage GET "/memory/lineage/1e3ca5b0…?userId=verify-owner"
  "chainLength": 2
  "lineage": [ { "id": "3952f3ec", "text": "Northwind runs client 3.2.", "active": false,
                 "inactiveReason": "superseded", "supersededBy": "1e3ca5b0" },
               { "id": "1e3ca5b0", "text": "Northwind runs client 4.1.", "active": true,
                 "supersedes": "3952f3ec" } ]
$ … list POST /memory/list $IN/store-list.json
  "memories": [ { "id": "1e3ca5b0", "memory": "Northwind runs client 4.1." } ]
$ … store-3-after POST /memory/store $IN/store-version-3.json
{ "success": true, "id": "4f03f54c", "outcome": "create",
  "reason": "kept both (value-preservation guard: …; cosine 0.981)", "matchedId": "1e3ca5b0" }
```

`prependContext` lists only "- Northwind runs client 4.1.".

## Kept both, then resolved

A second fresh instance, pid 60608.

```console
$ … store-3 POST /memory/store $IN/store-version-3.json
{ "success": true, "id": "a52b97fa", "outcome": "create" }
$ … store-4 POST /memory/store $IN/store-version-4.json
{ "success": true, "id": "547e3b74", "outcome": "create",
  "reason": "kept both (value-preservation guard: incoming carries a value the matched memory lacks; cosine 0.981)",
  "matchedId": "a52b97fa" }
$ … version-question POST /hooks/recall $IN/client-version-question.json
  "count": 2
  "selected": [ { "rank": 1, "content": "Northwind runs client 3.2." },
                { "rank": 2, "content": "Northwind runs client 4.1." } ]
$ … lineage-kept GET "/memory/lineage/547e3b74…?userId=verify-owner"
  "chainLength": 1

$ … resolve POST /memory/store -                   "text": "Northwind runs client 4.1.", "replaces": "a52b97fa"
POST /memory/store -> 200
{ "success": true, "id": "547e3b74", "outcome": "supersede",
  "reason": "retired the fact the caller named in favour of a stored fact that already says this",
  "matchedId": "a52b97fa", "replacedId": "a52b97fa" }
$ … version-question-after POST /hooks/recall $IN/client-version-question.json
  "count": 1
  "selected": [ { "id": "547e3b74", "content": "Northwind runs client 4.1." } ]
$ … lineage GET "/memory/lineage/547e3b74…?userId=verify-owner"
  "chainLength": 2
  "lineage": [ { "id": "a52b97fa", "text": "Northwind runs client 3.2.", "active": false,
                 "inactiveReason": "superseded", "supersededBy": "547e3b74" },
               { "id": "547e3b74", "text": "Northwind runs client 4.1.", "active": true,
                 "supersedes": "a52b97fa" } ]
$ … list POST /memory/list $IN/store-list.json
  "memories": [ { "id": "547e3b74", "memory": "Northwind runs client 4.1." } ]
```

Before the resolving save, `prependContext` lists "- Northwind runs client 3.2." and then
"- Northwind runs client 4.1.", unmarked, as on the baseline. After it, only the 4.1 line.

## Unchanged journeys on the same revision

Four more fresh instances, each stopped with `down`.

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
throwaway in-memory database on port 18777. **It gave no result.** At `7dad3f2` the
harness stopped with `Replay source links did not become linked: turn-26-capture` in
`--source-recall=all`, `off` and `on`. A separate checkout of `90103b4` stopped at the
same step with the same message, so the failure predates this change. No report was
written and no off-versus-on comparison exists for either revision. This change does not
alter what recall returns for facts that are not replaced by name.

## Not verified here

- The save tools in the plugins. Their formatting and the `replaces` argument are covered
  by the adapter tests and the Pi stub harness, not by a running agent.
- The retired fact's source through a route. Its row is not edited by the replace, and
  lineage returns its text and reason; no route returns the source of a retired fact.
- A fact written by a protected producer, and a replace racing another write.
