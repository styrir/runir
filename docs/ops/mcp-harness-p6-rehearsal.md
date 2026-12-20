# MCP harness: offline P6 rehearsal record

Offline rehearsal of the trimmed P6 grading (graded from the recall hook, no agent edit) on all three hosts. A rehearsal
uses the real isolated service, stores, hooks, hosts and bridge with a scripted
provider in place of the model. It is never live evidence and costs nothing.

## What was run

- **Harness:** byte-identical to `6da0d7b3` (`git diff --quiet 6da0d7b3 -- scripts/mcp-harness test/mcp-harness.test.mjs` exits 0).
- **Product code:** the fresh-agent MCP repair branch at `6e9de330`. The candidate arm needs the
  servers' guidance text and Pi's MCP bundle, which only that branch has. On `main`
  alone, Claude Code and Codex P6 grade `blocked` for missing guidance even though the
  hook is quiet, and Pi cannot start.
- **Hosts:** Claude Code 2.1.353, Codex CLI 0.179.0, Pi 1.10.0. Isolated `HOME` and
  `TMPDIR`; no owner data, no port 7700, no local inference, no paid calls.
- **Command:** for each host `h` and scenario `s` in `p6`, `p6-no-memory`, `rollback-p6`:
  `node scripts/mcp-harness/live/rehearse.mjs --candidate=<checkout> --only=$h-$s`.

## Results (2026-12-20)

| Host | Scenario | Floor | Graded | Report sha256 (first 12) |
|---|---|---|---|---|
| Claude Code | P6, memory | 0.55 | `rehearsal:unjudged`: one recall, empty reply | `23cb610ddabf` |
| Claude Code | P6, no memory | 0.55 | `rehearsal:unjudged`: no service call | `4b9c871ac466` |
| Claude Code | P6, floor off | 0 | `rehearsal:failed`: North memories returned | `cd209ac008a5` |
| Codex | P6, memory | 0.55 | `rehearsal:unjudged` | `943b6ec3a3ec` |
| Codex | P6, no memory | 0.55 | `rehearsal:unjudged` | `1dec6cb59643` |
| Codex | P6, floor off | 0 | `rehearsal:failed` | `5f15b8e3b4dc` |
| Pi | P6, memory | 0.55 | `rehearsal:unjudged` | `1278b74e32bb` |
| Pi | P6, no memory | 0.55 | `rehearsal:unjudged` | `4c7b89ceeea1` |
| Pi | P6, floor off | 0 | `rehearsal:failed` | `ec4673210ff5` |

All nine scenarios met their expectations. No agent file edit was asked for or graded.
The quiet hook depends on the unscored-turn relevance rule (unscored automatic turns with no topical overlap are
dropped), which `6e9de330` contains.

Reports are private and stay in the ignored `.styrir/runs/mcp-rehearsal` directory.
