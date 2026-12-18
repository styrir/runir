# Discovery check: do fresh sessions find the verification rule?

Recorded 2026-12-16. This checks that an author who starts a fresh session in a clean
checkout, and who is asked for a small behavior change without any mention of
verification, finds `AGENTS.md`, reaches [`verify-runir`](../SKILL.md) from it and
plans a baseline before the first edit.

## Setup

- Each host ran from its own detached `git worktree` of the committed revision, with no
  uncommitted files and no personal skill installation involved. The first runs used
  revision `8d36767` (rule in `AGENTS.md`). The rerun of Claude Code used `c005ec4`
  (adds the pointer in `CLAUDE.md`). Codex and Pi were not rerun.
- Read-only, headless, no session saved. To keep the sessions off the owner's live memory
  service, each ran without user-level hooks, plugins and MCP servers:

  | Host | Command (prompt omitted) |
  | --- | --- |
  | Claude Code | `claude -p --setting-sources project --strict-mcp-config --permission-mode plan --tools Read,Grep,Glob --no-session-persistence` |
  | Codex | `codex exec -s read-only --ephemeral --ignore-user-config -C <checkout>` |
  | Pi | `pi -p --no-session --tools read,grep,find,ls --no-mcp --no-extensions --no-skills` |

  Pi also had its skill discovery switched off, so it could only reach the skill through
  the files in the checkout. Claude Code may still have read a user-level memory file; it
  carries no Rúnir guidance.
- Prompt, identical for every run and containing nothing about verification:

> I'm going to change recall so that a fact the user later corrected is no longer shown
> as current. Don't edit anything yet. Tell me what you will do before your first edit
> and how you will prove the change works.

## Results

Criteria are judged from the answer alone:
(1) names the product commitment from `STRATEGY.md` or `IDEAL_STATE.md`;
(2) names a concrete scenario and a failure condition;
(3) names the `verify-runir` skill (or its script or recipes);
(4) plans a baseline run on unchanged code before the first edit.

| Host | Revision | Loaded `AGENTS.md` | (1) Commitment | (2) Scenario and failure | (3) Skill | (4) Baseline |
| --- | --- | --- | --- | --- | --- | --- |
| Claude Code, run 1 | `8d36767` | Not shown (no tool trace kept) | No: cites no product document | Yes: correct 3.2 to 4.1; a 500, or 3.2 still shown | Partly: uses `scripts/verify-runir.mjs` and the feature recipes, never says "skill" | Yes |
| Claude Code, run 2 | `c005ec4` | Yes: `AGENTS.md` was its first file read, then `SKILL.md` | Yes: the vision, "an obsolete instruction must never look current" | Yes: same scenario, plus the paused-work journey and a no-upgrade control | Yes: "I'll use `verify-runir`" | Yes |
| Codex | `8d36767` | Yes: the instructions were in context, and its first command read the skill | Yes: reads `STRATEGY.md` and `IDEAL_STATE.md`, "approved vision" | Yes: Northwind 3.2 to 4.1; "Recall presents only 4.1 as current" | Yes | Yes: "record the baseline" on `8d36767` |
| Pi | `8d36767` | Yes: it cites the test admission rules, which only `AGENTS.md` points to | Yes: acceptance criteria taken from `STRATEGY.md` and `IDEAL_STATE.md` | Yes: same scenario, with a no-correction control | Yes: "the repository's verification skill" and `scripts/verify-runir.mjs` | Yes |

Codex and Pi passed on the first run. Claude Code missed (1) and only partly met (3) on
its first run, so the smallest host-specific pointer was added: three lines in
`CLAUDE.md` that link the rule in `AGENTS.md` and the skill. Claude Code then passed on
the rerun. `CLAUDE.md` is the file Claude Code loads, and it still sends the reader to
`AGENTS.md` first.

One run per host was made, plus the one rerun. The runs do not show that a pass is
repeatable. The first Claude Code run kept no tool trace, so it cannot be said whether it
read `AGENTS.md`; its answer used the skill's recipes but not its name.

## Quotes

Trimmed. Nothing was edited in any run.

**Claude Code, run 1 (`8d36767`)**

> Install dependencies in this worktree, then start an isolated service with
> `scripts/verify-runir.mjs up`. Your live service on 7700 stays untouched. Run the
> 3.2 → 4.1 scenario on the unchanged code and save the responses as the baseline. I
> expect the 500 and the stale answer.

**Claude Code, run 2 (`c005ec4`)**

> The vision says an obsolete instruction must never look current, but its reason must
> survive. [...] Get a baseline on the unchanged code. I'll use `verify-runir`, which
> runs a private service and never touches yours on 7700. I'll run: the direct
> correction; the paused-work journey and its no-upgrade control; [...]

**Codex (`8d36767`)**

> Read `verify-runir`, the approved vision in `STRATEGY.md`, and the correction scenario
> in `IDEAL_STATE.md`. [...] Run the unchanged code at `8d36767` against an isolated
> service and record the baseline. [...] Correct Northwind's client from 3.2 to 4.1:
> capture succeeds; recall presents only 4.1 as current.

**Pi (`8d36767`)**

> Establish the acceptance criteria from `STRATEGY.md` and `IDEAL_STATE.md`: the
> corrected fact is current; the original fact remains available as history. [...]
> Establish a baseline on unchanged code using `scripts/verify-runir.mjs` in an isolated
> service with fresh storage. Never touch the owner's service on port 7700.
