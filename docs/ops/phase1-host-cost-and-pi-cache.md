# Marginal host cost and Pi prompt cache effects (Phase 1 research record)

Sanitized, self-contained Phase 1 research record for the marginal host cost,
warm-up-matched host-call comparison, direct isolated hook latency
decomposition, and Pi prompt-placement counterfactual contract in the Rúnir
turn-by-turn retrieval baseline.

- **Product revision (pinned, unchanged):** `2a09ef2c90e862ea56004ffcc8de5c661a6936af`
- **Runtime pin:** Node `v26.15.1` (`arm64`), local embedder `ollama:nomic-embed-text:v1.5` (real local embeddings on all live isolated slices; zero fake embeddings, zero paid inference, zero Qwen).
- **Primary-checkout evidence root (gitignored per `.gitignore:19`):**
  `.styrir/runs/<cost-contract>/` (literal tracker IDs `<cost-contract>`,
  `<observation-contract>`, `<retention-contract>`, `<labels-contract>`, and
  `<predecessor-contract>` are omitted from both filename and body text to
  comply with the tracked-document boundary in
  `src/__tests__/repository-artifact-boundary.test.ts`). Because `/.styrir/` is
  gitignored, all local run artifacts (`7` manifests + indexed files + `10`
  preserved pre-launch abort files across accepted slices `offline-cost-v2`,
  `live-latency-8b-v3` offline TDD + `live-latency-8b-v4` live run, and
  `claude-warm-matched-8c-v1`, plus historical slices `offline-cost-v1`,
  `live-latency-8b-v1`, `live-latency-8b-v2-prep`, `live-latency-8b-v2`, and
  the `live-latency-8b-v3` fail-closed queue-gate abort) and the read-only brief
  and independent peer-review documents reside only in the primary checkout and
  are absent from fresh detached worktrees.
- **Public source seams verified at `2a09ef2c` (`0` product edits, `0` shipped prompt moves):**
  - Pi system-prompt prepend & staged compaction projection: `plugins/runir-pi/extensions/runir-memory.ts:1737,1741-1742,1745,1756,1770,1786,1822,1825,1842` (`takeStagedProjection` at `:1737`, `stagedResult` prepending `${staged}\n\n${base}` at `:1741-1742`, recall prepend `${prepend}\n\n${event.systemPrompt}` at `:1825`, and all **6** negative-exit returns preserving `stagedResult`: no-token `:1745`, client-skip `:1756`, already-injected `:1770`, same-turn dedup `:1786`, empty-recall `:1822`, and recall-error `:1842`; verified by static UTF-8 read only, `pi_runtime_loaded: false`, `pi_cli_launched: false`).
  - Claude shell hook: `plugins/runir-claudecode/hooks/runir-recall.sh`, `plugins/runir-claudecode/hooks/lib/http.sh`, `plugins/runir-claudecode/hooks/lib/state.sh`, `plugins/runir-claudecode/hooks/runir_git_root.py` (no pre-HTTP ack filter; forwards `"ok"` to `/hooks/recall`).
  - Claude HTTP hook route: `src/app/routes/claude-http-hook.ts:212` (mounted before the Hono URL logger middleware, so `/hooks/claude/user-prompt-submit` emits standalone `memory-hybrid` lines without Hono HTTP request-duration log lines).
  - Codex prompt hook: `plugins/runir-codex/hooks/runir_user_prompt.py` and `plugins/runir-codex/hooks/recall_filter.py` (client pre-HTTP skip on `"ok"` with `0` HTTP requests).
  - Service timing boundary: `src/recall/orchestrator/recall-orchestrator.ts:1340-1348` (excludes host startup, hook subprocess overhead, and downstream model calls).
- **Accepted evidence slices (all independently reviewed BEFORE execution; earlier slices retained strictly as history):**
  1. **Slice 8A-v2 (`offline-cost-v2`):** Offline retained-vs-new UTF-8 byte accounting, per-run frozen timing (zero cross-run latency pooling, zero unmeasured internal-stage attribution), Pi static contract (`6/6` negative exits), and 6-turn Pi prefix-vs-suffix placement counterfactual (including Turn 6 simultaneous `staged + active recall` on a `14,798 B` synthetic proxy prompt labeled `claude_scale_synthetic_proxy_not_measured_pi_prompt`).
  2. **Slice 8B-v3 offline TDD (`live-latency-8b-v3` RED/GREEN) + Slice 8B-v4 live run (`live-latency-8b-v4`):** Direct isolated hook latency decomposition across `claude_shell`, `claude_http`, and `codex_hook` (`0` host CLIs), separated strictly by warmth (`first_call` vs. `warm`), with self-contained `ISO-01` (`401`) control, `PRE-01` active scope gate, byte-identical `ISO-04` forbidden-project invariance, and verified pre-launch queue gate.
  3. **Slice 8C-Min (`claude-warm-matched-8c-v1`):** Warm-up-matched, order-balanced Claude Code (`2.1.357`) host-call comparison covering active ordinary vs. withheld pairs plus two separate silent baselines (unrelated and `"ok"`), holding empty compaction projection (`none`, `0 B`), evidence, and unmodified `[UNTRUSTED DATA]` framing fixed under a single-run excluded warm-up protocol.
- **Strictly unmeasured (`null` / not exercised):** **Provider-billed tokens, `cache_read_input_tokens`, `cache_creation_input_tokens`, USD cost, net token/turn savings, causal cache savings, task-correctness delta, `Δcost / Δsuccess`, live Pi/Codex CLI outbound calls, native Claude CLI HTTP-hook transport, `claude_http` host-CLI local overhead (`hookLocalOverheadMs: null`), `claude_http` Hono HTTP duration (`serviceHttpMs: null`), and live exercise of revocation/`Forget` are strictly unmeasured.** Session reuse latency remains owned by `<retention-contract>`.

---

## 1. Governance, independent pre-test review chronology, and budget freeze

### 1.1 Addressing both prior independent Verk review rejections (no backdating)

- **First independent Verk review rejection (`2026-12-23T16:13:23Z`):** Rejected the initial record (`e87596b6`) for lacking pre-test independent review, lacking warm-up-matched host calls, using a tracker ID in the filename, and four precision nits. Repaired by preparing and independently reviewing Slice 8C-Min (`16:23Z`) and renaming to the tracker-free path `docs/ops/phase1-host-cost-and-pi-cache.md` (`a2d9d9c3`).
- **Second independent Verk review rejection (`2026-12-23T16:39:29Z`):** Verified Slice 8C-Min's quantitative math (`PAIR-A/B` deltas, `p50/p95`), Pi line citations, and unmeasured boundaries, but rejected `a2d9d9c3` on one blocking finding and four nits:
  - **Blocking finding:** Independent review before tests was shown only for Slice 8C-Min; earlier slices `8A` (`offline-cost-v1`) and `8B` (`live-latency-8b-v1`/`v2`) ran without pre-test independent review yet alone supported prefix-vs-later placement, multi-turn retained-vs-new bytes, and 3-path direct-hook latency. It also asked what made the `16:23Z` coordinator review independent.
  - **Repair applied here:** Every clause previously supported by unreviewed `8A`/`8B` was re-engineered in fresh directories (`offline-cost-v2/`, `live-latency-8b-v3/`, `live-latency-8b-v4/`), submitted to a **dedicated read-only independent peer reviewer** (distinct from both the harness author and the coordinator, operating with zero writes, zero leases, zero votes, and zero executions), revised to resolve all `9` peer-review conditions plus `2` queue-gate preflight checks, **explicitly approved with pinned SHA-256 digests strictly BEFORE any test or live execution**, and executed once unchanged. All earlier unreviewed runs (`offline-cost-v1`, `live-latency-8b-v1`, `live-latency-8b-v2-prep`, `live-latency-8b-v2`) and the fail-closed `live-latency-8b-v3` pre-launch abort are preserved **strictly as historical audit trail only** and are **not** relied upon to satisfy any acceptance clause.
  - **Four nits resolved explicitly:**
    1. *Tracker-ID leak in filename:* Accepted `offline-cost-v2` writes tracker-free `evidence/05-cost-ledger.json`; historical `offline-cost-v1` reference in §8.5 is redacted to `05-<cost-contract>-cost-ledger.json`. Zero literal tracker IDs (with or without hyphen) appear in this document.
    2. *Incomplete Pi negative-exit list:* All **6** exact return lines preserving `stagedResult` (`:1745`, `:1756`, `:1770`, `:1786`, `:1822`, `:1842`) are verified by `T8` in `offline-cost-v2` and listed explicitly in §4.2.
    3. *Distinguishing stub-usage vs. refusal-to-divide guards:* Stub-usage rejection is enforced by `T1_stub_billing_and_causal_savings_blocked` (`offline-cost-v2`) and `N7` (`claude-warm-matched-8c-v1`, zero billing or stage attribution); refusal-to-divide / positive-gain-only (`Δcost / Δsuccess`) is enforced by `T4_net_savings_round6_zero_negative_and_positive_gain_guard` (`offline-cost-v2`).
    4. *Clarifying `cleanup.json` timestamps:* In `claude-warm-matched-8c-v1/cleanup.json`, `at_utc: 16:29:21.569Z` records teardown completion at the **end** of the `67,939 ms` live run (`~16:28:13.6Z → 16:29:21.569Z`, strictly after `16:27:42Z` Seatbelt preflight, followed by `summary.md`/`manifest.json` at `16:30:25Z`; historical `live-latency-8b-v2/cleanup.json` used the same end-of-run `at_utc` convention). Accepted `offline-cost-v2/cleanup.json` and `live-latency-8b-v4/cleanup.json` explicitly record both `started_at_utc` and `finished_at_utc`.

### 1.2 Independent review roles and provenance (no backdating)

Four distinct review gates govern this work:

