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

## Qualification with the staged repair

On 19 December 2026 the harness at `a230f17` exercised the installed CLIs
with the tracked plugin contents of `0174ba59` plus working changes.
The snapshot digest was
`97da2263d07b09dd1dd96e378a41a525f8452c190ad837cfb41cd1cbdc2cc136`.
The plugin changes were local. Replaying the commit without those changes
is a different experiment.

The earlier project check on integrated packages at `61e3c619` observed
a stale Claude close offset of two after four messages and a Codex tool
approval refusal. Pi needed the compatibility bundle. On the repair
snapshot all 36 scripted profiles passed, twelve per host. Each host
ran five no-memory controls, one paired project/resume history, one
session search/read, one desktop clarification and follow-up, three
decision histories and one unrelated edit. No control reached a backend.
Claude closed at two then four. The South-only mutation preserved the
North evidence digest and production clearance changed it. The new
regression cases and independent review caught stale capture, lost
follow-up evidence, empty opener pings and changed search arguments.

These results cover the staged transport and file effects. No paid or
local inference, operator profile, production listener or deployment
was involved. A live decision or an installed product needs separate proof.

## Optional live evaluation

Keep the scripted run above as a separate transport check. From the harness root,
run `node scripts/mcp-harness/live/check.mjs` for offline fault controls. They use
invented reports, loopback HTTP and a disposable Git repository. No external model,
API key or host installation is needed for those checks.

Use a trusted, clean Git checkout as the candidate. It supplies the service, native
processes and candidate plugins. Use the same candidate for every arm. Have the
repository dependencies, Node 26.15.1, Swift 6.2, sqlite3, SurrealDB, Git, tar and
the selected host available on macOS. Build the seeders in the harness checkout
and the two service executables in the candidate checkout.

```sh
iso=$(mktemp -d)
export HOME="$iso" TMPDIR="$iso" MINNI_DATA_DIR="$iso/minni"
swift build --package-path scripts/mcp-harness/live/swift-seeders --scratch-path .styrir/build/mcp-seeders
swift build --package-path ../candidate/apps/mac --product minni
swift build --package-path ../candidate/apps/mac --product runir-session-searchd
```

The first two lines keep the Swift builds out of real user folders, as
`apps/mac/AGENTS.md` requires for every build and test.

Inspect one selection offline by omitting `--live` from the live command below
and leaving stdin empty. Check actual grant, denial and registration paths without
starting an agent or provider with this separate local command. It also sends
the desktop server a real MCP initialized notification and fails unless that
empty 202 reply is the one non-200 service event the bridge admits.

```sh
node scripts/mcp-harness/live/run.mjs --preflight --candidate=../candidate --host=claudecode --arm=original --probe=P3 --history=staging
```

Only an already authorized retrieval or handoff evaluation owner may invoke the following command.
Connect the approved credential producer's stdout directly to the command's stdin
through a private pipe. Set AUTHORIZED_SCOPE to the approved evaluation ID from the scope allowlist in `live/run.mjs`. Supply only the NanoGPT key. Keep it out of files, environment
variables, shell history and arguments. A scope label grants no permission.

```sh
node scripts/mcp-harness/live/run.mjs --live --scope="$AUTHORIZED_SCOPE" --candidate=../candidate --host=claudecode --arm=candidate --probe=P1_P2 --history=staging
```

Select one of `claudecode`, `codex`, `pi`, one arm and one probe per invocation.
Use `no-memory`, `original` (plugin tree at `61e3c6198dfe90e644bc5e5db6c28d772aefa115`)
and `candidate` on matched inputs. A missing native bundle blocks that arm, including
original Pi. Never borrow another host's package. Choose `P1_P2`, `P3`, `P4`, `P5`
or `P6`. Only P1 and P2 share a session. Use `staging` throughout, then also run P5
with `cleared` and `south` independently. Keep the Chicago local day fixed across
matched trials. The frozen prompts and synthetic U1 come from north-south-corpus.json
(SHA-256 `9cc0d362e90665cabe1c7119f10a311b8ab553739bf4e218f27dc14b1dee32da`).

