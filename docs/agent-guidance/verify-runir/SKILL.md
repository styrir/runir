---
name: verify-runir
description: Launch an isolated Rúnir memory service, drive it over HTTP the way an agent plugin does, and keep proof of what capture and recall returned. Use before and after changing capture, correction, supersession, recall or source excerpts, or when a claim about Rúnir's behavior needs evidence beyond unit tests.
---

# Verify Rúnir

Rúnir is an HTTP service. Agent plugins call `POST /hooks/capture` after a turn and
`POST /hooks/recall` before the next one. This skill starts a private copy of that
service, makes the same calls and saves every request and response.

Run every command from the repository root. Each run has its own directory, shown
below as `$RUN`. Shell variables may not survive between your tool calls, so paste the
real path when they don't. `scripts/verify-runir.mjs latest` prints the newest one.

**The owner's service listens on port 7700. Never call, restart or reconfigure it, and
never open its storage.** The helper picks another port, gives the service a new home
directory and refuses to act on a process that does not hold both.

## Launch

You need macOS on Apple silicon, Node.js 26.15.1 (the only runtime that supports the
embedded database) and Ollama on its default port with the product's default embedding
model. The service probes the embedder at startup and does not start without it.

```bash
node --version                             # v26.15.1
ollama list | grep nomic-embed-text:v1.5
npm ci --include=dev --ignore-scripts --no-audit --no-fund
npm ci --prefix src --include=optional --ignore-scripts --no-audit --no-fund
scripts/verify-runir.mjs up
```

`npm ci` replaces `node_modules`. Run it in your own worktree, never in the checkout
that serves port 7700. The second install adds the embedded database under `src/`. While
it is there, 9 native database tests in `npm test` fail, because they load a different
client version from the code they test. Remove it before running the suite, as shown in
[Cleanup](#cleanup).

`up` prints `run directory: <path>`, waits for `GET /ready` and runs Doctor. Ready means
the schema exists, the embedder answered and the database responded. It takes a few
seconds on an idle machine and gives up after three minutes. A failed launch removes
itself and leaves `service.log` in the run directory.

The service environment is built from nothing. It inherits no API key, `SURREAL_*`
value or `.env` file. These settings differ from the code defaults:

| Setting | Why |
| --- | --- |
| `RUNIR_TEST_MODE=1` | Lets a capture request carry `captureFixtureFacts` in place of the paid model's answer. |
| `RUNIR_SOURCE_STORE=on`, `RUNIR_SOURCE_RECALL=on` | Recall returns the original words behind each fact. Both are off by default. |
| `RUNIR_RECALL_RELEVANCE_FLOOR=0.55` | The value the README recommends. The code default is 0. |
| `RUNIR_LLM_BASE_URL=http://127.0.0.1:9` | No model key is set. This closed port also stops any ungated model call. |

All supersession flags keep their defaults.

## Doctor

```bash
scripts/verify-runir.mjs doctor "$RUN"
```

Run it first whenever something looks wrong. It changes nothing in the service. Every
check must be `true`:

- `port` and `dataDir`: the process started by `up` is the only listener on the port and
  has this run's database open. `call` repeats both checks before each request.
- `revision`: the commit and uncommitted product code match what was launched. If this is
  `false`, run `down` and then `up`. The service does not reload code.
- `ready`, `authRequired`, `authAccepted`: the database answers, requests without the
  run's key get 401 and requests with it succeed.

## Drive

```bash
scripts/verify-runir.mjs call "$RUN" <label> <METHOD> <path> [body.json|-]
```

`call` adds the run's key, prints the response and saves both sides as evidence. `-`
reads the body from standard input. It exits 1 when the status is not 2xx. The reason
for a failed request is in `$RUN/service.log`.

Choose a recipe from the [feature map](features/README.md). Start with
[picking up paused work](features/resume-paused-work.md). It proves capture, change and
recall across three sessions and includes a control run. Ready-made request bodies are
in [`inputs/`](inputs/).

For ranking, excerpt or supersession changes, also run the existing turn-by-turn replay
harness. The [source excerpt recipe](features/source-excerpts.md) shows how. The harness
cannot replace the paused-work journey. It uses word-count embeddings, stays in one
session and retires its corrected fact by editing the database.

## Evidence

Everything is under `.styrir/runs/verify-runir-<time>/`, which Git ignores:

- `manifest.json`: commit, port, process, home directory and settings
- `evidence/NN-<label>.json`: each request and response in order, plus Doctor results
- `service.log`: service output

The run's API key stays in the temporary home and is deleted with it. `runir workspace
cleanup --apply` removes runs older than 30 days.

What counts as proof:

- Use the routes a plugin uses. Do not write to the database or call test-only routes.
- Keep the capture responses as well as the recall. They show what was stored and how.
- Confirm a write through a second route, such as `GET /memory/get/:id`.
- Run the control. A check that returns the same result in both states proves nothing.
- Report what `prependContext` says. That is the text an agent receives. Say "the agent
  answered correctly" only if you watched an agent answer.
- If the result misses the expectation, record the failure and its reason in that
  feature's Gotchas. Do not change the expectation or the inputs to make it pass.

To commit a proof, write a short transcript. Remove home paths, keys and real data. See
the [paused-work run](transcripts/resume-paused-work.md). A baseline and a final run
are two files in `transcripts/`: `<recipe>-baseline.md` and `<recipe>.md`.

## Shared exact index

After installing the embedded engine and before cleanup, run
`node scripts/verify-runir.mjs compact` to launch and stop a fresh service.
The replay requires one create and one write similarity lookup per turn across 12
synthetic recall and capture pairs. At least 90% of the 11 lookups after the
first must return a compact result. The evidence includes every hit and miss.
This measures the write path in one small session with fixture extraction.
Use the turn-by-turn replay gate for recall behavior.

Run `node --import tsx scripts/check-compact-index.mjs` separately to check
database parity, isolation, eviction, concurrent mutation, deletion and recovery
in temporary storage.

## Cleanup

```bash
scripts/verify-runir.mjs down "$RUN"
scripts/verify-runir.mjs cleanup
```

`down` stops only the process that has this run's database open, waits for it to exit and
deletes the temporary home. It prints how many evidence files it kept. Run it after
failed attempts too, once for each `up`. Never stop a service by name.

`cleanup` removes the embedded database install, `src/node_modules`, from your worktree.
Run it when every instance is down and before `npm test`. It deletes nothing else: the
run directories, their evidence and the root `node_modules` stay. It refuses when:

- a run in this checkout is still up. Run `down` on that run first.
- the service on port 7700 runs from this checkout.
- `src/node_modules` is a link, is tracked by Git or was not written by npm.

Launch again with the second `npm ci` command.

## What this does not verify

- **The extraction model.** `captureFixtureFacts` replaces its answer. Redaction,
  normalization, deduplication, arbitration, storage, embedding and recall are real.
  Whether the model would produce those facts and tags from the same conversation is
  unknown. Checking that needs a paid key and the owner's approval.
- **Entity extraction.** The service skips it without a model key, so recall's entity
  search has nothing to match.
- **Installed plugins.** Nothing here runs the Claude Code, Codex, Pi or Grok hooks.
- **An agent's answer.** This skill shows what recall returned, not what an agent did.
- **The macOS app, external SurrealDB servers and other platforms.**
- **Elapsed time.** Sessions run seconds apart. Arbitration only compares facts from the
  last 72 hours, so a correction made weeks later can take a different path.
- **The owner's settings and data.** Their flags may differ from the table above.
