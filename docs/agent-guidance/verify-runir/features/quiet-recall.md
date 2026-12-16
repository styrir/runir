# Stay quiet and keep users apart

Recall returns nothing when the stored history does not help, and never returns one
user's memories to another.

## Sub-features

- `quiet-unrelated` returns nothing for an unrelated question in the same project.
- `quiet-other-user` returns nothing to a different user who asks the same question.

## How to get to it (user POV)

- Ask an agent with a Rúnir plugin about something you never discussed.
- Call `POST /hooks/recall` with another `userId`.

## Driving it with verify-runir

Preconditions: a fresh instance.

- **Store something.**
  `scripts/verify-runir.mjs call "$RUN" paused POST /hooks/capture $IN/session-1-paused.json`.
- **Prove it can be recalled.** Wait two seconds.
  `scripts/verify-runir.mjs call "$RUN" question POST /hooks/recall $IN/session-3-question.json`.
  `"count": 1`. Without this step, the empty results below prove nothing.
- **Ask something unrelated.**
  `scripts/verify-runir.mjs call "$RUN" unrelated POST /hooks/recall $IN/unrelated-question.json`.
  `"count": 0` and `"prependContext": null`.
- **Ask as another user.**
  `scripts/verify-runir.mjs call "$RUN" other-user POST /hooks/recall $IN/other-user-question.json`.
  `"count": 0` and `"prependContext": null`.

## Gotchas

- The quiet result depends on `RUNIR_RECALL_RELEVANCE_FLOOR=0.55`, which `up` sets. The code
  default of 0 turns that gate off.
- All callers share one service key. `userId` separates tenants but does not prove who is
  calling.
- One unrelated question is a smoke check, not a measure of recall precision.