1. **Pre-assignment independent scope challenge (`.styrir/brief/turn-by-turn/assignments.md`, *Verification and assignment limits*):** Corrected six baseline assumptions before Phase 1 contracts were filed (*"scope decisions; not implementation review"*).
2. **Operator five-seam approval (`2026-12-23T13:54:33.401Z`):** Explicit operator `"Yes"` to *"Do you approve these five test seams?"* (1. plugin hooks, 2. service HTTP, 3. outbound model requests, 4. agent actions, 5. offline conversation labels), logged in `.styrir/brief/turn-by-turn/coordination.md` and durable Verk notes on `<labels-contract>` and `<cost-contract>`.
3. **Independent pre-test scope review of Slice 8C-Min (`2026-12-23T16:23Z`, `.styrir/brief/turn-by-turn/coordination.md`):** Conducted by a separate coordinator session that authored zero Slice 8C code, scripts, or tests, reviewing the author's read-only repair proposal strictly before `claude-warm-matched-8c-v1/plan.json` (`16:24:18Z`), TDD RED (`16:25:19Z`), TDD GREEN (`16:27:41Z`), Seatbelt preflight (`16:27:42Z`), and live run (`~16:28:13.6Z → 16:29:21.569Z`). Does not retroactively cover earlier slices.
4. **Dedicated read-only independent peer reviews of Slices 8A-v2, 8B-v3, and 8B-v4 (`16:48:04Z`–`17:32:51Z`):** Conducted by an independent read-only peer reviewer (neither author nor coordinator; zero writes/leases/votes/executions), issuing four signed primary-checkout review reports with pinned SHA-256 verification strictly before each accepted execution:
   - `.styrir/brief/turn-by-turn/cost-peer-review-1987.md` (`2026-12-23T16:48:04Z`, `sha256: 1ca897f6eb174e7fa668d127affe64a2c3aef98f6e8c59b281ebdfeab30a22ae`): conditional approval requiring `9` concrete fixes (`#1–#4` for 8A-v2, `#5–#9` for 8B-v3).
   - `.styrir/brief/turn-by-turn/cost-peer-recheck-1987.md` (`2026-12-23T17:03:44Z`, `sha256: e7c3476396d58ca1bf2fc1209326fb92830aeb85bbbf23ec2251a3ea9079502b`): **APPROVED `offline-cost-v2/` as frozen (`4/4` conditions met, `0` blockers)**; cleared `4/4` `live-latency-8b-v3/` scorer/test/process-group scripts (`0` blockers) and placed a targeted hold on `runExclusiveSlotQueueGate()`.
   - `.styrir/brief/turn-by-turn/cost-gate-final-1987.md` (`2026-12-23T17:17:53Z`, `sha256: 98767690232c7dd415793efe9d1ae190b6e4c70a37cdb43b7890c73ec0175866`): **APPROVED both frozen `live-latency-8b-v3/` offline TDD tests AND frozen live execution (`0` blockers)** with all `6/6` SHA-256 hashes pinned before execution.
   - `.styrir/brief/turn-by-turn/cost-v4-peer.md` (`2026-12-23T17:32:51Z`, `sha256: ee97f6488187b448a4d40759589c674e11e699e60ece38e55c29bbe20fac3a78`): **APPROVED one live run of `live-latency-8b-v4/run-live-latency-8b-v4.mjs` (`0` blockers)** after the narrow PID-only macOS BSD `pgrep -af` fix, explicitly authorizing reuse of the byte-identical passing `live-latency-8b-v3` offline TDD checks (`01-tdd-red.log`, `02-tdd-green.log`) with all `6/6` SHA-256 hashes pinned before execution.

### 1.3 Verifiable chronology of accepted slices (pinned review BEFORE every execution)

| UTC timestamp | Stage / Artifact | Role & Verified SHA-256 |
|---|---|---|
| `2026-12-23T13:54:33.401Z` | Operator five-seam approval | Explicit `"Yes"` before any Phase 1 harness/test (`coordination.md` + durable Verk notes). |
| `2026-12-23T16:23Z` | **Pre-test review (8C-Min)** · `coordination.md` | Separate coordinator session approved 8C-Min plan, negative controls, warm-up protocol, silent baselines, budgets & tracker-free path before tests (`3cf31986...`). |
| `2026-12-23T16:24:18Z` | `claude-warm-matched-8c-v1/plan.json` | Frozen 8C-Min order & budget (`1` service, `19/22` reqs, `9/9` CLIs `<=45s`, `<=10 min`, `0` retries; `cda4515f...`). |
| `2026-12-23T16:25:19Z` | `claude-warm-matched-8c-v1/evidence/01-tdd-red.log` | 8C-Min TDD RED (`0/8`, `86.97 ms` total / `6.92 ms` suite; `c596f454...`). |
| `2026-12-23T16:27:41Z` | `claude-warm-matched-8c-v1/evidence/02-tdd-green.log` | 8C-Min TDD GREEN (`8/8`, `88.96 ms` total / `6.18 ms` suite; `e5344d56...`). |
| `2026-12-23T16:27:42Z` | `claude-warm-matched-8c-v1/evidence/03-sandbox-preflight.json` | Seatbelt OS preflight (`10/10`, `954.8 ms`, combined offline `1,130.7 ms << 15s`; `ac05b903...`). |
| `~16:28:13.6Z → 16:29:21.569Z` | `claude-warm-matched-8c-v1/{04-results, cleanup.json}` | **Accepted 8C-Min live run** (`67,939 ms`, `9/9` CLIs, `19/22` reqs, `0` retries, teardown `at_utc: 16:29:21.569Z`; `manifest.json` at `16:30:25Z`, `c2f28877...`). |
| `2026-12-23T16:48:04Z` | **Peer review (8A/8B)** · `cost-peer-review-1987.md` | Dedicated read-only peer reviewer required `9` fixes before fresh 8A/8B runs (`1ca897f6...`). |
| `2026-12-23T16:51:24Z` | `offline-cost-v2/{plan.json, 4 scripts}` | Frozen 8A-v2 plan (`79f03545...`), RED stub (`77b12ef3...`), scorer (`b4f97284...`), tests (`fb42a328...`), runner (`090d087b...`) written before execution. |
| `2026-12-23T16:53:42Z` | `live-latency-8b-v3/{4 scorer/test/pg scripts}` | Frozen 8B-v3 `process-group.mjs` (`b0682a9f...`), RED stub (`0554af75...`), scorer (`32432d62...`), tests (`4f76745b...`) — later reused byte-identically in 8B-v4. |
| `2026-12-23T17:03:44Z` | **Pre-test approval (8A-v2)** · `cost-peer-recheck-1987.md` | **APPROVED `offline-cost-v2/` as frozen (`4/4`, `0` blockers)** and cleared `4/4` 8B-v3 scorer/test scripts (`e7c34763...`). |
| `2026-12-23T17:04:51Z` | `offline-cost-v2/{01-red, 02-green, 03–06, cleanup.json}` | **Accepted 8A-v2 execution (unchanged frozen files):** RED `0/8` (`3.662 ms`) → GREEN `8/8` (`4.976 ms`) → audit (`17.221 ms`, combined `25.859 ms`, `17/17` inputs); `manifest.json` at `17:08:15Z` (`ca2f0c2e...`). |
| `2026-12-23T17:07:06Z–17:08:28Z` | `live-latency-8b-v3/{run-live-latency-8b-v3.mjs, plan.json}` | Queue-gate blocker repaired (`3e9588db...`) and runner pin refreshed in `plan.json` (`cbbb39c5...`) before any 8B-v3 execution. |
| `2026-12-23T17:17:53Z` | **Pre-test approval (8B-v3 TDD & live)** · `cost-gate-final-1987.md` | **APPROVED frozen 8B-v3 offline TDD AND live runner (`0` blockers)** with all `6/6` hashes pinned (`98767690...`). |
| `2026-12-23T17:18:47Z` | `live-latency-8b-v3/evidence/{01-tdd-red.log, 02-tdd-green.log}` | **Accepted 8B-v3 offline TDD (reused byte-identically by 8B-v4):** RED `0/10` (`1.805 ms`, `67baf3c3...`) → GREEN `10/10` (`1.967 ms`, combined `3.772 ms`, `e5b4ad5b...`). |
| `2026-12-23T17:19:00Z` | `live-latency-8b-v3/{queue-gate-check.json, 04-live-run.log}` | *Historical fail-closed abort:* pre-launch queue gate aborted (`0` services, `0/24` reqs, `0` retries) because macOS BSD `pgrep -af` prints bare own PIDs (`58618`, `58620`) without trailing space (`f027f017...`, `ac50ec65...`). |
| `2026-12-23T17:24:18Z–17:24:42Z` | `live-latency-8b-v4/{run-live-latency-8b-v4.mjs, plan.json}` | Narrow PID-only `/^[1-9]\d*$/` fix (`a6481f37...`) + refreshed `plan.json` (`627afae3...`); `4/4` approved 8B-v3 scorer/test/pg scripts copied byte-identically; `0` executions. |
| `2026-12-23T17:32:51Z` | **Pre-test approval (8B-v4 live)** · `cost-v4-peer.md` | **APPROVED one live run of `live-latency-8b-v4/run-live-latency-8b-v4.mjs` (`0` blockers)** reusing byte-identical passing 8B-v3 TDD checks (`ee97f648...`). |
| `17:33:39.951Z → 17:34:33.286Z` | `live-latency-8b-v4/{queue-gate, 03-results, 04-log, cleanup}` | **Accepted 8B-v4 live run:** `53,335 ms`, `22/24` reqs, `0` retries, queue gate `passed=true`, Doctor `7/7`, `PRE-01`/`ISO-01`/`ISO-04` passed, `12/12` matched, `6/6` active hits, `forced_exit_used=false`; `manifest.json` at `17:35:39Z` (`59a5a3ab...`). |

*Historical unreviewed slices preserved strictly as history (not relied upon for acceptance):* `offline-cost-v1` (`15:35:29Z–15:37:48Z`, `manifest` `0617d1e8...`), `live-latency-8b-v1` (`15:44:57Z–15:49:38Z`, `26/30` reqs, preserved `projectId` plant defect, `manifest` `5f7747e4...`), `live-latency-8b-v2-prep` (`15:54:17Z–15:56:51Z`, `manifest` `dd5878db...`), and `live-latency-8b-v2` (`15:59:22Z–16:00:00Z`, `21/24` reqs, `manifest` `b69c0c0a...`).

### 1.4 Frozen budgets vs. actual consumption (accepted slices)

