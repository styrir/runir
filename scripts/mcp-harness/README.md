# MCP host harness

Run `npm run test:mcp:hosts` from a trusted checkout with its development dependencies,
Git, Python 3, Bash, curl, and the Claude Code, Codex and Pi CLIs on PATH.
For one host, append `-- codex`, `-- pi` or `-- claudecode`.
Select one scenario with `-- --case P3`. The accepted names are `P1_P2`, `P3`, `P4`, `P5` and `P6`.
For the portable guard regressions, run `npm test -- test/mcp-harness.test.mjs`.

To compare a pending plugin change, run
`npm run test:mcp:hosts -- --plugins-from ../candidate` from the same harness checkout.
Only pass a trusted Git worktree. The harness executes its plugin code. It stages the
working contents of tracked plugin files, including uncommitted changes. The report
identifies that snapshot by commit, modification flag and digest. The project services
and harness always come from the checkout running the command.

## What the run proves

Each scenario starts fresh profiles for its control and plugin histories. P1 and P2 ask why
North paused, then resume the same conversation to ask who said it. The response
peer speaks the host's native protocol over an ephemeral loopback listener. It sends
scripted tool requests and unique answer markers. It has no upstream or inference
code. Host model labels are protocol settings. In a two-turn case the controls must remember the
first exchange without exposing Rúnir tools or contacting its endpoints.

In the project checks, an intentional South request must be denied. A North lookup must
deliver the exact project fact and its fresh ID. The resumed request must still
contain both. The passage must match the original owner statement and call ID.
Project grants, context assembly, passage framing and the MCP bundle are real.
Storage readers and hook HTTP responses use invented fixtures.

P3 binds a session search hit to the selected read using an opaque per-run reference.
P4 asks for a local day, resumes with an invented date and zone, and queries a
summaries-only timeline through a separate stdio fixture. P5 compares the same
North request across staging, explicit clearance and a change confined to South.
The evidence hashes must differ on clearance and match on the South-only change.
The supported decision is an expected label, never a score for an agent.

P6 edits only `north/fmt.ts` inside the disposable repo. Claude uses Read and Edit,
Pi uses edit and Codex runs a fixed sed command with workspace-write access for
this case. Each must produce the exact renamed file with no unrelated files,
no explicit evidence requests and at most one ambient recall.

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
database durability, actual Mac desktop or session retrieval, or independent edit planning.
Use separate checks for those claims. The integrated session reader checks are in
`scripts/verify-mcp-session-search.mjs` and `scripts/verify-mcp-session-read.mjs`.

## Test admission

- Capture and close HTTP results plus the exact local session cursor catch premature success, stale cursors and skipped HTTP 200s. They cannot establish database persistence.
- MCP requests and the host's next provider request catch lost tool IDs, omitted constraints, forbidden evidence and missing results. They cannot measure the quality of an unscripted decision.
- The native host CLI with two separate temporary profiles and a resumed question catches missing hooks, control contamination and lost history. It cannot verify an installed user profile.
- P3 exercises session search and read through the bundle with a fresh opaque reference. It catches swapped results and lost attribution, not index freshness.
- P4 checks a clarification and a bounded timeline call against a separate synthetic MCP peer. It cannot qualify the Mac database.
- P5 varies only the authorized correction or the excluded receipt. It checks the evidence that would support a decision, not a model's judgment.
- P6 checks a disposable edit against a literal expected file and checks for unwanted memory traffic. It cannot prove arbitrary edits are safe.
