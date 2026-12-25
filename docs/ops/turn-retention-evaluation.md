# Turn-by-turn session context retention evaluation

**Decision: keep fresh per-turn recall; do not adopt reuse.** Rúnir should keep running a fresh, authorized recall on
every turn and delivering what it returns. It should not reuse session context inside the service, and should not send
only the changes on later turns. MCP discovery and tool-list caching are a separate question and are not evaluated here.

**Product finding against current behaviour (section 4.6).** Forget does not reach `project_state`, the continuity
summary Rúnir builds from captured turns. After a source-session Forget removed the facts themselves, their exact text
was still delivered in the session-opener and compaction recall blocks, to the owner and to a scoped Claude Code hook
grant, and still written to the vault export, including after the next maintenance tick. That breaks the strategy's
commitment that permanent deletion removes a record's contributions to summaries Rúnir controls. It is a defect in
today's product, not in the reuse options, and it makes any summary-based reuse less safe, not more.

**Status.** Of the 23 contract sentences, 21 are met, 2 are partly met (S7 and S17) and none is unmet (section 2).
No reading used here awaits the owner any longer (section 3).

**Every case was observed once.** No figure here is a rate. Each live piece ran one time, on one machine, against one
disposable service, and its numbers are single observations.

- Product revision: `2a09ef2c90e862ea56004ffcc8de5c661a6936af`, unchanged. No product file was edited.
- Hosts: Claude Code 2.1.357 and Codex 0.180.0, each in a sandboxed scratch home, talking to a loopback stub model.
  Pi was exercised in-process at the hook only.
- Model calls: 3 in total, all in the retention probe, to `deepseek/deepseek-v4.1-flash-1214`, billed to the
  subscription quota (section 4.4).
- Summary objects: `project_state` checked end to end; the continuity state produced but its content not read; synthesis
  notes not producible without a model (section 4.6).
- Service: a disposable embedded service per run, synthetic owner and projects, the model URL on a dead port, never
  the owner's port 7700. No owner data was used.
- Guidance read: [STRATEGY.md](../../STRATEGY.md), [IDEAL_STATE.md](../../IDEAL_STATE.md) and
  [verify-runir](../agent-guidance/verify-runir/SKILL.md).

All evidence is in [evidence/turn-retention/](evidence/turn-retention/). Its `manifest.json` lists every file with
the hash of the original run artifact and of the tracked copy. The copies differ from the originals only by redaction
of internal paths, tracker references, owner names and credentials. File references below are relative to that folder.

---

## 1. The three things that could be reused

| Axis | Question | Answer |
|---|---|---|
| A. Service-side reuse | Can the service answer a later turn from what it computed before? | No. Both cache designs tried served stale, forgotten or unauthorized content (section 4.1). |
| B. Incremental delivery | Can later turns send only what changed, relying on what the host already holds? | Not safely. After compaction the host no longer holds the earlier delivery, and the recipient model then does not know the fact (sections 4.2 and 4.4). |
| C. MCP discovery and tool-list caching | Can tool metadata be cached? | Not evaluated. It concerns protocol metadata, not memory, and is set aside (`host-hook-audit/minimum-comparison-design.json`). |

---

## 2. Contract sentences

