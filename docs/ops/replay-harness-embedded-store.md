# Turn-by-turn replay release check on the embedded store

**Result in brief:** with source recall on, exact details recovered rose from 0 to 6,
all from excerpts, and no safety control failed. Selection changed on 15 of 124
turns from shadow to on, but on 17 when on simply ran twice, so the selection
change cannot be told apart from run-to-run noise. The 0 to 6 exact details are
the real signal.

## What was wrong

The release check in [`scripts/source-layer/README.md`](../../scripts/source-layer/README.md)
stopped before any scenario. The harness started each isolated service with an
external SurrealDB, and the service now refuses that with `storage_conflict:
external storage is unsupported`. It opens only an embedded store under its home.
The harness also connected to that database itself to seed history, take a
snapshot after every turn and apply the scripted changes. Only the service
process may open an embedded store, so that connection could not work either.

## What changed

Only the harness changed. Each scenario in each mode now runs in its own worker process:

- The harness creates a throwaway home under the temporary directory and removes it
  after the worker exits, whether the scenario passed or failed.
- It refuses a home that is the owner's home, inside it, the temporary root itself,
  or not one it created. The worker checks this again before the service opens
  any storage.
- The worker gets no `SURREAL_*` settings, `RUNIR_CONFIRM_FRESH=1`, its own random
  API key, a spool inside its home and a free loopback port. Port 7700 is refused.
- The worker boots the real service in-process, so the service binds a fresh
  embedded store in the throwaway home. The scenario then runs over the service's
  HTTP routes, and the worker seeds, snapshots and edits through the service's
  own database client.

## Run

`npx tsx scripts/turn-by-turn-replay-harness.ts --source-recall=all`. The run used
`env -i` with only `PATH`, `TMPDIR` and a scratch `HOME`: no model, embedding or
database settings and no database server. Services listened on 7794. It exited 0
in about ten minutes. Afterwards no `runir-replay-*` directory remained in the
temporary directory. The trimmed comparison is in
[`replay-harness-embedded-store.json`](replay-harness-embedded-store.json). The full
HTML report (183 MB) stays in the ignored `.styrir` workspace.

| | Result |
| --- | --- |
| Scenarios × modes (off, shadow, on, on repeat) | 16 of 16 passed |
| Turns compared per pair | 124 |
| Selection changed, shadow → on | 15 turns |
| Selection changed, off → on | 12 turns |
| Selection changed, on → on repeat (noise floor) | 17 turns |
| Turns with excerpts / excerpt tokens (on) | 9 / 1374 |
| Exact details recovered, before → after | 0 → 6, all from the excerpt block |
| Detail outside the fact-overlap window (RB-4187) | not recovered (0 of 3) |
| Positive controls failed | 0 of 3 |
| Excerpts for verified-source-ineligible facts | 0 of 12 cases |
| Correction leaks / forbidden fragments | 0 of 3 / 0 |
| Latency delta, shadow → on, p50 / p95 | 4 ms / 232 ms |

## Reading it

Source recall on adds excerpts only where a linked fact carries the detail. It
recovers the two details inside the fact-overlap window and none outside it. No
safety control fails. The selection changes between shadow and on (15 turns) are
not above the noise of running on twice (17 turns). The changed turns are the
same kind in both pairs: late turns whose candidates are facts captured during
the run, which swap rank positions. So this run shows no selection change that
excerpts cause. It also cannot tell a small real change from that noise.

## Limits

- Capture uses fixture facts and fake embeddings. No model call ran, so the run
  says nothing about extraction quality.
- Each worker boots a full service, so the 16 runs average about 37 seconds each.
- The harness labels every selection change "unexplained" and does not subtract
  the noise floor. Read the shadow → on count against the on → on repeat count.
