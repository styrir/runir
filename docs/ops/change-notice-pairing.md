# The change notice goes only on the fact a correction bears on

## Change

`markRecordedChanges` in `src/recall/recorded-change.ts` paired any newer fact with a
correction marker to every older fact sharing two slot tags. In the Q7 real-capture run
(the real-capture correction record in `docs/ops/`, §4.2) the staging correction and its reversal shared
`owner:project` and `subject:lark` with the unchanged production row, so production got
"A later memory in this list records a change that may bear on this."

New rule, recall only:

- A correction that capture applied (a supersede) carries the lineage root of the fact it
  replaced. It bears only on facts of that lineage: an older fact whose id is the root or
  which has the same root. A sibling in the same slot gets no notice.
- A correction that capture did not apply (both kept, no lineage root) keeps the slot rule:
  two shared slot tags and no conflicting subjects.

No text comparison, no tag word lists, and no change to the slot helpers in
`src/storage/writes/write-signals.ts` that capture arbitration uses. Nothing is stored,
retired or reordered; the token-ceiling fallback is unchanged.

## Evidence

`src/__tests__/recall-output-rendering.test.ts`, the change-notice case:

- Q7 shape, with the real run's tags: production row, staging correction, staging reversal
  (both carrying the replaced staging row's lineage root). On `2c489ce9` the production
  line came back as `[Recorded 2026-12-25. A later memory in this list records a change
  that may bear on this.] Lark production booking ...`; with the change no line is marked.
- If the replaced staging row is still in the list, it gets the notice and production does
  not.
- The Northwind pair (kept both, no lineage) still gets its notice; the existing unchanged
  cases and the token-ceiling fallback pass.

`src/__tests__/recorded-change-route.test.ts`, through the real capture and recall routes on
an owned in-memory SurrealDB with fixture facts and word-count test embeddings:

- Capture stores the production and staging rows, then a staging correction tagged
  `update`/`supersedes_prior`. Capture supersedes the staging row, so the stored correction
  carries its lineage root; recall reads that root from the stored record.
- Recall returns production and the correction and not the replaced staging value.
- With the `2c489ce9` version of `recorded-change.ts` the production line came back as
  `- [Recorded 2026-12-25. A later memory in this list records a change that may bear on
  this.] User recorded the Lark production booking as Heron-...`. With the change no line
  carries the notice.

This test replaces the replay release check as acceptance condition 3: the replay harness
cannot run against the embedded-only service (below), and this test checks the same risk,
that recall output moves only where the stored lineage says it should. Repairing the
harness is filed as a separate contract.

## Limit

A correction that capture did not apply (both facts kept, no lineage root) still uses the
slot rule, so it still marks a same-slot sibling. Tags do not say which bare tag names a
scope (staging, production) and which names a value, and separating them would need word
lists or text matching, both ruled out.

## Turn-by-turn replay release check: no result

Run as `scripts/source-layer/README.md` describes:
`npx tsx scripts/turn-by-turn-replay-harness.ts --source-recall=all` with `SURREAL_URL`
pointing at a throwaway in-memory SurrealDB 3.1.4 on `127.0.0.1:18731`, model and
embedding keys unset (the harness uses fake embeddings and fixture facts). It stopped
before any scenario:

```
turn-by-turn-replay-harness failed: Failed to start isolated replay service: Error: Timed out waiting for http://127.0.0.1:7794/health
runir-service: startup failed: Error: storage_conflict: external storage is unsupported. Keep the original service version, home and settings. Setup does not migrate data.
    at planServiceStorage (src/storage/service-storage.ts:257:13)
```

The service now opens only embedded storage, bound to `.runir-storage` under the home
directory, and refuses the external database the harness gives each isolated service.
Making the harness run would mean pointing each service at a throwaway home, a harness
change outside this contract. It was not attempted, and nothing was written under the home
directory. No report was written and no off-versus-on comparison exists. The harness has no
check that reads the change notice, so a run would show only that other recall output did
not move.