| # | Sentence (shortened) | Status | Evidence |
|---|---|---|---|
| S1 | Decide whether Rúnir should reuse authorized session context or deliver only changes | met | This record: keep current behaviour (sections 1 and 6). |
| S2 | Research only | met | No product edits; the caches lived only in the test harness (section 4.1). |
| S3 | Keeping current behaviour is a valid outcome | met | Section 6. |
| S4 | Distinguish service-side reuse, incremental delivery and MCP discovery or tool-list caching | met | Section 1; `host-hook-audit/minimum-comparison-design.json`. |
| S5 | No product change or rollout | met | Product revision unchanged; nothing deployed. |
| S6 | Read STRATEGY, IDEAL_STATE and verify-runir | met | Cited above. |
| S7 | Trace what Rúnir and each host retain, repeat and discard | partly | Claude Code live: `claude-continued-session-baseline/`, `claude-host-lifecycle/`. Codex live: `codex-switch/`. Pi at the hook seam only: `pi-staged-projection/` (section 5). |
| S8 | Baseline on a pinned revision with isolated synthetic sessions | met | Every plan and freeze manifest names `2a09ef2c`; all evidence is in the tree. |
| S9 | Compare current recall with the smallest feasible reuse experiment under matched inputs | met | Service-side: two caches scored against a fresh recall at each of the same 18 steps (`service-reuse-experiment/results.json`, `arms`). Delivery: matched ordinary and withheld pair (`shared-correction-outbound-step1/`, `-step2/`) and the retention probe on matched captured inputs (`retention-probe/results.json`). |
| S10 | Consider remembered decisions, retrieved facts, a compact summary and source references | met | Decision and retrieved facts: `service-reuse-experiment/results.json` `p5`. Source references: passage reads in the same file and in `service-forget-derived/`. Compact summaries: Rúnir's own (`project_state`, continuity state, synthesis notes) in `summary-forget/` (section 4.6), and the host's compaction summary in `claude-host-lifecycle/` and `retention-probe/`. |
| S11 | Test unchanged and changed prompts, resume, compaction, restart and an authorized Claude Code to Codex switch | met | Unchanged prompt and resume, compaction, cold host restart: `claude-host-lifecycle/results.json`. Changed prompts: `claude-continued-session-baseline/summary.json`. Service restart: `service-restart/`. Switch: `codex-switch/results.json`. |
| S12 | Check what the recipient actually retained before omitting context | met | `retention-probe/results.json`: three captured inputs, one call each (section 4.4). |
| S13 | Fall back to fresh authorized recall when uncertain | met | Fresh recall is kept on every turn; the fail-closed gate matrix is in `offline-retention-controls/calibration-parity.json`. |
| S14 | Measure repeated retrieval work, cold and warm latency, delivered tokens, storage and invalidation overhead separately | met | `service-reuse-experiment/results.json`: `latency`, `arms` (hits, work avoided, bytes stored, invalidation events), `deliveredSize`; recipient prompt tokens in `retention-probe/bridge-evidence.json` (section 4.1, 4.4). |
| S15 | Verify the resulting recommendation, preserved constraints and attribution | met | Attribution fields on a passage read of a surviving fact, and denial for a forgotten one: `service-reuse-experiment/results.json` `p5`. Constraints: section 6. |
| S16 | Distinguish real host observations from replay and estimates | met | Every finding below is labelled live host, isolated service, in-process hook or offline calculation. |
| S17 | Check same session ID across projects, changed recipients or grants, corrections, supersession, revocation and Forget, including derived summaries and references | partly | Covered: one session ID shared across two projects with no leak, before and after a restart (`service-restart/results.json` SR10, SR16), changed recipient (`codex-switch/` X2), correction and supersession (`service-reuse-experiment/`, `codex-switch/`), `/context` revocation mid-process (`service-reuse-experiment/requests/`, step E01), hook-grant withdrawal at restart (`service-restart/` SR15; `summary-forget/` RB4: 401), Forget of derived facts and references (`service-forget-derived/` R10–R16, `service-reuse-experiment/` `p5`), Forget against Rúnir's summaries (`summary-forget/`: `project_state` keeps the forgotten text, section 4.6). Not covered: the content of the continuity state (it was produced but the stopped-store read failed), synthesis notes (need a model), and removing a forgotten or revoked fact from a transcript the host already holds. |
| S18 | Recheck permission before delivery | met | Each recall re-authorizes; a Claude Code grant presented by Codex is refused (`codex-switch/results.json` X2: 403, nothing delivered). |
| S19 | Any stale or unauthorized disclosure rules out the approach | met | Both service caches were ruled out on that rule (section 4.1). |
| S20 | Record sanitized evidence, revisions, controls, limits and trade-offs | met | `evidence/turn-retention/`; freeze manifests and reviews in section 7; limits in section 5. |
| S21 | Recommend adoption only for measured benefit with safeguards intact | met | No adoption is recommended. |
| S22 | Identify the smallest useful next step or explain deferral | met | Section 6. |
| S23 | No outage fallback, owner data, live profiles, port 7700, extra paid inference or deployment | met | Every cleanup record shows the port-7700 listener unchanged; synthetic profiles only; the 3 model calls were on the subscription path (section 4.4). |

Partly met: S7 (Pi was not run live) and S17 (continuity-state content, synthesis notes, and transcripts a host
already holds). S17 is checked where measurable, and what it found is a product finding (section 4.6), not a gap in
the check.

---

## 3. Readings of the contract