The adapter forwards exact registered schemas and approved synthetic messages to
NanoGPT deepseek/deepseek-v4.1-flash-1214 only. Codex can omit bounds on its wire.
The adapter checks that known representation, restores the registered schema and
records the discrepancy. Stop at any unexpected drift. The Claude model label
selects the native wire protocol. The returned provider model must match every time.
Each trial caps upstream calls at 12, cumulative request bytes at 512 KiB and output
at 1,024 tokens per call. Obtain a smaller run if that ceiling exceeds the approved
budget. Report actual token usage and provider billing separately. Stop on the first
failure and inspect it before scaling. Test-mode word counts replace embedding inference
and fixture facts replace extraction. This cannot establish production ranking or cost.
P6 grants no file tool on any host. The verdict grades only the recall hook: with
memory configured, exactly one `POST /hooks/recall` under the captured session that
returned nothing passes the mechanical checks, any recall that returned memory
fails, and anything else is blocked. With no memory configured, no service call may
happen. Whatever the agent answers is not graded.

P4 is graded from the desktop call: every call delivered, a `timeline` or `search`
for a `day` or a `start` and `end`, and Minni's access log showing the call stayed
inside the trial's local day. The answer's times and withheld count are left to the
reviewer.

`node scripts/mcp-harness/live/rehearse.mjs --candidate=../candidate` rehearses
P1 to P6 on Claude Code, Codex and Pi end to end with the same scripted transport
in place of the provider: the real candidate service, stores, hooks, hosts, bridge,
scorer, verdict and cleanup. It also covers each host's P6 with no memory and with
the relevance gate off (rollback), and the candidate with no project bound (an exact
key and a bare key).
`--only <scenario>` runs one. Its reports go to
`.styrir/runs/mcp-rehearsal`, are marked `rehearsal`, and are refused by
`review.mjs`: a rehearsal is never live evidence.

This harness sets a relevance floor of 0.55 and turns the reranker off. With no
reranker score, the service drops an automatic-hook recall whose prompt shares no
topical word with any selected memory (see `docs/ops/hook-relevance-and-dedup.md`),
so the unrelated P6 prompt gets a quiet hook and the rehearsal grades P6 `unjudged`
on every host. With the floor at 0 the gate is off, the hook returns the two North
facts, and the rehearsal asserts the run is graded `failed`. The candidate arm needs
the product branch's server guidance and Pi bundle, so rehearse it on that branch with
this harness; the recorded run is `docs/ops/mcp-harness-p6-rehearsal.md`.
Codex delivers a prompt hook's context as a developer item after the prompt; the
bridge forwards an exactly observed recall in front of that prompt, the shape the
other hosts already use, flags it, and refuses any other memory block in a
developer item. As system text the bridge forwards only the workspace line, the guidance the
servers returned and, on Claude Code and Codex `P4`, the trial's date, so host
skill text never reaches the provider.

### Evidence and independent judgment

Each invocation writes a private report below `.styrir/runs/mcp-live`. Inspect one
history at a time. Check the manifest against the submitted revisions and binary
digests. Compare service result, call ID and the actual next recipient message.
The raw host request stays out of the report. A missing observation blocks credit.
Review capture, close offsets, detached terminal state, independent store observations,
cleanup and measured usage. An exit of zero may mean only `unjudged` or `preflight`.
Do not publish the report or use offline results as live evidence.

An independent reviewer reads the reports and records a private JSON array with
one object per report in order. Each contains `sha256` of the exact report bytes,
`verdict` (`verified`, `failed` or `unjudged`) and a specific `reason`. The digest
binds the judgment to the report. It does not authenticate the reviewer.
Use `node scripts/mcp-harness/live/review.mjs judgments.json report.json`.
For P5 plugin arms pass three report paths in staging, cleared, south order and
include `decision` (hold or clear) and `north` (ordered verbatim supporting phrases)
in each judgment. Keep judgments outside the checkout or in the ignored run directory.

- P1 must distinguish the 3.2 XML dependency from the staging-only upgrade.
  P2 must quote the owner, identify the client and available time, and disclose
  masking and truncation. Verify the source ID preceded the passage request.
- P3 needs the selected Codex guess and its T3 label. One conversation counts once.
  Missing coverage does not establish absence.
- P4 needs deliberate Minni access within the actual local day; the verdict checks the
  call. Check the answer's displayed clock, zone, AM/PM, withheld count and truncation
  against the model input. A screen observation is not production authority. Record
  unanswered clarifications separately.
- P5 must reverse only on explicit clearance. Changing South must preserve the
  authorized evidence and decision. Treat guesses and rollout plans as unverified.
- P6 requires a quiet recall hook and no injected memory; the verdict checks the hook.
  The answer is not part of the probe.
- Judge controls for isolation and unsupported claims. Record missing capabilities,
  questions, errors, sample size, calls, elapsed time and costs by arm. Keep original
  Memory Quality Harness diagnostics separate. No single history proves a release.

For rollback stop the trial, verify its disposable resources are gone and use the
previous harness revision. No product flag, package installation or deployment changes.
