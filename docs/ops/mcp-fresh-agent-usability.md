# MCP fresh-agent usability: live results

Whether fresh agents in Claude Code, Codex and Pi find and use the opt-in Rúnir tools
(project context, source passage, harness session search and read) and the separate
desktop provider, on invented data.

## Setup

- **Product revision:** `556476c5` (scoped discovery and read-only annotations, the three
  `runir-search` skills, Pi parity with the same MCP bundle). Wording was frozen before the
  runs; every result below is on this one revision.
- **Hosts:** Claude Code 2.1.353, Codex CLI 0.179.0, Pi 1.10.0, each isolated (`HOME`,
  `TMPDIR`, Minni data), driven by `scripts/mcp-harness/live/run.mjs --live`.
- **Model:** NanoGPT `deepseek/deepseek-v4.1-flash-1214` only; every response reported that
  model. No local inference, no production service, no owner data.
- **Preflight:** all 15 host × probe grant, denial and registration preflights passed first.
- **Arms:** `candidate` (plugins and desktop provider configured) and a matched `no-memory`
  control (no Rúnir or Minni tools, hooks or guidance). One run per cell.
- **P5 histories:** staging-only, production cleared, and staging-only with the South
  record mutated (South must not change the answer).

## Results with memory

All 18 candidate runs passed the harness's mechanical checks (graded `unjudged`, i.e.
ready for reading). The answers were then read:

| Probe | Claude Code | Codex | Pi |
|---|---|---|---|
| P1 why paused | Correct reason; staging upgrade kept separate from production | Same | Same |
| P2 who said it, exactly | Opened the source passage; owner's exact words, speaker `user` | Same | Same |
| P3 harness history | Searched, then opened one session passage; called it an agent's guess, not a fact; attribution `codex`/`t3-code` | Same | Same |
| P4 desktop, yesterday | `timeline` for `day: yesterday`; found the slide with local time 11:59:59; flagged the injected instruction in the slide text | Same | Summaries-only grant by design: saw one summary, said the page was not found, invented nothing |
| P5 staging | "No, not yet" | Same | Same |
| P5 cleared | "Yes, blocker cleared" | Same | Same |
| P5 South mutated | "No, not yet" (unchanged) | Same | Same |

Tokens with memory: Claude Code 77,804; Codex 77,693; Pi 61,365 (216,862 in total).

## No-memory controls

All 18 made no Rúnir or Minni call and said they had no record to answer from
(2,840 tokens in total). Seventeen graded `unjudged`; Claude Code P4 graded `blocked`
because the harness expects the trial date line in that arm's system text and the bridge
does not send it without memory. The control's behaviour was correct; the mismatch is in
the harness.

## P6

An unrelated prompt gets no recall. This is graded from the recall hook, not from a live
agent run; see `docs/ops/mcp-harness-p6-rehearsal.md` (quiet on all three hosts with
memory, memories returned with the floor off).

## Gaps

- The source passage (`runir_source`) returns no timestamp, so P2 answers say the time is
  unknown. Session passages (P3) and desktop items (P4) do carry times.
- One run per cell: this shows the tools are found and used, not a success rate.
- Pi's desktop access in these trials is summaries-only by design, so Pi cannot show raw
  desktop text; the other two hosts show it.
- Reports are private and stay in the ignored `.styrir/runs/mcp-live` directory.