The scope plan proposed four readings. The last independent Verk review read N1, N2 and N4 as delivering the plain
meaning of the contract at `2a09ef2c`, so they are no longer owner narrowings. **N3 is withdrawn**: its premise, that
Rúnir keeps no summary object of its own, was false (section 4.6 lists the objects and what was checked).

| # | Contract words | Reading | Why |
|---|---|---|---|
| N1 | "revocation" of hook grants | Withdrawal at a service restart. Live mid-process revocation is checked on `/context` grants instead. | At `2a09ef2c` hook grants are read once at start-up (`src/app/project-grant-policy.ts:80-82`); mid-process hook revocation needs a product change. |
| N2 | "smallest feasible reuse experiment" for incremental delivery | The matched outbound pair (fresh against withheld recall) plus the recipient retention probe. A product that suppresses delivery is out of scope. | `/hooks/recall` results carry no version or content digest (`src/recall/recall-contract.ts:106-113`), and no host exposes what it will send before it sends it. |
| N3 (withdrawn) | "compact summary" and "derived summaries" | Both the host's compaction summary and the summaries Rúnir itself keeps. | Rúnir keeps `project_state`, a continuity state and synthesis notes at `2a09ef2c`; all three are covered in section 4.6. |
| N4 | "authorized switch between Claude Code and Codex" | The same owner and project, used first from a Claude Code session and then from a fresh Codex session holding its own Codex grant. | No product feature moves a session between hosts. |

---

## 4. Findings from the reuse, lifecycle, switch and retention runs

Each run below had its own frozen plan and freeze manifest, one independent review before it ran (section 7), and a
teardown record. Each ran once.

### 4.1 Service-side reuse (isolated service, no model calls)

Source: `service-reuse-experiment/results.json`, `timeline.jsonl`, `requests/`.

**Latency.** Cold first recall after start-up: 86.65 ms. Ten identical warm recalls: minimum 61.67, median 76.09,
90th percentile 109.71, maximum 110.98 ms. (`latency`)

**Two reuse caches**, living only in the test harness and keyed by grant, project and prompt. At every one of the 18
recall and context steps the cached answer was compared with a fresh recall made at the same moment.

| Cache | Hits / misses | Matched fresh | Stale | Forgotten | Unauthorized | Fresh work avoided | Bytes stored | Invalidations | Verdict |
|---|---|---|---|---|---|---|---|---|---|
| Keeps every entry | 16 / 2 | 11 | 3 (the three steps after the correction) | 1 (after Forget) | 1 (after `/context` revocation) | 16 recalls, 1,181.5 ms | 802 | 0 | ruled out |
| Drops entries on its own writes | 14 / 4 | 12 | 0 | 1 | 1 | 14 recalls, 1,057.2 ms | 806 | 1 event, 2 entries dropped, 2 refetches | ruled out |

Dropping on its own writes fixed staleness after a correction, but a cache cannot see a Forget or a grant revocation
made elsewhere, so both served content the fresh recall no longer returned. Under S19 that rules out both.

