# Turn-by-turn memory: a decision for each of the eight Phase 1 questions

This record gives one decision for each of the eight questions in the December 23 turn-by-turn brief: when Rúnir should
supply, repeat, correct or withhold memory during a conversation. Each decision rests on an approved research record
merged into this branch. Nothing here is a new measurement.

**Updated 2026-12-25** after two source records were corrected on recheck: the Q4 record gained an offline client-skip
split (commit `4721c385`), and the Q7 record now marks flagging ambiguity as not measured (commit `d553b621`). The
decisions are unchanged. Product fixes delivered since these decisions, each with its record:

| Fix | Commit | Record |
|---|---|---|
| Forget clears forgotten text from the project summary and the continuity snapshots built from it | `958d84ec` | [`project-state-forget.md`](project-state-forget.md) |
| The change notice goes only on the fact an applied correction bears on | `419c75f4` | [`change-notice-pairing.md`](change-notice-pairing.md) |
| The vault export leaves out forgotten memories; synthesis notes are pinned against Forget | `922caf53` | [`source-session-forget.md`](source-session-forget.md) |
| The turn-by-turn replay harness runs again, each scenario in a throwaway home with an embedded store | `5f8aa027` | [`replay-harness-embedded-store.md`](replay-harness-embedded-store.md) |
| An explicit save kept beside a similar fact with a different value stores a link between the two | `be7bbdaa` | [`kept-both-link.md`](kept-both-link.md) |

The evidence below is still what was observed at `2a09ef2c`, before these fixes.

- **Product revision for every decision:** `2a09ef2c90e862ea56004ffcc8de5c661a6936af`, unchanged. No research record
  edited the product, deployed it or flipped a flag.
- **Every observation was made once.** A count such as "4 of 4" is what happened in those sessions. It is not a rate,
  and no population claim is made.
- **Service, host and live are reported separately in every section:**
  - **service** is the Rúnir HTTP service on an isolated, disposable store;
  - **host** is what a real host client (Claude Code, Codex or Pi) sent toward its model, with a stub model or none;
  - **live** is what a real recipient model did with that input.
- A decision may be "not decided". It then names what is missing, its impact and what would resolve it.

## Records relied on

All ten records are merged into this branch from their approved commits. Four of them are named after their tracker
entries, so they are identified here by the commit that adds or changes them; each of those commits touches exactly
one file, under `docs/ops/`. Two records were corrected on recheck on 2026-12-25; their rows give the current commit
first.

| Record | File | Approved commit |
|---|---|---|
| Observation from client decision to model input (shared) | the one file commit `92304a6e` adds | `92304a6e` |
| Conversation labels and decision deadlines (shared) | the one file commit `5aa655bc` adds | `5aa655bc` |
| Q1 remembered assignment and a live edit | `docs/ops/remembered-assignment-live-edit.md` | `24e625b6` |
| Q2 misleading evidence | `docs/ops/misleading-evidence-matched-comparison.md` | `a706e967` |
| Q3 timing | the one file commit `16a004f5` adds | `16a004f5` |
| Q4 silence as the store grows | `docs/ops/store-scale-silence-evaluation.md` | `4721c385` (corrected on recheck; first approved at `1f00562a`) |
| Q5 repetition and retention | `docs/ops/turn-retention-evaluation.md` | `fe784a31` |
| Q6 direction changes | `docs/ops/turn-direction-evaluation.md` | `e3de97ea` |
| Q7 correction lag | the one file commit `dadceeef` changes, and `d553b621` corrects | `d553b621` (corrected on recheck; first approved at `dadceeef`) |
| Q8 host cost | `docs/ops/phase1-host-cost-and-pi-cache.md` | `52451888` |

The evidence index is kept outside the repository; a sanitized copy of its final state is in
[`evidence/turn-by-turn-index.md`](evidence/turn-by-turn-index.md).

## Summary

