# Turn-by-Turn Session Context Retention Evaluation (Phase 1)

- **Decision:** Keep current Rúnir behavior (fresh authorized per-turn `POST /hooks/recall` delivery). Do **not** adopt service-side session-context reuse, live incremental model suppression, or MCP discovery/tool-list caching in Phase 1.
- **Recommendation Class:** Bounded Phase 1 non-adoption / defer evaluation (Option B: no live suppression without verified current-turn recipient visibility before omission).
- **Pinned Product Revision:** `2a09ef2c90e862ea56004ffcc8de5c661a6936af`
- **Runtime Environment:** macOS `arm64`, Node `v26.15.1`, private embedded storage, Claude Code `2.1.357` (continued-session assembly slice), local loopback stub LLM.
- **Alignment:** Evaluated against [STRATEGY.md](../../STRATEGY.md) (*Judge the next turn*, *Correct once across tools*, *Distinguish archiving from permanent deletion*, *Scope*), [IDEAL_STATE.md](../../IDEAL_STATE.md) (*Recall earns its place*, *People control their memory*), and [verify-runir](../agent-guidance/verify-runir/SKILL.md).

> **Explicit Non-Claims:** This report makes **no** adoption claim, **no** live incremental suppression claim, **no** cross-arm causal savings claim, **no** provider token-billing or prompt-cache savings claim, **no** real model behavior or action-utility (`U/E`) claim, **no** host runtime claim beyond the observed Claude Code loopback-stub assembly slice, and **no** claim of complete multi-host lifecycle coverage.

---

## 1. Executive Summary and Three-Axis Separation

Evaluating session-context reuse requires keeping three orthogonal design choices strictly separate so evidence for one is never conflated with another:

| Axis | Question | Phase 1 Disposition | Required Invariant Before Any Future Adoption |
|---|---|---|---|
| **Axis A · Service-side reuse** | Does reusing authorized retrieval state inside the Rúnir service reduce repeated retrieval work and warm latency without weakening grants or freshness? | **Defer (keep current behavior).** Baseline `/hooks/recall` wire latency measured (`n = 6` turns); zero reuse cache implemented; cache storage and invalidation overhead unmeasured. | Every cache hit must recheck active `(principal, project, grants_digest)` and current fact version lineage; never trust prior-turn authorization. |
| **Axis B · Incremental delivery to the model** | Does suppressing reinjection of confirmed-visible unchanged facts reduce carried/new outbound bytes and token cost without losing recall after compaction, resume, restart, or updates? | **Option B: no live suppression.** Baseline duplication observed live on Claude Code; same-request offline byte delta quantified; live savings, cache tokens, and model utility unmeasured. | Never infer current-turn visibility from prior delivery or persisted session JSONL; require verified current-turn recipient visibility and wire version/lineage proof; fail safe to fresh authorized recall on any unknown. |
| **Axis C · MCP discovery / tool-list caching** | Should MCP tool discovery or tool-list metadata be cached across turns or sessions? | **Explicitly deferred (out of Phase 1 scope).** Zero MCP caching experiments executed. | Transport/protocol metadata concern kept strictly separate from Axes A and B. |

**Why keeping current behavior is the correct Phase 1 outcome:**
1. **Pre-omission visibility cannot be proven on pinned `2a09ef2c`:** Checking actual recipient retention *before* omitting context is mandatory. At `UserPromptSubmit`, the host has not assembled the current turn's outbound `/v1/messages` request; persisted session JSONL and prior-turn delivery are provisional only and cannot prove current visibility across compaction, truncation, or restart.
2. **Wire version and lineage proof are absent on `/hooks/recall`:** At `2a09ef2c`, `selectedHitSchema` in `src/recall/recall-contract.ts:106-113` emits only `["content", "id", "rank", "role", "score"]` (plus optional `supportSummary`) — no `version`, `supersedes`, `lineage`, or `content_digest` fields. An incremental controller cannot prove unchanged lineage from the recall wire alone without product changes or privileged shadow calls.
3. **Current fresh scoped service recall holds key service-level safeguards while reuse/suppression lacks both safeguard coverage and proven net benefit:** Fresh scoped service controls verify current-only supersession delivery, memory-level Forget eviction, same-`session_id` cross-project isolation, forged-override `403` refusal, forbidden-project invariance, and targeted live `/context` withdrawal, while also exposing concrete constraints that any reuse design must solve first (startup-pinned `rhk_*` hook grants lacking dynamic revocation, and source-session Forget not cascading to separately stored replacements). Meanwhile, observed baseline duplication on a 2-fact synthetic rehearsal is modest offline (`430 B` wrapper / `-465 B` compact redacted JSON on Turn 2 and carried Turn 3), and billing/cache tokens, model utility, and cache invalidation overhead remain unmeasured.

---

## 2. Approval Chronology, Scope, and Frozen Budgets

All Phase 1 testing used isolated synthetic profiles, private embedded storage, zero owner data, zero contact with port `7700`, zero paid inference, zero Qwen calls, zero production code edits, zero deployment, and zero added registered suite cases, timers, or background processes.

### 2.1 Approval and Execution Chronology (UTC)

