# Forget and restore a memory

A user can take a memory out of recall, bring it back, or delete it for good.

## Sub-features

- `forget-soft` removes a memory from recall.
- `forget-restore` returns it to recall.
- `forget-hard` deletes the record.

## How to get to it (user POV)

- Call `POST /memory/forget` and `POST /memory/restore`.

## Driving it with verify-runir

Preconditions: a fresh instance. Replace `<id>` with the unit `id` from the first step.

- **Store.**
  `scripts/verify-runir.mjs call "$RUN" paused POST /hooks/capture $IN/session-1-paused.json`.
- **Forget.**
  `echo '{"userId":"verify-owner","memoryId":"<id>"}' | scripts/verify-runir.mjs call "$RUN" forget POST /memory/forget -`.
  Then `scripts/verify-runir.mjs call "$RUN" after-forget POST /hooks/recall $IN/session-3-question.json`
  returns `"count": 0`.
- **Restore.**
  `echo '{"userId":"verify-owner","memoryId":"<id>"}' | scripts/verify-runir.mjs call "$RUN" restore POST /memory/restore -`.
  The same recall returns `"count": 1`.
- **Delete.**
  `echo '{"userId":"verify-owner","memoryId":"<id>","hardDelete":true}' | scripts/verify-runir.mjs call "$RUN" delete POST /memory/forget -`.
  Then `scripts/verify-runir.mjs call "$RUN" after-delete GET "/memory/get/<id>?userId=verify-owner"`
  returns 404 and the helper exits 1. That exit code is expected here.

## Gotchas

- Pass `memoryId`. With `query` instead, the service forgets whichever memory matches best.
- This covers the memory record only. It does not check source turns, summaries, exports
  or backups, so do not cite it as proof of complete deletion.