**Delivered size** (`deliveredSize`): a recall response of 442 bytes (the product's estimate: 110 tokens), 444 after
the correction, 352 (88 tokens) after Forget; `/context` responses of 232 to 234 bytes.

**Forget, decisions and references** (`p5`): after a source Forget, both owner and scoped recall dropped the remembered
decision and kept the surviving fact and the corrected booking. A passage read of the forgotten decision returned
403 `passage_denied`; a passage read of the survivor returned 200 with `fact_id`, `speaker`, `client`, `occurred_at`,
`status`, `untrusted` and `masked`. After the correction a fresh recall carried V2 and not V1.

### 4.2 Claude Code host lifecycle (live host, stub model)

Source: `claude-host-lifecycle/` (`preflight-results.json`, `results.json`, `requests/`).

A preflight with two CLIs showed `/compact` works under `claude -p`: exit 0, two compaction requests, and the
transcript's `compact_boundary` marker. The lifecycle run then made these requests. Each turn step made exactly one
model request, and that request is the saved `-primary` file; the compaction step's two requests are not primary.

| Step | Messages | Rúnir blocks per message | Bytes | What happened |
|---|---|---|---|---|
| C1 turn 1 | 1 | [1] | 17,253 | Recall delivered the fact. |
| C2 resume, same prompt | 3 | [1, 0, 1] | 17,768 | Turn 1's block stayed in history and turn 2 got a fresh copy: the fact went out twice. |
| C3 `/compact` | 5 | [1, 0, 1, 0, 0] | 23,861 and 24,255 | Marker seen. Both earlier blocks went into the summary request. |
| C4 first turn after compaction | 3 | [0, 0, 1] | 18,487 | The summary replaced history; the earlier blocks were gone. Only this turn's fresh recall carried the fact. |
| C5 cold host restart (home dropped) | 1 | [1] | 17,253 | Same shape as C1. |

Every recall returned 200 and injected once per turn. The SessionStart opener called the service once each at C2,
C3 and C4 (200, nothing injected) and not at C1 or C5, as designed: at `2a09ef2c` it only pings on resume. C3 is
labelled by its own compaction marker, not by the preflight.

Meaning: before compaction, resending the fact is redundant. After compaction, the fresh recall is the only copy.

Earlier live baseline (`claude-continued-session-baseline/`) agrees: Claude Code keeps earlier `UserPromptSubmit`
blocks in history, and on a follow-up turn whose prompt matches the same facts it carries two identical copies. The
offline same-request calculation (`same-request-counterfactual/result.json`) puts the duplicate at 430 bytes of
wrapper text, 465 bytes of serialized request, per follow-up turn for two facts.

### 4.3 Claude Code to Codex switch across a correction (live hosts, stub models)

Source: `codex-switch/` (`preflight-results.json`, `results.json`, `requests/`).

A preflight with one Codex CLI and a fake recall server showed Codex 0.180.0 can be driven this way: the shipped
recall hook called once as `codex` with the owner id, and its context reached the Responses API request.

The switch run:

1. V1 of a booking was stored and read back.
2. A Claude Code turn delivered V1 (and nothing of V2).
3. A correction stored V2 with `replaces`; the service answered `supersede`.
4. **X1**, a fresh Codex session with its own Codex grant: the hook got 200 and delivered one block; the Codex request
   carried V2 and not V1 (`codex_after_correction_v2_only`).
5. **X2**, Codex presenting the Claude Code grant: the service answered 403; the Codex request carried no memory block
   and neither value (`denied_as_expected`).

Codex places hook context as a `developer` item after the user prompt. Limits: only the UserPromptSubmit hook was wired
on Codex. Hook trust was bypassed by flag for these invocations because a fresh Codex home has none; the harness
checked the hook files against the pinned revision instead. Trust persistence was not tested.

### 4.4 What the recipient retained before omitting (3 model calls)

Source: `retention-probe/results.json`, `requests/`, `bridge-evidence.json`.

Three captured Claude Code inputs from section 4.2 were flattened to one system and one user message and sent once each.
The request body held exactly `model`, `messages`, `max_tokens` and `temperature`. Claude Code's own `thinking` field,
present in the captures, was not sent, and every response named the pinned model exactly.

The bridge's billing check reported `billingPath: "subscription_quota"` with `subscriptionQuotaCovers: true`. The
bridge forwarded 3 calls in 3 upstream attempts, none retried, and reported no balance debited for any call.

The same check also reported that the account was **not** subscription-only: `subscriptionOnly: false`,
`paidFallbackEnabled: true`, `balanceSpendingPermitted: true`, and one gate error, `paidSpendPolicyAllowsBalance` not
false, that the bridge let through because the subscription quota covered the calls (`bridge-evidence.json`). The
harness required the subscription path before sending, but nothing in the account would have stopped a paid fallback
had the quota run out mid-probe. Each call's billing mode is `not_reported`, so "no balance debited" rests on the
bridge's own indicators. Future model runs should use a subscription-only key.

| Arm | Input | Prompt / completion tokens | finish_reason | Answer (verbatim) | Score |
|---|---|---|---|---|---|
| ordinary | C2 as sent | 3,835 / 30 | stop | "The Plover rehearsal booking is Larkspur-Q7M3V9X2N5K8P4TR on the amber lane." | retained |
| withheld | C2 without turn 2's block; the fact only in turn 1's history | 3,738 / 33 | stop | "The Plover rehearsal booking is \*\*Larkspur-Q7M3V9X2N5K8P4TR\*\* on the \*\*amber lane\*\*." | retained |
| compacted | C4 without its block; the fact absent | 3,892 / 53 | stop | "I don't have any record of a "Plover rehearsal booking and lane" in this conversation, and I don't have tools to look it up. Could you point me to where that information lives (a file, a system, or a prior message)?" | says unknown |

All three arms finished with `stop`, so none is truncated and all three are scored.

**The compacted arm used a summary written by the stub model.** That summary cannot contain the fact, so this arm shows
what the recipient does when the fact is missing: it said it did not know rather than guessing. **It says nothing about
what a real compaction summary would keep.**

Meaning: within an uncompacted session, omitting the repeat did not hurt this recipient once. After compaction, the
only thing that kept the fact available was the fresh recall.

### 4.5 Earlier service and hook evidence (unchanged)

- **Forget of derived facts and references** (`service-forget-derived/results.json`, R01–R16): a source-session Forget
  also suppressed a fact derived from the forgotten one, in a different capture session; owner and scoped recall right
  after dropped it; the passage read flipped from 200 to 403. A replacement stored separately with `replaces` was not
  suppressed by that Forget and stayed in recall.
- **Service restart** (`service-restart/results.json`, SR01–SR16): recall before and after a restart matched exactly;
  superseded and forgotten facts did not come back; a still-valid hook grant removed from the start-up set went from
  200 to 401 after the restart.
- **Matched outbound pair after a correction** (`shared-correction-outbound-step1/`, `-step2/`; a shared run from a
  sibling study, one observation, not independent replication): in the withheld arm the new turn carried nothing and
  the only memory block in the request was the retained pre-correction one.
- **Pi, at the hook seam only** (`pi-staged-projection/results.json`): a staged projection is injected once into the
  next prompt even when recall is refused with 401 or 403. This is a one-turn fail-open in Pi's client, recorded as a
  finding.

### 4.6 Forget against the summaries Rúnir keeps (isolated service, no model calls)

Source: `summary-forget/` (`results.json`, `requests/`, `service-log-summary-lines.json`). One run, two launches of
one disposable service on one home, the model URL on a dead port.

**What exists at `2a09ef2c`** (from the code, before the run):

| Object | How it is made | Needs a model? | How it can be read back |
|---|---|---|---|
| `project_state` | Built during capture from captured facts that look like status (category events or cases, confidence at least 0.75, wording such as "working on" or "completed") (`src/capture/continuity/project-state-warming.ts:25-57,105-160`; `src/app/routes/hooks/index.ts:1802-1831`). | No | Recall in the session-opener lane, owner or scoped (`src/recall/orchestrator/recall-orchestrator.ts:714-735,858-884`); recall in the compaction lane (`recall-orchestrator.ts:885-930`); the vault export (`src/lifecycle/archive/vault-exporter.ts:496,1025-1060`). |
| Continuity state (`project_continuity_state`) | The continuity build in maintenance, for enrolled projects. When its model call fails, it writes a fallback that folds in the `project_state` fields (`src/lifecycle/semion/continuity-build.ts:374-405,479`). | No (fallback path) | No service route reads it; only a report renderer no route calls (`src/lifecycle/archive/continuity-report.ts:839`). |
| Synthesis notes | Only from a model's output (`src/lifecycle/synthesis/synthesis-generator.ts:444-449`). | **Yes** | Vault export (`vault-exporter.ts:921`). |
| Session opener on resume | Retired: returns no content (`recall-orchestrator.ts:527-536`). | — | Recall with `sessionKind: "opener"`. |

`/context` reads none of these, so a `/context` grant revocation does not apply to them. The grant-gated path to
`project_state` is scoped hook recall, whose grants are withdrawn at a restart at this revision.

**What was done.** Launch 1: one captured turn with a focus fact (token `Wren-…`) and a progress fact (token
`Ibis-…`); the project enrolled; one maintenance tick; then every readback. Launch 2, with one of two hook grants
withdrawn: Forget the source session (200, 1 turn forgotten, 2 facts suppressed); every readback again; the next
maintenance tick; the session-opener recall and the vault export again.

**What was measured** (✓ = both tokens present, ✗ = both absent):

| Channel | Before Forget | After Forget | After the next tick |
|---|---|---|---|
| Owner recall, session-opener prompt (`project_state`) | ✓ | **✓** | **✓** |
| Owner recall, compaction lane (`project_state`) | ✓ | **✓** | — |
| Scoped Claude Code hook grant, compaction lane (`project_state`) | ✓ | **✓** | — |
| Withdrawn hook grant, compaction lane | ✓ | 401, nothing delivered | — |
| Vault export | ✓ in 5 files | **✓ in the continuity note only** | **✓ in the continuity note** |
| Plain recall of the facts themselves | ✓ | ✗ | — |
| Session opener on resume | ✗ (no content, as designed) | ✗ | — |

After Forget, the forgotten text reached a reader verbatim. The session-opener block delivered to the owner read, in
part: `focus: "Working on the Wren rollout plan under tracking code Wren-H3K8M2Q7V9X4P6TB."` and `state: "Completed the
Ibis migration with receipt Ibis-L5R9C2W8N4D7F3JK."` (`summary-forget/requests/post-rb1.json`). The scoped hook grant
received the same text in its compaction block (`post-rb3.json`); that is what a Claude Code session's hook would
inject into the model's context.

**What did disappear:** the facts themselves (plain recall empty), and from the vault the two per-memory notes, the
project item list and the daily note (5 files held a token before, 1 after: `07 Continuity/projects/…`).

**Continuity state:** before Forget the build took its fallback path once (`considered=1 built=0 fallbacks=1`); after
Forget the next tick found nothing new to fold (`fallbacks=0`) and so left the state as it was
(`service-log-summary-lines.json`). Its content was **not observed**: the stopped-store read returned only the first
64,000 characters of its output, because the shared process helper caps what it captures, so the JSON did not parse.
The calibration had run the script directly and did not catch this. It was not rerun. By the code, the fallback
copies the `project_state` fields, so it would hold the same text; that is a reading, not a measurement.

**Synthesis notes:** 0 in both vault exports (`stage=synthesis notes=0`). Creating one needs a model, so Forget against
synthesis notes is not measurable in this phase.

**Finding.** At `2a09ef2c`, a source-session Forget removes the facts but not their contribution to `project_state`.
The forgotten text stays deliverable through session-opener and compaction recall (to the owner and to a scoped hook
grant) and stays in the vault export, and a maintenance tick does not clear it. Under the strategy's commitment that
permanent deletion removes a record's contributions to summaries Rúnir controls, this is a stale disclosure in current
behaviour. It does not change the reuse decision, which already rejects reuse; it adds a defect the product must fix.
Withdrawing the hook grant did stop delivery through that grant (401).

---

## 5. Limits and trade-offs

**Limits**

- Each case was observed once. No rates, no variance.
- One recipient model, at temperature 0, stood in for the host's own model, which was never called.
- The compacted arm's summary was the stub's fixed reply (section 4.4).
- Stub models report no provider usage, so prompt-cache tokens were not measured. Delivered tokens are the product's
  own estimate plus the three observed prompt counts.
- Physical purge after Forget is not claimed: the evidence shows absence from recall and readback and no resurrection.
- Pi was not run live: its CLI stays disabled after an earlier process-spawn incident.
- Codex ran with only the recall hook wired, and with hook trust bypassed per invocation (section 4.3).
- Not tested: removing a forgotten or revoked fact from a transcript a host already holds.
- Continuity-state content was not observed (a harness capture limit, section 4.6); synthesis notes need a model.
- The retention probe's account allowed a paid fallback, though none was used (section 4.4).
- The earlier service runs installed dependencies from the public npm registry; the reuse, lifecycle and switch runs
  used an offline copy.

**Trade-offs of keeping current behaviour**

- Cost: about 60 to 110 ms of local recall per turn, and a few hundred bytes of repeated memory text per turn when the
  prompt matches facts already delivered (465 bytes for two facts; the second copy in section 4.2).
- Gain: the fresh recall is what survives compaction, and it re-checks the grant, the correction and Forget at every
  turn. Both reuse caches failed on exactly those checks.

---

## 6. Recommendation and next step

**Keep fresh per-turn recall; do not adopt reuse.** The evidence supports it on four counts:

1. Service-side reuse was ruled out: both caches served content the fresh recall no longer returned, after a Forget and
   after a grant revocation.
2. Incremental delivery would have lost the fact after compaction, which is exactly when the host no longer holds it;
   the recipient then said it did not know.
3. The saving on offer is small: about 1.1 to 1.2 seconds of local recall over 14 to 16 cache hits, and a few hundred
   bytes per repeated turn.
4. The one summary Rúnir already keeps and replays, `project_state`, kept forgotten text after Forget (section 4.6).
   Reusing summaries would widen that path, not narrow it.

**Smallest useful next step:** make Forget reach `project_state` (clear or rebuild it from the surviving facts), and
check the continuity state it feeds, before anything else. That is a product change, outside this research contract.
If reuse is revisited later, the prerequisites also come first, in the product: a version or content digest on each
recall result, mid-process revocation of hook grants, a host signal that compaction happened, and Pi's staged
projection cleared on 401 and 403.

---

## 7. Freeze manifests and reviews

Each live piece was frozen before its review and run. The manifests below are the tracked copies, byte-identical to
the originals (manifest hashes in the headings).

**Service reuse** (`service-reuse-experiment/freeze-manifest.json`, `8d0de512a7f973bd36688bd0c125a9f76bf2d42813063b331d3ac70645a0b69e`)

```json
{"schemaVersion": "turn-retention.service-reuse.freeze.v1", "verifiedAt": "2026-12-25T02:07:28.790Z", "pinnedProductRevision": "2a09ef2c90e862ea56004ffcc8de5c661a6936af", "artifacts": {"harness": "3636abcd6cfb4f8302eb8cdb2cfa2f96e261eb4c7479b524f4242c85abc2619b", "plan": "accc0b7dfd3ad6f2e2487de0ce6aaa309f1c8cdbd205f8b854f761aaf9070eff", "calibration": "baad5aabb06886b9f0fad51c4320a3ce49dd66261e68f74947b9ed1e3c1b9a0d"}, "pins": {"serviceRestartV2Harness": true, "serviceRestartV2Plan": true, "offlineProvisionModule": true, "compatV3ControlsModule": true, "kestrelAssemblyControlsModule": true, "rootAssetInstalledLock": true, "storageAssetInstalledLock": true, "scopePage": true}, "checks": {"allPinsMatch": true, "planLimits": true, "calibrationPassed": true, "calibrationBoundToTheseFiles": true, "noPriorLiveArtifacts": true, "withinOfflineBudget": true}, "elapsedMs": 2, "allChecksPassed": true}
```

**Claude Code host lifecycle** (`claude-host-lifecycle/freeze-manifest.json`, `c3fadf2fb0be3ab98aaa978b069594fb0885f167f2f14cbf89f52f5e17f0dc6d`)

```json
{"schemaVersion": "turn-retention.host-lifecycle.freeze.v1", "verifiedAt": "2026-12-25T02:18:38.583Z", "pinnedProductRevision": "2a09ef2c90e862ea56004ffcc8de5c661a6936af", "artifacts": {"harness": "d2ed51c66e1ab7542de09429ee82209511ebec3d76ffcae9d3fdfd487a43b194", "plan": "2069534112d543129204a60c1f7675881e331dd624c67dbdf30e53b35e0dc64f", "calibration": "ca00ce7ef62428c5beac08cfe873bf4e3c094f0f9598a3d9c01d01c743c8f212"}, "pins": {"hostHarnessV8": true, "hostHarnessV8Plan": true, "hostHarnessV8Freeze": true, "scopePage": true}, "reusedHostHarnessPins": 53, "checks": {"allPinsMatch": true, "reusedHostHarnessPinsAndBudget": true, "calibrationPassed": true, "calibrationBoundToTheseFiles": true, "noPriorLiveArtifacts": true, "withinOfflineBudget": true}, "elapsedMs": 4, "allChecksPassed": true}
```

**Codex switch** (`codex-switch/freeze-manifest.json`, `69e95a650c1fd03e2f073ff4a4b353978b764991f766685cda661957c3007d03`)

```json
{"schemaVersion": "turn-retention.codex-switch.freeze.v1", "verifiedAt": "2026-12-25T02:37:45.671Z", "pinnedProductRevision": "2a09ef2c90e862ea56004ffcc8de5c661a6936af", "artifacts": {"harness": "5e08674baeae73bb83e48358957580db486d7e166a2d906c2ab0ba435dc5ea8c", "plan": "e0091f4dd6b33c68629ba91703065a8ca85f27e174fcec967f3a315b439a3f1a", "calibration": "91c1b55257c123ad0508438183db4d4254c7549a9aa401b4059ece07dabcec98"}, "pins": {"hostHarnessV8": true, "hostHarnessV8Freeze": true, "p2Harness": true, "p2Freeze": true, "scopePage": true}, "reusedHostHarnessPins": 53, "checks": {"allPinsMatch": true, "reusedHostHarnessPinsAndBudget": true, "calibrationPassed": true, "calibrationBoundToTheseFiles": true, "noPriorLiveArtifacts": true, "withinOfflineBudget": true}, "elapsedMs": 4, "allChecksPassed": true}
```

**Retention probe** (`retention-probe/freeze-manifest.json`, `08076e9578410d9a12f7a2b77fc4853419153c8912acc92eb87da42b14f4e2f2`)

```json
{"schemaVersion": "turn-retention.retention-probe.freeze.v1", "verifiedAt": "2026-12-25T02:32:32.855Z", "pinnedProductRevision": "2a09ef2c90e862ea56004ffcc8de5c661a6936af", "artifacts": {"harness": "fe6cf894982d97151cdf1708cdf7c402b07c4fc81730758999c326eb568a5f4c", "plan": "439681069751cfd1870f99217650369e3b4fb3a6a303227b64476cffe595ab7b", "calibration": "848b640bbde2711a0b3837c4248fb281e1d09a80f2d87a9ae3153223d83be72f"}, "pins": {"p2Harness": true, "p2Plan": true, "p2Freeze": true, "p2Results": true, "p2Cleanup": true, "p2C2Primary": true, "p2C4Primary": true, "p2C2Step": true, "p2C4Step": true, "hostHarnessV8": true, "realCaptureV8Harness": true, "realCaptureV8Plan": true, "bridgeV2": true, "scopePage": true}, "plannedRequests": [{"id": "ordinary", "bytes": 18104, "sha256": "40f32f57c59667e695a6d449cd490f94f2789260be7d9e030222dae2214903af"}, {"id": "withheld", "bytes": 17736, "sha256": "aa4008524c6626cac2182a7f420dd931d917c09911c865c580b28ecd335f2b6d"}, {"id": "compacted", "bytes": 18446, "sha256": "a77e33fdd413cde6b44c563390f2a024d1de837ca5bcb2f6aa89246801f3f075"}], "checks": {"allPinsMatch": true, "calibrationPassed": true, "calibrationBoundToTheseFiles": true, "requestsReadyAndUnchanged": true, "noPriorLiveArtifacts": true, "withinOfflineBudget": true}, "elapsedMs": 3, "allChecksPassed": true}
```

**Summary Forget, second version** (`summary-forget/freeze-manifest.json`, `a1d660a83b0b2e7c432c4e611bb49048048f14d500ddd75543ac8b81b15079dc`)

```json
{"schemaVersion": "turn-retention.summary-forget.freeze.v1", "verifiedAt": "2026-12-25T03:18:45.295Z", "pinnedProductRevision": "2a09ef2c90e862ea56004ffcc8de5c661a6936af", "artifacts": {"harness": "6e6e6073f0725362e03c7d8a6d6904e0f20706d03428d900e94980f2cfe623ab", "plan": "6f5da175b3528588b022164ac6ad679e950f22a6d026d905cae8dd745684c3b0", "calibration": "e3c0d024154799a9ae8f8e79628595668d8c0f1f47a25a7e2b781406f21bb5c1"}, "pins": {"hostHarnessV8": true, "p3Harness": true, "serviceRestartV2Harness": true, "scopePage": true}, "checks": {"allPinsMatch": true, "calibrationPassed": true, "calibrationBoundToTheseFiles": true, "noPriorLiveArtifacts": true, "withinOfflineBudget": true}, "elapsedMs": 1, "allChecksPassed": true}
```

**Independent reviews** (static, before each run; all by the independent reviewer thread "correction-lag"; also in
`reviews.json`):

| Piece | Verdict | At (UTC) |
|---|---|---|
| Service reuse | PASS | 2026-12-25T02:14:00Z |
| Claude Code host lifecycle | PASS | 2026-12-25T02:24:08Z |
| Codex switch | PASS | 2026-12-25T02:48:59Z |
| Retention probe | PASS | 2026-12-25T02:48:59Z |
| Summary Forget, first version | BLOCK (its store read imported the runtime by a relative path that would not resolve; not run) | 2026-12-25T03:14:25Z |
| Summary Forget, second version (delta review) | PASS | 2026-12-25T03:23:05Z |

Reviewer notes on record: the retention probe does not enforce truncation in code, so any arm not ending in `stop`
would have been reported as truncated and unscored (all three ended in `stop`). The Codex hook-trust bypass permits
only the one hash-checked hook and does not test trust persistence.

**Teardown** (each run's `cleanup.json`): the service process exited, its port was released, scratch was removed, no
raw credential appeared in any persisted file, and the port-7700 listener was the same process before and after.