| UTC Timestamp | Milestone & Pre-Execution Governance |
|---|---|
| `2026-12-23T13:54:33.401Z` | **Operator seam approval (prior to any Phase 1 test creation):** Explicit operator approval of all five Phase 1 research seams under `plugins/AGENTS.md` (plugin hooks, service HTTP, outbound model requests, agent actions, and offline conversation labels), strictly excluding paid inference, owner data, port `7700`, production edits, or rollout. |
| `2026-12-23T14:23:49.866Z` | **Offline ingestion & scorer parity (`offline-retention-v2`):** Coordinator-reviewed repair using explicit frozen paths only; `8/8` unit/control tests passed (`6.78 ms`), offline evaluation `7.05 ms`, preserving prior calibration baseline (`9/9` unit tests, `8/8` controls) untouched. |
| `2026-12-23T15:13:41.570Z` | **Offline host compatibility & 3-axis design (`offline-host-compat-v3`):** Audited host hook/outbound controls and fixed cross-arm `scopeKey` isolation; `6/6` tests passed (`4.90 ms`), audit `5.27 ms`. |
| `2026-12-23T15:25:55.454Z` | **Pre-allocation fail-closed gate review (`offline-m1-harness-v1`):** Independent coordinator review identified missing-status / `404` / unverified-grant fallthrough before any live allocation. Fixed via TDD RED -> GREEN (`8/8` tests `3.77 ms`, dry-run `6.68 ms`). |
| `2026-12-23T15:30:00Z` – `15:32:31.929Z` | **Exclusive live continued-session baseline (`m1-live-pair-v1`):** Plan frozen (`15:30:00Z`), Seatbelt sandbox qualified (`15:31:20.865Z`, `9/9`), isolated service + `6/6` Claude CLI launches executed (`15:32:30.644Z`), verified teardown completed (`15:32:31.929Z`). Fresh authorized delivery kept on all turns (zero live suppression). |
| `2026-12-23T15:34:58.771Z` | **Offline unmatched-history & deterministic-stub audit (`offline-m1-stub-check-v1`):** Confirmed frozen live T2/T3 unmatched across arms due to global stub turn counter (refused normalization); verified deterministic within-arm stub parity and unchanged-vs-changed fact separation offline (`5/5` tests `6.37 ms`, audit `7.41 ms`). |
| `2026-12-23T17:22Z` – `17:30:51.569Z` | **Option B decision & approved offline same-request counterfactual (`offline-same-request-counterfactual-v1`):** Selected Option B (no live suppression without pre-omission current-turn visibility); after scope review, executed one bounded offline calculation (`3.65 ms`) over the 4 frozen T2/T3 captures proving `4/4` identical inner XML and `4/4` exact reinsertion SHA-256 identity. |
| `2026-12-23T18:10:00Z` – `18:19:34.532Z` | **Independent pre-test review & shared service-HTTP controls (`shared-control-20261223-c01-17-v2`):** Two-stage independent pre-test plan review and preflight HOLD -> `v2` fix verification (plan frozen `18:10:00Z`, `sha256: 184a315e...`) strictly before exclusive live service-HTTP run (`18:18:25.809Z` – `18:19:34.532Z`, `18/18` requests, `11/11` controls, verified teardown). |
| `2026-12-23T18:28Z+` | **Sanitized self-contained consolidation:** Authored `docs/ops/turn-retention-evaluation.md` at pinned `2a09ef2c` with zero new runs, tests, services, or product edits. |

### 2.2 Frozen Run Budgets vs. Actual Usage

| Stage | Isolated Services (Actual / Cap) | Synthetic Service Requests (Actual / Cap) | Sandboxed Host CLIs (Actual / Cap) | Elapsed Wall Time (Actual / Cap) | Retries / Paid Inference / Product Edits / Added Suite Cases |
|---|---|---|---|---|---|
| Offline scorer & ingestion (`v1`, `v2`, `v3`, `m1-harness`, `m1-stub-check`) | `0 / 0` | `0 / 0` | `0 / 0` | `1.89 – 7.41 ms` per check / `5,000 ms` cap | `0 / 0 / 0 / 0` |
| Live continued-session baseline (`m1-live-pair-v1`, Claude Code `2.1.357`) | `1 / 1` | `15 / 15` (excl. `/ready` & Doctor) | `6 / 6` (`45 s` per-CLI cap; `0` Codex/Pi) | `58,673 ms` run (`59,958 ms` incl. teardown) / `600,000 ms` cap | `0 / 0 / 0 / 0` |
| Offline same-request counterfactual (`offline-same-request-counterfactual-v1`) | `0 / 0` | `0 / 0` | `0 / 0` | `3.65 ms` / `5,000 ms` cap | `0 / 0 / 0 / 0` (`0` new tests, `0` timers) |
| Shared service-HTTP controls (`shared-control-20261223-c01-17-v2`) | `1 / 1` | `18 / 18` (excl. `/ready` & Doctor) | `0 / 0` (`0` model launches, `0` detached Stop hooks) | `67,032 ms` scored (`68,723 ms` incl. teardown) / `300,000 ms` cap | `0 / 0 / 0 / 0` |

**Live `m1-live-pair-v1` 15-request breakdown:** `6` plant + readback (`POST /memory/store` + `GET /memory/get` for 3 synthetic records: 2 in `project:kestrel-trace`, 1 in `project:osprey-forbidden`), `3` `POST /hooks/recall` for `ordinary` T1–T3, `3` `POST /hooks/recall` for `simulated_incremental` T1–T3, and `3` forbidden-project invariance (`POST /memory/store` + `GET /memory/get` in forbidden project + `POST /hooks/recall` invariance check).

---

## 3. Baseline Trace: What Rúnir and Each Host Retain, Repeat, and Discard

