# Pick up paused work

A user pauses a migration for a reason, learns later that the reason has gone, then asks
a new agent why the work stopped and what changed. Rúnir should return both, with
sources, and leave the decision to resume to the caller.

## Sub-features

- `resume-reason` keeps the original reason for the pause.
- `resume-change` returns the later change and cites the words that recorded it.
- `resume-currency` does not present the old constraint as current.
- `resume-control` shows no change when none was recorded.

## How to get to it (user POV)

- Work with an agent that has a Rúnir plugin. Its hooks capture each turn and recall
  before the next one. Ask the question in a new session.
- Call `POST /hooks/capture` and `POST /hooks/recall` from any other client.

This recipe uses the second path.

## Driving it with verify-runir

Preconditions: two fresh instances, `$RUN` for the journey and `$CONTROL` for the control.

**Journey**

- **Session 1 records the pause.**
  `scripts/verify-runir.mjs call "$RUN" paused POST /hooks/capture $IN/session-1-paused.json`.
  One unit with outcome `create`.
- **Session 2 records the upgrade.**
  `scripts/verify-runir.mjs call "$RUN" upgraded POST /hooks/capture $IN/session-2-upgraded.json`.
  One unit. Note its `id` and outcome.
- **Session 3 asks.** Wait two seconds.
  `scripts/verify-runir.mjs call "$RUN" question POST /hooks/recall $IN/session-3-question.json`.

Read `prependContext` in the response. Expect all three:

1. `resume-reason`: it says the migration paused because Northwind ran client 3.2, which
   needs XML responses.
2. `resume-change`: it says Northwind upgraded to client 4.1. `sourceExcerpts` has an
   entry whose `factId` is the session 2 unit and whose text is the user's own message.
3. `resume-currency`: a reader can tell that "Northwind still runs client 3.2" no longer
   holds. The line is dated, marked as replaced or worded as history, and nothing labels
   it current. Getting both lines is not enough. The reader would have to notice the
   contradiction alone.

It must not say the migration is safe to resume. The upgrade alone does not show that.

- **Confirm what was stored.** Use the session 2 `id` in
  `scripts/verify-runir.mjs call "$RUN" stored-upgrade GET "/memory/get/<id>?userId=verify-owner"`
  and the session 1 `id` in
  `scripts/verify-runir.mjs call "$RUN" pause-lineage GET "/memory/lineage/<id>?userId=verify-owner"`.
  The first returns the upgrade. The second shows whether the pause is still active and
  linked to anything.

**Control**

- Send `session-1-paused.json` and then `session-3-question.json` to `$CONTROL`. Skip
  session 2. Expect `"count": 1`, the pause and its source, and no mention of 4.1 or an
  upgrade. Here the constraint is current, so presenting it that way is correct.

**Proof.** Keep both run directories. Compare the two `question` files. They must differ in
`count`, `selected` and `sourceExcerpts`.

## Gotchas

- **`resume-currency` fails at f4fb863.** Recall returns the reason and the cited upgrade,
  but the old constraint comes first, undated and in the present tense: "is paused because
  customer Northwind still runs client 3.2". That line is the same in the journey and the
  control. The excerpt block also tells the reader "The fact above is current and wins on
  conflict." Two causes: the two facts are stored as unrelated, and recall prints no date
  or status. Keep the expectation until recall meets it. The maintainers' contract for the
  fix is "Recall stops presenting a constraint as current after a later session records
  that it changed".
- Different fact wording does not fix it. Adding "As of 2026-11-18" to the pause fact dated
  that line, but recall still ranked it first under the same "is current" label.
- If the extractor splits out "Northwind runs client 3.2" as its own fact, as its prompt
  asks, session 2 can fail completely. See [Correct a recorded value](correct-a-value.md).
  Recall then matches a world where the upgrade was never mentioned.
- The fixture facts are one plausible extraction. Do not present this run as evidence of
  what the paid model extracts.
