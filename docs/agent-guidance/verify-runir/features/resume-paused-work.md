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
3. `resume-currency`: a reader can tell that "Northwind still runs client 3.2" was recorded
   earlier and that something has changed since. The pause line starts with
   `[Recorded <date>. A later memory in this list records a change that may bear on this.]`,
   the upgrade line starts with `[Recorded <date>.]` and nothing labels either as current.
   Order, scores and `selected[].content` are the same as without the prefixes.
   The notice pairs a newer correction with an older fact in its slot only while capture
   kept both. A correction that capture applied (a supersede, so it carries the replaced
   fact's lineage root) marks only facts of that lineage, never a sibling in the same
   slot such as a production row beside a corrected staging row.

It must not say the pause is wrong or that the migration is safe to resume. The upgrade
alone does not show that.

- **Confirm what was stored.** Use the session 2 `id` in
  `scripts/verify-runir.mjs call "$RUN" stored-upgrade GET "/memory/get/<id>?userId=verify-owner"`
  and the session 1 `id` in
  `scripts/verify-runir.mjs call "$RUN" pause-lineage GET "/memory/lineage/<id>?userId=verify-owner"`.
  The first returns the upgrade. The second shows whether the pause is still active and
  linked to anything.

**Control**

- Send `session-1-paused.json` and then `session-3-question.json` to `$CONTROL`. Skip
  session 2. Expect `"count": 1`, the pause and its source, and no mention of 4.1 or an
  upgrade. The pause line has no bracketed prefix. No change was recorded, so presenting
  the constraint plainly is correct.

**Proof.** Keep both run directories. Compare the two `question` files. They must differ in
`count`, `selected`, `sourceExcerpts` and the pause line of `prependContext`.

## Gotchas

- The slot rule in this unlinked example applies only when recall selects both
  facts, the later one carries a correction tag (`update`, `supersedes_prior`,
  `invalidation` or `no_longer_true`) and the two share two slot tags without naming
  different subjects. If the upgrade is not retrieved, or the extractor leaves out the tag,
  the pause line reads as it does in the control. `GET /memory/lineage/<id>` still shows
  the pause as active with no link. A stored [kept correction](../../../ops/kept-both-recall-note.md)
  can mark the pause alone while both facts remain active and readable.
- Both sessions run the same day here, so both dates are equal and only the note tells
  the lines apart.
- A request with `budgetTokens` gets the plain lines when the prefixes would not fit.
- The fixture facts are one plausible extraction. Do not present this run as evidence of
  what the paid model extracts.