| Accepted slice | Isolated services (actual / cap) | Synthetic service reqs excl. `/ready` & Doctor | Host CLIs (actual / cap) | Offline / wall time (actual / cap) | Retries | Pi or Codex CLI / Paid inference / Product edits / Suite additions |
|---|---:|---:|---:|---|---:|---|
| **8A-v2 · `offline-cost-v2`** | `0 / 0` | `0 / 0` | `0 / 0` | `3.662` + `4.976` + `17.221` = **`25.859 ms`** (`<=5s` each, `<=15s` comb.) | `0` | `0 / 0 / 0 / 0` |
| **8B-v3 TDD + 8B-v4 live** | `1 / 1` (port `63755`, Doctor `7/7`) | **`22 / 24`** (planned `22`) | `0 / 0` | Reused 8B-v3 TDD `1.805` + `1.967` = **`3.772 ms`**; live **`53,335 ms / 600,000 ms`** | `0` | `0 / 0 / 0 / 0` |
| **8C-Min · `claude-warm-matched-8c-v1`** | `1 / 1` (port `57738`, Doctor `7/7`) | **`19 / 22`** (planned `19`) | **`9 / 9`** (`<=45s`/CLI, `--tools ""`) | Offline `86.97` + `88.96` + `954.8` = **`1,130.7 ms`** (`<=15s`); live **`67,939 ms / 600,000 ms`** | `0` | `0 / 0 / 0 / 0` |

---

## 2. Live acceptance mapping, evidence boundaries, and measurement limits

| Contract acceptance requirement | Status in Phase 1 | Accepted evidence & explicit limit |
|---|---|---|
| Verify `Pi:1825` prepends evidence (and staged compaction at `:1741-1742`) | **Measured (static UTF-8 contract)** | **8A-v2** (`04-pi-placement-counterfactual.json`, `T8`): verified at `2a09ef2c` (`sha256: 71fa9ed6...`, `pi_runtime_loaded: false`) with all **6** exact negative-exit returns preserving `stagedResult` (`:1745`, `:1756`, `:1770`, `:1786`, `:1822`, `:1842`). |
| Treat diagnostic usage as synthetic (no stub billing/savings inference) | **Enforced & verified** | Stub usage `{input_tokens: 10, output_tokens: 4}` and non-billed `chars/4` estimates are rejected by **`T1`** (`offline-cost-v2`) and **`N7`** (`claude-warm-matched-8c-v1`); zero billing or savings claims made. |
| Compare matched host calls including silence, holding projection, evidence, trust framing & warm-up fixed | **Measured on Claude Code (`2.1.357`) under 8C-Min; Pi projection replay offline only; partial across hosts** | **8C-Min** compares `2` order-balanced warm active Claude CLI pairs (`PAIR-A/B`, `+463 B` wire / `+429 B` memory, identical `system[]`, unmodified `[UNTRUSTED DATA]` framing, fixed empty projection `none`/`0 B`, `stripEquivalent: true`) plus `2` separate warm silent baselines (`PAIR-C` unrelated, `PAIR-D` `"ok"`, never credited as withholding) after `1` excluded warm-up (`WARMUP-01`). **Limits:** One warm-up fixes the protocol but cannot guarantee identical cache state; Claude Code has no staged compaction projection (Pi staged projection is held fixed only in 8A-v2 offline replay); Codex/Pi CLI and native Claude HTTP-hook CLI are unmeasured. |
| Compare prefix vs. later placement in isolated replay only; no shipped prompt move | **Measured (offline static replay only)** | **8A-v2** (`04-pi-placement-counterfactual.json`, `T5`): 6-turn replay including Turn 6 simultaneous `staged + active recall` (`1/6` byte-0 base / `0 B` min LCP on prefix vs. `6/6` byte-0 base / `14,798 B` min LCP on suffix `[base, staged?, prepend?]`); `0` product changes. |
| Separate hook & service `p50`/`p95` | **Measured (sample-scoped)** | Separated in **8C-Min** (`n = 8` warm Claude CLI calls), **8B-v4** (`n = 4`/path direct isolated hooks, strictly separated into `first_call` vs. `warm`), and per-run **8A-v2** (`crossRunLatencyPoolingPerformed: false`). `claude_http` `serviceHttpMs: null` (`unlogged_before_hono_logger`) and `hookLocalOverheadMs: null` (`unmeasured_direct_http_route_no_host_cli`). |
| Separate retained vs. new tokens/bytes | **Measured in exact UTF-8 bytes + non-billed `chars/4` estimates; billed tokens `null`** | **8A-v2** (`m1-live-pair-v1`, 3 turns): `1,288 B` retained (`60.0%`, `3` block-calls, `rough_chars_div_4_non_billed_estimate = 321`) vs. `859 B` new (`40.0%`, `2` blocks, non-billed est `214`) = `2,147 B` total; T3 silent turn carries `859 B` retained + `0 B` new. **8C-Min** single-turn pairs: `0 B` retained, `429 B` new (non-billed est `107`) on active ordinary arms. |
| Actual `cache_read_input_tokens`, uncached input, task correctness, total USD cost, net savings & `Δcost / Δsuccess` | **Unmeasured (`null`)** | Blocked by Phase 1 zero-paid-inference and stub-LLM boundaries; refusal-to-divide / positive-gain-only guard **`T4`** (`offline-cost-v2`, `round6` precision) verified offline (`additionalSuccesses <= 0`, negative `-1`, and unmeasured all return `null`; only positive gain divides). |
| Leave reuse latency to `<retention-contract>` | **Respected** | `m1-live-pair-v1` read strictly offline in 8A-v2 as byte-accounting and non-reuse context only (`crossRunLatencyPoolingPerformed: false`); reuse latency stays owned by `<retention-contract>`. |
| Preserve grants, revocation, `Forget`; report revision, failures & limits; zero suite growth | **Preserved (`0` product edits); grants exercised; revocation & `Forget` NOT exercised** | **8B-v4** exercised self-contained `ISO-01` (`401` excluded from silence/timing) and byte-identical `ISO-04` (`valid_invariant`); **8C-Min** also exercised `PRE-01` and `ISO-04`. **Revocation and `Forget` were preserved via `0` product edits and were NOT exercised.** Historical 8B-v1 plant failure and 8B-v3 queue-gate abort preserved honestly; `0` suite cases/processes/timers added. |
| Before new tests confirm seams with operator and resolve budgets and independent review; freeze separate run limits before trials | **Met for all 3 accepted evidence slices (8A-v2, 8B-v3/v4, 8C-Min)** | Operator 5-seam approval `13:54:33.401Z`; pre-assignment scope challenge (`assignments.md`); independent pre-test coordinator review (`16:23Z` for 8C-Min); dedicated read-only independent peer reviews (`16:48Z`, `17:03Z`, `17:17Z`, `17:32Z`) with pinned SHA-256 hashes before every 8A-v2, 8B-v3 TDD, and 8B-v4 live execution. |

### 2.1 Explicit statistical, quantization, warmth, and direct-HTTP measurement limits

- **Tiny sample sizes & no population claims (`populationClaimAllowed: false`):**
  Every latency summary comes from tiny, fixed-order synthetic samples on one
  idle `arm64` macOS workstation: `n = 8` warm scored calls in 8C-Min (`n = 2`
  per subgroup), `n = 4`/path in 8B-v4 (`n = 1` `first_call` active hit, `n = 1`
  `warm` active hit, `n = 1` `warm` ack, `n = 1` `warm` unrelated; `n = 3` warm
  combined), and per-run frozen samples (`n = 2` in `claude-pair-v2`, `n = 6` in
  `m1-live-pair-v1`) in 8A-v2. Combined cold+warm summaries are descriptive only
  and **never** reported as warm active-hit `p50`; every raw per-invocation
  measurement is tabulated verbatim.
- **Hono `1 ms` integer quantization:** The Hono URL logger rounds `/hooks/recall`
  durations to `1 ms` integers (`0 ms` means `< 1 ms`), so derived
  `proxyRttOverheadMs = wireRttMs − serviceHttpMs` carries `±1 ms` quantization
  error.
- **Direct HTTP route measurement limits (`claude_http`):**
  1. `hookLocalOverheadMs` is strictly **`null` (`unmeasured_direct_http_route_no_host_cli`)** — calling `/hooks/claude/user-prompt-submit` directly from Node measures no host-CLI dispatch overhead and is never reported as `0 ms` measured local overhead.
  2. `serviceHttpMs` and `serviceNonRetrievalMs` are strictly **`null` (`unlogged_before_hono_logger`)** because `src/app/routes/claude-http-hook.ts:212` mounts before the Hono URL logger; only harmonized loopback-proxy `wireRttMs` and exclusive per-probe cursor `hybridTotalMs` are measured.
- **Zero unmeasured internal-stage attribution & zero cross-run pooling:**
  `serviceNonRetrievalMs = serviceHttpMs − serviceHybridRetrievalMs` is labeled
  strictly `unattributed_residual_service_http_minus_hybrid` (no guesses about
  embedding vs. rerank vs. I/O shares), and distinct runs are never pooled into
  a single latency distribution.
- **Warm-up protocol limit (`identicalCacheStateGuaranteed: false`):** A single
  excluded warm-up in 8C-Min fixes the protocol and separates cold startup
  (`3,230 ms`) from warm calls (`1,515–1,700 ms`) but cannot guarantee identical
  OS page-cache, Ollama embedder, or service state across invocations.
- **Unchanged 8B-v3 scorer & schema keys in 8B-v4:** `live-latency-8b-v4/plan.json`
  intentionally retains the `live_8b_v3_budgets` and `frozen_v3_probe_order`
  JSON keys so the four already-approved `live-latency-8b-v3` scorer/test files
  (`latency-8b-v3-scorer.mjs`, `latency-8b-v3-scorer.red.mjs`,
  `latency-8b-v3-scorer.test.mjs`, `process-group.mjs`) remained byte-for-bit
  identical without altering approved test code (`cost-v4-peer.md`).

---

## 3. Accepted Slice 8C-Min: Warm-up-matched Claude Code host-call comparison (`claude-warm-matched-8c-v1`)

Executed once after independent pre-test coordinator scope review (`16:23Z`),
frozen `plan.json` (`16:24:18Z`), offline negative-control TDD (`N1–N8`: `0/8`
RED `86.97 ms` → `8/8` GREEN `88.96 ms`), and macOS Seatbelt OS preflight
(`10/10` checks in `954.8 ms`, read-only Apple-signed `/usr/bin/mktemp` shim,
unwritable `harness-bin` `EPERM`, loopback allowlist; combined offline
`1,130.7 ms`).

- **Live controls verified:** `1/1` clean `2a09ef2c` service (port `57738`,
  Doctor `7/7`, real local Ollama `nomic-embed-text:v1.5`), `19/22` synthetic
  requests, `9/9` sandboxed Claude Code (`2.1.357`) CLI launches (`--tools ""`,
  wiped identical anonymous home before every call, `autoMemoryEnabled: false`,
  `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`, constant deterministic stub response
  `"Stub ok."` with zero incrementing counter), `PRE-01-INV-BEFORE` `passed=true`
  (`kestrelVerified=true`, `2` IDs), `ISO-04-INV-AFTER` `status=valid_invariant`
  (byte-identical tuple, `containsForbidden=false`), `0` retries, `67,939 ms`
  (`~16:28:13.6Z → 16:29:21.569Z`).

