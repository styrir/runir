# Baseline run: turn-by-turn replay stops at turn 26

Run on 16 December 2026 by following the replay step of
[Read the source behind a fact](../features/source-excerpts.md), before the change
described in the [final run](source-excerpts-replay.md).

**Result: the replay passes on `6eae1a8` and stops on every later revision up to
`90103b4`.** The first failing revision is `1cfddf4`, which keeps an explicit save that
changes a value instead of skipping it. The product did what that change intends. The
replay's test embeddings were at fault.

Each run used a throwaway in-memory database on port 18777 and a service the harness
started itself. No real model, key or stored memory was involved.

```console
$ surreal start --log none --user root --pass verify --bind 127.0.0.1:18777 memory
$ env -i PATH="$PATH" HOME="$(mktemp -d)" TMPDIR="$TMPDIR" \
    SURREAL_URL=http://127.0.0.1:18777 SURREAL_USER=root SURREAL_PASS=verify \
    npx tsx scripts/turn-by-turn-replay-harness.ts --source-recall=on
```

| Revision | `--source-recall=on` |
| --- | --- |
| `6eae1a8` | Passed 8 of 8, twice |
| `1cfddf4` | Stopped: `Replay source links did not become linked: turn-26-capture` |
| `3089285`, `4c79436`, `563d58e`, `e7b4f13`, `eb46a17`, `e590e81` | Stopped the same way |
| `90103b4` | Stopped the same way |

## What happened at turn 26

The capture at turn 26 records "The unrelated lane marker is PATH-5529." on a second
project path. The harness then waits for that fact's source link to become `linked`.

| | `6eae1a8` | `90103b4` |
| --- | --- | --- |
| Explicit saves, turns 1 to 22 | 17 sent: 1 `create`, 1 `merge-update`, 15 `skip` | Several kept as their own facts |
| Capture at turn 26 | `create`, its own fact on the second path | `merge-update` into the explicit save from turn 7, on the first path |
| Source link of that fact | `linked` | `unavailable` |

The harness's service has no embedding model. It counted characters, so every pair of
English sentences in the replay scored between 0.71 and 0.93, and the merge threshold is
0.85. On `6eae1a8` the explicit saves had collapsed into one fact, which the harness
retires at turn 25, so nothing similar was left for the turn 26 capture to merge into.
From `1cfddf4` on, explicit saves that carry a new value stay as separate facts. The
turn 26 sentence scored 0.86 and 0.87 against two of them and was folded into one. That
fact is filed under the first project path and the turn under the second, so the service
refused the link, as it should for a fact and a turn on different paths.

With hashed word counts in place of character counts and nothing else changed, the same
replay on `90103b4` passed 8 of 8.