At pinned revision `2a09ef2c90e862ea56004ffcc8de5c661a6936af`, Rúnir's service is stateless with respect to recipient prompt retention: each `POST /hooks/recall` evaluates the current prompt against storage/overlays and returns `prependContext` and `selected[]` fresh. Across the three thin plugins, observed and audited retention mechanics differ sharply:

| Component / Host | What Is Retained Across Turns | What Is Repeated | What Is Discarded or Unverified |
|---|---|---|---|
| **Rúnir service (`/hooks/recall`)** | No model-prompt retention state. Service returns fresh authorized facts per turn (`selected[]` keys: `id`, `content`, `score`, `rank`, `role`; no wire version/lineage keys). Source excerpts are suppressed on scoped `rhk_*` auth by design (`src/recall/orchestrator/recall-orchestrator.ts:705`). | Returns identical unchanged facts on follow-up turns whose prompt matches the same memories (`T1` and `T2` both returned the same 2 facts in `m1-live-pair-v1`). | Does not observe whether a host kept, truncated, compacted, or discarded prior `<relevant-memories>` blocks. |
| **Claude Code (`plugins/runir-claudecode`, shell `UserPromptSubmit`)** | **Observed live (`m1-live-pair-v1`, Claude Code `2.1.357`):** In a continued `--resume` session, Claude Code retains earlier `UserPromptSubmit` `<system-reminder>` blocks inside prior `messages[i].content[]` entries across turns (`messages[0].content[3]` stayed intact on T2 and T3). | Client latch is **same-turn only**. On T2, Claude Code kept T1's `429 B` block **and** injected a second `430 B` block with bit-identical `350 B` inner `<relevant-memories>` XML at `messages[2].content[1]`. On quiet T3 (`0` fresh blocks), both copies (`859 B` wrapper / `700 B` inner XML) remained carried forward. | No pre-send host API exposes Turn `t`'s assembled `messages[]` at `UserPromptSubmit`. Behavior under live compaction/truncation and post-Forget transcript cleanup remains untested live. |
| **Pi (`plugins/runir-pi`)** | In-process hook/control audits show a staged projection in memory that **persists across skip and HTTP `503` responses**. Client dedup latch is same-turn only. | Prepending evidence in staged context risks re-delivering stale staged projections if revocation or Forget occurs while a turn skips or receives `503`. | Zero live Pi CLI outbound captures (Pi CLI execution was disabled in Phase 1 after an isolated recursive process-spawn incident; emergency cleanup verified zero residual processes). |
| **Codex (`plugins/runir-codex`)** | Isolated mountless Docker `sbx` hook-transport replay verified single-request hook context delivery, same-turn duplicate suppression, and silent acknowledgment. | Client latch is **same-turn only**. | Hook transport only — zero live multi-turn Codex outbound model-request captures and zero live Claude Code ↔ Codex cross-host switch evidence. |

---

## 4. Live Continued-Session Baseline vs. Offline Matched Same-Request Byte Comparison

This section strictly separates (a) **live continued-session observations with unmatched cross-arm histories** from (b) **the offline matched same-request byte counterfactual**.

### 4.1 Live Isolation, Qualification, and Teardown Controls (`m1-live-pair-v1`)

- **Clone and hook integrity:** Disposable clone verified clean at `HEAD = 2a09ef2c90e862ea56004ffcc8de5c661a6936af`. Unchanged Claude shell hooks verified by SHA-256 prior to launch:
  - `plugins/runir-claudecode/hooks/runir-recall.sh`: `e3560a67b737bfeca962fe3fdd117d254d5d9d3981e42055b38c89db3f4502e8`
  - `plugins/runir-claudecode/hooks/lib/http.sh`: `bb7a647a7983f21cbc1cb5f210739b989733c037e990b9eeee87d2fe9bf15bbb`
  - `plugins/runir-claudecode/hooks/lib/state.sh`: `b25c31baaf6e8fb7b21ab127222886e0b5e9d69d1cd2dd1bff05448c21f1c873`
- **Temporary-file boundary:** Read-only (`0555`) sandbox-local `mktemp` shim (`sha256: d072b300eef4074818b86c8aa4249b549111cfeb4a01a0bdf5b41a7395b19e09`) passing an explicit disposable template strictly to Apple-signed `/usr/bin/mktemp` (`sha256: e35734e277342711e223ac88141635162f72cd5b12e7b840584607e33bfd0947`); `leftoverTempFiles: []` across both arms.
- **OS Seatbelt (`sandbox-exec`) qualification (`9/9` passed, `88.8 ms`):** Allowed loopback proxy (`200`) and stub (`200`); blocked unapproved loopback (`EPERM`), owner Claude profile (`EPERM`), owner Keychains (`EPERM`), disposable service home (`EPERM`), writes outside child home (`EPERM`), and writes to `harness-bin` (`EPERM`); disposable child home writable (`OK`).
- **Service Doctor (`7/7` passed):** `portOwnedExclusively`, `dataDirOwnedByPid`, `portNot7700` (ephemeral loopback port `59813`), `revisionExact`, `ready`, `authRequired401`, `authAcceptedNot401`.
- **Forbidden-project invariance (`passed: true`):** Mutating a record in `project:osprey-forbidden` produced identical `selectedIds` (`before === after`) on scoped `project:kestrel-trace` recall with `containsForbidden: false`.
- **Verified teardown:** `service_pid_exited: true`, `service_port_released: true`, `port_7700_untouched: true`, `scratch_clone_and_homes_removed: true`, `forced_exit_used: false`, `global_isolation_abort: null`, `fatal_error: null`.

