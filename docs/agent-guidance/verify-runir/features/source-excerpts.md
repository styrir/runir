# Read the source behind a fact

Recall can attach the user's original words to a fact, so an agent can check a claim
instead of trusting a summary.

## Sub-features

- `source-link` ties a captured fact to the turn it came from.
- `source-recall` returns a short quoted excerpt with the fact.
- `source-replay` checks excerpts over a longer conversation in every mode.
- `source-mcp` lets an authorized stdio MCP client open one bounded verified passage for a returned project fact ID via opt-in `runir_source(project, fact_id, token_budget)`.

## How to get to it (user POV)

- Ask an agent with a Rúnir plugin about earlier work while `RUNIR_SOURCE_STORE=on` and
  `RUNIR_SOURCE_RECALL=on`.
- Read `sourceExcerpts`, or the quoted block in `prependContext`, from `POST /hooks/recall`.
- Or, with separate passage permission (`RUNIR_PASSAGE_ENABLED=1` on the service and `RUNIR_MCP_SOURCE_ENABLED=1` on the MCP adapter), call `runir_source(project, fact_id, token_budget)` for a `fact_id` returned by `runir_context`.

## Driving it with verify-runir

Preconditions: a fresh instance. The replay also needs the `surreal` command and a free
port 18777.

- **Capture and ask.**
  `scripts/verify-runir.mjs call "$RUN" paused POST /hooks/capture $IN/session-1-paused.json`,
  wait two seconds, then
  `scripts/verify-runir.mjs call "$RUN" question POST /hooks/recall $IN/session-3-question.json`.
  `sourceExcerpts[0].factId` equals the captured unit's `id`, its `role` is `user` and its
  text is the user's message, not the fact's wording.
- **Replay a long conversation.** Start a throwaway in-memory database in one shell:
  `surreal start --log none --user root --pass verify --bind 127.0.0.1:18777 memory`.
  In another, run:

  ```bash
  env -i PATH="$PATH" HOME="$(mktemp -d)" TMPDIR="$TMPDIR" \
    SURREAL_URL=http://127.0.0.1:18777 SURREAL_USER=root SURREAL_PASS=verify \
    npx tsx scripts/turn-by-turn-replay-harness.ts --source-recall=on
  ```

  The last lines report `"failed": 0`. The report is written to
  `.styrir/analysis/replay-harness/`. Stop the database you started. The full release check
  is `--source-recall=all`, described in
  [the harness guide](../../../../scripts/source-layer/README.md).
- **Inspect a bounded passage over MCP.** With `src/node_modules` installed in an isolated worktree (and removed afterward via `scripts/verify-runir.mjs cleanup`), run `node scripts/verify-mcp-source.mjs` to drive both staged Claude Code and Codex `.mcp.json` bundles against a disposable scoped loopback service (paired North/South control, real redaction, exact `cl100k_base` budget trimming, `missing_link`, wrong-recipient/expired denials, and independent rollback). For independent client SDK and Pi MCP runtime coverage, run `npm run test:runir-mcp:installed -- --clients` per [installed MCP compatibility](../../../ops/mcp-compatibility.md).

## Gotchas

- One mode takes about two minutes or more. Run it in the background.
- Without `SURREAL_URL`, the harness uses port 8000, which may be someone's real database.
  Always set it.
- The harness starts its own service and does not use `$RUN`.
- The harness has no embedding model. Its service counts hashed words instead
  (`RUNIR_TEST_FAKE_EMBEDDINGS=words`), so only sentences that share wording score as
  similar. It used to count characters, which scored any two English sentences in this
  replay between 0.71 and 0.93. Once explicit saves that change a value were kept as
  their own facts,
  the capture at turn 26 was folded into one of them, and the replay stopped with
  `Replay source links did not become linked: turn-26-capture`. See the
  [baseline run](../transcripts/source-excerpts-replay-baseline.md) and the
  [final run](../transcripts/source-excerpts-replay.md).
- A captured fact that is folded into a similar fact filed under another project path
  gets no source link: the link state becomes `unavailable`, because the turn and the fact
  are on different paths. Seen only with the character-count embeddings above. Whether a
  real embedding model scores two such facts above the 0.85 merge threshold was not driven.
- The excerpt label says only that a memory line takes precedence over its quote. It does
  not say a fact is current. See [Pick up paused work](resume-paused-work.md).
