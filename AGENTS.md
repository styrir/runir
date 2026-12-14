# AGENTS.md — Rúnir (product)

Standalone HTTP memory service. Clients call it; it does not orchestrate agents.

**Plugins:** `plugins/runir-claudecode`, `plugins/runir-codex`, `plugins/runir-pi` (thin HTTP clients).

**Service:** default local dogfood `:7700`; see
[`docs/ops/local-launchd-service.md`](docs/ops/local-launchd-service.md).

## Tracking and closeout

Verk is the primary tracker for Rúnir. Use project `runir` for durable work.
For contracts, dependencies, handoffs and receipt verification, follow
[the Verk guide](docs/agent-guidance/verk.md).

A request to execute or continue tracked work authorizes ordinary commits
and a branch push for verified in-scope changes only. Never rewrite history,
force-push or include unrelated work. Before reporting repository work complete,
verify the pushed branch and the Verk receipt for any associated contract.

## Commit identity (hard rule)

This repository is public. Commit only as `styrir <304483768+styrir@users.noreply.github.com>`,
never add `Co-authored-by` trailers, and keep personal names and home paths out of
files and messages. `.githooks/` and CI enforce this
(`git config core.hooksPath .githooks`).

## Generated workspace (`/.styrir/`)

Agents and local automation that create generated reports, benchmark bundles,
pipeline state, build products, logs, caches, or scratch files should read
[`docs/agent-guidance/styrir-workspace.md`](docs/agent-guidance/styrir-workspace.md).
Generated non-source work belongs in the ignored `/.styrir/` workspace; never
force-add it or store secrets there.

## Progressive agent guidance

Keep this always-loaded file short. Do not add large procedural, reference, or
command blocks to `AGENTS.md`. Put detailed topic guidance in
`docs/agent-guidance/<topic>.md`, then add only a short conditional link here.

- When deciding what belongs in Rúnir or weighing product trade-offs, use
  the [vision](STRATEGY.md#vision).
- When defining success or evaluating a change, use the [ideal state](IDEAL_STATE.md)
  to identify the user outcome and a scenario that tests it. Verify current
  behavior separately against the implementation and test results.
- Before changing tests, follow the [test admission rules](docs/agent-guidance/test-admission.md).
- Agents preparing or consuming a multi-session or agent-to-agent handoff
  should read
  [`docs/agent-guidance/handoffs.md`](docs/agent-guidance/handoffs.md).
- Agents changing what recall returns (excerpts, ranking, supersession) must
  run the turn-by-turn replay release check described in
  [`scripts/source-layer/README.md`](scripts/source-layer/README.md) before
  proposing a production flag flip.
- Capture fixture facts replace only the model response; they pass through the
  same extraction post-processing as production facts. Source-link and replay
  details are in [`scripts/source-layer/README.md`](scripts/source-layer/README.md).
- Agents designing Minni summary ingestion, later processing or consumer delivery
  must read [`docs/minni-summary-policy.md`](docs/minni-summary-policy.md); its
  source requirements do not establish active runtime enforcement.
- Read-only and isolated subagents should skip tracker and handoff guidance
  unless their task directly needs it.

## Shell and file operations

Agents running shell commands or file operations should read
[`docs/agent-guidance/non-interactive-shell.md`](docs/agent-guidance/non-interactive-shell.md).
Agents that do not use the shell should skip it.