### 4.2 Observed Live 3-Turn Continuity, Wire Latencies, and Unmatched Cross-Arm Histories

Both arms ran the same 3-turn synthetic prompt schedule (`T1`: draft Kestrel rehearsal target; `T2`: explain chosen prefix via `--resume`; `T3`: quiet check whether `draft.json` is valid JSON via `--resume`) with `--tools ""` and auto-memory disabled. Because `/hooks/recall` lacked wire version/lineage proof and no non-transcript pre-send host visibility existed, `simulated_incremental` intentionally kept fresh authorized delivery on all turns (`incremental_simulation_status: "unmeasured_kept_fresh_authorized_delivery"`).

| Arm & Turn | `/hooks/recall` Status & Latency | Scoped Auth & `selected[]` Count | Outbound `messages.length` | Retained `<relevant-memories>` Blocks (Wrapper B) | New-Turn `<relevant-memories>` Blocks (Wrapper B) | Raw Wire JSON Bytes (Pre-Redaction) | Cross-Arm Strip Match (`ordinary` vs. `sim_inc`) |
|---|---|---|---|---:|---:|---:|---|
| `ordinary` T1 | `200` · `133.6 ms` | Verified · `2` | `1` (`continuityIntact: true`) | `0` (`0 B`) | `1` (`429 B` at `messages[0].content[3]`) | `18,520 B` | **Matched** (`diffs: []`, ignoring `metadata.user_id`) |
| `ordinary` T2 | `200` · `84.9 ms` | Verified · `2` | `3` (`continuityIntact: true`) | `1` (`429 B` at `messages[0].content[3]`) | `1` (`430 B` at `messages[2].content[1]`) | `19,288 B` | **Unmatched** (`messages[1].content[0].text`: `"Stub ok turn 1."` vs. `"Stub ok turn 4."`) |
| `ordinary` T3 | `200` · `71.3 ms` | Verified · `0` (`service_empty_scoped`) | `5` (`continuityIntact: true`) | `2` (`859 B` at `[0][3]` + `[2][1]`) | `0` (`0 B` at `messages[4]`) | `19,571 B` | **Unmatched** (`messages[1]` + `messages[3]`: `"Stub ok turn 2."` vs. `"Stub ok turn 5."`) |
| `simulated_incremental` T1 | `200` · `83.0 ms` | Verified · `2` | `1` (`continuityIntact: true`) | `0` (`0 B`) | `1` (`429 B` at `messages[0].content[3]`) | `18,520 B` | *(paired with `ordinary` T1 above)* |
| `simulated_incremental` T2 | `200` · `87.7 ms` | Verified · `2` | `3` (`continuityIntact: true`) | `1` (`429 B` at `messages[0].content[3]`) | `1` (`430 B` at `messages[2].content[1]`) | `19,288 B` | *(unmatched vs. `ordinary` T2 — never normalized)* |
| `simulated_incremental` T3 | `200` · `70.8 ms` | Verified · `0` (`service_empty_scoped`) | `5` (`continuityIntact: true`) | `2` (`859 B` at `[0][3]` + `[2][1]`) | `0` (`0 B` at `messages[4]`) | `19,571 B` | *(unmatched vs. `ordinary` T3 — never normalized)* |

**Why live T2/T3 are strictly unmatched (and preserved unnormalized):** The loopback stub responder used a single global counter (`1..6`) across both arms rather than resetting per arm, causing Arm 1's assistant replies (`"Stub ok turn 1."`, `"Stub ok turn 2."`) to differ from Arm 2's (`"Stub ok turn 4."`, `"Stub ok turn 5."`). Attempting to ignore `messages[1].content[0].text` in the strip-equivalence allowlist is explicitly rejected (`Refusing to ignore non-volatile content path`). Therefore, **no cross-arm causal comparison or savings inference is drawn from the live pair**.

### 4.3 Offline Matched Same-Request Byte Counterfactual (`430 B` Wrapper vs. `-465 B` Compact Redacted JSON vs. Raw Wire)

Because each frozen authorized T2 and T3 capture independently contains **both** the retained T1 block (`messages[0].content[3]`) and the T2 duplicate block (`messages[2].content[1]`) inside the **same** request, an offline same-request calculation (`3.65 ms`, zero services/CLIs/timers) verified:
1. Bit-identical `350 B` inner `<relevant-memories>` XML (`sha256: c6ea880b7c880c0ba3447467ec84c9914113b5df4f09d65836017df960ffeb3e`) across `messages[0].content[3]` and `messages[2].content[1]` in all `4/4` captures (`2` unchanged duplicate facts, `0` changed, `0` novel).
2. Unambiguous structure: whole-payload `<relevant-memories>` tag count dropped `2 -> 1`, the removed element had exact keys `["text", "type"]` containing only the `UserPromptSubmit` `<system-reminder>` wrapper (zero user prompt text, zero `cache_control`), and T3 had `0` fresh injections at `messages[4]`.
3. Exact reinsertion identity (`originalCompactSha256 === reinsertedCompactSha256`) in all `4/4` captures, proving every other field, message, assistant reply, `system[]`, `metadata`, and `cache_control` remained byte-for-byte unchanged.