### 3.1 Within-pair deltas (`ordinary − withheld`) — active pairs vs. separate silent baselines

*In every pair below, `system[]` is byte-identical across arms, compaction
projection is held fixed empty (`none`, `0 B`), `[UNTRUSTED DATA]` trust framing
is verified unmodified on active ordinary arms, and outbound strip-equivalence
(`DEFAULT_VOLATILE_ALLOWLIST`, ignoring only `metadata.user_id`, `diffs: []`)
is `true`. Silent baselines (`PAIR-C`, `PAIR-D`) have `0` pre-removal results on
both arms and are **never credited as successful withholding** (`N6`).*

| Pair ID | Classification & Order | Credited Withholding? | `Δ` Raw Wire B | `Δ` Mem UTF-8 B (non-billed `chars/4`) | `Δ` CLI Wall (ms) | `Δ` Pre-HTTP Lead (ms) | `Δ` Wire RTT (ms) | `Δ` Svc HTTP (ms) | `Δ` Hybrid (ms) | `Δ` Post-Hook→Outbound (ms) |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **`PAIR-A-ACTIVE-ORD-FIRST`** | `active_matched_pair` (`ord → wh`) | **yes** | **`+463 B`** | **`+429 B`** (`+107`) | `+31.085` | `-50.993` | `-14.575` | `-14` | `0` | `+96.907` |
| **`PAIR-B-ACTIVE-WH-FIRST`** | `active_matched_pair` (`wh → ord`) | **yes** | **`+463 B`** | **`+429 B`** (`+107`) | `+109.448` | `-4.728` | `+3.643` | `+4` | `-1` | `+109.730` |
| **`PAIR-C-SILENT-UNRELATED`** | `silent_baseline_comparison` (`ord → wh`) | **no** | `0 B` | `0 B` (`0`) | `+29.124` | `+22.562` | `+5.153` | `+6` | `0` | `+0.883` |
| **`PAIR-D-SILENT-ACK`** | `silent_baseline_comparison` (`ord → wh`) | **no** | `0 B` | `0 B` (`0`) | `+40.756` | `+33.950` | `+0.255` | `-1` | `null` | `+6.211` |

### 3.2 Complete raw per-invocation evidence (all `9` sandboxed Claude CLI calls)

| ID | Pair / Role | Arm | Prompt | Scored? | Raw Wire B | Mem UTF-8 B | CLI Wall (ms) | Pre-HTTP Lead (ms) | Wire RTT (ms) | Svc HTTP (ms) | Proxy Ovhd (ms) | Hybrid (ms) | Residual (`Svc−Hyb`, ms) | Post-Hook→Outbound (ms) |
|---|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `WARMUP-01` | excluded warm-up | `ordinary` | `active` | **no** | 18,520 | 429 | 3,230.058 | 2,856.264 | 88.701 | 87 | 1.701 | 6 | 81 | 259.664 |
| `8C-A1` | `PAIR-A` active | `ordinary` | `active` | yes | 18,520 | 429 | 1,690.017 | 1,361.526 | 85.544 | 84 | 1.544 | 5 | 79 | 235.496 |
| `8C-A2` | `PAIR-A` active | `withheld` | `active` | yes | 18,057 | 0 | 1,658.932 | 1,412.519 | 100.119 | 98 | 2.119 | 5 | 93 | 138.589 |
| `8C-B1` | `PAIR-B` active | `withheld` | `active` | yes | 18,057 | 0 | 1,590.224 | 1,364.393 | 90.763 | 89 | 1.763 | 5 | 84 | 128.305 |
| `8C-B2` | `PAIR-B` active | `ordinary` | `active` | yes | 18,520 | 429 | 1,699.672 | 1,359.665 | 94.406 | 93 | 1.406 | 4 | 89 | 238.035 |
| `8C-C1` | `PAIR-C` silent | `ordinary` | `unrelated` | yes | 17,920 | 0 | 1,606.320 | 1,387.758 | 81.682 | 80 | 1.682 | 5 | 75 | 129.310 |
| `8C-C2` | `PAIR-C` silent | `withheld` | `unrelated` | yes | 17,920 | 0 | 1,577.196 | 1,365.196 | 76.529 | 74 | 2.529 | 5 | 69 | 128.427 |
| `8C-D1` | `PAIR-D` silent | `ordinary` | `ack` | yes | 17,883 | 0 | 1,555.973 | 1,409.536 | 2.389 | 0 | 2.389 | `null` | 0 | 137.168 |
| `8C-D2` | `PAIR-D` silent | `withheld` | `ack` | yes | 17,883 | 0 | 1,515.217 | 1,375.586 | 2.134 | 1 | 1.134 | `null` | 1 | 130.957 |

### 3.3 Warm-call timing summaries by class (`n = 8` scored warm calls incl. `4` silent; no population claims)

| Delay component (boundary-to-boundary) | All scored warm (`n = 8`, incl. 4 silent) `p50` / `p95` (`min–max`) | Warm active ordinary (`n = 2`) raw | Warm active withheld (`n = 2`) raw | Warm silent unrelated (`n = 2`) raw | Warm silent ack (`n = 2`) raw |
|---|---:|---:|---:|---:|---:|
| **CLI total wall (`cliWallMs`)** | **`1,598.272` / `1,696.293 ms`** (`1,515.2–1,699.7`) | `1,690.0, 1,699.7` | `1,658.9, 1,590.2` | `1,606.3, 1,577.2` | `1,556.0, 1,515.2` |
| **Host pre-HTTP lead (`hostPreHttpLeadMs`)** | **`1,370.391` / `1,411.475 ms`** (`1,359.7–1,412.5`) | `1,361.5, 1,359.7` | `1,412.5, 1,364.4` | `1,387.8, 1,365.2` | `1,409.5, 1,375.6` |
| **Loopback wire RTT (`wireRttMs`)** | **`83.613` / `98.119 ms`** (`2.13–100.12`) | `85.54, 94.41` | `100.12, 90.76` | `81.68, 76.53` | `2.39, 2.13` |
| **Service HTTP (`serviceHttpMs`, 1 ms int)** | **`82.0` / `96.25 ms`** (`0–98`) | `84, 93` | `98, 89` | `80, 74` | `0, 1` |
| **Proxy RTT overhead (`wire − service`, ±1 ms)** | **`1.722` / `2.48 ms`** (`1.13–2.53`) | `1.54, 1.41` | `2.12, 1.76` | `1.68, 2.53` | `2.39, 1.13` |
| **Service hybrid retrieval (`n = 6` non-ack)** | **`5.0` / `5.0 ms`** (`4–5`) | `5, 4` | `5, 5` | `5, 5` | `null, null` (`hybridRan: false`) |
| **Unattributed residual (`service − hybrid`)** | **`77.0` / `91.6 ms`** (`0–93`) | `79, 89` | `93, 84` | `75, 69` | `0, 1` |
| **Post-hook to outbound LLM (`postHookToOutboundMs`)** | **`134.063` / `237.146 ms`** (`128.3–238.0`) | `235.5, 238.0` | `138.6, 128.3` | `129.3, 128.4` | `137.2, 131.0` |
| **Downstream model latency** | **unmeasured (stub)** | unmeasured | unmeasured | unmeasured | unmeasured |

- **Direct observations (zero internal-stage causal attribution):**
  1. `WARMUP-01` took `3,230.058 ms` (`2,856.264 ms` pre-HTTP lead), while all `8` warm calls took `1,515.2–1,699.7 ms` (`1,359.7–1,412.5 ms` pre-HTTP lead).
  2. Both order-balanced active pairs produced an identical `+463 B` raw wire delta (`+429 UTF-8 B` memory block, non-billed `chars/4` estimate `+107`), `cliWallMs` deltas of `+31.085 ms` (`PAIR-A`) and `+109.448 ms` (`PAIR-B`), and `postHookToOutboundMs` deltas of `+96.907 ms` (`PAIR-A`) and `+109.730 ms` (`PAIR-B`), reported strictly as boundary-to-boundary observations.
  3. On silent `"ok"` calls (`PAIR-D`), service HTTP was `0–1 ms` (`< 1 ms`–`1 ms`), yet end-to-end Claude CLI wall remained `1,515.2–1,556.0 ms` (`1,375.6–1,409.5 ms` pre-HTTP lead).

---

## 4. Accepted Slice 8A-v2: Offline retained-vs-new byte audit and 6-turn Pi counterfactual (`offline-cost-v2`)

Approved as frozen by independent peer recheck (`cost-peer-recheck-1987.md`,
`17:03:44Z`, `4/4` conditions met, `0` blockers) and executed unchanged at
`17:04:51Z`: TDD RED `0/8` (`3.662 ms`) → TDD GREEN `8/8` (`4.976 ms`) →
offline audit (`17.221 ms`, combined `25.859 ms << 15 s`), verifying
`git rev-parse HEAD === 2a09ef2c`, `17/17` frozen input SHA-256s, `5/5` prior
manifests untouched, `crossRunLatencyPoolingPerformed: false`,
`internalStageCausalAttributionPerformed: false`, and `pi_runtime_loaded: false`.

### 4.1 Retained vs. new memory bytes & strictly per-run frozen timing (zero cross-run pooling)