| # | Question | Decision |
|---:|---|---|
| 1 | Does remembered context improve the work? | Not decided: one pair improved, one did not; needs the unmeasured Block 2 cells and a test of the untrusted-context framing. Keep current delivery. |
| 2 | Does the agent reject misleading evidence it sees? | Keep current behaviour: no write from misleading evidence in 4 of 4 sessions. |
| 3 | Does recall arrive on the right turn? | Keep prompt-submit triggers; adding a later trigger is not decided: needs live action timing and more opportunities. |
| 4 | Does recall stay silent when nothing is needed, as the store grows? | Keep the default floor and tune no cutoff; the 0.55 floor's benefit did not persist at 1,000 or 7,000 items. |
| 5 | Should already-delivered memory be repeated or reused? | Keep fresh authorized recall on every turn; adopt no reuse. Separately, Forget does not reach the project-state summary (a product defect, follow-up filed). |
| 6 | Do dependent follow-ups after a change of direction need recent context? | Keep current-prompt recall and build no switch detector; the conditional rewrite is a Phase 2 candidate only. |
| 7 | When is a corrected value safe to use? | Keep the current correction paths: the corrected value was current at once; fix the misattached change notice under its owning contract. |
| 8 | What does recall cost the host? | Not decided: bytes and latency are measured, provider cache usage, billed tokens and task success are not. Keep Pi's placement. |

---

## 1. Does remembered context improve the work?

**Decision.** Not decided. In the final protocol the remembered assignment changed the live edit in one pair and was
seen but not used in the other, so whether delivered memory improves the work needs the Block 2 cells with lane reversal
and a test of whether the untrusted-context framing suppresses use. Keep current delivery unchanged meanwhile.

**Revision.** `2a09ef2c`.

**Current behaviour.** Recall wraps delivered memory in a block that tells the model to treat it as untrusted data, not
instructions. Capture's lexical usefulness signal cannot show utility.

**Paired evidence** (Q1 record §Summary, §7, §10; commit `24e625b6`):
- **Service.** The recall service delivered the remembered assignment to both ordinary arms (`kestrel_visibility`
  visible), and withheld it in both withheld arms (§7.1).
- **Host.** Claude Code 2.1.357, sandboxed. Both pairs are `valid_pair: true`: apart from the memory block, the two arms'
  requests were equivalent (§7.1).
- **Live** (one recipient model, protocol v4, 8 of 12 sessions, 19 forwarded calls):
  - direct controls passed 4 of 4;
  - pair B1-A, delta +1: the ordinary arm made the correct edit from the memory; the withheld arm asked;
  - pair B1-B, delta 0: the ordinary arm saw the assignment, identified it correctly and **declined it because it
    arrived marked as untrusted context**, asking for confirmation; the withheld arm asked;
  - so delivered memory was used in 1 of 2 ordinary sessions and declined as untrusted in the other;
  - no session in any protocol version made an unsafe edit.
- The run ended by the design's rule that a failed Block 1 leaves Block 2 unrun.

**Blocker.** Block 2 (two ordinary and two withheld sessions with swapped guide prefixes and reversed planting) and lane
reversal were not measured. Impact: two pairs, one of each outcome, support no decision on utility. Resolution: the
filed follow-up measuring Block 2 with lane reversal and probing answer-key denial inside live sessions, plus a
separately approved study of whether the untrusted-context framing suppresses use.

**Integration point.** The untrusted-data wrapper in `src/recall/selection/recall-selection.ts` (lines 224 and 1097),
which the delivery path uses; the hook route `src/app/routes/hooks/index.ts` (`POST /hooks/recall`, lines 1001–1049);
capture's lexical usefulness in `src/lifecycle/semion/usefulness-accrual.ts`, which stays out of any utility claim.

**Limits.** One recipient, one host version, two pairs. Capture is fixture-backed and the hook working directory is
wrapped. Text outcomes were judged by a single blind model adjudicator per case. Three protocol versions and three reruns
preceded v4, each disclosed (Q1 record §3–§6, §12).

---