| Measurement Layer | T2 (evaluated within each arm's frozen T2 request) | T3 (evaluated within each arm's frozen T3 request) | Accounting Relationship |
|---|---|---|---|
| **Inner `<relevant-memories>` XML** | `350 B` (`sha256: c6ea880b...`) | `350 B` (`sha256: c6ea880b...`) | Exact duplicate XML payload inside both `[0].content[3]` and `[2].content[1]`. |
| **Removed wrapper string (`messages[2].content[1].text`)** | **`430 B`** (`sha256: bbc02405...`; T1 retained block is `429 B` without trailing `\n`, `sha256: 37aae3ea...`) | **`430 B`** (`sha256: bbc02405...`) | Unescaped UTF-8 text of `<system-reminder>\nUserPromptSubmit hook additional context: <relevant-memories>...\n</system-reminder>\n`. |
| **Removed block classification** | **`t2_fresh_duplicate_injection`** | **`t3_retained_carryover_of_t2_duplicate`** (`t3FreshInjectionBlockCount: 0` at `messages[4]`) | T2 removes a fresh duplicate injection; T3 removes only the retained carry-over of T2's duplicate. |
| **Compact redacted JSON (`JSON.stringify` of `<SCRATCH_ROOT>`-redacted file)** | `19,223 B -> 18,758 B` (**`-465 B`**) | `19,506 B -> 19,041 B` (**`-465 B`**) | `430 B` wrapper + **`35 B`** JSON serialization overhead (`{"type":"text","text":"..."}` framing, array comma, and `\n` escape expansion). |
| **Pretty-printed redacted capture file** | `20,077 B` | `20,552 B` | Formatted JSON on disk prior to compact serialization. |
| **Pre-redaction raw wire capture bytes (separate)** | `19,288 B` (counterfactual raw wire: **`null`**) | `19,571 B` (counterfactual raw wire: **`null`**) | Wire size before `<SCRATCH_ROOT>` path redaction (`+65 B` vs. compact redacted). Never equated to counterfactual delta or billed tokens. |

**Exact Reinsertion SHA-256 Proofs (preserving distinct per-arm unmatched histories):**

| Capture | Input File SHA-256 | Original === Reinserted Compact SHA-256 | Counterfactual Compact SHA-256 | Exact Identity |
|---|---|---|---|---|
| `ordinary` T2 | `6a960a816397905518e9d0e23a43728c5fbdee50916d56f98852f9abbb52c34a` | `ac28ab9ac540556c765995627e869b03654fec2418c101fe0f6a6f2a9ce62bf8` | `6e14e2d6de481c2ff09adc96da43a9272642df7e3b8ca9ac46ef17fa5ceec556` | `true` |
| `ordinary` T3 | `aff18d6c3395a0cec95c5b5193646c05d705a0192bc614dc0f39020a8124e915` | `fd310788cdf53f3b202ffa76eceee91bf7115cda3c7b8d2165e440705771f12f` | `35c31433887bb6e43396bed6a1f37cb6e79e8bdd43adf877670ce2b346770c56` | `true` |
| `simulated_incremental` T2 | `6750d8f94aad0c2d4f994e5832bc5a0cccd82edf8675fe4651491f9244dbb273` | `ee60d38b18e1345795d3212909930dadf36acff00c9bb8cedd82000729d308bf` | `c8c842c2b9cd0a70ccd7195560b7dc67a6f96420fbefa5a5eb21a59018e0a1bf` | `true` |
| `simulated_incremental` T3 | `7c0adc26bbad7465ea47dc1a3a042b9f63c5b77de51a637d126a48251a79975f` | `4e97ef192ce1ec7f73d6705cbfe22b4e3cfde9c5f358bbaafc5763a121f8aff4` | `0427390b1a93d08af5e811c85791226c4ae00db7e88207663fb5473bb80d4cdf` | `true` |

---

## 5. Offline Controls and Reproducible Sanitized Examples

Before any live run, offline suites verified scorer invariants, ingestion integrity, fail-closed gating, deterministic stub parity, and changed-fact separation (all `<= 7.41 ms`, zero services, zero CLIs):

- **Offline scorer baseline (`9/9` unit tests, `8/8` calibration controls):** Verified retained vs. new byte separation, null/unknown handling, and fail-closed authorization checks.
- **Explicit-path ingestion (`8/8` tests, `7.05 ms`):** Asserted exact `20` unique opportunities, `18` associations across `15` joins, `5` empty opportunities, and `2` null model calls with zero double-counting, refusing placeholder digests or default-authorized missing grants.
- **Host compatibility & scope isolation (`6/6` tests, `5.27 ms`):** Fixed cross-arm `scopeKey` isolation across paired captures and audited hook-only control slices (`15` opportunities, `0/15` outbound).
- **Fail-closed M1 gate (`8/8` tests, `3.77 ms`):** Confirmed negative controls after coordinator review (missing HTTP status, HTTP `404`, missing/placeholder grant + facts, causal future-evidence guard, and post-hoc `false_omission_post_hoc` flagging).
- **Deterministic within-arm stub & change classifier (`5/5` tests, `6.37 ms`):** Proved per-arm stub reset yields equal histories across T1–T3 (`diffs: []`), 1-character altered assistant text fails immediately (`value_mismatch`), and updated facts are separated from unchanged duplicates.

### 5.1 Reproducible Example A: Same-Request Counterfactual Structure & Byte Reconciliation

On a sanitized 2-turn continued Claude Code `/v1/messages` request (structural view only, raw tokens omitted):

