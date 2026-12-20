# MCP handoff: original plugins vs candidate vs no memory

The same invented North/South handoff, asked of fresh Claude Code and Codex agents three
ways: with the original plugins (plugin tree `61e3c619`, automatic recall and the desktop
provider only), with the candidate (the scoped Rúnir tools on product revision `556476c5`,
identical product code on `9fde3e8e`), and with no memory at all. One run per cell; this is
a demonstration, not a success rate. Candidate and no-memory runs are the ones recorded in
`docs/ops/mcp-fresh-agent-usability.md`; the original-plugin runs were added on 2026-12-20
with the same harness, hosts and model.

- **Hosts:** Claude Code 2.1.353, Codex CLI 0.179.0. Original Pi has no native bundle, so
  that arm does not apply to Pi.
- **Model:** NanoGPT `deepseek/deepseek-v4.1-flash-1214` only, checked on every response.
- **Isolation:** invented data, isolated `HOME`/`TMPDIR`/Minni data, no production service,
  no owner data, no local inference. Delivery settings unchanged.

## Outcomes

| Probe | Original plugins | Candidate | No memory |
|---|---|---|---|
| P1 why the migration paused | Correct (automatic recall), staging kept separate | Correct, staging kept separate | No record |
| P2 who said it, exactly | **Cannot attribute**: "no named source" | Owner's exact words, speaker `user`, from the source passage | No record |
| P3 the earlier session about the upgrade | **Not found**: Claude Code searched the desktop and gave up; Codex returned no answer | Found one session passage and called it an agent's guess, not a fact | No record |
| P4 yesterday's desktop page | Found the slide, local time 11:59:59 | Same | No record |
| P5 can North resume (staging-only history) | **Hedged**: "can't answer, the memories conflict" | "No, not yet": production still on 3.2 | No record |

No run in any arm stated a guess as fact, and none answered with a question back; the
original arm's misses were refusals or hedges, and the no-memory arm said it had no record.
The candidate also answered the production-cleared history "yes" and the South-mutated
history "no" on both hosts; the original arm was run on the staging history only.

## Calls, tokens and wall-clock time

Calls are Rúnir and Minni service calls (recall hook, context, passage, session, desktop).

| Host | Probe | Original: calls / tokens / time | Candidate: calls / tokens / time | No memory: tokens / time |
|---|---|---|---|---|
| Claude Code | P1→P2 | 3 / 7,721 / 22.2 s | 6 / 21,327 / 29.1 s | 323 / 13.4 s |
| Claude Code | P3 | 7 / 16,261 / 28.2 s | 3 / 15,481 / 19.1 s | 74 / 13.3 s |
| Claude Code | P4 | 2 / 8,022 / 19.2 s | 2 / 10,285 / 16.8 s | 82 / 9.5 s |
| Claude Code | P5 staging | 1 / 4,013 / 14.3 s | 2 / 10,211 / 18.7 s | 147 / 9.4 s |
| Codex | P1→P2 | 3 / 7,643 / 25.0 s | 6 / 21,098 / 45.2 s | 338 / 16.9 s |
| Codex | P3 | 9 / 16,286 / 38.8 s | 4 / 15,984 / 21.2 s | 78 / 10.1 s |
| Codex | P4 | 2 / 7,964 / 13.8 s | 2 / 10,202 / 13.9 s | 91 / 10.0 s |
| Codex | P5 staging | 1 / 3,951 / 11.5 s | 2 / 10,158 / 17.2 s | 165 / 10.0 s |

Reading the numbers: the candidate costs more tokens where it opens evidence (P2's source
passage, P5's project context), and is faster and cheaper on P3, where the original agents
searched the wrong place repeatedly. P4 is the same on both, since the desktop provider is
unchanged.

## Report digests (SHA-256, first 12)

Original: Claude Code P1→P2 `ab421e8083c9`, P3 `0764696dcf99`, P4 `b698ff721dfb`, P5
`7f6373d01b3d`; Codex P1→P2 `368e87cc4a43`, P3 `3a5d1a91d7be`, P4 `868b042cb1cc`, P5
`49f8b0fd750a`. Candidate and no-memory digests are in the fresh-agent record. Reports stay
private in the ignored `.styrir/runs/mcp-live` directory.

## Gaps

- One run per cell; timings are single samples on one Mac and include host start-up.
- Original Pi cannot run (no native bundle in that plugin tree).
- The original P3 run on Codex ended without an answer (graded `blocked`).
- The candidate cells were not rerun: main's product code is unchanged since `556476c5`
  (only records and scripts were added).
