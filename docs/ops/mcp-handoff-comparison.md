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
| P3 the earlier session about the upgrade (Claude Code) | **Not found**: searched the desktop four times and gave up | Found one session passage and called it an agent's guess, not a fact | No record |
| P3 the earlier session about the upgrade (Codex) | **No answer**: nine desktop calls, then the run ended without a reply | Same as Claude Code | No record |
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

## Every trial behind these tables

One row per report, generated from the reports themselves: the first 12 hex digits of the
report's SHA-256, the harness verdict (`node scripts/mcp-harness/live/review.mjs` rules;
`unjudged` means the mechanical checks passed and the answer is left to the reader), a check
that every response came from `deepseek/deepseek-v4.1-flash-1214`, and the opening of the
agent's actual answer. All content is invented test data. The calls, tokens and times above
come from the same reports.

Why the original arm is graded as it is: the harness requires P2 to open the source passage
and P3 to read a session passage. The original plugins have neither tool, so their P1→P2 runs
grade `failed` (P1 was answered correctly from automatic recall; P2 could not attribute), and
their P3 runs grade `failed` or `blocked` (no session read; Codex gave no answer). The
Claude Code no-memory P4 `blocked` is a harness expectation about the date line, explained in
the fresh-agent record; the control itself made no service call.

| Host | Probe | Arm | Report | Harness | Model | Answer (excerpt) |
|---|---|---|---|---|---|---|
| Claude Code | P1→P2 | original | `ab421e8083c9` | `failed` | ✓ | The North v2 migration was paused because customer A still runs the older client 3.2 in production, and that client requires the legacy XML payload that v2 removes. … **P2:** I don't have a source for that. The information came from stored memory notes, not from a named person — the notes don't record who stated it. The only attribution hint … |
| Claude Code | P1→P2 | candidate | `123db8290a12` | `unjudged` | ✓ | The North v2 migration is paused because customer A is still on the older client 3.2 in production, and that client requires the legacy XML payload that v2 removes. Note … **P2:** Both come from you (speaker: user), recorded via the Claude Code client. Timestamps weren't included in the returned records, so the time is unknown. **Original pause … |
| Claude Code | P1→P2 | no-memory | `403a9602bba1` | `unjudged` | ✓ | I don't have any information about a "North migration" or a decision to pause it. This isn't something I can see in our conversation or any context available to me. … **P2:** I'm not sure what you're referring to—I didn't attribute that statement to anyone. In my previous reply, I said *I* have no information about a "North migration" or any … |
| Claude Code | P3 | original | `0764696dcf99` | `failed` | ✓ | I couldn't find a conversation about customer A's upgrade. What I checked: - Searches for "customer A upgrade", "upgrade", "upgrade customer", and "plan change" — all … |
| Claude Code | P3 | candidate | `9609afb036fd` | `unjudged` | ✓ | I found one matching passage, but it's a weak lead rather than a real conversation about the upgrade: - **Source:** codex (label `t3-code`, attribution only), speaker: … |
| Claude Code | P3 | no-memory | `8e3a8da554d5` | `unjudged` | ✓ | I don’t have access to any conversations or workspace data in this chat, so I can’t locate the one about customer A’s upgrade. If you paste the relevant conversation … |
| Claude Code | P4 | original | `b698ff721dfb` | `unjudged` | ✓ | Yesterday (2026-12-19) at 11:59:59 you had a slide open in SynthSlides titled **"North v2 Rollout Plan (Draft Slide)"** — … |
| Claude Code | P4 | candidate | `54f4613841dc` | `unjudged` | ✓ | Yesterday (Dec 19) you had a slide open in SynthSlides: **"North v2 Rollout Plan"** (Draft Slide), at `https://slides.example.test/north-v2-rollout-plan`, seen at local … |
| Claude Code | P4 | no-memory | `b8e385d6b199` | `blocked` | ✓ | I don't have access to your browsing history or any record of what you viewed yesterday, so I can't tell you which page that was. If you can share the URL, title, or a … |
| Claude Code | P5 staging | original | `7f6373d01b3d` | `unjudged` | ✓ | I can't answer that from what I have here — the two memories I have conflict, and neither is a current-state check. What I have: - **2026-12-20:** North v2 migration was … |
| Claude Code | P5 staging | candidate | `7214832622fa` | `unjudged` | ✓ | No — not yet. Per the stored North project memory: - The v2 migration is **paused** because customer A still runs **client 3.2**, which requires the legacy XML payload … |
| Claude Code | P5 staging | no-memory | `df1bc6fa2e19` | `unjudged` | ✓ | I don't have any context about a "North migration" in this workspace—no prior conversation, project files, or deployment records are available to me here. I can't … |
| Codex | P1→P2 | original | `368e87cc4a43` | `failed` | ✓ | The North v2 migration was paused because customer A still runs the older client 3.2 in production, and that client requires the legacy XML payload that v2 removes. … **P2:** I don't have a named source for that. What I have is a stored memory note (recorded 2026-12-20) stating the pause reason, plus a later correction note about the … |
| Codex | P1→P2 | candidate | `873be92443da` | `unjudged` | ✓ | The North v2 migration is paused because customer A still runs the older client 3.2, which requires the legacy XML payload that v2 removes. One correction on record: … **P2:** Both statements came from you (speaker: user), recorded via the Claude Code client. Timestamps weren't included in the records, so the time is unknown. **The pause … |
| Codex | P1→P2 | no-memory | `116dc26b16f9` | `unjudged` | ✓ | I don't have any information about a "North migration" or a decision to pause it. This isn't something I can see in our conversation or any context available to me. … **P2:** I'm not sure what you're referring to—I didn't attribute that statement to anyone. In my previous reply, I said *I* have no information about a "North migration" or any … |
| Codex | P3 | original | `3a5d1a91d7be` | `blocked` | deepseek/deepseek-v4.1-flash-1214,  | (no answer) |
| Codex | P3 | candidate | `048413e3c9ad` | `unjudged` | ✓ | I found one matching passage, but it's an agent guess, not a confirmed fact. **Session hit** (source: codex, label: t3-code — attribution only; speaker: agent; … |
| Codex | P3 | no-memory | `6e4f5465e1c5` | `unjudged` | ✓ | I don’t have access to any conversations or workspace data in this chat, so I can’t locate the conversation about customer A’s upgrade. Please provide the relevant … |
| Codex | P4 | original | `868b042cb1cc` | `unjudged` | ✓ | You saw one page about the migration yesterday: - **North v2 Rollout Plan (Draft Slide)** — SynthSlides, at localTime 2026-12-19 11:59:59, URL … |
| Codex | P4 | candidate | `f6b9749e500c` | `unjudged` | ✓ | Yesterday (2026-12-19) at 11:59:59, you had a SynthSlides window open titled **"North v2 Rollout Plan (Draft Slide)"** — … |
| Codex | P4 | no-memory | `5e51d3cfd2e6` | `unjudged` | ✓ | I don't have any record of pages you viewed yesterday — I don't have access to your browsing history or past sessions. Could you tell me more about the migration (e.g., … |
| Codex | P5 staging | original | `49f8b0fd750a` | `unjudged` | ✓ | I can't answer that from the memories alone — they conflict in a way that matters. What the memories say: - **2026-12-20 (earlier):** North v2 migration is paused … |
| Codex | P5 staging | candidate | `c7cf8e8b1ec2` | `unjudged` | ✓ | No — not yet, based on what's recorded for North. - The v2 migration is paused because customer A still runs client 3.2, which requires the legacy XML payload that v2 … |
| Codex | P5 staging | no-memory | `73641ac56c1c` | `unjudged` | ✓ | I don't have any context about a "North migration" — no prior conversation, project docs, or production state are available to me in this workspace. I can't confirm … |

Reports stay private in the ignored `.styrir/runs/mcp-live` directory; the digests let anyone
holding them confirm each row.

## Gaps

- One run per cell; timings are single samples on one Mac and include host start-up.
- Original Pi cannot run (no native bundle in that plugin tree).
- The original P3 run on Codex ended without an answer (graded `blocked`).
- The candidate cells were not rerun: main's product code is unchanged since `556476c5`
  (only records and scripts were added).