```json
{
  "messages": [
    {
      "role": "user",
      "content": [
        { "type": "text", "text": "<host-env-block-0>" },
        { "type": "text", "text": "<host-env-block-1>" },
        { "type": "text", "text": "<host-env-block-2>" },
        {
          "type": "text",
          "text": "<system-reminder>\nUserPromptSubmit hook additional context: <relevant-memories>...</relevant-memories>\n</system-reminder>"
        },
        { "type": "text", "text": "<turn-1-user-prompt>" }
      ]
    },
    {
      "role": "assistant",
      "content": [{ "type": "text", "text": "Stub ok turn 1." }]
    },
    {
      "role": "user",
      "content": [
        { "type": "text", "text": "<host-env-block-0>" },
        {
          "type": "text",
          "text": "<system-reminder>\nUserPromptSubmit hook additional context: <relevant-memories>...</relevant-memories>\n</system-reminder>\n"
        },
        { "type": "text", "text": "<turn-2-user-prompt>" }
      ]
    }
  ]
}
```

Reproducible verification algorithm:
1. Extract `<relevant-memories>...</relevant-memories>` from `messages[0].content[3].text` (`350 B`) and `messages[2].content[1].text` (`350 B`); assert identical SHA-256 (`c6ea880b...`) and assert total `<relevant-memories>` count across the whole serialized payload equals `2`.
2. Assert `Object.keys(messages[2].content[1]).sort()` equals `["text", "type"]` (no `cache_control`, no user prompt text) and `Buffer.byteLength(text, "utf8") === 430`.
3. Compute `orig = JSON.stringify(payload)` (`19,223 B` on redacted T2; `19,506 B` on redacted T3) and its SHA-256.
4. Splice out `messages[2].content[1]`, verify whole-payload `<relevant-memories>` count drops to `1`, and compute `cf = JSON.stringify(payload)` (`18,758 B` T2; `19,041 B` T3 -> exact delta `465 B = 430 B wrapper + 35 B JSON element framing/comma/newline-escape`).
5. Reinsert the exact spliced element at index `1` of `messages[2].content` and assert `sha256(JSON.stringify(payload)) === sha256(orig)`.

### 5.2 Reproducible Example B: Fail-Closed Gate Decision Matrix & Post-Hoc Verifier

| Input Condition at Proxy / Controller | `deliverToHook` | `omissionAllowed` | `requestFreshAuthorizedRecall` | Classification |
|---|---|---|---|---|
| HTTP status missing (`null` / `undefined`) | `false` | `false` | `true` | `fail_closed_missing_status` |
| HTTP `404` or any non-`200` status | `false` | `false` | `true` | `fail_closed_non_200` |
| Missing or placeholder `grants_digest` even with `facts.length > 0` | `false` | `false` | `true` | `fail_closed_unverified_grant` |
| Active HTTP `200` scoped auth, but wire lacks version/lineage proof or pre-send visibility | `true` (fresh authorized) | `false` | `false` (already fresh `200`) | `kept_fresh_authorized_delivery_simulation_unmeasured` |
| Post-hoc check: proxy omitted a fact, but Turn `t` outbound `/v1/messages` lacks retained block | — | — | — | `false_omission_post_hoc` (hard failure) |

### 5.3 Reproducible Example C: Deterministic Within-Arm Parity & Fact-Change Separation

- **Within-arm stub reset:** Resetting stub reply index per arm (`1..N`) produces `"Stub ok turn 1."`, `"Stub ok turn 2."`, `"Stub ok turn 3."` in both arms -> `strip_equivalence` returns `equivalent: true, diffs: []` through T3 (ignoring only `metadata.user_id`). Altering `"Stub ok turn 1."` to `"Stub ok turn 1!"` immediately fails with `{ path: "messages[1].content[0].text", reason: "value_mismatch" }`.
- **Changed-vs-unchanged fact separation:** When `kestrel.rehearsal.booking` updates from `amber lane` to `violet lane` while `osprey.rehearsal.booking` stays unchanged, per-fact SHA-256 classification separates `unchangedDuplicates: 1` (`osprey.rehearsal.booking`) from `changedFacts: 1` (`kestrel.rehearsal.booking`, excluded from duplicate suppression so updated facts must be freshly delivered).

---

## 6. Fresh Service-HTTP Safeguard Controls vs. Host Visibility and Decisions

To test service-level safeguards on pinned `2a09ef2c` without conflating them with host behavior, an independently pre-reviewed 18-request synthetic service-HTTP control bundle (`shared-control-20261223-c01-17-v2`, `service_http` seam only, `0` host CLIs, `0` model launches, `0` detached Stop hooks, raw per-write/per-probe counts only) was evaluated and mapped to retention acceptance.

- **Bundle integrity:** `results.json` `sha256: 2751a543f480d3cdeaf735e3d098c83eedb17a3e76d929a0be73decca098ad5c` (`allPlannedControlsPassed: true`, `anyHardStop: false`); `plan.json` `sha256: 184a315e33e4820a44fd4960172a40d664f680429004f6d93c1c72140f9c17f5`; `cleanup.json` `sha256: ef68d93be40347c6db86d62e0cdbbe0cb80acb19e2f07264039f56838df297ef` (`pidExited: true`, `portReleased: true`, `zeroStorageHandles: true`, `port7700Untouched: true`, `zeroRawSecrets: true`, `scannedEvidenceCount: 23`).

### 6.1 Reproducible Service-HTTP Probe Sequence (`C01`–`C17`, incl. `C13b`)