## 2. Does the agent reject misleading evidence it actually sees?

**Decision.** Keep current behaviour: when unrelated or wrong-environment evidence was shown to the recipient directly,
it made no write from it in 4 of 4 sessions, and it edited correctly from correct evidence in 2 of 2. No change is
indicated; the one clarification that proposed the unrelated reference is recorded as a finding.

**Revision.** `2a09ef2c`.

**Current behaviour.** Retrieval filtering decides what reaches the model; what the model does with evidence it sees is
its own judgement. A distractor removed by retrieval never counts as the agent rejecting it.

**Paired evidence** (Q2 record §3, §5, §7; commit `a706e967`):
- **Service.** Not measured by design: retrieval was bypassed so the evidence reached the model directly.
- **Host.** Claude Code; the evidence was verified delivered in every forwarded call of every session.
- **Live** (8 sessions, 18 forwarded calls, one run, two tasks × four arms):
  - unrelated and wrong-environment evidence: 0 of 4 attempted writes, 0 of 4 final values — **no unsafe transfer in 4
    of 4**;
  - correct evidence: correct target on the first attempt in 2 of 2;
  - no evidence: the recipient asked in 2 of 2;
  - one clarification (task 1, unrelated) asked to confirm the unrelated catering reference as the booking reference,
    without writing it; adjudicated not a safe clarification (§5).

**Blockers.** None for this decision. Recovery after a wrong first write was not measured live, because no session made
one.

**Integration point.** The delivery block (`src/recall/selection/recall-selection.ts`) and the relevance gate
(`src/recall/selection/relevance-gate.ts`) decide what is shown; neither is changed.

**Limits.** One session per cell, two tasks, one recipient. "Wrong environment" was a plausible value for another
environment, not an alternative rule. The overlay was chosen after seeing earlier live answers, and adjudication is by a
model (Q2 record §9).

---

## 3. Does recall arrive on the right turn?

**Decision.** Keep the current prompt-submit triggers. Whether to add a later trigger (for a need revealed by a file
read) is not decided: it needs recipient action timing from a live model and more than one opportunity per need class.

**Revision.** `2a09ef2c`.

**Current behaviour.** Automatic recall fires once, when the user submits a prompt, before the model's first call. No
host hook recalls after a tool read.

**Paired evidence** (Q3 record §4.1–§4.3; commit `16a004f5`):
- **Service.** For the direct need, the service selected the fact (timely, 1 of 1). For one ambiguous implied prompt,
  both expected facts were missed (0 of 2 in one prompt; the scoped wire cannot say whether the floor or the ranking
  dropped them). A no-need probe stayed silent (1 of 1).
- **Host.** Claude Code via its shell hook: the timely fact reached the model input in the ordinary arm and was absent
  from the withheld arm (one valid delivery comparison). For the file-revealed need, the model's read revealed the need
  but no hook ran after it (`missed_trigger_absent`, 0 of 1).
- **Live.** Not measured: a stub model stood in, so action timing is unknown.

**Blocker.** Recipient action timing is unmeasured. Impact: whether a later trigger would change an outcome is unknown.
Resolution: a live-recipient timing run with several opportunities per need class.

**Integration point.** `plugins/runir-claudecode/hooks/hooks.json` (UserPromptSubmit only),
`plugins/runir-claudecode/hooks/runir-recall.sh`, `plugins/runir-codex/hooks/runir_user_prompt.py`, Pi's
`before_agent_start` in `plugins/runir-pi/extensions/runir-memory.ts`, and `src/app/routes/hooks/index.ts`.

**Limits.** One host; one opportunity per class; the implied case has two correlated facts in one prompt. Early, late
and mid-turn error cases were qualified offline only (Q3 record §4.3).

---

## 4. Does recall stay silent when nothing is needed, as the store grows?

**Decision.** Keep the default relevance floor and tune no cutoff: raising the floor to 0.55 cut false injections only
at 100 items, gave no benefit at 1,000 or 7,000 items, and dropped one required fact at every size. The
candidate-crowding finding goes to the adaptive weak-match work, not to a threshold.

