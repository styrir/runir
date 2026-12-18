# Final run: turn-by-turn replay completes in every mode

Run on 16 December 2026 on `d6b1ad1`, with a clean tree, by following the replay step of
[Read the source behind a fact](../features/source-excerpts.md). The
[baseline run](source-excerpts-replay-baseline.md) shows the replay stopping at turn 26.

**Result: the replay runs to completion in `all`, `off` and `on`, with no failed
scenario.** The change is to the harness, not the product: its service now counts hashed
words (`RUNIR_TEST_FAKE_EMBEDDINGS=words`) where it counted characters. No check was
removed or relaxed, and no product behaviour changed. With `RUNIR_TEST_FAKE_EMBEDDINGS=1`
the embeddings are what they were.

Each run used a throwaway in-memory database on port 18777 and a service the harness
started itself. No real model, key or stored memory was involved.

```console
$ env -i PATH="$PATH" HOME="$(mktemp -d)" TMPDIR="$TMPDIR" \
    SURREAL_URL=http://127.0.0.1:18777 SURREAL_USER=root SURREAL_PASS=verify \
    npx tsx scripts/turn-by-turn-replay-harness.ts --source-recall=all
```

| Mode | Scenarios passed | Runs inside it |
| --- | --- | --- |
| `all` | 16 of 16 | off, shadow, on and a repeat of on, 4 scenarios each |
| `off` | 4 of 4 | off |
| `on` | 8 of 8 | on and a repeat of on |

Every scenario has 31 turns. In `all`, off against on: excerpts appeared on 18 of 124
turns, and the exact detail was recovered on 0 probes with recall off and 5 of 9 with it
on, all 5 from an excerpt. The record number at turn 31 was recovered in 1 to 3 of 3
cases across the runs. That figure is reported, not checked, and it also moved between
the two on runs.

## The step that used to stop

Core scenario, source recall on.

| Step | Result |
| --- | --- |
| 17 explicit saves, turns 1 to 22 | 17 `create` |
| Captures at turns 14, 17, 23, 25, 28 and 30 | Each `create`, each source link `linked` |
| Four captures at turn 26 | Each `create`, each source link `linked` |
| Turn 24, `linked-in-scope-positive-control` | Passed, the excerpt for the turn 23 fact was returned |
| Turn 27, `retired-fact-excerpt-absent` | Passed, 0 excerpts for the retired fact |
| Turn 27, `verified-source-ineligible-excerpts-absent` | Passed, 4 seeded, 0 observed |

The four turn 26 facts are the ones the harness then makes ineligible: another user, a
fact and turn on different paths, a session-scoped turn in another session, and an
evidence-only link. Linked facts at the end of each writing scenario: 9, all 9 still
carrying a raw span.

## The two correction recipes, same revision

Driven on fresh instances with Doctor `"ok": true`, real embeddings.

| Recipe | Result |
| --- | --- |
| [Correct a value with an explicit save](../features/correct-a-value-by-store.md) | Passes. Second save `create`, reason starting `kept both`, `matchedId` naming the first. Recall and the list hold 3.2 and 4.1. Saving 3.2 again twice returns `skip` with `id` and `matchedId` |
| [Correct a recorded value](../features/correct-a-value.md) | Passes. Second capture `supersede`. Recall returns only 4.1. Lineage holds 3.2 inactive, reason `superseded`, and 4.1 active |

## Not covered

- The measurement harness (`npm run measure:source-layer`) still uses the character-count
  embeddings and was not run.
- Whether a real embedding model scores two facts on different project paths above the
  merge threshold was not driven. If it does, the folded fact gets no source link.