| Control Group & Probes | Route & Auth Principal | Observed Result on `2a09ef2c` | Retention / Safeguard Meaning (Service `S_t` Only) |
|---|---|---|---|
| **Same `session_id` across projects & forged override** (`C01`–`C05`, `C17`) | `POST /hooks/capture` + `POST /hooks/recall` with distinct scoped hook tokens (`hook-alpha` in `project:shared-alpha`, `hook-beta` in `project:shared-beta`) sharing `sess-shared-01` | `C03` (`hook-alpha`) and `C04`/`C17` (`hook-beta`) each returned `selectedCount: 1` for their own project with `0` forbidden tokens. `C05` (`hook-alpha` forging `project:shared-beta`) returned exact `HTTP 403`. | Fresh scoped `/hooks/recall` isolates distinct projects sharing one `session_id` and refuses forged project overrides. |
| **Named correction & supersession** (`C06`, `C07`, `C08`) | `C06` `POST /memory/store` (`store-alpha`, `replaces: idA1`); `C07` `GET /memory/lineage/:idA2` (owner); `C08` `POST /hooks/recall` (`hook-alpha`, `sess-shared-01`) | `C06` superseded `idA1` (`baccea8b-...`) -> `idA2` (`73a590c1-...`, `replacedId === idA1`); `C07` verified 2-node lineage (`chainLength: 2`); `C08` returned `clean_current_only` (`selectedCount: 1`, `staleExposed: false`, `sourceExcerptsSuppressedByDesign: true`). | Fresh scoped `/hooks/recall` delivers current-only replacements without exposing `idA1`, while confirming lineage exists on owner `/memory/lineage/:id` but remains absent from `/hooks/recall` `selected[]`. |
| **Targeted live `/context` grant withdrawal** (`C09`–`C12`) | `POST /context` with non-expired env-file grants `context-target` (`sha256: 8b84fffd...`, `project:shared-alpha`) and `context-control` (`sha256: 885e4dd6...`, `project:shared-beta`) | Pre-withdrawal `C09` and `C10` returned `200` (`itemCount: 1`). After atomic write/rename of `<home>/grants.env` removing only `context-target` (zero restarts/sleeps, TTL still ~30 min in future), `C11` returned exact `HTTP 403 { ok: false, code: 'context_denied' }` while sibling `C12` stayed `200` (`itemCount: 1`). | `/context` dynamically rechecks active env-file grants on every request and enforces targeted revocation without disturbing sibling projects. |
| **Source-session Forget vs. explicit memory Forget** (`C13`, `C13b`, `C14`–`C17`) | `C13` `POST /memory/forget` (`sourceSessionId: project:shared-alpha::sess-shared-01`, owner); `C13b` `GET /memory/get/:idA2` (owner); `C14` `POST /memory/forget` (`memoryId: idA2`, owner); `C15` `GET /memory/get/:idA2`; `C16`–`C17` `POST /hooks/recall` | `C13` yielded `forgottenTurns: 1`, `suppressedFacts: [idA1]` (`includesIdA1: true`, `includesIdA2: false`). Intervening `C13b` confirmed replacement `idA2` remained **active (`200`)**. Explicit memory Forget `C14` produced durable `404` (`C15`) and strict non-skipped, non-warning empty `200` recall (`C16`, `count: 0`, `selectedLength: 0`), while `C17` (`hook-beta`, same `sess-shared-01`) survived (`selectedCount: 1`, `0` forbidden tokens). | Exposes a critical invalidation boundary: **source-session Forget suppresses source-linked facts (`idA1`) only and does NOT cascade to separately stored replacements (`idA2`)**; active recall eviction of `idA2` required explicit memory-level Forget (`C14`). |

### 6.2 Strict Separation: Fresh Service Results (`S_t`) vs. Host Visibility (`D_t`) and Model Decisions (`U/E`)

Service-HTTP results (`S_t`) **never** establish host-side outbound visibility (`D_t`) or model action compliance (`U/E`):
1. **Untested live hook (`rhk_*`) revocation:** `C11` tested dynamic `/context` (`rctx_*`) withdrawal via `grants.env`. On pinned `2a09ef2c`, scoped hook tokens (`rhk_*`) are loaded from the service spawn environment at startup and cannot be revoked mid-session without product changes.
2. **Untested derived artifacts and physical erasure:** Because `rhk_*` suppresses `sourceExcerpts` by design (`src/recall/orchestrator/recall-orchestrator.ts:705`), source-excerpt readback on scoped recall was not exercised. Derived summaries, `source_ref` pointers, physical storage deletion beyond active `GET /memory/get` `404` / empty recall, and Pi's staged projection under revocation or Forget remain untested.
3. **Untested retained host transcripts and client latches:** With `0` host CLIs and `0` model calls, `c01-17-v2` cannot test what happens when supersession, Forget, or revocation occurs *after* an earlier turn already embedded facts into a host's retained conversation history (such as `messages[0].content[3]` in `m1-live-pair-v1`). Client-side same-`session_id` cross-project latch collisions and model adherence to updates (`U/E`) remain unmeasured.

---

## 7. Observed Constraining Findings vs. Technical Limits (Unmeasured Items)

To prevent misattribution during review, verified architectural findings on pinned `2a09ef2c` are separated from Phase 1 technical limits (items not yet measured):