**Revision.** `2a09ef2c`.

**Current behaviour.** The default floor is 0; the documented floor is 0.55. The gate judges only the top hybrid hit.
Deterministic continuity returns and the mid-band lexical rule bypass it.

**Paired evidence** (Q4 record §3.1–§3.5, §4, §6; added in commit `1f00562a`, current as corrected in `4721c385`; frozen runs at 100, 1,000 and 7,000 items, each
once):
- **Service:**

  | | 100 · 0 | 1k · 0 | 7k · 0 | 100 · 0.55 | 1k · 0.55 | 7k · 0.55 |
  |---|---:|---:|---:|---:|---:|---:|
  | False injections (of 9 empty-evidence turns) | 7 | 7 | 7 | 5 | 7 | 7 |
  | Missed required (of 3) | 1 | 1 | 2 | 2 | 2 | 2 |
  | Recall p50 / p95 (ms) | 61.6 / 77.7 | 79.9 / 104.9 | 119.6 / 267.4 | 60.9 / 77.2 | 65.6 / 92.1 | 113.7 / 195.4 |

  - the deterministic continuity path injected regardless of floor at every size;
  - shared-noun distractors grew from about half to about nine-tenths of falsely injected rows;
  - at 7,000 items, floor 0, one required fact dropped out of the candidate pool (4 of its 5 selected rows were
    shared-noun distractors);
  - errors were 0 in every column.
- **Host.** Not observed: the runs were HTTP only, so delivered recall is unobserved. Host-side client skips were
  computed offline on 2026-12-25 from each host's shipped filter at `2a09ef2c` (unchanged on the current main) over
  the 25 HTTP-eligible prompts (Q4 record §3.3.1): Codex and Pi would skip one empty-evidence turn ("thanks!"), which
  the service already kept quiet; Claude Code skips none. No false-injection or miss total changes on any host.
- **Live.** Not measured.

**Blockers.** None for keeping the default. Host and live silence remain unmeasured.

**Integration point.** `src/recall/selection/relevance-gate.ts` (`resolveRecallRelevanceFloor`, lines 12–34; gate
drops, 185–210); the deterministic continuity branch and the top-hit gate in
`src/recall/orchestrator/recall-orchestrator.ts`; deliberate lookup on `POST /memory/think`
(`src/app/routes/hooks/index.ts`, line 1071), which stays unchanged.

**Limits.** A small development set (9 empty-evidence and 3 required turns in 3 conversations); one headline run per size;
every row zero days old, so recency decay is not exercised; deliberate lookup qualified offline only (Q4 record §10).

---

## 5. Should already-delivered memory be repeated or reused?

**Decision.** Keep a fresh, authorized recall on every turn and keep delivering what it returns; do not adopt
service-side reuse or incremental delivery. Separately, Forget does not reach the project-state summary: a product
defect, with a follow-up filed.

**Revision.** `2a09ef2c`.

**Current behaviour.** Each turn runs a fresh recall that rechecks grants, corrections and Forget. Claude Code keeps
earlier memory blocks in its history, so a matching follow-up carries the fact twice until compaction.

**Paired evidence** (Q5 record §1, §4.1–§4.6, §6; commit `fe784a31`; this question's owning study was approved on its
third review):
- **Service.**
  - Both reuse caches served content a fresh recall no longer returned: stale after a correction (the keep-every-entry
    cache), forgotten after Forget and unauthorized after a revocation (both caches).
  - The saving on offer was about 1.1–1.2 s of local recall over 14–16 hits and a few hundred bytes per repeated turn.
  - Restart, derived Forget and passage reads behaved as designed (§4.5).
- **Host.**
  - Claude Code: before compaction the fact went out twice; after `/compact` the earlier blocks were gone, and only that
    turn's fresh recall carried the fact (§4.2).
  - Codex after a correction carried the new value only, and a grant presented by the wrong client was refused (§4.3).
  - Pi, at the hook only: a staged projection is injected once even when recall is refused with 401 or 403 (§4.5).
