# Marginal host cost and Pi prompt cache effects (Phase 1 research record)

Sanitized, self-contained Phase 1 research record for the marginal host cost,
warm-up-matched host-call comparison, direct-hook latency decomposition, and Pi
prompt-placement counterfactual contract in the Rúnir turn-by-turn retrieval
baseline.

- **Product revision (pinned, unchanged):** `2a09ef2c90e862ea56004ffcc8de5c661a6936af`
- **Runtime pin:** Node `v26.15.1` (`arm64`), local embedder `ollama:nomic-embed-text:v1.5` (real local embeddings on all live isolated slices; zero fake embeddings, zero paid inference, zero Qwen).
- **Primary-checkout evidence root (gitignored per `.gitignore:19`):**
  `.styrir/runs/<cost-contract>/` (literal tracker IDs `<cost-contract>`,
  `<observation-contract>`, `<retention-contract>`, and `<labels-contract>` are
  omitted from both filename and body text to comply with the tracked-document
  boundary in `src/__tests__/repository-artifact-boundary.test.ts`). Because
  `/.styrir/` is gitignored, all **67** local run artifacts (`62`
  manifest-indexed files + `5` `manifest.json` files across `offline-cost-v1`,
  `live-latency-8b-v1`, `live-latency-8b-v2-prep`, `live-latency-8b-v2`, and
  `claude-warm-matched-8c-v1`) and the read-only brief documents reside only in
  the primary checkout and are absent from fresh detached worktrees.
- **Public source seams verified at `2a09ef2c` (`0` product edits, `0` shipped prompt moves):**
  - Pi system-prompt prepend & staged compaction projection: `plugins/runir-pi/extensions/runir-memory.ts:1737,1741-1742,1745,1756,1822,1825,1842` (`takeStagedProjection` at `:1737`, `stagedResult` prepending `${staged}\n\n${base}` at `:1741-1742`, no-token early return at `:1745`, client-skip return at `:1756`, empty-recall return at `:1822`, recall prepend `${prepend}\n\n${event.systemPrompt}` at `:1825`, and recall-error return at `:1842`; verified by static UTF-8 read only, `pi_runtime_loaded: false`, `pi_cli_launched: false`).
  - Claude shell hook: `plugins/runir-claudecode/hooks/runir-recall.sh`, `plugins/runir-claudecode/hooks/lib/http.sh`, `plugins/runir-claudecode/hooks/lib/state.sh`, `plugins/runir-claudecode/hooks/runir_git_root.py` (no pre-HTTP ack filter; forwards `"ok"` to `/hooks/recall`).
  - Claude HTTP hook route: `src/app/routes/claude-http-hook.ts:212` (mounted before the Hono URL logger middleware, so `/hooks/claude/user-prompt-submit` emits standalone `memory-hybrid` lines without Hono HTTP request-duration log lines).
  - Codex prompt hook: `plugins/runir-codex/hooks/runir_user_prompt.py` and `plugins/runir-codex/hooks/recall_filter.py` (client pre-HTTP skip on `"ok"` with `0` HTTP requests).
  - Service timing boundary: `src/recall/orchestrator/recall-orchestrator.ts:1340-1348` (excludes host startup, hook subprocess overhead, and downstream model calls).
- **Narrow scope of measured claims:** This record establishes (1) exact
  UTF-8 request-byte accounting separating retained prior-turn memory copies
  from new current-turn memory blocks on frozen Claude Code stub-LLM payloads
  (with non-billed `chars/4` estimates kept strictly distinct from measured
  provider tokens), (2) a warm-up-matched, order-balanced Claude Code
  (`2.1.357`) host-call comparison (`claude-warm-matched-8c-v1`) covering
  active ordinary vs. withheld pairs plus two separate silent baselines
  (unrelated and `"ok"`), holding empty compaction projection (`none`, `0 B`),
  evidence, and unmodified `[UNTRUSTED DATA]` framing fixed under a single-run
  excluded warm-up protocol, (3) direct isolated hook latency decomposition
  across `claude_shell`, `claude_http`, and `codex_hook` (`0` host CLIs), and
  (4) an offline 5-turn Pi prefix-vs-after-stable string counterfactual holding
  evidence, staged compaction projection (`239 B`), and `[UNTRUSTED DATA]`
  framing fixed without loading the Pi runtime. **Provider-billed tokens,
  `cache_read_input_tokens`, `cache_creation_input_tokens`, USD cost, net
  token/turn savings, causal cache savings, task-correctness delta,
  `Δcost / Δsuccess`, live Pi/Codex CLI outbound calls, native Claude CLI
  HTTP-hook transport, `claude_http` Hono HTTP duration, and live exercise of
  revocation/`Forget` are strictly unmeasured (`null` / not exercised).**
  Session reuse latency remains owned by `<retention-contract>`.

---

## 1. Governance, independent pre-test review, actual chronology, and budget freeze

### 1.1 Operator seam approval and independent review provenance (no backdating)

Three distinct review milestones govern this work and are kept explicitly
separate without backdating:

1. **Pre-assignment independent scope challenge (`.styrir/brief/turn-by-turn/assignments.md`, *Verification and assignment limits*):** Before the Phase 1 research contracts were filed, an independent scope challenge corrected six baseline assumptions (capture completion differs from hook exit; Pi's staged projection can survive a skip; trace persistence precedes final authorization; deterministic recall can bypass the relevance floor; diagnostic mock usage is synthetic; and `<retention-contract>` already owns reuse latency). As `assignments.md` states verbatim, *"These are scope decisions. They do not constitute implementation review."*
2. **Operator five-seam approval (`2026-12-23T13:54:33.401Z`):** Before any Phase 1 harness script, test check, or disposable verification service was written or executed, the operator explicitly approved all five Phase 1 test seams in response to *"Do you approve these five test seams?"* with **"Yes"** at **`2026-12-23T13:54:33.401Z`** (verified by the coordinator, logged in `.styrir/brief/turn-by-turn/coordination.md`, and recorded in durable Verk notes on `<labels-contract>` and `<cost-contract>` under the authors' native identities; private thread/session/message IDs are excluded from this public file): (1) plugin hooks, (2) service HTTP, (3) outbound model requests, (4) agent actions, (5) offline conversation labels.
3. **Pre-test independent coordinator scope review for Slice 8C-Min (`2026-12-23T16:23Z`):**
   - **Earlier slices (8A `offline-cost-v1`, 8B-v1 `live-latency-8b-v1`, 8B-v2-prep `live-latency-8b-v2-prep`, 8B-v2 `live-latency-8b-v2`):** Each ran after operator seam confirmation and coordinator plan/budget authorization, **with no separate pre-test independent Verk review decision opened on those earlier harness scripts prior to execution**. When the initial proof record was submitted to independent Verk review, it was rejected for failing to show pre-test independent review, overclaiming warm-up-matched host calls, naming the proof file with a tracker ID, and four non-blocking precision defects.
   - **Slice 8C-Min (`claude-warm-matched-8c-v1`):** Following that rejection, the author prepared a strictly read-only repair proposal (`0` writes, `0` leases, `0` launches). The coordinator independently reviewed and approved the 8C-Min design, negative-test controls, warm-up protocol, silent-baseline separation, budgets, and tracker-free filename (`docs/ops/phase1-host-cost-and-pi-cache.md`) at **`2026-12-23T16:23Z`** (recorded in `.styrir/brief/turn-by-turn/coordination.md`, *Independent pre-test scope review · 2026-12-23T16:23Z*) **strictly before** `claude-warm-matched-8c-v1/plan.json` (`16:24:18Z`), offline TDD RED (`16:25:19Z`), TDD GREEN (`16:27:41Z`), Seatbelt OS preflight (`16:27:42Z`), and the live 8C-Min run (`16:29:21Z`). As `coordination.md` notes explicitly, this `16:23Z` coordinator review is distinct from a Verk verdict and does **not** retroactively cover earlier slices.

### 1.2 Actual chronological order (authoritative UTC mtimes and JSON timestamps)

| UTC timestamp | Slice / Artifact | Verified ordering, provenance & scope |
|---|---|---|
| `2026-12-23T13:54:33.401Z` | Operator seam approval | Explicit operator `"Yes"` approving all five Phase 1 seams (durable Verk notes + `coordination.md`). |
| `2026-12-23T15:35:00Z` *(initial freeze; mtime `15:37:38Z`)* | `offline-cost-v1/plan.json` | Slice 8A plan frozen (`T1–T8`, `C1–C5`, `<=5s`/check, `<=15s` comb., `17` input digests). **Provenance note:** On first run, `run-offline-cost-audit.mjs` failed closed on a 1-hex-char SHA-256 transcription typo for `outbound-redacted-ordinary-t3.json`; fixing that single hex digit updated `plan.json`'s mtime to `15:37:38Z` (after `01-tdd-red.log` and `02-tdd-green.log`) without altering any frozen case, order, or budget, and the offline audit was re-executed once (`1` offline audit re-execution; `0` live retries). |
| `2026-12-23T15:35:29Z` | `offline-cost-v1/evidence/01-tdd-red.log` | Slice 8A TDD RED (`0/8` passed, `8/8` failed on targeted assertions, `1.90 ms`). |
| `2026-12-23T15:37:19Z` | `offline-cost-v1/evidence/02-tdd-green.log` | Slice 8A TDD GREEN (`8/8` passed, `4.43 ms`). |
| `2026-12-23T15:37:48Z` | `offline-cost-v1/{cleanup.json, manifest.json}` | Slice 8A offline audit (`8.216 ms`, combined `14.546 ms`), `17/17` input digests verified, `12` hashed files archived. |
| `2026-12-23T15:44:57Z` *(JSON `15:46:00Z`)* | `live-latency-8b-v1/plan.json` | Slice 8B-v1 frozen order (`18` matched direct-hook probes + `ISO-01..04`) and budget (`1` service, `26/30` reqs, `<=600s`, `0` CLIs, `0` retries) written before TDD RED. |
| `2026-12-23T15:45:29Z` | `live-latency-8b-v1/evidence/01-tdd-red.log` | Slice 8B-v1 TDD RED (`0/6` passed, `6/6` failed, `0.95 ms`). |
| `2026-12-23T15:47:24Z` | `live-latency-8b-v1/evidence/02-tdd-green.log` | Slice 8B-v1 TDD GREEN (`6/6` passed, `1.57 ms`, combined `2.52 ms`). |
| `2026-12-23T15:48:52Z–15:49:38Z` | `live-latency-8b-v1/{cleanup.json, manifest.json}` | Slice 8B-v1 live run (`26/30` reqs, `78,589 ms`, Doctor `7/7`, `0` retries, teardown verified); fixture `projectId` plant defect preserved honestly (`6/6` active probes empty, `ISO-04` invalid). |
| `2026-12-23T15:54:17Z` *(JSON `15:55:00Z`)* | `live-latency-8b-v2-prep/plan.json` | Slice 8B-v2 offline repair plan & trimmed budget (`21/24` reqs, `PRE-01` gate, byte-identical `ISO-04`, exclusive cursor rule) written before TDD RED. |
| `2026-12-23T15:54:56Z–15:56:51Z` | `live-latency-8b-v2-prep/{01-red, 02-green, cleanup, manifest}` | Slice 8B-v2-prep TDD RED (`0/7`, `2.16 ms`) → GREEN (`7/7`, `2.95 ms`) → read-only v1 re-audit (`2.23 ms`, `0` live services, `4/4` prior files untouched). |
| `2026-12-23T15:59:22Z–16:00:00Z` | `live-latency-8b-v2/{service.log, 03-results, cleanup, summary, manifest}` | Authorized Slice 8B-v2 single live execution (`21/24` reqs, `~53 s`, Doctor `7/7`, `PRE-01` passed, `12/12` matched, `6/6` active hits, `ISO-04` `valid_invariant`, `0` retries, teardown verified). |
| `2026-12-23T16:13:23Z` | Initial independent Verk review verdict | Initial local proof rejected (pre-test independent review missing, warm-up gap on host calls, tracker ID in filename, plus 4 nits); read-only repair proposal requested. |
| `2026-12-23T16:23Z` | Independent pre-test scope review (`coordination.md`) | Coordinator independently reviewed and approved Slice 8C-Min plan, negative controls, warm-up protocol, silent-baseline separation, budgets, and tracker-free filename **before** any Slice 8C test was written. |
| `2026-12-23T16:24:18Z` | `claude-warm-matched-8c-v1/plan.json` | Slice 8C-Min frozen order (`WARMUP-01` + `PAIR-A/B` order-balanced active + `PAIR-C/D` silent baselines + `PRE-01`/`ISO-04`) and budget (`1` service, `19/22` reqs, `9/9` CLIs `<=45s`, `<=10 min`, `0` retries) written before tests. |
| `2026-12-23T16:25:19Z` | `claude-warm-matched-8c-v1/evidence/01-tdd-red.log` | Slice 8C-Min TDD RED (`0/8` passed, `8/8` failed on negative controls `N1–N8`, `86.97 ms` total / `6.92 ms` suite). |
| `2026-12-23T16:27:41Z` | `claude-warm-matched-8c-v1/evidence/02-tdd-green.log` | Slice 8C-Min TDD GREEN (`8/8` passed, `88.96 ms` total / `6.18 ms` suite). |
| `2026-12-23T16:27:42Z` | `claude-warm-matched-8c-v1/evidence/03-sandbox-preflight.json` | Seatbelt OS preflight (`10/10` passed, `954.8 ms`, read-only Apple-signed `/usr/bin/mktemp` shim, unwritable `harness-bin` `EPERM`, combined offline `1,130.7 ms << 15s`). |
| `2026-12-23T16:29:21Z–16:30:25Z` | `claude-warm-matched-8c-v1/{04-results, cleanup, summary, manifest}` | Authorized Slice 8C-Min single live run (`67,939 ms`, `9/9` sandboxed Claude CLIs, `19/22` reqs, `0` retries, Doctor `7/7`, `PRE-01` ok, `ISO-04` `valid_invariant`, `scored.valid=true`, teardown verified, `22` hashed files). |

### 1.3 Frozen budgets vs. actual consumption across all five slices

| Slice | Isolated services (actual / cap) | Synthetic service reqs excl. `/ready` & Doctor | Host CLIs (actual / cap) | Wall / offline check time (actual / cap) | Retries / re-executions | Pi or Codex CLI / Paid inference / Product edits / Suite additions |
|---|---:|---:|---:|---|---|---|
| **8A · `offline-cost-v1`** | `0 / 0` | `0 / 0` | `0 / 0` | `1.90` + `4.43` + `8.216` = **`14.546 ms`** (`<=5s` each, `<=15s` comb.) | `0` live retries; `1` offline audit re-execution after 1-char digest typo fix in `plan.json` | `0 / 0 / 0 / 0` |
| **8B-v1 · `live-latency-8b-v1`** | `1 / 1` (port `63601`, Doctor `7/7`) | **`26 / 30`** | `0 / 0` | Offline TDD `2.52 ms`; live **`78,589 ms / 600,000 ms`** | `0` retries | `0 / 0 / 0 / 0` |
| **8B-v2-prep · `live-latency-8b-v2-prep`** | `0 / 0` | `0 / 0` | `0 / 0` | `2.16` + `2.95` + `2.23` = **`7.34 ms`** (`<=5s` each, `<=15s` comb.) | `0` retries | `0 / 0 / 0 / 0` |
| **8B-v2 · `live-latency-8b-v2`** | `1 / 1` (port `49928`, Doctor `7/7`) | **`21 / 24`** (planned `21`) | `0 / 0` | Live **`~53,000 ms / 600,000 ms`** | `0` retries | `0 / 0 / 0 / 0` |
| **8C-Min · `claude-warm-matched-8c-v1`** | `1 / 1` (port `57738`, Doctor `7/7`) | **`19 / 22`** (planned `19`) | **`9 / 9`** (`<=45s`/CLI, `--tools ""`) | Offline `1,130.7 ms` (`<=5s` each, `<=15s` comb.); live **`67,939 ms / 600,000 ms`** | `0` retries | `0 / 0 / 0 / 0` |

---

## 2. Live acceptance mapping, evidence boundaries, and statistical limits

| Contract acceptance requirement | Status in Phase 1 | Evidence & explicit limit |
|---|---|---|
| Verify `Pi:1825` prepends evidence (and staged compaction at `:1741-1742`) | **Measured (static UTF-8 contract)** | Verified at `2a09ef2c` (`sha256: 71fa9ed6...`, `pi_runtime_loaded: false`); staged projection survives no-token (`:1745`), client-skip (`:1756`), empty-recall (`:1822`), and recall-error (`:1842`) exits. |
| Treat diagnostic usage as synthetic (no stub billing/savings inference) | **Enforced & verified** | Stub usage `{input_tokens: 10, output_tokens: 4}` and non-billed `chars/4` estimates are rejected by `T1` (8A) and `N7` (8C) guards; zero billing or savings claims made. |
| Compare matched host calls including silence, holding projection, evidence, trust framing & warm-up fixed | **Measured on Claude Code (`2.1.357`) under 8C-Min warm-up protocol; Pi projection replay offline only; partial across hosts** | **8C-Min** compares `2` order-balanced warm active Claude CLI pairs (`PAIR-A/B`, `+463 B` wire / `+429 B` memory, identical `system[]`, unmodified `[UNTRUSTED DATA]` framing, fixed empty projection `none`/`0 B`, `stripEquivalent: true`) plus `2` separate warm silent baselines (`PAIR-C` unrelated, `PAIR-D` `"ok"`, never credited as withholding) after `1` excluded warm-up (`WARMUP-01`). **Limits:** One warm-up fixes the protocol but cannot guarantee identical cache state; Claude Code has no staged compaction projection (Pi staged projection is held fixed only in offline static replay); Codex/Pi CLI and native Claude HTTP-hook CLI are unmeasured. |
| Compare prefix vs. later placement in isolated replay only; no shipped prompt move | **Measured (offline static replay only)** | 8A `04-pi-placement-counterfactual.json`: `1/5` byte-0 base (`0 B` min LCP) on prefix vs. `5/5` byte-0 base (`14,798 B` min LCP) on after-stable placement; `0` product changes. |
| Separate hook & service `p50`/`p95` | **Measured (sample-scoped)** | Separated in 8C-Min (`n = 8` warm Claude CLI calls), 8A (`n = 8` frozen Claude CLI calls), and 8B-v2 (`n = 4`/path direct isolated hooks); `claude_http` Hono duration `null` (`unlogged_before_hono_logger`). |
| Separate retained vs. new tokens/bytes | **Measured in exact UTF-8 bytes + non-billed `chars/4` estimates; billed tokens `null`** | 8A `m1-live-pair-v1` (3 turns): `1,288 B` retained (`60.0%`, `3` block-calls, est `321` non-billed) vs. `859 B` new (`40.0%`, `2` blocks, est `214` non-billed) = `2,147 B` total; T3 silent turn carries `859 B` retained + `0 B` new. 8C-Min single-turn pairs: `0 B` retained, `429 B` new (est `107` non-billed) on active ordinary arms. |
| Actual `cache_read_input_tokens`, uncached input, task correctness, total USD cost, net savings & `Δcost / Δsuccess` | **Unmeasured (`null`)** | Blocked by Phase 1 zero-paid-inference and stub-LLM boundaries; refusal-to-divide guard (`T4` / `N7`) verified offline (`additionalSuccesses <= 0` never divides; cache misses never double-counted). |
| Leave reuse latency to `<retention-contract>` | **Respected** | `m1-live-pair-v1` read strictly offline for byte/timing accounting; reuse latency stays owned by `<retention-contract>`. |
| Preserve grants, revocation, `Forget`; report revision, failures & limits; zero suite growth | **Preserved (`0` product edits); grants exercised; revocation & `Forget` NOT exercised** | `ISO-01` (`401` excluded in 8B-v1) and `ISO-04` (`valid_invariant` in 8B-v2 and 8C-Min) exercised grant/project boundaries. **Revocation and `Forget` were preserved via `0` product edits and were NOT exercised in this contract.** 8B-v1 fixture failure preserved honestly; `0` suite cases/processes/timers added. |
| Before new tests confirm seams with operator and resolve budgets and independent review; freeze separate run limits before trials | **Met for Slice 8C-Min; earlier slices had pre-assignment scope challenge & coordinator authorization only (no backdating)** | Operator 5-seam approval `13:54:33.401Z`; pre-assignment scope challenge in `assignments.md`; independent pre-test coordinator scope review of 8C-Min at `16:23Z` before `plan.json` (`16:24:18Z`), TDD (`16:25:19Z`–`16:27:41Z`), Seatbelt (`16:27:42Z`), and live run (`16:29:21Z`). |

### 2.1 Explicit `p50`/`p95`, warm-up protocol, and no-population-claim limits

- **No population claims (`population_claims_allowed: false`):** All timing
  tables come from small, fixed-order synthetic samples on one idle `arm64`
  macOS workstation (`n = 8` scored warm calls in 8C-Min with `n = 2` per
  subgroup; `n = 8` pooled frozen calls in 8A; `n = 6`/path in 8B-v1;
  `n = 4`/path and `n = 2` active hits/path in 8B-v2).
- **Warm-up protocol limit (`identical_cache_state_guaranteed: false`):** In
  Slice 8C-Min, running `1` excluded warm-up (`WARMUP-01`) before scored pairs
  fixes the experimental protocol and removes the cold-start jump observed on
  first launch (`3,230 ms` vs. `1,515–1,700 ms`), **but cannot guarantee
  identical OS page-cache, Ollama embedder, or service state across
  invocations**. Order-balanced active pairs (`PAIR-A` `ord → wh` and `PAIR-B`
  `wh → ord`) mitigate directional drift, and every within-pair delta and raw
  invocation is reported individually.
- **No cross-run causal stage attribution:** Distinct runs (`8A`, `8B-v1`,
  `8B-v2`, `8C-Min`) are never pooled into one distribution, and latency
  differences are never attributed to an unmeasured internal stage.

---

## 3. Slice 8C-Min: Warm-up-matched Claude Code host-call comparison (`claude-warm-matched-8c-v1`)

Executed once after independent pre-test coordinator scope review (`16:23Z`),
frozen `plan.json` (`16:24:18Z`), offline negative-control TDD (`8/8` RED→GREEN
in `86.97 ms` / `88.96 ms`), and macOS Seatbelt OS preflight (`10/10` checks in
`954.8 ms`, verifying signed Apple `/usr/bin/mktemp` shim, unwritable
`harness-bin` `EPERM`, and loopback allowlist; combined offline `1,130.7 ms`).

- **Live controls verified:** `1/1` clean `2a09ef2c` service (port `57738`,
  Doctor `7/7`, real local Ollama `nomic-embed-text:v1.5`), `19/22` synthetic
  requests, `9/9` sandboxed Claude Code (`2.1.357`) CLI launches (`--tools ""`,
  wiped identical anonymous home before every call, `autoMemoryEnabled: false`,
  `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`, constant deterministic stub response
  `"Stub ok."` with zero incrementing counter), `PRE-01-INV-BEFORE` `passed=true`
  (`kestrelVerified=true`, `2` IDs), `ISO-04-INV-AFTER` `status=valid_invariant`
  (byte-identical tuple, `containsForbidden=false`), `0` retries, `67,939 ms`.

### 3.1 Within-pair deltas (`ordinary − withheld`) — active pairs vs. separate silent baselines

*In every pair below, `system[]` is byte-identical across arms, compaction
projection is held fixed empty (`none`, `0 B`), `[UNTRUSTED DATA]` trust framing
is verified unmodified on active ordinary arms, and outbound strip-equivalence
(`DEFAULT_VOLATILE_ALLOWLIST`, ignoring only `metadata.user_id`, `diffs: []`)
is `true`. Silent baselines (`PAIR-C`, `PAIR-D`) have `0` pre-removal results on
both arms and are **never credited as successful withholding**.*

| Pair ID | Classification & Order | Credited Withholding? | `Δ` Raw Wire B | `Δ` Mem UTF-8 B (non-billed `chars/4`) | `Δ` CLI Wall (ms) | `Δ` Pre-HTTP Lead (ms) | `Δ` Wire RTT (ms) | `Δ` Svc HTTP (ms) | `Δ` Hybrid (ms) | `Δ` Post-Hook→Outbound (ms) |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **`PAIR-A-ACTIVE-ORD-FIRST`** | `active_matched_pair` (`ord → wh`) | **yes** | **`+463 B`** | **`+429 B`** (`+107`) | `+31.085` | `-50.993` | `-14.575` | `-14` | `0` | `+96.907` |
| **`PAIR-B-ACTIVE-WH-FIRST`** | `active_matched_pair` (`wh → ord`) | **yes** | **`+463 B`** | **`+429 B`** (`+107`) | `+109.448` | `-4.728` | `+3.643` | `+4` | `-1` | `+109.730` |
| **`PAIR-C-SILENT-UNRELATED`** | `silent_baseline_comparison` (`ord → wh`) | **no** | `0 B` | `0 B` (`0`) | `+29.124` | `+22.562` | `+5.153` | `+6` | `0` | `+0.883` |
| **`PAIR-D-SILENT-ACK`** | `silent_baseline_comparison` (`ord → wh`) | **no** | `0 B` | `0 B` (`0`) | `+40.756` | `+33.950` | `+0.255` | `-1` | `null` | `+6.211` |

### 3.2 Complete raw per-invocation evidence (all `9` sandboxed Claude CLI calls)

| ID | Pair / Role | Arm | Prompt | Scored? | Raw Wire B | Mem UTF-8 B | CLI Wall (ms) | Pre-HTTP Lead (ms) | Wire RTT (ms) | Svc HTTP (ms) | Proxy Ovhd (ms) | Hybrid (ms) | Svc Non-Retr (ms) | Post-Hook→Outbound (ms) |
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

| Delay component (directly measured boundary-to-boundary) | All scored warm (`n = 8`, incl. 4 silent) `p50` / `p95` (`min–max`) | Warm active ordinary (`n = 2`) raw | Warm active withheld (`n = 2`) raw | Warm silent unrelated (`n = 2`) raw | Warm silent ack (`n = 2`) raw |
|---|---:|---:|---:|---:|---:|
| **CLI total wall (`cliWallMs`)** | **`1,598.272` / `1,696.293 ms`** (`1,515.2–1,699.7`) | `1,690.0, 1,699.7` | `1,658.9, 1,590.2` | `1,606.3, 1,577.2` | `1,556.0, 1,515.2` |
| **Host pre-HTTP lead (`hostPreHttpLeadMs`)** | **`1,370.391` / `1,411.475 ms`** (`1,359.7–1,412.5`) | `1,361.5, 1,359.7` | `1,412.5, 1,364.4` | `1,387.8, 1,365.2` | `1,409.5, 1,375.6` |
| **Loopback wire RTT (`wireRttMs`)** | **`83.613` / `98.119 ms`** (`2.13–100.12`) | `85.54, 94.41` | `100.12, 90.76` | `81.68, 76.53` | `2.39, 2.13` |
| **Service HTTP (`serviceHttpMs`, cursor)** | **`82.0` / `96.25 ms`** (`0–98`) | `84, 93` | `98, 89` | `80, 74` | `0, 1` |
| **Proxy RTT overhead (`wire − service`)** | **`1.722` / `2.48 ms`** (`1.13–2.53`) | `1.54, 1.41` | `2.12, 1.76` | `1.68, 2.53` | `2.39, 1.13` |
| **Service hybrid retrieval (`n = 6` non-ack)** | **`5.0` / `5.0 ms`** (`4–5`) | `5, 4` | `5, 5` | `5, 5` | `null, null` (`hybridRan: false`) |
| **Service non-retrieval (`service − hybrid`)** | **`77.0` / `91.6 ms`** (`0–93`) | `79, 89` | `93, 84` | `75, 69` | `0, 1` |
| **Post-hook to outbound LLM (`postHookToOutboundMs`)** | **`134.063` / `237.146 ms`** (`128.3–238.0`) | `235.5, 238.0` | `138.6, 128.3` | `129.3, 128.4` | `137.2, 131.0` |
| **Downstream model latency** | **unmeasured (stub)** | unmeasured | unmeasured | unmeasured | unmeasured |

- **Direct observations (zero internal stage causal attribution):**
  1. `WARMUP-01` took `3,230.058 ms` (`2,856.264 ms` pre-HTTP lead), while all `8` subsequent warm calls took `1,515.2–1,699.7 ms` (`1,359.7–1,412.5 ms` pre-HTTP lead).
  2. On both order-balanced active pairs, `ordinary` vs. `withheld` produced an identical `+463 B` raw wire delta (`+429 UTF-8 B` memory block, non-billed `chars/4` estimate `+107`), `cliWallMs` deltas of `+31.085 ms` (`PAIR-A`) and `+109.448 ms` (`PAIR-B`), and `postHookToOutboundMs` deltas of `+96.907 ms` (`PAIR-A`) and `+109.730 ms` (`PAIR-B`). Because no sub-stage inside `runir-recall.sh` or Claude CLI was instrumented between hook HTTP exit and `POST /v1/messages`, this `+96.9–109.7 ms` interval is reported strictly as a boundary-to-boundary observation without attributing it to a specific internal stage.
  3. On silent `"ok"` calls (`PAIR-D`), service HTTP was `0–1 ms`, yet end-to-end Claude CLI wall remained `1,515.2–1,556.0 ms` (`1,375.6–1,409.5 ms` pre-HTTP lead).

---

## 4. Slice 8A: Offline retained-vs-new byte audit and Pi static counterfactual (`offline-cost-v1`)

All findings in Section 4 were computed offline from `17` SHA-256-verified
frozen inputs (`8.216 ms`, `0` live calls, `pi_runtime_loaded: false`; `8/8`
TDD RED→GREEN in `1.90 ms` / `4.43 ms`).

### 4.1 Retained vs. new memory bytes on frozen Claude Code payloads

- **Single-turn matched pair (`<observation-contract>/claude-pair-v2`):**
  `ordinary = 18,455 B` vs. `withheld = 17,992 B` compact redacted JSON
  (`+463 B` compact delta; `+461 B` raw summary delta); `newTurn = 1` block
  (`429 UTF-8 B`, `427` chars, non-billed `chars/4` estimate `107`),
  `retained = 0 B`, `system[]` byte-identical (`14,934 UTF-8 B`,
  `systemCanonicalHash = 78dda769...`). *Note: `claude-pair-v2` compared cold
  `ordinary` (`2,020 ms` pre-HTTP lead, `114 ms` service HTTP) against warm
  `withheld` (`1,182 ms` pre-HTTP lead, `82 ms` service HTTP), so it is used
  only for byte accounting and cold-vs-warm reference — warm-matched host
  timing comes strictly from Slice 8C-Min (§3).*
- **3-turn continued Claude Code session (`<retention-contract>/m1-live-pair-v1`):**
  Within-arm memory-block accounting (both arms carried identical memory bytes
  because fail-closed simulation kept fresh delivery; cross-arm utility/savings
  comparisons are excluded because T2/T3 stub assistant text differed across
  arms due to a global turn counter):

| Turn | Prompt role / silence class | Compact redacted wire bytes (raw summary bytes) | Retained prior blocks (`count` / UTF-8 B / non-billed `chars/4`) | New current-turn blocks (`count` / UTF-8 B / non-billed `chars/4`) | Total memory in call (`count` / UTF-8 B / non-billed `chars/4`) |
|---:|---|---:|---:|---:|---:|
| **T1** | Active handoff (`service_hybrid_selected`) | `18,455 B` (`18,520 B`) | `0` / **`0 B`** / `0` | `1` / **`429 B`** / `107` | `1` / **`429 B`** / `107` |
| **T2** | Follow-up (`service_hybrid_selected`, redundant copy) | `19,223 B` (`19,288 B`) | `1` / **`429 B`** / `107` | `1` / **`430 B`** / `107` | `2` / **`859 B`** / `214` |
| **T3** | Silent turn (`"Check whether draft.json is valid JSON."`, `service_empty_scoped`) | `19,506 B` (`19,571 B`) | `2` / **`859 B`** / `214` | `0` / **`0 B`** / `0` | `2` / **`859 B`** / `214` |
| **3-turn cumulative (per arm)** | `2` active + `1` silent | `57,184 B` | **`3` block-calls / `1,288 B` (`60.0%`)** / est `321` | **`2` blocks / `859 B` (`40.0%`)** / est `214` | **`5` block-calls / `2,147 B` (`100%`)** / est `535` |

- **Frozen timing reference (`n = 8` pooled across `claude-pair-v2` + `m1-live-pair-v1`, incl. `2` cold & `2` silent T3):** Host pre-HTTP lead `p50 / p95 = 1,128 / 2,060.95 ms` (cold `2,020–2,083 ms`, warm `1,083–1,182 ms`); wire RTT `84.4 / 127.475 ms`; service HTTP `82.5 / 124.4 ms`; proxy RTT overhead `1.9 / 3.075 ms`; hybrid `5.0 / 12.3 ms`; service non-retrieval `78.0 / 112.1 ms`. Cross-arm leakage = `0`; `1` HTTP `401` denied control (`direct-controls-v3`) excluded from quiet/savings denominators.

### 4.2 Pi static source contract & 5-turn prefix-vs-after-stable counterfactual (`pi_runtime_loaded: false`)

- **Static UTF-8 verification** of `plugins/runir-pi/extensions/runir-memory.ts`
  (`sha256: 71fa9ed6ec4c70c09e95e74581415000b0259265e735e3817353e9191a1cbd23`,
  `piRuntimeLoaded: false`, `piProductModified: false`):
  - `:1737` `takeStagedProjection(state, ctx)` consumes staged compaction projection first.
  - `:1741-1742` `stagedResult(base)` prepends `${staged}\n\n${base}`.
  - Staged projection survives every negative exit: **no-token return at `:1745`**, **client-skip return at `:1756`**, **empty-recall return at `:1822`**, and **recall-error return at `:1842`**. *(Note: frozen `04-pi-placement-counterfactual.json` recorded `skipReturnLine: 1745` pointing to the no-token early return rather than `:1756`; the frozen JSON is preserved untouched and corrected here.)*
  - `:1825` builds `${prepend}\n\n${event.systemPrompt}` and passes it to `stagedResult(base)` at `:1826`.
- **Controlled 5-turn isolated counterfactual** (`04-pi-placement-counterfactual.json`): holds base `systemPrompt` (`14,798 UTF-8 B`), verbatim `<relevant-memories>` evidence (`350 B` T1 / `351 B` T2), staged compaction projection (`239 B` on T4 skip & T5 `503`), `[UNTRUSTED DATA]` framing, and total prompt bytes identical across placements:

| Turn | Condition (`skipped` / `recallError` / `stagedBytes` / `recallBytes`) | Total UTF-8 B (identical) | Prefix: base offset / byte-0 preserved / LCP with prev turn | After-stable: base offset / byte-0 preserved / LCP with prev turn |
|---:|---|---:|---|---|
| **T1** | Active handoff (`false` / `false` / `0 B` / `350 B`) | `15,150 B` | `+352 B` / `false` / `—` | `0 B` / `true` / `—` |
| **T2** | Updated recall (`false` / `false` / `0 B` / `351 B`) | `15,151 B` | `+353 B` / `false` / **`223 B`** | `0 B` / `true` / **`15,023 B`** |
| **T3** | Silent `"ok"` skip (`true` / `false` / `0 B` / `0 B`) | `14,798 B` | `0 B` / `true` / **`0 B`** | `0 B` / `true` / **`14,798 B`** |
| **T4** | Silent `"ok"` + staged compaction (`true` / `false` / `239 B` / `0 B`) | `15,039 B` | `+241 B` / `false` / **`0 B`** | `0 B` / `true` / **`14,798 B`** |
| **T5** | Recall `503` + staged survival (`false` / `true` / `239 B` / `0 B`) | `15,039 B` | `+241 B` / `false` / `15,039 B` | `0 B` / `true` / `15,039 B` |
| **Summary** | `5` turns, identical bytes & framing | `14,798–15,151 B` | **`1/5` byte-0 base** · min LCP **`0 B`** · max LCP `15,039 B` | **`5/5` byte-0 base** · min LCP **`14,798 B`** (`100%` stable base) · max LCP `15,039 B` |

- **Strict counterfactual boundary:** Establishes structural byte-0 prefix
  stability only. `providerCacheSavingsUsd`, `cacheReadInputTokensDelta`,
  `cacheCreationInputTokensDelta`, and `taskCorrectnessDelta` remain **`null`**.

---

## 5. Slices 8B-v1, 8B-v2-prep, and 8B-v2: Direct isolated hook latency (`0` host CLIs)

### 5.1 Slice 8B-v1 preserved fixture failure & raw empty-recall rows (`live-latency-8b-v1`)

Slice 8B-v1 (`1/1` service on port `63601`, Doctor `7/7`, `26/30` synthetic
requests, `78,589 ms`, `0` host CLIs, `0` retries) exposed one harness plant
defect and one product observability gap (both preserved without retrying):

1. **Harness plant defect (`project` vs. `projectId`):** `run-live-latency-8b.mjs`
   planted synthetic records with `project: "project:kestrel-trace"` instead of
   bare `projectId: "kestrel-trace"` + `tags: ["project:kestrel-trace", ...]`.
   Scoped grants therefore filtered out planted records: all **6/6** active
   probes (`CS-01/04`, `CH-01/04`, `CX-01/04`) returned `0 results` (reclassified
   in `live-latency-8b-v2-prep` as **`active_missed_empty`**, never unrelated
   silence), and **`ISO-04` failed (`inconclusive_empty_baseline`**, also noting
   a before/after request-tuple mismatch).
2. **Product observability gap:** `src/app/routes/claude-http-hook.ts:212`
   mounts `/hooks/claude/user-prompt-submit` before the Hono URL logger, so
   `service.log` had zero Hono HTTP duration lines for `claude_http` (`4`
   standalone `memory-hybrid` lines `[3, 4, 4, 5] ms` kept strictly
   `ambiguous_batch_log_unassigned` in v1 due to missing per-probe cursors).
3. **Valid controls established by 8B-v1:** `ISO-01` (`codex_hook` invalid token
   `401`) passed and was excluded from silence/timing denominators; zero-request
   client skip (`codex_hook` `"ok"`, `0` HTTP reqs) was separated from server
   adaptive skip (`claude_shell` / `claude_http` `"ok"`).

Compact raw 8B-v1 per-invocation timings (all `18` probes; active probes marked `active_missed_empty` per v2-prep re-audit):

| Path | Raw probes `(id: kind/warmth → hookWall / localOvhd / wireRTT / svcHttp / hybrid ms)` |
|---|---|
| `claude_shell` (`n=6`, `6` HTTP) | `CS-01` active[cold,miss]: `655.1 / 612.0 / 43.1 / 41 / 6`; `CS-02` ack: `381.7 / 379.8 / 1.9 / 0 / —`; `CS-03` unrel: `415.6 / 377.9 / 37.7 / 37 / 3`; `CS-04` active[warm,miss]: `411.7 / 375.5 / 36.2 / 35 / 3`; `CS-05` ack: `377.8 / 376.1 / 1.6 / 1 / —`; `CS-06` unrel: `411.9 / 372.1 / 39.8 / 39 / 3` |
| `claude_http` (`n=6`, `6` HTTP, Hono unlogged) | `CH-01` active[cold,miss]: `44.9 / 0 / 44.9 / — / —`; `CH-02` ack: `1.8 / 0 / 1.8 / — / —`; `CH-03` unrel: `40.3 / 0 / 40.3 / — / —`; `CH-04` active[warm,miss]: `36.7 / 0 / 36.7 / — / —`; `CH-05` ack: `2.2 / 0 / 2.2 / — / —`; `CH-06` unrel: `38.6 / 0 / 38.6 / — / —` |
| `codex_hook` (`n=6`, `4` HTTP, `2` client skips) | `CX-01` active[cold,miss]: `381.3 / 348.1 / 33.2 / 32 / 3`; `CX-02` ack[0 HTTP]: `62.7 / 62.7 / — / — / —`; `CX-03` unrel: `116.0 / 78.5 / 37.5 / 36 / 3`; `CX-04` active[warm,miss]: `120.8 / 82.4 / 38.4 / 37 / 3`; `CX-05` ack[0 HTTP]: `66.4 / 66.4 / — / — / —`; `CX-06` unrel: `112.3 / 77.1 / 35.3 / 34 / 3` |

### 5.2 Slice 8B-v2-prep offline repair & Slice 8B-v2 live active-hit verification

`live-latency-8b-v2-prep` (`0` services, `7/7` TDD RED→GREEN in `2.16 ms` /
`2.95 ms`, read-only v1 re-audit `2.23 ms`) repaired `projectId` planting,
added a pre-probe active scope gate (`PRE-01-INV-BEFORE`), enforced a
byte-identical `ISO-04-INV-AFTER` request tuple, added exclusive per-probe
`standaloneLines.length` cursors for `claude_http`, and trimmed the budget to
`21` planned / `24` cap (omitting already-proven `ISO-01` and redundant repeats).

Executed once in `live-latency-8b-v2` (`1/1` service port `49928`, Doctor `7/7`,
**`21/24`** synthetic reqs, `~53 s`, `0` host CLIs, `0` retries):
`PRE-01-INV-BEFORE` `passed=true` (`2` IDs), **`12/12` matched** (**`6/6` active
hits**, `0` `active_missed_empty`), **`ISO-04-INV-AFTER` `valid_invariant`**
(`requestTupleIdentical=true`, `containsForbidden=false`).

| Path (`n = 4`: `active[first_call], ack[warm], unrelated[warm], active[warm]`) | HTTP calls / Client skips | Active hits (`n`) | Active-hit hook wall (`first_call / warm`, `p50` / `p95`) | Active-hit service HTTP (`first_call / warm`, `p50` / `p95`) | All-probe hook wall (`p50` / `p95`) | All-probe local hook overhead (`p50` / `p95`) | Server silence (`ack / unrel`) |
|---|---:|---:|---:|---:|---:|---:|---|
| **`claude_shell`** (`runir-recall.sh`) | `4 / 0` | 2 | **`817.777` / `628.836 ms`** (`723.307` / `808.33`) | **`79` / `100 ms`** (`89.5` / `98.95`) | `590.322` / `789.436 ms` | `506.494` / `704.83 ms` | `2` (`1` / `1`) |
| **`claude_http`** (`/hooks/claude/...`) | `4 / 0` | 2 | **`73.51` / `65.249 ms`** (`69.38` / `73.097`) | `null` (`unlogged_before_hono_logger`) | `60.29` / `72.271 ms` | `0` / `0 ms` | `2` (`1` / `1`) |
| **`codex_hook`** (`runir_user_prompt.py`) | `3 / 1` | 2 | **`435.487` / `164.023 ms`** (`299.755` / `421.914`) | **`89` / `76 ms`** (`82.5` / `88.35`) | `167.697` / `395.87 ms` | `86.547` / `305.473 ms` | `1` (`0` / `1`) |

Complete raw `live-latency-8b-v2` per-invocation timings (`12` probes; zero cross-run causal attribution):

| ID | Path | Prompt | Warmth | Classification | HTTP? | Hook wall (ms) | Local ovhd (ms) | Wire RTT (ms) | Proxy ovhd (ms) | Service HTTP (ms) | Hybrid (ms) | Svc non-retr (ms) | Cursor / log association |
|---|---|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| `CS-01` | `claude_shell` | `active` | `first_call` | `service_hybrid_selected` | yes | `817.777` | `736.219` | `81.558` | `2.558` | `79` | `5` | `74` | `hono_logged` |
| `CS-02` | `claude_shell` | `ack` | `warm` | `server_adaptive_skip` | yes | `480.482` | `478.338` | `2.144` | `2.144` | `0` | `null` | `0` | `hono_logged` |
| `CS-03` | `claude_shell` | `unrelated` | `warm` | `server_empty_scoped` | yes | `551.807` | `486.031` | `65.776` | `1.776` | `64` | `5` | `59` | `hono_logged` |
| `CS-04` | `claude_shell` | `active` | `warm` | `service_hybrid_selected` | yes | `628.836` | `526.957` | `101.879` | `1.879` | `100` | `5` | `95` | `hono_logged` |
| `CH-01` | `claude_http` | `active` | `first_call` | `service_hybrid_selected` | yes | `73.51` | `0` | `73.51` | `null` | `null` | `5` | `null` | `associated_by_exclusive_per_probe_cursor` |
| `CH-02` | `claude_http` | `ack` | `warm` | `server_adaptive_skip` | yes | `1.958` | `0` | `1.958` | `null` | `null` | `null` | `null` | `no_hybrid_line_emitted` |
| `CH-03` | `claude_http` | `unrelated` | `warm` | `server_empty_scoped` | yes | `55.331` | `0` | `55.331` | `null` | `null` | `5` | `null` | `associated_by_exclusive_per_probe_cursor` |
| `CH-04` | `claude_http` | `active` | `warm` | `service_hybrid_selected` | yes | `65.249` | `0` | `65.249` | `null` | `null` | `4` | `null` | `associated_by_exclusive_per_probe_cursor` |
| `CX-01` | `codex_hook` | `active` | `first_call` | `service_hybrid_selected` | yes | `435.487` | `344.025` | `91.462` | `2.462` | `89` | `4` | `85` | `hono_logged` |
| `CX-02` | `codex_hook` | `ack` | `warm` | `client_pre_http_skip` | no (`0`) | `74.288` | `74.288` | `null` | `null` | `null` | `null` | `null` | `hono_logged` |
| `CX-03` | `codex_hook` | `unrelated` | `warm` | `server_empty_scoped` | yes | `171.371` | `87.009` | `84.362` | `1.362` | `83` | `5` | `78` | `hono_logged` |
| `CX-04` | `codex_hook` | `active` | `warm` | `service_hybrid_selected` | yes | `164.023` | `86.084` | `77.939` | `1.939` | `76` | `5` | `71` | `hono_logged` |

- **Same-run direct-hook observations (sample-scoped, no cross-run attribution):**
  - Warm active-hit wall: `claude_http` (`65.249 ms`, `0 ms` local subprocess overhead) < `codex_hook` (`164.023 ms`, `86.084 ms` local overhead) << `claude_shell` (`628.836 ms`, `526.957 ms` local overhead).
  - Warm ack (`"ok"`) wall: `claude_http` (`1.958 ms`, `server_adaptive_skip`) < `codex_hook` (`74.288 ms`, `0` HTTP reqs `client_pre_http_skip`) << `claude_shell` (`480.482 ms`, `478.338 ms` local overhead + `0 ms` service HTTP).
  - Within 8B-v2 alone, Hono-logged service HTTP overlapped between active hits (`76–100 ms`, `4–5 ms` hybrid) and unrelated-empty calls (`64–83 ms`, `5 ms` hybrid); no internal sub-stage delta is attributed across runs.

---

## 6. Strictly unmeasured metrics, scope boundaries, and follow-ups

1. **Provider-billed tokens, cache telemetry, USD cost, net savings & `Δcost / Δsuccess`:** Strictly **`null` / `unmeasured`** across all five slices. Synthetic stub usage (`{input_tokens: 10, output_tokens: 4}`) is rejected; character-divided estimates (`chars/4`) are strictly non-billed and never priced.
2. **Revocation and `Forget`:** Preserved via `0` product edits and **not exercised** by any slice of this contract.
3. **Host coverage boundaries:** Warm-matched outbound CLI assembly (8C-Min) covers Claude Code (`2.1.357`) shell hook only (`projection = none`, `0 B`). Live Pi CLI outbound calls, live Codex CLI outbound calls, native Claude CLI HTTP-hook transport, and task-correctness delta remain unmeasured.
4. **Hono HTTP duration on `/hooks/claude/user-prompt-submit`:** Strictly **`null` (`unlogged_before_hono_logger`)**; only client `wireRttMs` and cursor-verified `hybridTotalMs` (`5, null, 5, 4 ms`) are reported.
5. **Follow-ups for Phase 2 / future contracts (zero product edits made here):**
   - `src/app/routes/claude-http-hook.ts:212` is mounted before the Hono URL logger, omitting HTTP request-duration logs for `/hooks/claude/user-prompt-submit`.
   - Future contract acceptances should state explicitly whether `"tokens"` means billed provider tokens or byte/character estimates, and whether `"independent review"` requires a pre-test review decision on the plan or post-proof Verk review.

---

## 7. Verified teardown across all five slices

Every slice wrote a verified `cleanup.json` and preserved all prior manifests bit-for-bit:

- **`offline-cost-v1/cleanup.json` (`15:37:48.637Z`):** `0` services/CLIs/paid/external calls, `pi_runtime_loaded: false`, `port_7700_touched: false`, `0` product/suite edits.
- **`live-latency-8b-v1/cleanup.json` (`15:48:52.713Z`):** `service_pid_exited: true`, `service_port_released: true`, `port_7700_untouched: true`, `scratch_clone_and_homes_removed: true`, `claude_shell_leftover_temp_files: []`, `forced_exit_used: false`, `prior_8a_manifest_intact: true`.
- **`live-latency-8b-v2-prep/cleanup.json` (`15:56:51.052Z`):** `0` services/CLIs/paid/external calls, `v1_and_8a_preserved_bit_for_bit: true`.
- **`live-latency-8b-v2/cleanup.json` (`15:59:23.130Z`):** `service_pid_exited: true`, `service_port_released: true`, `port_7700_untouched: true`, `scratch_clone_and_homes_removed: true`, `claude_shell_leftover_temp_files: []`, `forced_exit_used: false`.
- **`claude-warm-matched-8c-v1/cleanup.json` (`16:29:21.569Z`):** `service_pid_exited: true`, `service_port_released: true`, `port_7700_untouched: true`, `scratch_clone_and_homes_removed: true`, `prior_4_manifests_intact: true`, `host_cli_launches_used: 9`, `synthetic_service_requests_used: 19`, `forced_exit_used: false`, `active_resources_at_cleanup: []`.

---

## 8. Complete artifact inventory and SHA-256 verification digests

All relative paths below reside in the primary checkout (gitignored under `/.styrir/` except pinned repository source files at `2a09ef2c`).

### 8.1 Five run manifests (authoritative anchors)

| Relative primary-checkout path | Bytes | SHA-256 |
|---|---:|---|
| `.styrir/runs/<cost-contract>/offline-cost-v1/manifest.json` | 5,876 | `0617d1e89bf24cd70547ef011a3a4bb9e249b1f75a1d7589755bf6d64a9723ed` |
| `.styrir/runs/<cost-contract>/live-latency-8b-v1/manifest.json` | 3,264 | `5f7747e4456b0ac6a53c8b334ae8a46f31d5f2d9c6e25c8503192857f6b6045c` |
| `.styrir/runs/<cost-contract>/live-latency-8b-v2-prep/manifest.json` | 2,493 | `dd5878db35eeab266e74fd44162be9b02e4bf2aff432a03f9275b3e8881f82df` |
| `.styrir/runs/<cost-contract>/live-latency-8b-v2/manifest.json` | 1,442 | `b69c0c0a36d2cc4262ff97c463de5f2942dc5cc9f5b333a2e4817fd7c004dfeb` |
| `.styrir/runs/<cost-contract>/claude-warm-matched-8c-v1/manifest.json` | 4,924 | `c2f288775f5dcf1935cc1e3f5678767bcd667cbda2bb7d6b85d613c07cc83d89` |

### 8.2 Read-only brief documents, pinned repository sources, and frozen cross-contract inputs

| Relative primary-checkout path | Bytes | SHA-256 |
|---|---:|---|
| `.styrir/brief/turn-by-turn/coordination.md` *(incl. `16:23Z` pre-test review)* | 19,191 | `8467c51be6bf6157e090c1bc6473e8f458ebe97b12f659af92163a68b03294b7` |
| `.styrir/brief/turn-by-turn/assignments.md` *(incl. pre-filing scope challenge)* | 19,925 | `4de6ce25b3df929079cc99162efbeda24f685eaf3909f4ec0750769e32620893` |
| `.styrir/brief/turn-by-turn/test-harness.md` | 67,098 | `2841c7de731b1f4bc9ed092f649008250c2ce2532aca06ea345974217d491354` |
| `plugins/runir-pi/extensions/runir-memory.ts` *(static read only)* | 85,493 | `71fa9ed6ec4c70c09e95e74581415000b0259265e735e3817353e9191a1cbd23` |
| `plugins/runir-claudecode/hooks/runir-recall.sh` | — | `e3560a67b737bfeca962fe3fdd117d254d5d9d3981e42055b38c89db3f4502e8` |
| `plugins/runir-claudecode/hooks/lib/http.sh` | — | `bb7a647a7983f21cbc1cb5f210739b989733c037e990b9eeee87d2fe9bf15bbb` |
| `plugins/runir-claudecode/hooks/lib/state.sh` | — | `b25c31baaf6e8fb7b21ab127222886e0b5e9d69d1cd2dd1bff05448c21f1c873` |
| `plugins/runir-claudecode/hooks/runir_git_root.py` | — | `edafd4793f152e304e3642d25588100b3e1fb6a62a84652dc752d84271b0d04e` |
| `plugins/runir-codex/hooks/runir_user_prompt.py` | — | `a4e47ca5a2ec0f1a80b16f6040c7e17dff401c5057d4b6de3778b939d0613d98` |
| `plugins/runir-codex/hooks/recall_filter.py` | — | `b4e27de7ef679d467e02251871d897e4bb96d4650b5397d51efc60efd7181b63` |
| `.styrir/runs/<observation-contract>/claude-pair-v2/summary.json` | — | `1c4e2178b485584cc5c74a6878422178423f70b853e817e033e4a7af518e0e98` |
| `.styrir/runs/<observation-contract>/claude-pair-v2/opportunities.jsonl` | — | `099c312ebb601a5e8370e63ec764f380fea1e4de126200efe0e6fbbcb17a2d03` |
| `.styrir/runs/<observation-contract>/claude-pair-v2/outbound-redacted-ordinary.json` | — | `a7f7461a91003e3d8e067ca23c3019e6be9def0f32890d4c3e86d2afede00e36` |
| `.styrir/runs/<observation-contract>/claude-pair-v2/outbound-redacted-withheld.json` | — | `4d6eded9037e166ff11f9bf89337a3000924c9a70e920d289986d1c376f8cda0` |
| `.styrir/runs/<observation-contract>/claude-pair-v2/service.log` | — | `abf3bd2530470f695cb531967a5051fd5d8b4881401d05d5dfd4268bb7e95f40` |
| `.styrir/runs/<observation-contract>/direct-controls-v3/summary.json` | — | `761cc7e61774b17f1b8732ab21d61f1f63bc32ad540dae10252cc790eec68012` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/summary.json` | — | `a571253ad8e7c494cad0cd6e8327c3954a7ba9b73b636e47c1257eb8ec688642` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/opportunities.jsonl` | — | `19250b99efd9e33b895536d684b9e5f14751b1af8759cd00b0a9ae33d17dc219` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/service.log` | — | `c2891f7a5db6692b1b542aefaf6e191f688ac9b204cb9775ed3c997f482e6911` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/outbound-redacted-ordinary-t1.json` | — | `6c69d247433782e3103e5a851f2d784a9bb8c2f4a2ca63c60b1037a4505e4b02` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/outbound-redacted-ordinary-t2.json` | — | `6a960a816397905518e9d0e23a43728c5fbdee50916d56f98852f9abbb52c34a` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/outbound-redacted-ordinary-t3.json` | — | `aff18d6c3395a0cec95c5b5193646c05d705a0192bc614dc0f39020a8124e915` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/outbound-redacted-simulated_incremental-t1.json` | — | `801b5d7f1251caf9d78a350a0a053ee58cb8b75ea18163ae3527d79c87a34d72` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/outbound-redacted-simulated_incremental-t2.json` | — | `6750d8f94aad0c2d4f994e5832bc5a0cccd82edf8675fe4651491f9244dbb273` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/outbound-redacted-simulated_incremental-t3.json` | — | `7c0adc26bbad7465ea47dc1a3a042b9f63c5b77de51a637d126a48251a79975f` |
| `.styrir/runs/<labels-contract>/20261223-phase1-rehearsal-v1/frozen/rehearsal-adjudicated-v1.json` | — | `e2ab1079c854e7669c26ceae092f4c40af18ffe0bbe20a173e20fcbbd7f42e69` |

### 8.3 Slice 8C-Min warm-matched Claude host pairs (`claude-warm-matched-8c-v1`, 22 manifest-indexed files)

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

### 8.4 Slice 8A offline audit (`offline-cost-v1`, 12 manifest-indexed files)

| Relative path under `.styrir/runs/<cost-contract>/` | Bytes | SHA-256 |
|---|---:|---|
| `offline-cost-v1/plan.json` | 8,991 | `4e7393dc7f9774f163826c700971c5dad88ffbf08a83ef1cdac5d30cfea25e77` |
| `offline-cost-v1/cost-audit.mjs` | 21,904 | `911d61330d5c5c12eed5ff761d4f91cba33049a7331333497b40b6fd08dec55b` |
| `offline-cost-v1/cost-audit.test.mjs` | 13,032 | `f3803b3455c2374db4a2862a69c81325fa82adf1c1a008f97fa51291d1436f18` |
| `offline-cost-v1/run-offline-cost-audit.mjs` | 32,792 | `767a9d91dd28b99f129372542c40037a0ac1fe6b2192d3c714fc310288515ffa` |
| `offline-cost-v1/evidence/01-tdd-red.log` | 1,024 | `f0815b39cd52c91d154bc3acaf872da6868bb385587c9cb5b1c0b95f0cecf1d6` |
| `offline-cost-v1/evidence/02-tdd-green.log` | 580 | `f80a4e9162e3b2a0244f80f4a4b9664c7b286f4ca747114c22fd60b509e03213` |
| `offline-cost-v1/evidence/03-frozen-request-bytes-and-timing.json` | 49,799 | `f8008768632700523eadae09bba97754c7e381bfc1c772648fd6c3cfad790584` |
| `offline-cost-v1/evidence/04-pi-placement-counterfactual.json` | 5,835 | `d8ecb93c749de8f3b00cdc9f50f8dad36af5c3479acc35c08be787510d21ea32` |
| `offline-cost-v1/evidence/05-vk4984-cost-ledger.json` | 2,707 | `741454e3c62bd4d6c40b2d55557441a57e7346360e94bdba3676b17f04103241` |
| `offline-cost-v1/evidence/06-offline-audit-run.log` | 287 | `634ebe086a7a8c00326fe59d8733648ffb1372258ca2c5143212295b6fcc806b` |
| `offline-cost-v1/summary.md` | 5,760 | `899bad13fa10cf666f9dec643a7d5318e080ce6a4936d5a6a54c83e7e78808fc` |
| `offline-cost-v1/cleanup.json` | 613 | `b85d91304be3d1d6b5dc1adc809b7da154360ec07ae485e996312ceb555b3617` |

### 8.5 Slices 8B-v1, 8B-v2-prep, and 8B-v2 (`28` manifest-indexed files)

| Relative path under `.styrir/runs/<cost-contract>/` | Bytes | SHA-256 |
|---|---:|---|
| `live-latency-8b-v1/plan.json` | 7,233 | `db2840e9fa9bc76cb099f7fe2d0ef0180dbc7ac2cd393ae89581ef6b3317de86` |
| `live-latency-8b-v1/latency-8b-scorer.mjs` | 11,340 | `a975d5aa4e51ab24dd9ab9d661fdc1216c6fbf129eebb4d647793be90430f4b9` |
| `live-latency-8b-v1/latency-8b-scorer.test.mjs` | 9,230 | `16575cabe0298782729d30ecda8d36e4d2896323a9321dc54c35c900c5230adf` |
| `live-latency-8b-v1/process-group.mjs` | 3,989 | `bdfad15cfa0fcf85717db2a8379223cf83b5abce0ef3729500220648c9db1f03` |
| `live-latency-8b-v1/run-live-latency-8b.mjs` | 40,708 | `a243bc4abd211f2232765133b2bda65ec06dabed3f6cdd09fa9678f5ddab5a37` |
| `live-latency-8b-v1/evidence/01-tdd-red.log` | 951 | `6dd131bc89d95e6dcef9263f752fecea25bde23054576b9f4c2aacfaf822efdc` |
| `live-latency-8b-v1/evidence/02-tdd-green.log` | 541 | `cc6a8190c01f93c0e9e634c1b21709ddcc87cf758fefa8f3962f0ae2781e61c1` |
| `live-latency-8b-v1/evidence/03-live-latency-8b-results.json` | 63,840 | `a33f4185f41baaf815a3ac56e82cf8cdbf9aab898cf53f047c3842e89e37740e` |
| `live-latency-8b-v1/evidence/04-live-run.log` | 189 | `6b4b998f7ca810300596372b090535f67bcc7bfe2c7da3b4cf5e93a373c9ae53` |
| `live-latency-8b-v1/service.log` | 4,515 | `5b203e31854a3dde9c4b936df788a0533a35c14c130a7208dfa6d98982139b7c` |
| `live-latency-8b-v1/summary.md` | 5,896 | `050c189c1b414582cceedb0a5b12ba5a5ffbd396a527d881b1459cc79ac221c5` |
| `live-latency-8b-v1/cleanup.json` | 458 | `dd9ddd3a90b851ed925ea9bb18d8126f63396d8674fcf80c4ecfed9ad60730cd` |
| `live-latency-8b-v2-prep/plan.json` | 7,077 | `3dae7368e83e724f8957c1c474a95217ae7d32429877a276658abc2c063c4f08` |
| `live-latency-8b-v2-prep/latency-8b-v2-scorer.mjs` | 18,332 | `70c557a713d2885b4a31b2fa05ba7c68c584b275162c498535e4a72713c40de7` |
| `live-latency-8b-v2-prep/latency-8b-v2-scorer.test.mjs` | 12,289 | `e0e2b9d0fce890aa12a7e961f4d608ac9fe0035bab3e9981d82272bbe9cd6ed6` |
| `live-latency-8b-v2-prep/run-offline-v2-prep.mjs` | 10,561 | `65da423eb335d4a31ab96dae56efcdd79b73789ae58a9de168a64e1038e2daf3` |
| `live-latency-8b-v2-prep/run-live-latency-8b-v2.mjs` | 29,194 | `baf5f0b8310963fdfd560555f614c9b27a897229119354b1ba7a09496712e513` |
| `live-latency-8b-v2-prep/evidence/01-tdd-red.log` | 1,378 | `3afd2e81c8912b6f67f79a52b4c20b97c0e1509f06c19119b56575215d701c3c` |
| `live-latency-8b-v2-prep/evidence/02-tdd-green.log` | 748 | `feac31429834d7bf5dba0ff8b58cdeaf343fded28abc6ab459816278607a5040` |
| `live-latency-8b-v2-prep/evidence/03-v1-reaudit-and-v2-readiness.json` | 12,078 | `6bed9068a7ff9d5b7b35d26ae55d0d779b3aba9af102b5d7f8107b77c7a599c5` |
| `live-latency-8b-v2-prep/evidence/04-offline-prep.log` | 288 | `c71a3f0a31644c3569e5b44c58ee770da5cd40107e9c9a7896515602587a9d06` |
| `live-latency-8b-v2-prep/summary.md` | 3,561 | `913b5b3ab78d138177147399b4594cc3cdd015d03344e5b3e77deee78b727ee1` |
| `live-latency-8b-v2-prep/cleanup.json` | 616 | `4750bec5a94e33820f643905cd8d858542fa4930d39598c84280e97878c4f981` |
| `live-latency-8b-v2/evidence/03-live-latency-8b-v2-results.json` | 21,763 | `c4d8b727f2de69b47b19e0da9e9c7bd0f805e33bc89ca47e6f7b988076756e04` |
| `live-latency-8b-v2/evidence/04-live-run.log` | 0 | `e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855` |
| `live-latency-8b-v2/service.log` | 4,093 | `236e3859c13997965de83ab00da824d56c295a5d32614a02874c1b700d20c4a8` |
| `live-latency-8b-v2/summary.md` | 4,627 | `4fc71ca1bbd89538aee4f904bd6a2fc11a66579c4cfa763b0eddb46cf7d64ca2` |
| `live-latency-8b-v2/cleanup.json` | 251 | `91fae90c62341be0be757c0b065e6fc26b686dbf0d499b1d851c60cb1c008003` |