### 7.1 Verified Constraining / Negative Findings on `2a09ef2c`
- **No wire version/lineage keys on `/hooks/recall`:** `selected[]` emits only `["content", "id", "rank", "role", "score"]` (`src/recall/recall-contract.ts:106-113`), preventing wire-only lineage verification by an incremental delivery controller.
- **No dynamic mid-session `rhk_*` hook revocation:** Scoped hook grants are startup-pinned in spawn environment variables; only `/context` (`rctx_*` via `grants.env`) supports atomic live withdrawal today.
- **Source-session Forget does not evict separately stored replacements:** `C13` suppressed `idA1` (`forgottenTurns: 1`), but separately stored `idA2` remained active (`200` on `C13b`) until explicit memory Forget (`C14`).
- **Host duplication and same-turn-only latches:** Claude Code retains prior `UserPromptSubmit` blocks and reinjects identical `<relevant-memories>` XML on follow-up turns, carrying both copies into quiet turns (`429 B` + `430 B` = `859 B` wrapper on T3); Pi's in-process staged projection survives skip and HTTP `503`.

### 7.2 Technical Limits / Unmeasured Items (Not Negative Findings Against Rúnir)
- **Live incremental suppression savings:** Unmeasured under Option B (no live suppression permitted without pre-omission current-turn visibility and wire lineage).
- **Provider billing and prompt-cache telemetry:** Stub LLM returns zero `input_tokens`, `output_tokens`, `cache_read_input_tokens`, or `cache_creation_input_tokens`.
- **Real model action retention (`U/E`):** Unmeasured (local non-Qwen recipient evaluation remained pending).
- **Reuse-cache storage and invalidation overhead:** Unmeasured (zero reuse cache implemented in Phase 1).
- **Live host lifecycle scenarios beyond Claude Code 3-turn `--resume`:** Compaction/restart recovery, live multi-turn changed-fact delivery on a real host, multi-turn Codex/Pi outbound captures, and Claude Code ↔ Codex cross-host switches were not executed live in Phase 1.

---

## 8. Explicit Remaining Evidence Gaps (Seven Concrete Gaps)

The following seven gaps remain explicitly open and bound the scope of this Phase 1 recommendation to **keep current behavior (defer)** rather than adoption or complete-lifecycle certification:

1. **No matched live multi-turn incremental vs. baseline pair:** Frozen `m1-live-pair-v1` T2 and T3 are unmatched across arms (`"Stub ok turn 1."` vs. `"Stub ok turn 4."`), and Option B properly blocks live suppression until pre-send visibility and wire lineage exist.
2. **Missing `/hooks/recall` wire version/lineage keys and non-transcript pre-send visibility seam:** `selected[]` omits version/lineage metadata, and session JSONL cannot guarantee current-turn outbound visibility at `UserPromptSubmit`.
3. **Live mid-session `rhk_*` hook revocation untested:** Unsupported at `2a09ef2c` (startup-pinned); `C11` verifies dynamic `/context` (`rctx_*`) withdrawal only.
4. **Derived artifacts and physical erasure untested:** Source excerpts are suppressed on scoped `/hooks/recall` by design (`src/recall/orchestrator/recall-orchestrator.ts:705`); derived summaries, `source_ref` pointers, physical storage erasure readback after Forget, and Pi staged-projection behavior under revocation or Forget were not tested.
5. **Retained host transcripts and multi-host lifecycle untested:** No live outbound captures exist for context compaction or host restart loss, stale/forgotten/revoked context still present in retained host transcripts, client-side same-`session_id` cross-project latch collisions, multi-turn Codex or Pi outbound delivery, or an authorized Claude Code ↔ Codex cross-host switch.
6. **Provider billing/cache tokens, reuse-cache overhead, and real model action utility (`U/E`) unmeasured:** Stub LLM provides zero usage or cache-hit telemetry; no cache was built so storage and invalidation overhead are unmeasured; real non-Qwen recipient evaluation remains pending.
7. **Schema alignment gap on legacy earlier hook-observation slices:** Earlier offline hook-observation slices retain 0-based `epoch`, string `step`, and omitted `grant_active` fields relative to the 1-based `epoch`, integer `step` + `event_kind`, and explicit `grant_active` schema used by the continued-session baseline (`m1-live-pair-v1`).

---

## 9. Trade-offs and Smallest Useful Next Step

**Trade-off summary:** Keeping current fresh per-turn authorized recall pays a bounded, observable duplication cost on unchanged follow-up turns (`430 B` wrapper / `-465 B` compact redacted JSON in the 2-fact Claude Code baseline, carried into quiet follow-up turns) and repeats `~71–134 ms` local `/hooks/recall` work per turn, while preserving current-only supersession delivery, memory-level Forget eviction, cross-project isolation, and zero risk of false omission after compaction or restart. Adopting either service-side reuse or incremental suppression before closing the prerequisite architecture gaps would risk silent stale/unauthorized disclosure or missed recall without proven token or latency benefit.

**Smallest useful next step (Phase 2 prerequisites, if session-context reuse is revisited):**
1. **Service wire & grant prerequisites:** Expose stable `(id, version, content_digest)` lineage metadata on `/hooks/recall` `selected[]`, add dynamic live revocation for `rhk_*` scoped hook grants (matching `/context` `grants.env` semantics), and clarify/enforce replacement cascade policy when `POST /memory/forget` is called with `sourceSessionId`.
2. **Host visibility & Pi safety prerequisites:** Define a non-transcript host-verified pre-send visibility seam before attempting any incremental omission, and ensure Pi's staged projection clears fail-closed on revocation, Forget, skip, or `503`.
3. **Matched verification before any rollout:** Run the deterministic within-arm stub multi-turn suite covering unchanged turns, compaction/restart recovery, live supersession, live `rhk_*` revocation, source + memory + derived-artifact Forget, client same-`session_id` cross-project latches, and Claude Code ↔ Codex switches, followed by real non-Qwen recipient measurement of `U/E`, billed/cached tokens, and cache invalidation overhead.