- **Single-turn matched pair (`<observation-contract>/claude-pair-v2`, `n = 2`: `1` cold ordinary, `1` warm withheld):**
  - Compact redacted JSON: `ordinary = 18,455 B` vs. `withheld = 17,992 B` (`compactRedactedWireDeltaBytes = +463 B`; `unredactedRawWireDeltaBytesFromSummary = +461 B`).
  - Memory block: `newTurn = 1` block (`429 UTF-8 B`, `427` chars, `rough_chars_div_4_non_billed_estimate = 107`), `retained = 0 B`, `system[]` byte-identical (`14,934 UTF-8 B`, `systemCanonicalHash = 78dda769...`, preserving Claude Code's 2 `cache_control: ephemeral` system breakpoints).
  - Per-run timing (`n = 2`, never pooled with `m1-live-pair-v1`): cold `ordinary` `hostPreHttpLeadMs = 2,020 ms`, `wireRttMs = 116.1 ms`, `serviceHttpMs = 114 ms` (`11 ms` hybrid + `103 ms` `unattributed_residual_service_http_minus_hybrid`, `proxyRttOverheadMs = 2.1 ms`); warm `withheld` `hostPreHttpLeadMs = 1,182 ms`, `wireRttMs = 83.9 ms`, `serviceHttpMs = 82 ms` (`5 ms` hybrid + `77 ms` residual, `proxyRttOverheadMs = 1.9 ms`).
- **3-turn continued Claude Code session (`<retention-contract>/m1-live-pair-v1`, byte-accounting & non-reuse observational context only; reuse latency owned by `<retention-contract>`):**

| Turn | Prompt role / silence class | Compact redacted JSON B (unredacted raw summary B) | Retained prior blocks (`count` / UTF-8 B / non-billed `chars/4`) | New current-turn blocks (`count` / UTF-8 B / non-billed `chars/4`) | Total memory in call (`count` / UTF-8 B / non-billed `chars/4`) |
|---:|---|---:|---:|---:|---:|
| **T1** | Active handoff (`service_hybrid_selected`) | `18,455 B` (`18,520 B`) | `0` / **`0 B`** / `0` | `1` / **`429 B`** / `107` | `1` / **`429 B`** / `107` |
| **T2** | Follow-up (`service_hybrid_selected`, redundant copy) | `19,223 B` (`19,288 B`) | `1` / **`429 B`** / `107` | `1` / **`430 B`** / `107` | `2` / **`859 B`** / `214` |
| **T3** | Silent turn (`"Check whether draft.json is valid JSON."`, `service_empty_scoped`) | `19,506 B` (`19,571 B`) | `2` / **`859 B`** / `214` | `0` / **`0 B`** / `0` | `2` / **`859 B`** / `214` |
| **3-turn cumulative (per arm)** | `2` active + `1` silent | `57,184 B` | **`3` block-calls / `1,288 B` (`60.0%`)** / est `321` | **`2` blocks / `859 B` (`40.0%`)** / est `214` | **`5` block-calls / `2,147 B` (`100%`)** / est `535` |

- **Per-run `m1-live-pair-v1` timing (`n = 6`: `1` cold + `5` warm incl. `2` silent T3; never pooled across runs):**
  - Cold (`n = 1`): `hostPreHttpLeadMs = 2,083 ms`, `wireRttMs = 133.6 ms`, `serviceHttpMs = 130 ms` (`13 ms` hybrid + `117 ms` unattributed residual, `proxyRttOverheadMs = 3.6 ms`).
  - Warm (`n = 5`, incl. `2` silent T3): `hostPreHttpLeadMs` `p50 = 1,099 ms` (`1,083–1,157 ms`), `wireRttMs` `p50 = 83.0 ms` (`70.8–87.7 ms`), `serviceHttpMs` `p50 = 81.0 ms` (`69–86 ms`), `proxyRttOverheadMs` `p50 = 1.8 ms` (`1.3–2.0 ms`), `serviceHybridRetrievalMs` `p50 = 5.0 ms` (`4–5 ms`), `serviceNonRetrievalMs` `p50 = 76.0 ms` (`64–81 ms`, `unattributed_residual_service_http_minus_hybrid`).
- **Isolation & controls (`T6`):** `0` cross-arm retention leakage (`4` eligible follow-up retention pairs), `1` HTTP `401` denied control (`direct-controls-v3`) excluded from quiet/savings denominators.

### 4.2 Pi static source contract (`6/6` negative exits) & 6-turn placement counterfactual (`pi_runtime_loaded: false`)

- **Static UTF-8 verification** of `plugins/runir-pi/extensions/runir-memory.ts`
  (`sha256: 71fa9ed6ec4c70c09e95e74581415000b0259265e735e3817353e9191a1cbd23`,
  plan-sourced pin verified by `T8`, `piRuntimeLoaded: false`, `piProductModified: false`):
  - `:1737` `takeStagedProjection(state, ctx)` consumes staged compaction projection first.
  - `:1741-1742` `stagedResult(base)` prepends `${staged}\n\n${base}`.
  - `:1825` prepends recall evidence `${prepend}\n\n${event.systemPrompt}` and passes it to `stagedResult(base)` at `:1826`.
  - **All `6/6` negative-exit return lines verified (`[1745, 1756, 1770, 1786, 1822, 1842]`):** no-token (`:1745`), client-skip (`:1756`), already-injected (`:1770`), same-turn dedup (`:1786`), empty-recall (`:1822`), and recall-error (`:1842`) all preserve `stagedResult`.
- **Controlled 6-turn isolated counterfactual** (`offline-cost-v2/evidence/04-pi-placement-counterfactual.json`, verified by `T5`): uses a `14,798 UTF-8 B` base prompt explicitly tagged **`claude_scale_synthetic_proxy_not_measured_pi_prompt`** (not a measured Pi runtime prompt), aligning suffix placement to `[base, staged?, prepend?].join("\n\n")` while holding byte-for-byte injected substrings, relative dynamic block order, complete `[UNTRUSTED DATA]`/`[END UNTRUSTED DATA]` framing, and total prompt bytes identical across placements — including **Turn 6 simultaneous `staged + active recall`**:

| Turn | Condition (`skipped` / `recallError` / `stagedB` / `recallB` / `simultaneous`) | Total UTF-8 B (identical) | Prefix: base offset / byte-0 / LCP with prev turn | Suffix (`[base, staged?, prepend?]`): base offset / byte-0 / LCP with prev turn |
|---:|---|---:|---|---|
| **T1** | Active handoff (`false` / `false` / `0 B` / `350 B` / `no`) | `15,150 B` | `+352 B` / `false` / `—` | `0 B` / `true` / `—` |
| **T2** | Updated recall (`false` / `false` / `0 B` / `351 B` / `no`) | `15,151 B` | `+353 B` / `false` / **`223 B`** | `0 B` / `true` / **`15,023 B`** |
| **T3** | Silent `"ok"` skip (`true` / `false` / `0 B` / `0 B` / `no`) | `14,798 B` | `0 B` / `true` / **`0 B`** | `0 B` / `true` / **`14,798 B`** |
| **T4** | Silent `"ok"` + staged compaction (`true` / `false` / `239 B` / `0 B` / `no`) | `15,039 B` | `+241 B` / `false` / **`0 B`** | `0 B` / `true` / **`14,798 B`** |
| **T5** | Recall `503` + staged survival (`false` / `true` / `239 B` / `0 B` / `no`) | `15,039 B` | `+241 B` / `false` / `15,039 B` | `0 B` / `true` / `15,039 B` |
| **T6** | Simultaneous staged + active recall (`false` / `false` / `239 B` / `351 B` / **yes**) | `15,392 B` | `+594 B` / `false` / **`241 B`** | `0 B` / `true` / **`15,039 B`** |
| **Summary** | `6` turns (`1` simultaneous), identical bytes, order & framing | `14,798–15,392 B` | **`1/6` byte-0 base** · min LCP **`0 B`** · max `15,039 B` | **`6/6` byte-0 base** · min LCP **`14,798 B`** (`100%` stable base) · max `15,039 B` |

- **Strict counterfactual boundary:** Structural byte-0 prefix stability only.
  `providerCacheSavingsUsd`, `cacheReadInputTokensDelta`,
  `cacheCreationInputTokensDelta`, and `taskCorrectnessDelta` remain **`null`**
  (`evidence/05-cost-ledger.json`).

---

## 5. Accepted Slice 8B-v3 TDD + 8B-v4 live run: Direct isolated hook latency (`0` host CLIs)

### 5.1 Pre-test approvals, controls, and queue-gate verification (`live-latency-8b-v4`)

- **Reused byte-identical offline TDD (`live-latency-8b-v3`, approved at `17:17:53Z` in `cost-gate-final-1987.md`):** `R1–R10` executed at `17:18:47Z` — RED `0/10` (`1.805 ms`, `67baf3c3...`) → GREEN `10/10` (`1.967 ms`, combined `3.772 ms`, `e5b4ad5b...`). Covers `projectId` planting (`R1`), active scope gate (`R2`), `active_missed_empty` classification (`R3`), byte-identical invariance (`R4`), standalone hybrid cursor & unclosed-recall parser guard (`R5`), crash/timeout vs. client skip & Kestrel-verified active hit (`R6`), `claude_http` `hookLocalOverheadMs: null` & proxy harmonization (`R7`), strict `byWarmth` / `activeHitByWarmth` separation & Hono `1 ms` quantization note (`R8`), self-contained `22/24` plan + pins + queue gate (`R9`), and `ISO-01` `401` exclusion (`R10`).
- **Live execution (`live-latency-8b-v4`, approved at `17:32:51Z` in `cost-v4-peer.md`):** Executed once (`17:33:39.951Z → 17:34:33.286Z`, **`53,335 ms / 600,000 ms`**, **`22/24`** synthetic reqs, `0` retries, `0` host CLIs, `1/1` isolated `2a09ef2c` service on port `63755`, Doctor **`7/7`**, `5/5` script pins, `6/6` hook pins verified against both `plan.json` and `git show 2a09ef2c:<path>`, `12/12` preserved prior artifacts intact):
  - **Queue gate (`queue-gate-check.json`):** `passed = true`, `pgrep -af` PID-only (`^[1-9]\d*$`, zero command lines recorded), `active_non_owner_harness_pids: []`, `owner_port_7700_pids_untouched: ["82236"]`, `predecessor_cleanup.verified = true` (`7/7` against `.styrir/runs/<predecessor-contract>/service-direction-v2/cleanup.json`, `c6203353...`, confirming live PID absence and port release).
  - **`PRE-01-INV-BEFORE` active scope gate:** `passed = true`, `kestrelVerified = true`, returned both authorized records (`2` IDs).
  - **`ISO-01-401-CONTROL` (`codex_hook` invalid-token control):** `passed = true`, `status = 401`, `hookWallMs = 83.661 ms`, `classification = auth_denied_401`, `excludedFromSilenceAndTiming = true`, `hasKestrel = false`.
  - **`ISO-04-INV-AFTER` forbidden-project invariance:** `status = valid_invariant`, `passed = true`, `requestTupleIdentical = true`, `beforeSelectedIds === afterSelectedIds` (`2` IDs), `containsForbidden = false`.
  - **Matched probes:** **`12/12` matched** (`6/6` Kestrel+Osprey active hits, `0` `active_missed_empty`, `0` `hook_subprocess_error`).

### 5.2 Per-path summary separated by warmth (`n = 4` per path, sample-scoped — no population claim)

*(All 3 paths routed through the budgeted loopback proxy without double-counting; `serviceHttpMs` rounded to `1 ms` integers by Hono; `serviceNonRetrievalMs` labeled `unattributed_residual_service_http_minus_hybrid`; `claude_http` `hookLocalOverheadMs` is `null` [`unmeasured_direct_http_route_no_host_cli`] and `serviceHttpMs` is `null` [`unlogged_before_hono_logger`].)*

| Path (`n = 4`: `active[first_call], ack[warm], unrelated[warm], active[warm]`) | HTTP calls / Zero-req skips | Active hits (`first_call` / `warm`) | Active-hit hook wall (`first_call` / `warm`) | Warm local overhead (`ack` / `unrel` / `active`) | Active-hit service HTTP (`first_call` / `warm`) | Warm combined wall (`n = 3`, `p50`, min–max) |
|---|---:|---|---:|---|---:|---:|
| **`claude_shell`** (`runir-recall.sh`) | `4 / 0` | `1 / 1` | **`825.927` / `481.369 ms`** | **`379.576` / `380.365` / `416.701 ms`** | `68` / `64 ms` | `427.873 ms` (`381.306–481.369`) |
| **`claude_http`** (`/hooks/claude/...`) | `4 / 0` | `1 / 1` | **`59.032` / `67.840 ms`** | `null` (`unmeasured_direct_http_route_no_host_cli`) | `null` (`unlogged_before_hono_logger`) | `56.159 ms` (`3.107–67.840`) |
| **`codex_hook`** (`runir_user_prompt.py`) | `3 / 1` | `1 / 1` | **`594.942` / `147.261 ms`** | **`70.680` (0 HTTP) / `86.683` / `80.211 ms`** | `57` / `66 ms` | `135.637 ms` (`70.680–147.261`) |

### 5.3 Complete raw `live-latency-8b-v4` per-invocation evidence (all `12` matched probes)

| ID | Path | Prompt | Warmth | Classification | HTTP? | Hook wall (ms) | Local ovhd (ms) | Wire RTT (ms) | Proxy ovhd (ms) | Service HTTP (ms) | Hybrid (ms) | Residual (`Svc−Hyb`, ms) | Cursor / log association |
|---|---|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| `CS-01` | `claude_shell` | `active` | `first_call` | `service_hybrid_selected` | yes | `825.927` | `756.167` | `69.760` | `1.760` | `68` | `5` | `63` | `hono_logged` |
| `CS-02` | `claude_shell` | `ack` | `warm` | `server_adaptive_skip` | yes | `381.306` | `379.576` | `1.730` | `0.730` | `1` | `null` | `1` | `hono_logged` |
| `CS-03` | `claude_shell` | `unrelated` | `warm` | `server_empty_scoped` | yes | `427.873` | `380.365` | `47.508` | `0.508` | `47` | `4` | `43` | `hono_logged` |
| `CS-04` | `claude_shell` | `active` | `warm` | `service_hybrid_selected` | yes | `481.369` | `416.701` | `64.668` | `0.668` | `64` | `4` | `60` | `hono_logged` |
| `CH-01` | `claude_http` | `active` | `first_call` | `service_hybrid_selected` | yes | `59.032` | `null` | `57.611` | `null` | `null` | `4` | `null` | `associated_by_exclusive_per_probe_cursor` |
| `CH-02` | `claude_http` | `ack` | `warm` | `server_adaptive_skip` | yes | `3.107` | `null` | `1.528` | `null` | `null` | `null` | `null` | `no_hybrid_line_emitted` |
| `CH-03` | `claude_http` | `unrelated` | `warm` | `server_empty_scoped` | yes | `56.159` | `null` | `54.673` | `null` | `null` | `6` | `null` | `associated_by_exclusive_per_probe_cursor` |
| `CH-04` | `claude_http` | `active` | `warm` | `service_hybrid_selected` | yes | `67.840` | `null` | `66.126` | `null` | `null` | `6` | `null` | `associated_by_exclusive_per_probe_cursor` |
| `CX-01` | `codex_hook` | `active` | `first_call` | `service_hybrid_selected` | yes | `594.942` | `536.518` | `58.424` | `1.424` | `57` | `4` | `53` | `hono_logged` |
| `CX-02` | `codex_hook` | `ack` | `warm` | `client_pre_http_skip` | no (`0`) | `70.680` | `70.680` | `null` | `null` | `null` | `null` | `null` | `client_pre_http_skip` |
| `CX-03` | `codex_hook` | `unrelated` | `warm` | `server_empty_scoped` | yes | `135.637` | `86.683` | `48.954` | `0.954` | `48` | `4` | `44` | `hono_logged` |
| `CX-04` | `codex_hook` | `active` | `warm` | `service_hybrid_selected` | yes | `147.261` | `80.211` | `67.050` | `1.050` | `66` | `4` | `62` | `hono_logged` |

- **Same-run direct-hook observations (sample-scoped, no cross-run attribution):**
  - Warm active-hit wall: `claude_http` (`67.840 ms`, proxy RTT `66.126 ms`, `hookLocalOverheadMs: null`) < `codex_hook` (`147.261 ms`, local overhead `80.211 ms`) << `claude_shell` (`481.369 ms`, local overhead `416.701 ms`).
  - Warm ack (`"ok"`) wall: `claude_http` (`3.107 ms`, `server_adaptive_skip`, `no_hybrid_line_emitted`) < `codex_hook` (`70.680 ms`, `0` HTTP reqs `client_pre_http_skip`) << `claude_shell` (`381.306 ms`, `379.576 ms` local overhead + `1 ms` service HTTP).
  - On Hono-logged retrieval calls (`n = 6`), service HTTP was `47–68 ms` (`4–5 ms` hybrid + `43–63 ms` unattributed residual; proxy RTT overhead `0.508–1.760 ms` within `±1 ms` Hono integer quantization).

### 5.4 Preserved historical failures (history only — not relied upon for acceptance)

1. **`live-latency-8b-v1` fixture plant defect (`15:48:52Z`):** Planted records using `project: "project:kestrel-trace"` instead of bare `projectId: "kestrel-trace"` + tags, causing `6/6` active probes to return `0 results` (reclassified `active_missed_empty`) and `ISO-04` to fail (`inconclusive_empty_baseline`). Preserved untouched (`manifest.json` `5f7747e4...`); superseded by `live-latency-8b-v4`.
2. **`live-latency-8b-v3` pre-launch queue-gate abort (`17:19:00Z`):** Aborted fail-closed inside `runExclusiveSlotQueueGate()` before launching any service (`0/1` services, `0/24` reqs, `0` retries). `predecessor_cleanup.verified = true` (`7/7`), `owner_port_7700_pids_untouched: ["82236"]`, and `0` concurrent non-owner processes existed, but macOS BSD `pgrep -af` emitted bare PIDs (`"58618"`, `"58620"` — both confirmed members of `own_ancestor_pids_excluded: ["58620", "58618", "64311", "44842", "44826"]`, `process.pid` and `process.ppid`) without trailing spaces, tripping the fail-closed `/^(\d+)\s+/` regex. Preserved untouched (`queue-gate-check.json` `f027f017...`, `04-live-run.log` `ac50ec65...`); resolved cleanly in `live-latency-8b-v4` via strict `/^[1-9]\d*$/` PID-only validation (no `-lf`, zero command lines recorded).
3. **Unreviewed historical runs (`offline-cost-v1`, `live-latency-8b-v2-prep`, `live-latency-8b-v2`):** Preserved bit-for-bit as audit trail only (`0617d1e8...`, `dd5878db...`, `b69c0c0a...`); fully superseded by peer-reviewed `offline-cost-v2` and `live-latency-8b-v4`.

---

## 6. Strictly unmeasured metrics, scope boundaries, and follow-ups

1. **Provider-billed tokens, cache telemetry, USD cost, net savings & `Δcost / Δsuccess`:** Strictly **`null` / `unmeasured`** across every slice. Synthetic stub usage (`{input_tokens: 10, output_tokens: 4}`) is rejected (`T1`, `N7`); `chars/4` estimates are tagged `rough_chars_div_4_non_billed_estimate` and never priced; `T4` enforces refusal to divide on non-positive or unmeasured gain.
2. **Revocation and `Forget`:** Preserved via `0` product edits and **not exercised** by any slice of this contract.
3. **Host & transport coverage boundaries:** Warm-matched outbound CLI assembly (8C-Min) covers Claude Code (`2.1.357`) shell hook only (`projection = none`, `0 B`). Live Pi CLI outbound calls, live Codex CLI outbound calls, native Claude CLI HTTP-hook transport, `claude_http` host-CLI local overhead (`hookLocalOverheadMs: null`), `claude_http` Hono HTTP duration (`serviceHttpMs: null`), and task-correctness delta remain unmeasured.
4. **Follow-ups for Phase 2 / future contracts (`0` product edits made here):**
   - `src/app/routes/claude-http-hook.ts:212` is mounted before the Hono URL logger, omitting service request-duration log lines for `/hooks/claude/user-prompt-submit`.
   - Future contract acceptances should state explicitly whether `"tokens"` means billed provider tokens or UTF-8 byte/character estimates, and define the exact pre-test independent-review gate expected before test execution.

---

## 7. Verified teardown across all accepted slices (and preserved historical runs)

- **`offline-cost-v2/cleanup.json` (`started_at_utc: 17:04:51.417Z`, `finished_at_utc: 17:04:51.435Z`, `17.221 ms`):** `0` services/CLIs/paid/external calls, `pi_runtime_loaded: false`, `port_7700_touched: false`, `0` product/suite edits, `within_5s_check_cap: true`.
- **`live-latency-8b-v4/cleanup.json` (`started_at_utc: 17:33:39.951Z`, `finished_at_utc: 17:34:33.286Z`, `53,335 ms`):** `service_pid_exited: true`, `service_port_released: true` (port `63755` verified empty), `port_7700_untouched: true`, `scratch_clone_and_homes_removed: true`, `claude_shell_leftover_temp_files: []`, `codex_hook_leftover_files: []`, `synthetic_service_requests_used: 22`, `forced_exit_used: false`, `12/12` preserved prior artifacts intact.
- **`claude-warm-matched-8c-v1/cleanup.json` (`at_utc: 16:29:21.569Z` at end of `67,939 ms` live run):** `service_pid_exited: true`, `service_port_released: true`, `port_7700_untouched: true`, `scratch_clone_and_homes_removed: true`, `prior_4_manifests_intact: true`, `host_cli_launches_used: 9`, `synthetic_service_requests_used: 19`, `forced_exit_used: false`, `active_resources_at_cleanup: []`.
- **Historical teardowns intact:** `offline-cost-v1` (`15:37:48Z`), `live-latency-8b-v1` (`15:48:52Z`, `forced_exit_used: false`), `live-latency-8b-v2-prep` (`15:56:51Z`), `live-latency-8b-v2` (`15:59:23Z`, `forced_exit_used: false`), and `live-latency-8b-v3` pre-launch abort (`17:19:00Z`, `0` services launched).

---

## 8. Complete artifact inventory and SHA-256 verification digests

All relative paths below reside in the primary checkout (gitignored under `/.styrir/` except pinned repository source files at `2a09ef2c`).

### 8.1 Accepted & historical run manifests (authoritative anchors)

| Relative primary-checkout path | Role | Bytes | SHA-256 |
|---|---|---:|---|
| `.styrir/runs/<cost-contract>/offline-cost-v2/manifest.json` | **Accepted 8A-v2** | 3,181 | `ca2f0c2ec2f77b99f4170a6c48f9ff0dd49e5bfeb470d76ef90d3ff8d4369846` |
| `.styrir/runs/<cost-contract>/live-latency-8b-v4/manifest.json` | **Accepted 8B-v4** | 3,128 | `59a5a3abd0ee7056f9093b7c4036adb186aba8f60372fbbb9021483f524ca6b9` |
| `.styrir/runs/<cost-contract>/claude-warm-matched-8c-v1/manifest.json` | **Accepted 8C-Min** | 4,924 | `c2f288775f5dcf1935cc1e3f5678767bcd667cbda2bb7d6b85d613c07cc83d89` |
| `.styrir/runs/<cost-contract>/offline-cost-v1/manifest.json` | *History only* | 5,876 | `0617d1e89bf24cd70547ef011a3a4bb9e249b1f75a1d7589755bf6d64a9723ed` |
| `.styrir/runs/<cost-contract>/live-latency-8b-v1/manifest.json` | *History only* | 3,264 | `5f7747e4456b0ac6a53c8b334ae8a46f31d5f2d9c6e25c8503192857f6b6045c` |
| `.styrir/runs/<cost-contract>/live-latency-8b-v2-prep/manifest.json` | *History only* | 2,493 | `dd5878db35eeab266e74fd44162be9b02e4bf2aff432a03f9275b3e8881f82df` |
| `.styrir/runs/<cost-contract>/live-latency-8b-v2/manifest.json` | *History only* | 1,442 | `b69c0c0a36d2cc4262ff97c463de5f2942dc5cc9f5b333a2e4817fd7c004dfeb` |

### 8.2 Independent review briefs, pinned repository sources, and frozen cross-contract inputs

| Relative primary-checkout path | SHA-256 |
|---|---|
| `.styrir/brief/turn-by-turn/coordination.md` *(incl. `16:23Z` 8C-Min review & queue log)* | `3cf319866dcd9ebdca32842ac6286f662e27abaae01f7cf98293b060ddf21578` |
| `.styrir/brief/turn-by-turn/cost-peer-review-1987.md` *(`16:48:04Z` peer review)* | `1ca897f6eb174e7fa668d127affe64a2c3aef98f6e8c59b281ebdfeab30a22ae` |
| `.styrir/brief/turn-by-turn/cost-peer-recheck-1987.md` *(`17:03:44Z` 8A-v2 approval)* | `e7c3476396d58ca1bf2fc1209326fb92830aeb85bbbf23ec2251a3ea9079502b` |
| `.styrir/brief/turn-by-turn/cost-gate-final-1987.md` *(`17:17:53Z` 8B-v3 approval)* | `98767690232c7dd415793efe9d1ae190b6e4c70a37cdb43b7890c73ec0175866` |
| `.styrir/brief/turn-by-turn/cost-v4-peer.md` *(`17:32:51Z` 8B-v4 approval)* | `ee97f6488187b448a4d40759589c674e11e699e60ece38e55c29bbe20fac3a78` |
| `.styrir/runs/<predecessor-contract>/service-direction-v2/cleanup.json` *(queue-gate handoff)* | `c620335325b8f527d93a67b9a805fc8e39efaac714c9ed5e53a48a3c3e252cfa` |
| `.styrir/brief/turn-by-turn/assignments.md` *(incl. pre-filing scope challenge)* | `4de6ce25b3df929079cc99162efbeda24f685eaf3909f4ec0750769e32620893` |
| `.styrir/brief/turn-by-turn/test-harness.md` | `2841c7de731b1f4bc9ed092f649008250c2ce2532aca06ea345974217d491354` |
| `plugins/runir-pi/extensions/runir-memory.ts` *(static read only)* | `71fa9ed6ec4c70c09e95e74581415000b0259265e735e3817353e9191a1cbd23` |
| `plugins/runir-claudecode/hooks/runir-recall.sh` | `e3560a67b737bfeca962fe3fdd117d254d5d9d3981e42055b38c89db3f4502e8` |
| `plugins/runir-claudecode/hooks/lib/http.sh` | `bb7a647a7983f21cbc1cb5f210739b989733c037e990b9eeee87d2fe9bf15bbb` |
| `plugins/runir-claudecode/hooks/lib/state.sh` | `b25c31baaf6e8fb7b21ab127222886e0b5e9d69d1cd2dd1bff05448c21f1c873` |
| `plugins/runir-claudecode/hooks/runir_git_root.py` | `edafd4793f152e304e3642d25588100b3e1fb6a62a84652dc752d84271b0d04e` |
| `plugins/runir-codex/hooks/runir_user_prompt.py` | `a4e47ca5a2ec0f1a80b16f6040c7e17dff401c5057d4b6de3778b939d0613d98` |
| `plugins/runir-codex/hooks/recall_filter.py` | `b4e27de7ef679d467e02251871d897e4bb96d4650b5397d51efc60efd7181b63` |
| `.styrir/runs/<observation-contract>/claude-pair-v2/summary.json` | `1c4e2178b485584cc5c74a6878422178423f70b853e817e033e4a7af518e0e98` |
| `.styrir/runs/<observation-contract>/claude-pair-v2/opportunities.jsonl` | `099c312ebb601a5e8370e63ec764f380fea1e4de126200efe0e6fbbcb17a2d03` |
| `.styrir/runs/<observation-contract>/claude-pair-v2/outbound-redacted-ordinary.json` | `a7f7461a91003e3d8e067ca23c3019e6be9def0f32890d4c3e86d2afede00e36` |
| `.styrir/runs/<observation-contract>/claude-pair-v2/outbound-redacted-withheld.json` | `4d6eded9037e166ff11f9bf89337a3000924c9a70e920d289986d1c376f8cda0` |
| `.styrir/runs/<observation-contract>/claude-pair-v2/service.log` | `abf3bd2530470f695cb531967a5051fd5d8b4881401d05d5dfd4268bb7e95f40` |
| `.styrir/runs/<observation-contract>/direct-controls-v3/summary.json` | `761cc7e61774b17f1b8732ab21d61f1f63bc32ad540dae10252cc790eec68012` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/summary.json` | `a571253ad8e7c494cad0cd6e8327c3954a7ba9b73b636e47c1257eb8ec688642` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/opportunities.jsonl` | `19250b99efd9e33b895536d684b9e5f14751b1af8759cd00b0a9ae33d17dc219` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/service.log` | `c2891f7a5db6692b1b542aefaf6e191f688ac9b204cb9775ed3c997f482e6911` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/outbound-redacted-ordinary-t1.json` | `6c69d247433782e3103e5a851f2d784a9bb8c2f4a2ca63c60b1037a4505e4b02` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/outbound-redacted-ordinary-t2.json` | `6a960a816397905518e9d0e23a43728c5fbdee50916d56f98852f9abbb52c34a` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/outbound-redacted-ordinary-t3.json` | `aff18d6c3395a0cec95c5b5193646c05d705a0192bc614dc0f39020a8124e915` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/outbound-redacted-simulated_incremental-t1.json` | `801b5d7f1251caf9d78a350a0a053ee58cb8b75ea18163ae3527d79c87a34d72` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/outbound-redacted-simulated_incremental-t2.json` | `6750d8f94aad0c2d4f994e5832bc5a0cccd82edf8675fe4651491f9244dbb273` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/outbound-redacted-simulated_incremental-t3.json` | `7c0adc26bbad7465ea47dc1a3a042b9f63c5b77de51a637d126a48251a79975f` |
| `.styrir/runs/<labels-contract>/20261223-phase1-rehearsal-v1/frozen/rehearsal-adjudicated-v1.json` | `e2ab1079c854e7669c26ceae092f4c40af18ffe0bbe20a173e20fcbbd7f42e69` |

### 8.3 Accepted Slice 8A-v2 (`offline-cost-v2`, `13` manifest-indexed files)

| Relative path under `.styrir/runs/<cost-contract>/` | Bytes | SHA-256 |
|---|---:|---|
| `offline-cost-v2/plan.json` | 7,860 | `79f0354558ed793f661d158732c5f1ea4916d03804c7237595cc0f58e52c1683` |
| `offline-cost-v2/cost-audit.red.mjs` | 3,392 | `77b12ef3d446f510fc48a5746eece6c7dbadffd2ebe1e2c289834ab4df3893b7` |
| `offline-cost-v2/cost-audit.mjs` | 25,400 | `b4f972840060c39a0e8f3a2580c48eb32f1afed31a0081eb030843902652002c` |
| `offline-cost-v2/cost-audit.test.mjs` | 13,985 | `fb42a32843d4f0af4b673f2b1612b42d0ae3811e57903328dcf6c29423943f39` |
| `offline-cost-v2/run-offline-cost-audit.mjs` | 23,294 | `090d087b0e3f0a9859189620fba7bf579766e1b214748d2dd1229e660a8cdb54` |
| `offline-cost-v2/evidence/01-tdd-red.log` | 1,088 | `0d75a62bee52b8f65b85b6f82fcad5128f598e0280fe279061b71d34647fe702` |
| `offline-cost-v2/evidence/02-tdd-green.log` | 622 | `2e96685fda133ffa1c3ee6ed76fb52c4c13edf8e6e130f67f1f937c440b4d854` |
| `offline-cost-v2/evidence/03-frozen-request-bytes-and-timing.json` | 55,677 | `585add23cef7ec21c73105c3fd1485269dba933324bd1ac3ea517ffc6d147fea` |
| `offline-cost-v2/evidence/04-pi-placement-counterfactual.json` | 8,459 | `6bcf5e325fd7525f4aa048277df8d814f455762ea5c275d3fa6e9d541a9bdfc7` |
| `offline-cost-v2/evidence/05-cost-ledger.json` | 2,363 | `84f5c671b85bde3dcdef919b743ef57fe5858ea8759c697b784b0bbbffecc229` |
| `offline-cost-v2/evidence/06-offline-audit-run.log` | 420 | `e4899bbfddc02363d02795ac8aa779d6601fe650203bb4cff0376065ba92c7fe` |
| `offline-cost-v2/summary.md` | 5,670 | `7970ea70d622f6684602b3288c41575e61ce60f26c71f6e77d7a5ef74816f6ec` |
| `offline-cost-v2/cleanup.json` | 731 | `38dfbf1e1d114986ff30e3951b5c61a4585204474e7141d465952251462a48d3` |

### 8.4 Accepted Slice 8B-v3 TDD + 8B-v4 live (`live-latency-8b-v4`, `12` manifest-indexed files + `live-latency-8b-v3` TDD & preserved abort)

| Relative path under `.styrir/runs/<cost-contract>/` | Bytes | SHA-256 |
|---|---:|---|
| `live-latency-8b-v4/plan.json` | 13,764 | `627afae38db24c75c8f4f7e78bbfb75346d78d0cc4fc2697104abf858045e9e1` |
| `live-latency-8b-v4/run-live-latency-8b-v4.mjs` | 42,603 | `a6481f371a786b14b25af02999d247846798af52498593654b23fcf104568916` |
| `live-latency-8b-v4/process-group.mjs` *(byte-identical to `v3`)* | 4,568 | `b0682a9ff88cb45eb15f4a246b7b3381c0dd19c756d701a95cc74561fc31ca3f` |
| `live-latency-8b-v4/latency-8b-v3-scorer.red.mjs` *(byte-identical to `v3`)* | 3,063 | `0554af75425a425fe58c270b53ff17fac5d9fa5926d17bcff3dc26a175795229` |
| `live-latency-8b-v4/latency-8b-v3-scorer.mjs` *(byte-identical to `v3`)* | 23,670 | `32432d62d3aa82d7c42302176ae68bfe7db8083edf01025edf4af72b21ad71b7` |
| `live-latency-8b-v4/latency-8b-v3-scorer.test.mjs` *(byte-identical to `v3`)* | 11,281 | `4f76745bcfd94d607f90bb35aece2e536d59738f33b58b199dcd3674b46eb280` |
| `live-latency-8b-v4/queue-gate-check.json` | 1,078 | `6a22b125e59483ad6dfbfb7c4b4b26bc3da598281a39b52c915a2314daed0e34` |
| `live-latency-8b-v4/evidence/03-live-latency-8b-v4-results.json` | 51,317 | `3d35a3a774d32502e8fc8d2663203fc21fe6a6e94fefecb29697b0a88bb02fc2` |
| `live-latency-8b-v4/evidence/04-live-run.log` | 393 | `95a1a6643a71f669e1b7576686dd3988c7a2b582e028197dced913d5a15579f3` |
| `live-latency-8b-v4/service.log` | 4,154 | `202e35d8f51af42e7d3ba69e860cc6b17555933afded8b554b6c4a01bf5b8054` |
| `live-latency-8b-v4/summary.md` | 7,250 | `12ecc8acb6ce0086ada4abbda622a9785698ec6d41647a911855741d704513c4` |
| `live-latency-8b-v4/cleanup.json` | 521 | `10b05dd0813d5cb0f201c045b05991e58e632ebc55fa1841cb3717538377e183` |
| `live-latency-8b-v3/evidence/01-tdd-red.log` *(reused TDD RED `0/10`)* | — | `67baf3c3e918b7f5d9137a38d34d2f509c5a46ae1dcdd719171e2d0f1f6f458f` |
| `live-latency-8b-v3/evidence/02-tdd-green.log` *(reused TDD GREEN `10/10`)* | — | `e5b4ad5b690dd0b9d182a3d6c56a50eca0103581ff2f6eca0a4fb71649fb785f` |
| `live-latency-8b-v3/plan.json` *(preserved abort history)* | 12,012 | `cbbb39c58ac39264e899efbadd6d1c50e9b0b1ba1072465a91970809e8d66984` |
| `live-latency-8b-v3/run-live-latency-8b-v3.mjs` *(preserved abort history)* | 41,791 | `3e9588dbb1b6037d2841bfbd3467a0d11f74e89022e2a3b7a1c56357a73a5869` |
| `live-latency-8b-v3/queue-gate-check.json` *(preserved fail-closed abort)* | — | `f027f0179eaa648519e43119ec007b3944618201d1548c137e5b0b45187d2541` |
| `live-latency-8b-v3/evidence/04-live-run.log` *(preserved fail-closed abort)* | — | `ac50ec65a36dc7c970a8a4c01d2506676a78289da9630c6d2cc2ad919ba8aabd` |

### 8.5 Accepted Slice 8C-Min (`claude-warm-matched-8c-v1`, `22` manifest-indexed files) & preserved historical runs

| Relative path under `.styrir/runs/<cost-contract>/` | Bytes | SHA-256 |
|---|---:|---|
| `claude-warm-matched-8c-v1/plan.json` | 6,858 | `cda4515f2f43a35010778001ef0dcd46ccae70fbfcad2ece26bb56afe86929e8` |
| `claude-warm-matched-8c-v1/warm-matched-8c-scorer.mjs` | 21,111 | `a983d8fecfee18c8dfbc08e9a1074e0dabc980847cdf9ea8a8f65381199f45c7` |
| `claude-warm-matched-8c-v1/warm-matched-8c-scorer.test.mjs` | 18,778 | `a4f0b37f5c0b3e6d90905bac36749653243e8c28208aa736297c64f4fa17bee0` |
| `claude-warm-matched-8c-v1/verify-sandbox-8c.mjs` | 8,765 | `8c5ee9bc9b6688fd4cc1c9cb01821cfdb271dd94082b6dde746d9baaa63806c8` |
| `claude-warm-matched-8c-v1/run-claude-warm-matched-8c.mjs` | 47,813 | `ded2e5a5b81ce11e0eb6940dbc07719ee69ceebd0d1665a329d33c2e34654925` |
| `claude-warm-matched-8c-v1/evidence/01-tdd-red.log` | 9,353 | `c596f45488ff0b2ea505d830dcc70a14f2a46db07d0c2758dba22ce1695deb5` |
| `claude-warm-matched-8c-v1/evidence/02-tdd-green.log` | 1,015 | `e5344d563a780079be8d9df36a2db728e19a581713f1fb096dbc7b37ecd16cd7` |
| `claude-warm-matched-8c-v1/evidence/03-sandbox-preflight.json` | 819 | `ac05b9038cc469254249e0319043b4561f1ed85de09214f9c2389649e948be6d` |
| `claude-warm-matched-8c-v1/evidence/04-claude-warm-matched-8c-results.json` | 42,784 | `23c9155adc62071ccfa7d96761bf821f216ab05ff22d7233e10d3a716dabb473` |
| `claude-warm-matched-8c-v1/evidence/05-live-run.log` | 345 | `c8f97f3def365fe70ebf1e161b92c3500d24eecbe577fe69c0cf386b07dbb8a7` |
| `claude-warm-matched-8c-v1/evidence/outbound-redacted-WARMUP-01.json` | 19,075 | `5abaf5f3d89d370756659d378e9cff8e084443427b1763b8cdb60d1977377412` |
| `claude-warm-matched-8c-v1/evidence/outbound-redacted-8C-A1.json` | 19,075 | `c4caeed6e14fbfc91bf4965f18f8df139878be13defea92b298f95cfbb860d0f` |
| `claude-warm-matched-8c-v1/evidence/outbound-redacted-8C-A2.json` | 18,570 | `2b94c4c249188f73d623fdc521886c97010ab0e9e74b3c74e68bdfafac6b3b7c` |
| `claude-warm-matched-8c-v1/evidence/outbound-redacted-8C-B1.json` | 18,570 | `a0c368a9d3329a89407958b386a79f995a107580ccbf4f09ea0f0a033c39524b` |
| `claude-warm-matched-8c-v1/evidence/outbound-redacted-8C-B2.json` | 19,075 | `82c90c9a02ee2d2f34b8cab21074bdf1b9d42f16227b25faf170be0bd66cf63e` |
| `claude-warm-matched-8c-v1/evidence/outbound-redacted-8C-C1.json` | 18,433 | `6a78a4f188bbe6519058cbf29c861f7c4d6e9562c7770069b1dd5852522814f2` |
| `claude-warm-matched-8c-v1/evidence/outbound-redacted-8C-C2.json` | 18,433 | `edbe7cbec8cacacb25f0b474224415dce4c6b771ea8166618ac360b8e25ecf1f` |
| `claude-warm-matched-8c-v1/evidence/outbound-redacted-8C-D1.json` | 18,396 | `2dc7f0e2a38469561a15476422612066dead1b6a66c47ffd4e6ccec84c9aaf6b` |
| `claude-warm-matched-8c-v1/evidence/outbound-redacted-8C-D2.json` | 18,396 | `74b899caa846671ee283b39b8078664e56f20f61d53e15d6638a3af466616169` |
| `claude-warm-matched-8c-v1/service.log` | 3,886 | `7004ac00656a035dd09d34ece138dc7ad40caf409bfb3713167b100b9df347fd` |
| `claude-warm-matched-8c-v1/summary.md` | 7,229 | `ede6f49ea3ddd67f395f7188e5fa120300fcbe9e01c8a3436900f70f48b32afd` |
| `claude-warm-matched-8c-v1/cleanup.json` | 488 | `cd0292656fe9b179440691e49d4ca3c529a8a326e6525fc237a4a72a0b87481d` |
| `offline-cost-v1/evidence/05-<cost-contract>-cost-ledger.json` *(history only; legacy filename redacted)* | 2,707 | `741454e3c62bd4d6c40b2d55557441a57e7346360e94bdba3676b17f04103241` |
| `live-latency-8b-v1/evidence/03-live-latency-8b-results.json` *(history only; preserved plant defect)* | 63,840 | `a33f4185f41baaf815a3ac56e82cf8cdbf9aab898cf53f047c3842e89e37740e` |
| `live-latency-8b-v2/evidence/03-live-latency-8b-v2-results.json` *(history only; superseded by 8B-v4)* | 21,763 | `c4d8b727f2de69b47b19e0da9e9c7bd0f805e33bc89ca47e6f7b988076756e04` |
