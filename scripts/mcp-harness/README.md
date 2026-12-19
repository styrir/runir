# MCP host harness

Run `npm run test:mcp:hosts` from a trusted checkout with its development dependencies,
Git, Python 3, Bash, curl, and the Claude Code, Codex and Pi CLIs on PATH.
For one host, append `-- codex`, `-- pi` or `-- claudecode`.
For the portable guard regressions, run `npm test -- test/mcp-harness.test.mjs`.

To compare a pending plugin change, run
`npm run test:mcp:hosts -- --plugins-from ../candidate` from the same harness checkout.
Only pass a trusted Git worktree. The harness executes its plugin code. It stages the
working contents of tracked plugin files, including uncommitted changes. The report
identifies that snapshot by commit, modification flag and digest. The project services
and harness always come from the checkout running the command.

## What the run proves

Each host gets one clean no-memory profile and one clean plugin profile. Both ask why
North paused, then resume the same conversation to ask who said it. The response
peer speaks the host's native protocol over an ephemeral loopback listener. It sends
scripted tool requests and unique answer markers. It has no upstream or inference
code. Host model labels are protocol settings. The controls must remember the
first exchange without exposing Rúnir tools or contacting its endpoints.

With the plugin, an intentional South request must be denied. A North lookup must
deliver the exact project fact and its fresh ID. The resumed request must still
contain both. The passage must match the original owner statement and call ID.
Project grants, context assembly, passage framing and the MCP bundle are real.
Storage readers and hook HTTP responses use invented fixtures.

A successful exit alone cannot pass. Each prompt must reach recall and each answer
must reach capture in its session. Codex must advance its own watermark. Claude Code
also needs a successful detached close, matching HTTP offset and saved end state.
Pi captures on agent end. When a checkout has no Pi MCP bundle the report labels
the Pi extension plus Codex bundle as a compatibility run. That result cannot
qualify native Pi packaging.

## Reading a failure

The command exits nonzero on a failed arm and prints the report path under
`.styrir/runs/mcp-harness/`. The HTTP tuples contain path, status, captured
message count and close offset. The per-turn count is cumulative. Inspect
which turn and which layer failed before changing the fixture or running models.
For example, a missing session close and a refused tool call require different fixes.
Disposable profiles and the staged package snapshot live under `.styrir/tmp/`
and are removed after use. The report omits transcripts, credentials and raw replies.

This is an offline preflight. It cannot establish model judgment, deployed behavior,
database durability, desktop recall, session search or file-edit quality.
Use separate checks for those claims. The integrated session reader checks are in
`scripts/verify-mcp-session-search.mjs` and `scripts/verify-mcp-session-read.mjs`.

## Test admission

- Capture and close HTTP results plus the exact local session cursor catch premature success, stale cursors and skipped HTTP 200s. They cannot establish database persistence.
- MCP requests and the host's next provider request catch lost tool IDs, omitted constraints, forbidden evidence and missing results. They cannot measure the quality of an unscripted decision.
- The native host CLI with two separate temporary profiles and a resumed question catches missing hooks, control contamination and lost history. It cannot verify an installed user profile.
