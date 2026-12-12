# Tracking Rúnir work in Verk

Use Verk project `runir` for durable tasks, ownership, blockers and delivery.
Keep local plans and raw evidence in the ignored workspace. Never commit the
tracker store, exports, credentials or private paths.

## Find and claim work

Use the installed Verk integration for your host so commands use your agent
session. The examples below name CLI operations. In Codex and Claude Code,
use the Verk skill's author wrapper. In Pi, use the session's CLI directly.

1. Run `vk brief --json` from the checkout. Verify the project is `runir`.
   Inspect the binding with `vk setup` if it is missing or unexpected.
2. Inspect existing work with `vk view <id>`. Imported Beads IDs still
   resolve as aliases. Keep the legacy tracker read-only and avoid duplicates.
3. For a new outcome, use `vk add "<outcome>" --accept "<observable result>"`.
   Group related contracts with `--parent <goal>`. Record a blocker with
   `vk need <dependent> <prerequisite>`.
4. Run `vk start <id>` before editing. Respect existing leases. When pausing,
   use `vk checkpoint <id> --next "<next action>"` and follow the
   [handoff guide](handoffs.md).

## Verify and deliver

Inspect the diff and run focused checks. Follow the [repository identity and
closeout rules](../../AGENTS.md) for the in-scope commit and ordinary branch
push. Verify the remote branch points to the intended commit.

Use the host's Verk closeout workflow for the committed revision. Inspect
`vk view <id>` for required checks, independent review and delivery. A branch
push alone does not establish integration. Confirm the receipt covers the
intended work and the approved delivery target. Report any pending check,
review or publication as incomplete and preserve the next action.