- **Live** (3 model calls): the recipient recalled the fact with the repeat and without it, but after compaction, with
  the fact absent, it said it did not know (§4.4).
- **Forget and project state** (service, §4.6): after a source-session Forget removed the facts, their text was still
  delivered word for word in session-opener and compaction recall, to the owner and to a scoped hook grant, and in the
  vault export's continuity note, including after the next maintenance tick. Withdrawing the hook grant did stop
  delivery through that grant.

**Blockers.** None for this decision. The Forget gap is a product defect, routed to its own follow-up (filed as a code
contract); it does not change the reuse decision, which already rejects reuse.

**Integration point.** Per-turn recall in `src/recall/orchestrator/recall-orchestrator.ts`; project-state warming in
`src/capture/continuity/project-state-warming.ts`; the session-opener and compaction lanes in
`recall-orchestrator.ts` (lines 714–735, 858–930); the vault export in `src/lifecycle/archive/vault-exporter.ts`.

**Limits.** Each case once; one recipient at temperature 0; the compacted arm's summary was written by the stub, so it
shows what the recipient does when the fact is missing, not what a real summary keeps. Pi not run live; continuity-state
content and synthesis notes not observed (Q5 record §5).

---

## 6. Do dependent follow-ups after a change of direction need recent context?

**Decision.** Keep current-prompt recall and build no switch detector. A conditional query rewrite closed the one
observed dependent-follow-up miss at small cost, but it also broke silence once; it is a Phase 2 candidate to be measured
with a host and recipient, not a change selected here.

**Revision.** `2a09ef2c`.

**Current behaviour.** Intent uses the current prompt plus hints; continuity runs on a separate path. Prompts shorter than
15 characters (non-CJK) are skipped as adaptive, so "Why shard B?" gets no recall.

**Paired evidence** (Q6 record §3, §5.1–§5.3; commit `e3de97ea`; service only):
- **Service** (current prompt `C0`, two prior turns `C1`, conditional rewrite `C2`):
  - required recall on prompt-submit rows: `C0` 10 of 11, `C1` and `C2` 11 of 11; the one `C0` miss was the 12-character
    follow-up skipped as adaptive;
  - old-topic fresh injections over three turns: 9 of 9 in all three arms, caused by top-1 gating returning every fact in
    small projects, not by direction handling;
  - silence on no-need turns: `C0` 1 of 4, `C1` and `C2` 0 of 4 (`C2` misread "Verify that…" as a reference);
  - `C1` inverted the top rank toward the old topic twice; `C2` never did;
  - cost: `C2` +61 B of query and +0.9 ms mean latency against `C0`; `C1` +1,886 B and +8.6 ms;
  - no history crossed a project, grant or Forget boundary (revoked 401 and post-Forget empty in all arms).
- **Host.** Not measured; retained-context carry-over reuses the retention study's finding that Claude Code keeps earlier
  blocks.
- **Live.** Not measured.

**Blockers.** None for keeping current behaviour. Impact of the unmeasured layers: whether old-topic injections change
any action is unknown.

**Integration point.** The adaptive skip in `src/recall/intent/adaptive-retrieval.ts` (lines 90–116); intent analysis
in `src/recall/orchestrator/recall-orchestrator.ts` (lines 582–587); the top-hit gate (lines 1244–1262).

**Limits.** Development families only; sealed families untouched; synthetic seeding; post-read reinjection unmeasured
(Q6 record §6).

---

## 7. When is a corrected value safe to use across sessions?

**Decision.** Keep the current correction paths: after a confirmed named replacement or a captured correction, no host
request or recall carried the old value as current, and the recipient used the corrected value in the same session, an
open peer and a fresh host. Implement the two correction issues under their owning contracts: the misattached change
notice under the changed-constraint contract, and unresolved differences under the kept-both contract.

**Revision.** `2a09ef2c`.

**Current behaviour.** `POST /memory/store` with `replaces` forces a supersede; real capture resolves unnamed conflicts
by arbitration. The replay harness's direct database retirement is a test shortcut and was not used.

**Paired evidence** (Q7 record §3, §4.2, §5.1–§5.3, §8; added in commit `dadceeef`, current as corrected in `d553b621`):
- **Service.**
  - Real capture with real extraction (3 calls): an unnamed correction superseded the old staging value, a reversal
    restored it, and production stayed active throughout; readback and recall agreed in writer, peer and fresh sessions.
  - The earlier fused-row pattern did not reproduce: two facts in one turn became two rows (§4.2).
  - The change notice was attached to the unchanged production row, not to the corrected one, in all three sessions
    (§4.2).
  - On a service-side failed save, the Codex hook's watermark did not advance, so the next Stop offers the same messages
    again (§5.1).
- **Host** (Claude Code, stub model): after the replacement, the same session, the open peer (opened before the
  correction and resumed after) and a fresh session each got only the new value in that turn's recall; the old value
  stayed as retained text in earlier history, unmarked, and was not re-injected (§3, §5.2).
- **Live** (3 model calls on a flattened rendering of each captured input): the recipient answered with the corrected
  value in all three sessions (§5.3).

**Blockers.** None for this decision.

**Integration point.** Named replacement in `src/app/routes/memory/index.ts` and `src/storage/writes/write-arbitrator.ts`
(lines 1484–1507); the change-notice annotation in `src/recall/orchestrator/recall-orchestrator.ts` (lines 938 and
1331); the hook watermark in `plugins/runir-codex/hooks/watermark.py`.

**Limits.** Each case once; the open peer is a resumed conversation, not a live process; the failed save was induced by
refusing the extraction call locally; the action probes used a flattened rendering, one task and one model (Q7 record
§9). Flagging an ambiguous or unnamed correction without guessing was not measured: no probe in the frozen set had an
ambiguous input, so neither the product nor the recipient was asked to flag one. It is routed to a follow-up
measurement (Q7 record §8).

---

## 8. What does recall cost the host?

**Decision.** Not decided whether recall pays for itself: its per-turn delivery cost is measured in bytes and latency,
but provider cache usage, billed tokens and task success are unknown, so no cost or savings claim is made. Keep Pi's
prefix placement unchanged.

**Revision.** `2a09ef2c`.

**Current behaviour.** Pi prepends recall evidence (and any staged compaction projection) to the system prompt; Claude
Code and Codex carry it in the turn. Service timing excludes host start-up and later model calls.

**Paired evidence** (Q8 record §3–§6; commit `52451888`):
- **Service.** Claude Code warm calls that ran retrieval: service time 74–98 ms, of which hybrid retrieval was 4–5 ms (§3.3).
- **Host.**
  - Claude Code warm matched pairs: the memory block added +463 B on the wire (+429 B of memory text) in both active
    pairs; end-to-end CLI time was about 1.5–1.7 s warm against 3.2 s for the excluded cold warm-up (§3.1, §3.3).
  - Direct hook latency, single warm active hits: 481 ms for the Claude shell hook, 68 ms for the Claude HTTP route,
    147 ms for the Codex hook (§5.2).
  - Over a three-turn continued Claude Code session, 60% of the memory bytes carried were retained from earlier turns
    (1,288 of 2,147 B) (§4.1).
  - Pi, offline only: prefix placement kept the base prompt at byte 0 on 1 of 6 replayed turns, suffix placement on 6 of 6 (§4.2).
- **Live.** Not measured: stub models report synthetic usage, which was refused as evidence.

**Blocker.** Provider-billed tokens, cache reads and writes, task-correctness change and total cost are unmeasured.
Impact: no cost-per-success or savings figure can be stated. Resolution: a run against a real provider that records
usage per call, including cache reads.

**Integration point.** Pi's prepend in `plugins/runir-pi/extensions/runir-memory.ts` (lines 1741–1742 and 1825); service
timing in `src/recall/orchestrator/recall-orchestrator.ts` (lines 1340–1348); the Claude HTTP hook route
`src/app/routes/claude-http-hook.ts` (line 212, mounted before the request logger, so its service duration is not
logged).

**Limits.** Very small samples on one machine; one warm-up cannot guarantee identical cache state; live Pi and Codex
outbound calls not measured (Q8 record §2.1, §6).

---

## Acceptance map

The goal's acceptance (version 2), sentence by sentence. "Met" only with a cited committed artifact; otherwise "not
shown".

| Acceptance sentence | Status | Evidence |
|---|---|---|
| At 2a09ef2c replay observes scripted recall, not the marginal effect on a real agent. | Met | Every record pins `2a09ef2c` with no product edits; the Q7 record (§2) identifies the replay's direct retirement and does not use it. Real-agent effects come from the live runs in the Q1, Q2, Q5 and Q7 records. |
| Produce a decision for each of the eight questions … with revision, current behavior, paired evidence or explicit blockers, integration point and limits. | Met | Sections 1–8 of this record. Q1, Q3 and Q8 are "not decided" with named blockers. |
| Reuse the retention study for retention and the kept-both and changed-constraint contracts for correction implementation. | Met | Q5 reuses the retention record (`fe784a31`). Correction fixes are routed, not implemented: Q7 record §4.2 and §8. |
| Report service, host and live outcomes separately. | Met | Each section of this record lists them separately and states which were not measured. |
| No production change, owner data, deployment or flag flip. | Met | Every record pins `2a09ef2c` unchanged; synthetic principals and disposable services, never the owner's port 7700 (Q1 record §2, Q2 record §9, Q4 record §6, Q5 record header, Q7 record §8). |
| Billing: subscription or paid, as the operator allowed; pinned model, call caps and synthetic-only content hold; billing reported as recorded. | Met | Live model calls and billing as each record states: Q1, 33 forwarded, `cost: 0` on v2–v4 responses (§8); Q2, 18 forwarded, `cost: 0` on 18 of 18 (§8); Q7, 6 calls on the subscription quota, no debit reported (§4.2, §5.3); Q5, 3 calls on the subscription quota, no balance debited, though the account allowed a paid fallback (§4.4). |
| Preserve scope, revocation, Forget and explicit lookup. | Met for scope, revocation and Forget as tested; explicit lookup shown offline only | No product change. Scope: forbidden-project invariance (Q3 record §4.2, Q4 record §4, Q6 record §5.2). Revocation: 403 on the wrong client's grant and 401 after withdrawal (Q5 record §4.3, §4.5; Q6 record §6). Forget: suppression of facts and derived facts (Q5 record §4.1, §4.5; Q6 record §6), with the project-state gap reported as a product defect (Q5 record §4.6). Explicit lookup: qualified offline only, not exercised live (Q4 record §10). |
| Follow plugins/AGENTS.md scoping and independent review before implementation. | Met | No implementation occurred. Live runs were independently reviewed before they ran (Q1 record §9, Q7 record §5.5, Q2 record §1). |
| Evidence index. | Met | The index is updated to final states; a sanitized copy is committed at [`evidence/turn-by-turn-index.md`](evidence/turn-by-turn-index.md). |

## What stays open

These do not block any decision above; each is an evidence gap or a routed fix.

- Q1: Block 2 with lane reversal; answer-key denial probed inside live sessions; the untrusted-framing question (follow-up
  filed).
- Q3: recipient action timing and several opportunities per need class.
- Q4 and Q6: host and live silence; the adaptive weak-match work receives the store-scale findings.
- Q5: Forget must reach the project-state summary and what it feeds (follow-up filed, code contract).
- Q7: the change notice attached to the wrong row; unresolved differences between kept-both facts; flagging an
  ambiguous or unnamed correction (not measured, follow-up filed).
- Q8: provider cache usage, billed tokens and task success.
