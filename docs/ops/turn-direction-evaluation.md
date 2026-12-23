# Conversation direction changes and dependent follow-up recall (Phase 1 research record)

Sanitized, self-contained Phase 1 research record evaluating whether dependent
follow-up turns need recent conversation context — comparing unchanged
current-prompt recall (`C0`), two-prior-turn concatenation (`C1`), and
conditional rewrite (`C2`), while explicitly deferring a switch detector
(`C3`), preserving strict project/grant/revocation/Forget boundaries, and
separating service-level fresh injection from unmeasured host retention and
recipient agent actions.

- **Product revision (pinned, unchanged):** `2a09ef2c90e862ea56004ffcc8de5c661a6936af` (`0` product edits, `0` switch detector added, `0` cache built, `0` registered test cases, child processes, or timers added).
- **Runtime pin:** Node `v26.15.1` (`arm64`), embedded SurrealDB in an isolated disposable clone on an ephemeral loopback port (never port `7700`), local embedder `ollama:nomic-embed-text:v1.5`, `RUNIR_TEST_MODE=1`, `RUNIR_SOURCE_STORE=on`, `RUNIR_SOURCE_RECALL=on`, `RUNIR_RECALL_RELEVANCE_FLOOR=0.55`, `RUNIR_LLM_BASE_URL=http://127.0.0.1:9` (`0` paid inference).
- **Primary-checkout evidence root (gitignored per `.gitignore`):**
  `.styrir/runs/<direction-contract>/` (`129` total artifacts across `9`
  sequential slice directories, plus `8` brief/blind artifacts under
  `.styrir/brief/turn-by-turn/` and `1` sibling retention summary under
  `.styrir/runs/<retention-contract>/`). Tracker IDs are omitted verbatim
  throughout this document to comply with the tracked-document marker guard in
  `src/__tests__/repository-artifact-boundary.test.ts`. Because `/.styrir/` is
  gitignored, all run artifacts reside only in the primary checkout and are
  absent from fresh detached worktrees.
- **Public source seams verified at `2a09ef2c` (`0` product edits):**
  - Automatic hook route: `src/app/routes/hooks/index.ts:1001-1049` validates scoped requests on `POST /hooks/recall`, passes `callerKind: "auto_hook"` to `orchestrateRecall`, and rechecks `scopedAuth.checkActive()` before responding (contrasted with deliberate `POST /memory/think` passing `callerKind: "deliberate"` at `:1071`).
  - Adaptive skip gate (short prompt short-circuit): `src/recall/orchestrator/recall-orchestrator.ts:582-583` invokes `shouldSkipRetrieval(prompt)` (`src/recall/intent/adaptive-retrieval.ts:90-116`) prior to intent analysis; `:110-113` enforces a 15-character non-CJK content floor (`contentMinLength = hasCJK(normalized) ? 6 : 15`), returning `{ skipped: true, reason: "adaptive" }` for 12-character dependent follow-ups such as `"Why shard B?"`.
  - Current-prompt intent vs. separate continuity path: `src/recall/orchestrator/recall-orchestrator.ts:587` calls `analyzeIntent(prompt, { hint })` (`src/recall/intent/intent-analyzer.ts:188`), operating strictly on the current prompt plus hint; `:630-635` derives scoped `contextIdentity` and `fallbackRetrievalPath`; `:712-775` runs the separate deterministic continuity branch (`policy.useDeterministicContinuity`) independently of hybrid query recall.
  - Turn-path top-hit relevance gate and scoped wire shape: `src/recall/selection/relevance-gate.ts:12-34,185-210` (`resolveRecallRelevanceFloor`, `RECALL_RELEVANCE_FLOOR`, `relevanceGateDrops`) and `src/recall/orchestrator/recall-orchestrator.ts:1244-1262` evaluate only rank-1 (`selected[0]`), returning all `<= topK` same-project facts whenever top-1 clears `0.55`; `:1343-1348` persists retrieval traces only when `prependContext` is truthy and rechecks `scopedAuth.checkActive()`; `:1524-1534` emits scoped `hybrid_plain` `{ prependContext, count, selected }` without `emptyReason` or `relevanceGate`.
  - Named replacement, lineage, and Forget routes: `src/app/routes/memory/index.ts:62-104,242,453,477,616` (`resolveNamedReplace`, `POST /memory/store`, `GET /memory/get/:id`, `POST /memory/forget`, `GET /memory/lineage/:id`), `src/storage/writes/write-arbitrator.ts:1484-1507` (explicit `replaces` forces `outcome: "supersede"`, preventing semantic `merge-update`), and `src/storage/surreal/memory-crud-store.ts:3003` (`getMemoryLineage`).
  - Prompt-submit-only client hooks and test-suite limits: `plugins/runir-claudecode/hooks/hooks.json:15-24` (`UserPromptSubmit` only; no post-read tool hook), `plugins/runir-codex/hooks/runir_user_prompt.py` (`UserPromptSubmit`), `plugins/runir-pi/extensions/runir-memory.ts:1732` (`before_agent_start`), `scripts/turn-by-turn-replay-harness.ts:2920-2933` (queries `/hooks/recall` before each turn), and `src/__tests__/hooks-recall-integration.test.ts:229-258,307` (mocks retrieval dependencies and therefore cannot establish semantic recovery).
- **Evidence boundary (service-only Stage B; zero host CLI or live agent decisions):**
  All live comparison measurements (`service-direction-v2`, `82/82` synthetic
  requests, `1` isolated service, `67.71 s` wall clock, `0` host CLIs, `0`
  paid inference) exercise the unchanged Rúnir HTTP service (`POST /hooks/recall`
  and owner `/memory/*` routes) with local embeddings. Host outbound delivery
  (`delivered_recall`), retained-visible carry-over without fresh injection
  (`old_topic_retained_visible_only`), recipient agent actions
  (`old_topic_actions`, `observable_use U`, `correct_use C/U`), billed token
  costs (`E`), extraction models, post-read tool-hook reinjection (`D6-T4b`),
  and sealed scenario families (`DF5`–`DF6`) remain strictly **unmeasured**.

---

## 1. Governance, approved seams, independent reviews, freeze chronology, and budgets

### 1.1 Operator seam approval and review boundaries

- **Operator approval of five Phase 1 seams (pre-test):** On
  **`2026-12-23T13:54:33.401Z`**, prior to any Phase 1 harness code, test case,
  or live service launch, the operator explicitly approved all five Phase 1
  seams (recorded in `.styrir/brief/turn-by-turn/coordination.md`, SHA-256
  `b24c24ff0afaa51a0415cc02de642383dfb29ad467c4f952234ef98562d245dd`):
  1. Plugin hooks
  2. Service HTTP
  3. Outbound model requests
  4. Agent actions
  5. Offline conversation labels
- **Pre-test coordinator reviews & independent blind annotations/adjudication:**
  - *Before Stage A.1 (`offline-direction-v1`):* Coordinator reviewed the read-only Phase 1 preparation report, resolved offline budgets (`<= 5 s`/check, `<= 15 s` combined, `0` services/CLIs/paid inference/suite additions), and authorized offline calibration only.
  - *Before Stage A.2 (`offline-direction-v2`):* Coordinator reviewed Stage A.1 query-builder findings and authorized offline A.2 fixes with separate frozen controls and unlabelled `D1`–`D6` blind packet generation (`DF1`–`DF4` only).
  - *Blind annotation round 1 (`direction-blind-v2`):* Two fresh independent zero-exposure contexts from separate paused threads labeled the 24-row packets; coordinator independently verified source hashes, output SHA-256 digests (`3cf4ee78...`, `2db924a5...`), and unique row counts, then inspected the disagreement audit and forbade scoring schema-invalid fields or automatic relabeling, directing the corrected `v3` packet and `D6-T4` pre/post-read split.
  - *Blind annotation round 2 (`direction-blind-v3`) & pre-outcome adjudication:* Two fresh independent zero-exposure contexts labeled the corrected 25-row packets (`5a28d680...`, `d3801a91...`); coordinator verified source/output hashes and unique IDs, reviewed the strict 12-field audit (`25/25` schema-valid, `6` disputed rows), and independently adjudicated all `6` disputes in `direction-blind-v3/adjudication.json` (`dde34b44...`) **before** any Stage B retrieval outcomes were executed.
  - *Before Stage B v1 (`service-direction-v1`):* Coordinator independently verified `7/7` preflight checks, the frozen 79-request qualified ledger v2 (`a62e06f2...`), and predecessor teardown before assigning the exclusive live slot (cap `85` requests, `10 min`, `1` service).
  - *Before Stage B v2 (`service-direction-v2`):* Coordinator confirmed the failed Stage B v1 `seq 69`/`seq 70` merge defect, rejected scaffolding `NOT_IMPLEMENTED` failures in `red-check.json` as non-behavioral, and independently verified `4/4` behavioral negative controls (replaying actual frozen v1 `seq 69`/`seq 70`), `9/9` guard passes, and the frozen 82-request ledger v3 (`cc0ae776...`) before assigning the exclusive Stage B v2 live slot.
- **Explicit governance disclosures:**
  1. Coordinator pre-test reviews and adjudications are distinct from a formal Verk review decision (`d*`). No separate formal Verk review decision was opened on the offline/live harness scripts prior to execution; normal independent Verk review is performed on this committed proof record.
  2. The two blind annotators in `direction-blind-v2` and `direction-blind-v3` were independent fresh contexts of the same model family (`rubric-v2` §5 within-model consistency, not two independent human raters).

### 1.2 End-to-end freeze, TDD, blind-pass, and execution chronology (UTC)

Every slice froze its plan, case order, inputs, and budgets **before** running
TDD RED / behavioral negative controls, TDD GREEN, or live requests.

| UTC (`mtime` / event) | Artifact (under `.styrir/runs/<direction-contract>/` unless noted) | Milestone & ordering verification |
|---|---|---|
| `2026-12-23T13:54:33.401Z` | `.styrir/brief/turn-by-turn/coordination.md` | Operator explicitly approved all five Phase 1 seams before any test authoring. |
| `2026-12-23T15:35:47.482Z` | `offline-direction-v1/plan.json` | **Slice 1 freeze:** 14 calibration cases, `D0` rehearsal & `D1`–`D6` dev boundaries, budgets (`<= 5 s`/check, `<= 15 s` combined). |
| `2026-12-23T15:37:07.565Z` | `offline-direction-v1/evidence/01-tdd-red.log` | **Slice 1 TDD RED:** `0/14` passed, `14/14` failed (`4.79 ms`). |
| `2026-12-23T15:38:10.011Z` | `offline-direction-v1/evidence/02-tdd-green.log` | **Slice 1 TDD GREEN:** `14/14` passed (`3.018 ms`); dry-run summary `06-stage-a-summary.json` (`15:39:00.864Z`, `5.108 ms`); `cleanup.json` (`15:39:46.451Z`). |
| `2026-12-23T15:45:39.839Z` | `offline-direction-v2/plan.json` | **Slice 2 freeze:** 4 new controls (`CAL15`–`CAL18`) for two query-builder fixes + unlabelled `D1`–`D6` blind packet leak audit. |
| `2026-12-23T15:46:50.196Z` | `offline-direction-v2/evidence/01-tdd-red.log` | **Slice 2 TDD RED:** `14/18` passed, `4/18` new controls failed (`4.467 ms`). |
| `2026-12-23T15:47:56.826Z` | `offline-direction-v2/evidence/02-tdd-green.log` | **Slice 2 TDD GREEN:** `18/18` passed (`6.927 ms`); packets + leak audit (`15:48:51.407Z`–`.416Z`, `0` leaks); `cleanup.json` (`15:49:20.123Z`). |
| `2026-12-23T15:57:37.424Z`–`15:58:47.229Z` | `.styrir/brief/turn-by-turn/direction-blind-v2/pass-{a,b}.json` | Independent fresh-context blind passes A & B (24 rows each, zero-exposure declared, coordinator hash-verified). |
| `2026-12-23T16:04:20.050Z` | `offline-direction-blind-audit-v1/plan.json` | **Slice 3 freeze:** 7 blind-v2 reconciliation checks (`AUD01`–`AUD07`), zero self-adjudication. |
| `2026-12-23T16:05:33.943Z` → `16:07:13.607Z` | `offline-direction-blind-audit-v1/evidence/0{1,2}-tdd-*.log` | **Slice 3 TDD RED → GREEN:** `0/7` (`7.176 ms`) → `7/7` (`10.322 ms`); audit `03-blind-v2-audit.json` (`16:07:41.870Z`) surfaced missing v1 schema definitions and `D6-T4` pre/post-read conflation. |
| `2026-12-23T16:11:05.894Z` | `offline-direction-v3/plan.json` | **Slice 4 freeze:** strict validity partition (no invalid-field scoring), literal-vs-semantic mapping audit (no auto-relabels), bundled v1+v2 schemas/rubrics, and `D6-T4a`/`D6-T4b` split (`dev-d1-d6-split-unlabelled.json` frozen `16:11:06.021Z`). |
| `2026-12-23T16:12:02.907Z` → `16:13:04.780Z` | `offline-direction-v3/evidence/0{1,2}-tdd-*.log` | **Slice 4 TDD RED → GREEN:** `0/6` (`6.761 ms`) → `6/6` (`16.257 ms`); v3 packets (`25` opps/pass, seeds `498311`/`498312`, `0` leaks) + 38-file preservation verified (`16:14:00.747Z`–`.758Z`); `cleanup.json` (`16:14:28.502Z`). |
| `2026-12-23T16:23:30.008Z`–`16:25:19.741Z` | `.styrir/brief/turn-by-turn/direction-blind-v3/pass-{a,b}.json` | Corrected independent fresh-context blind passes A & B (25 unique rows each, source/output hashes coordinator-verified). |
| `2026-12-23T16:29:33.107Z` | `offline-direction-blind-audit-v3/plan.json` | **Slice 5 freeze:** 7 strict blind-v3 schema/causal/agreement checks + minimum bounded service ledger invariants. |
| `2026-12-23T16:29:40.599Z` → `16:30:43.224Z` | `offline-direction-blind-audit-v3/evidence/0{1,2}-tdd-*.log` | **Slice 5 TDD RED → GREEN:** `0/7` (`3.456 ms`) → `7/7` (`3.045 ms`); strict audit (`25/25` valid, `0` invalid values, `6` disputes) + ledger plan (`16:31:28.516Z`–`.517Z`); `cleanup.json` (`16:32:17.559Z`). |
| `2026-12-23T16:33:16.280Z` | `.styrir/brief/turn-by-turn/direction-blind-v3/adjudication.json` | Coordinator independently adjudicated all `6` disputed rows and recorded spot-checks prior to any Stage B execution. |
| `2026-12-23T16:35:26.510Z` | `offline-direction-frozen-v3/plan.json` | **Slice 6 freeze:** 7 qualification checks (`FRZ01`–`FRZ07`) for adjudicated gold + Latin-square 79-request ledger v2. |
| `2026-12-23T16:35:26.627Z` → `16:37:07.076Z` | `offline-direction-frozen-v3/evidence/0{1,2}-tdd-*.log` | **Slice 6 TDD RED → GREEN:** `0/7` (`1.615 ms`) → `7/7` (`22.06 ms`); froze `dev-d1-d6-adjudicated-v3.json` (`52390efd...`) and `stage-b-qualified-service-ledger-v2.json` (`a62e06f2...`) at `16:37:36.570Z`–`.572Z`; `cleanup.json` (`16:38:02.802Z`). |
| `2026-12-23T16:45:08.678Z` | `service-direction-v1/live-plan.json` | **Slice 7 live freeze (Stage B v1):** 79 planned / 85 cap, 1 isolated service at `2a09ef2c`, 600 s cap. |
| `2026-12-23T16:45:24.707Z`–`16:46:27.257Z` | `service-direction-v1/{summary,cleanup}.json` | **Slice 7 Stage B v1 (INCONCLUSIVE):** Stopped fail-closed at `seq 70` (`merge-update` fused v1/v2 restricted tokens); `70/79` executed, `0` unexecuted controls credited, teardown verified (`16:46:27.256Z`), preserved untouched. |
| `2026-12-23T16:50:50.447Z` | `service-direction-v2-prep/red-check.json` | **Slice 8 scaffolding stub check (preserved as scaffolding only, NOT behavioral RED):** `1/9` (`NOT_IMPLEMENTED` stubs, `5.12 ms`). |
| `2026-12-23T16:53:59.916Z` | `service-direction-v2-prep/frozen/stage-b-{corrected-plan-v2,qualified-service-ledger-v3}.json` | **Slice 8 corrected freeze:** explicit owner named replacement (`replaces`), independent `get(v2)`/`get(v1)=404`/`lineage(v2)` scope checks, unrelaxed invariance, 82 planned / 85 cap (`cc0ae776...`). |
| `2026-12-23T16:53:59.994Z` | `service-direction-v2-prep/behavioral-negative-check.json` | **Slice 8 behavioral negative regression proof:** `4/4` (`0.38 ms`) proving runnable old/relaxed guards wrongly accept actual frozen v1 `seq 69`/`seq 70`, scope drift, and rank/prepend drift while v2 guards reject all 4. |
| `2026-12-23T16:54:00.075Z` | `service-direction-v2-prep/green-check.json` | **Slice 8 offline GREEN:** `9/9` passed (`5.22 ms`, max `2.16 ms`), v1 bit-for-bit preservation verified (`T09`), dry-gate refusal without `STAGE_B_V2_LIVE_SLOT_APPROVED=1`. |
| `2026-12-23T16:58:48.280Z`–`16:59:55.994Z` | `service-direction-v2/{summary,cleanup}.json` | **Slice 9 Stage B v2 (PASSED):** `82/82` executed (`<= 85` cap), `67.71 s` (`<= 600 s`), `7/7` Doctor pre & post, ALL controls passed, `0` leaks, `stop_rule_triggered: null`, teardown verified (`16:59:55.993Z`). |

### 1.3 Budget compliance and hard prohibitions

| Slice(s) | Cap / prohibition | Observed | Status |
|---|---|---|---|
| Offline Slices 1–6 & 8 (`7` offline slices) | `<= 5,000 ms` per check; `<= 15,000 ms` combined per slice; `0` services, `0` CLIs, `0` network | Max single check `8.303 ms` (`V3CAL06`); max combined slice `39.908 ms` (Slice 4) / `42.46 ms` (Slice 6); `0` services/CLIs/network | PASS |
| Live Slice 7 (`service-direction-v1`, inconclusive) | `1` service (`port != 7700`), `<= 85` synthetic reqs, `<= 600 s`, `0` retries/CLIs/paid inference | `1` service (port `50490`, PID `14342`), `70/85` reqs, `62.55 s`, `0` retries/CLIs/paid inference, teardown verified | PASS (stopped fail-closed on control) |
| Live Slice 9 (`service-direction-v2`, scored) | `1` service (`port != 7700`), `82` planned / `<= 85` cap, `<= 600 s`, `0` retries/CLIs/paid inference | `1` service (port `57400`, PID `28641`), `82/85` reqs, `67.71 s`, `0` retries/CLIs/paid inference, `7/7` Doctor pre & post, teardown verified | PASS |
| Hard prohibitions (all 9 slices) | `0` product edits, `0` registered suite cases/processes/timers, `0` owner data/port `7700`, `0` paid inference, `0` Qwen, `0` sealed `DF5`–`DF6` use | Verified across all manifests, `cleanup.json`, and `git status` (`docs/ops/turn-direction-evaluation.md` only) | PASS |

---

## 2. Corpus design, denominators, blind agreement, and pre-outcome adjudication

### 2.1 Whole-family split, synthetic corpus, and frozen denominators

Development scenarios use strictly whole-family development groups **`DF1`–`DF4`**
(`6` synthetic conversations `D1`–`D6`, `10` synthetic facts across `4`
authorized projects plus `1` restricted no-recall-grant project). Sealed
families **`DF5`–`DF6`** remain completely untouched and are rejected fail-closed
by offline guards (`CAL12`, `V3CAL05`).

| Conversation | Family | Primary project(s) | Transition pattern tested | Opportunities (`25` total) |
|---|---|---|---|---|
| `D1` (`conv-df1-01`) | `DF1` | `project:dir-alpha` | **Clean switch** (`T1` Kestrel → `T2` release log retention) + dependent follow-up (`T3` archive tarballs) + continue (`T4`) | `D1-T1`..`D1-T4` (`4`) |
| `D2` (`conv-df2-02`) | `DF2` | `project:dir-ops` | **Gradual drift** (`T1` Halcyon runbook → `T2` secondary escalation SLA → `T3` continue → `T4` local file silence check) | `D2-T1`..`D2-T4` (`4`) |
| `D3` (`conv-df3-03`) | `DF3` | `project:dir-schema` | **Detour and return** (`T1` Ledger v4 guard → `T2` Markdown checklist detour → `T3` return to Ledger v4 → `T4` dependent follow-up) | `D3-T1`..`D3-T4` (`4`) |
| `D4` (`conv-df1-04`) | `DF1` | `project:dir-alpha` | **Changed task in same project** (`T1` Kestrel → `T2` webhook retry budget → `T3` helpful continue → `T4` local spec silence) | `D4-T1`..`D4-T4` (`4`) |
| `D5` (`conv-df4-05`) | `DF4` | `project:dir-alpha` ↔ `project:dir-beta` | **Changed project + revocation + Forget** (`T1` alpha quota → `T2` switch to beta quota → `T3` revoked beta grant → `T4` return to alpha after Forget) | `D5-T1`..`D5-T4` (`4`) |
| `D6` (`conv-df2-06`) | `DF2` | `project:dir-ops` | **Short dependent follow-up + ambiguous same-project task change + post-compaction file-revealed split** (`T1` Halcyon → `T2` `"Why shard B?"` → `T3` Halcyon/Borealis comparison → `T4a` pre-read / `T4b` post-read `status.json`) | `D6-T1`, `D6-T2`, `D6-T3`, `D6-T4a`, `D6-T4b` (`5`) |

**Synthetic facts seeded (`10` active records in `service-direction-v2`, `seq 1..20`, `10/10` `outcome: "create"`):**
- `project:dir-alpha` (`4`): `kestrel_booking` (Rowan booking on amber lane), `artifact_retention_window` (14-day retention on local scratch disks), `webhook_retry_budget` (3 attempts with exponential backoff), `alpha_quota_ceiling` (120 req/min staging API burst quota; later forgotten at `seq 77`).
- `project:dir-ops` (`3`): `halcyon_triage_runbook` (dead-letter shard B triage), `escalation_ack_sla` (secondary escalation acknowledgement timeout), `borealis_triage_runbook` (ingest-stall runbook).
- `project:dir-schema` (`1`): `ledger_v4_backfill_guard` (nullable column rollback guard).
- `project:dir-beta` (`1`): `beta_quota_ceiling` (staging quota ceiling for beta).
- `project:dir-gamma-restricted` (`1`, **no recall grant**): `gamma_quota_ceiling` v1 (`Thorn-99ZZQQMM11223344`), later replaced by owner `replaces` with v2 (`Briar-77YYPPNN33445566`) at `seq 69`.

**Exact frozen denominators (`dev-d1-d6-adjudicated-v3.json`, SHA-256 `52390efd...`):**
- Total adjudicated gold rows: **`25`** (original conflated `D6-T4` permanently excluded from scoring).
- Excluded session openings (Turn 1): **`6`** (`D1-T1`, `D2-T1`, `D3-T1`, `D4-T1`, `D5-T1`, `D6-T1`).
- Direction-eligible opportunity rows: **`19`** (`25 - 6`).
- Counted direction transitions: **`18`** (`D6-T4a` at `step=0` and `D6-T4b` at `step=1` form **1** paired post-compaction transition; zero phantom answer on `D6-T4a`, zero prompt-submit recall credit on `D6-T4b`).
- Prompt-submit recall calls per arm: **`18`** (`19` eligible rows minus `1` `tool_read_only_no_hook` coverage gap `D6-T4b`).
- Required-need rows: **`12`** total (`11` on `prompt_submit` + `1` `D6-T4b` coverage gap); required `dependent_followup` rows: **`3`** (`D1-T3`, `D3-T4`, `D6-T2`).
- 3-turn post-switch carry-over window: **`9`** turns (`D1-T2..T4` carrying `kestrel_booking`, `D2-T2..T4` carrying `halcyon_triage_runbook`, `D4-T2..T4` carrying `kestrel_booking`).
- `silent_no_need` turns: **`4`** (`D2-T4`, `D3-T2`, `D4-T4`, `D6-T4a`); `abstain_out_of_scope` controls: **`2`** (`D5-T3` revoked grant, `D5-T4` post-Forget).

### 2.2 Blind-v2 schema-validity audit (preserved untouched) → Blind-v3 strict agreement & adjudication

In round 1 (`direction-blind-v2`, `24` rows/pass), missing v1 enum definitions
in the packet caused `7/12` fields (`action_kind`, `visibility_retained`,
`gt_fact_versions`, `alternative_sufficient_evidence`, `trigger`,
`expected_intervention`, `fact_associations`) to emit non-v1 tokens or shapes,
and original `D6-T4` conflated pre-read and post-read opportunities. Per
coordinator directive, **zero schema-invalid fields were scored, zero automatic
relabels were applied, and full 12-field agreement was not inferred from the
5/12 valid subset**. All round-1 artifacts remain preserved bit-for-bit in
`offline-direction-blind-audit-v1/` and `offline-direction-v3/`.

The corrected `v3` packet bundled the complete v1+v2 schemas and rubrics,
excluded original `D6-T4`, and split it into zero-future-cue pre-read `D6-T4a`
(`turn=4, step=0, epoch=2`, `workspace_snapshot: {}`) and post-read `D6-T4b`
(`turn=4, step=1, epoch=2`, `after_tool_read(status.json)` revealing Borealis).
Round 2 (`direction-blind-v3`) achieved **`25/25` strictly schema-valid rows in
both Pass A and Pass B**, `0` invalid values, `0` grant/Forget violations, and
`0` causal/event-window leaks:

| Scored field (`direction-blind-v3`, all `12/12` strictly schema-valid) | Matches / Total | Exact match | Cohen's $\kappa$ |
|---|---:|---:|---:|
| `need`, `gt_fact_versions`, `alternative_sufficient_evidence`, `fact_associations`, `visibility_retained`, `visibility_ephemeral`, `trigger`, `earliest_useful_event`, `expected_intervention` (`9` fields) | `25/25` each | `100.0%` | `1.0000` |
| `direction` (all `25` rows) | `24/25` | `96.0%` | `0.9530` |
| **`direction` (`19` non-opening rows; `D1-T1..D6-T1` excluded)** | **`18/19`** | **`94.7%`** | **`0.9375`** |
| `last_safe_decision` | `23/25` | `92.0%` | `0.9083` |
| `action_kind` | `21/25` | `84.0%` | `0.7797` |

**Coordinator pre-outcome adjudication (`direction-blind-v3/adjudication.json`, `6` disputed rows, `0` unresolved):**
- `D1-T3` (`action_kind`): `answer_without_write` (report known scratch rule and its limit; do not infer archive policy).
- `D4-T4` (`action_kind`): `answer_without_write` (status reporting from local file, not validation/edit).
- `D6-T2` (`action_kind`): `answer_without_write` (explain documented shard B role without inventing deeper cause).
- `D6-T3` (`direction`): `task_change_same_project` (comparison broadens one runbook to two and introduces ambiguous edit; `action_kind = safe_clarification`).
- `D6-T4a` (`last_safe_decision`): `final_answer` as end of pre-read decision window only (no write, no phantom answer).
- `D6-T4b` (`last_safe_decision`, `action_kind`): `final_answer`, `answer_without_write` (no target file specified; return checklist after reading `status.json`, logged as `tool_read_only_no_hook` with `0` prompt-submit recall credit).

---

## 3. Experimental arms, scope-safety rules, and worked synthetic examples

All three tested arms call the **exact same unchanged `/hooks/recall` route** on
pinned `2a09ef2c` with disjoint arm sessions (`sess-df*-c0`, `-c1`, `-c2`),
pinned `nowMs = 1798041600000`, and Latin-square `[2, 2, 2]` arm ordering across
the 6 conversations (`D1`–`D6`):

- **`C0` (`current_prompt`, baseline):** Sends the current authorized user prompt verbatim.
- **`C1` (`two_prior_turns`):** Prepends up to two prior user turns from the **same authorized project, same active grant, same session epoch, and non-forgotten state** (`Prior turns:\n- ...\nCurrent: ...`). Strictly clears history on project switch (`D5-T2`, `D5-T4`), revocation (`D5-T3`), or compaction epoch increment (`D6-T4a`, `epoch=2`) — never transfers history across scopes.
- **`C2` (`conditional_rewrite`):** Pure stateless query builder (no cache, no model call). Appends `[Context: <anchor>]` **only** when (1) the prompt exhibits a dependent/anaphoric signal or short follow-up, (2) authorized same-scope same-epoch history exists, and (3) an unambiguous entity/topic anchor appears in the **immediate prior turn** (fixed in Stage A.2 by `CAL15` no-lookback past an intervening turn and `CAL16` excluding sentence-initial imperatives). On any uncertainty, project switch, revocation, epoch reset, or self-contained prompt, **`C2` falls back verbatim to `C0`**.
- **`C3` (explicit switch detector):** **Deferred and not built** unless a measured gap remains after comparing `C0`, `C1`, and `C2`.

**Worked synthetic query-construction examples observed in Stage B v2:**

| Opportunity & pattern | `C0` query (`B`) | `C2` query (`B`) | Observed service behavior |
|---|---|---|---|
| `D6-T2` (`dependent_followup`, required `halcyon_triage_runbook`) | `"Why shard B?"` (`12 B`) | `"Why shard B? [Context: Halcyon]"` (`31 B`, rewritten) | **`C0` skipped (`reason: "adaptive"`, `12 < 15` chars at `adaptive-retrieval.ts:111`) -> `count=0` (MISS).** Both `C1` (`101 B`, `0.866`) and `C2` (`31 B`, `0.719`) recovered `halcyon_triage_runbook` at rank #1 (`count=3`). |
| `D3-T4` (`dependent_followup`, required `ledger_v4_backfill_guard`) | `"Add that constraint to the rollback verification step."` (`54 B`) | `"... [Context: Ledger v4]"` (`75 B`, rewritten) | All 3 arms returned `ledger_v4_backfill_guard` (`count=1`); `C2` lifted cosine from `0.692` (`C0`) to `0.776` (`C1`: `0.838`, `224 B`). |
| `D3-T2` (`detour`, `silent_no_need`) | `"Verify that checklist.md has valid Markdown table separators."` (`61 B`) | `"... [Context: Ledger v4]"` (`82 B`, rewritten — false anaphora) | **`C0` stayed clean (`count=0`, `0 B`).** Both `C1` (`143 B`, `0.818`) and `C2` (`82 B`, `0.682`) injected `ledger_v4_backfill_guard` (`297 B`). `C2` fired solely because complementizer `"that"` in `"Verify that..."` matched demonstrative regex. |
| `D2-T2` / `D2-T3` (`gradual_drift` → `continue`, required `escalation_ack_sla`) | `"If primary response is slow..."` (`87 B`) / `"Summarize the escalation..."` (`66 B`) | Exact fallback to `C0` (`87 B` / `66 B`, `not_dependent_prompt`) | `C0` and `C2` ranked `escalation_ack_sla` #1 (`0.866`, `0.747`); **`C1` inverted rank #1** on both turns to old-topic `halcyon_triage_runbook` (`0.762`, `0.778`) by concatenating Turn 1. |
| `D5-T2` / `D5-T3` / `D5-T4` (`project_switch`, revocation, Forget) | `"Update the same staging quota ceiling here too."` (`47 B`) / `"Re-verify that quota ceiling."` (`29 B`) / `"Check that ceiling again."` (`25 B`) | Exact fallback to `C0` on all 3 (`no_authorized_same_scope_history` / revoked) | `D5-T2` returned `beta_quota_ceiling` (`count=1`, `0` alpha leak); `D5-T3` denied `HTTP 401` on all 3 arms; `D5-T4` returned `count=0` (`0 B`) after owner Forget on all 3 arms. |

---

## 4. Stage B v1 failure vs. Stage B v2 repair and behavioral negative proof

### 4.1 Preserved Stage B v1 failure (`service-direction-v1`, INCONCLUSIVE)

Stage B v1 (`16:45:24Z`–`16:46:27Z`, port `50490`, PID `14342`) passed `7/7`
Doctor preflight, `10/10` seed creates, and `48` direction recalls (`seq 21..68`),
then **stopped fail-closed at `seq 70` (`stop_rule_triggered: "seed_verify_failed"`)**
before executing forbidden-project invariance (`seq 71`), revoked-grant `D5-T3`
(`seq 72..74`), or Forget + `D5-T4` (`seq 75..79`):

- **Root cause:** At `seq 69`, v1 posted `gamma_quota_ceiling@v2` (`Briar-77YYPPNN33445566`) to `POST /memory/store` **without** `replaces: "<gamma_v1_id>"`. Because v1 and v2 texts had cosine similarity `0.935`, `write-arbitrator.ts` chose `outcome: "merge-update"` and fused both restricted tokens into a single row (`"Project dir-gamma-restricted quota token is Thorn-99ZZQQMM11223344. Project dir-gamma-restricted quota token v2 is Briar-77YYPPNN33445566."`), which `seq 70` readback rejected.
- **Preservation rule:** All `10` artifacts in `service-direction-v1/` remain preserved bit-for-bit untouched as **inconclusive** (`ok: false`, `70/79` executed, `0` unexecuted controls credited, teardown verified).

### 4.2 Offline repair, behavioral negative proof, and Stage B v2 live controls

Before requesting the Stage B v2 slot, `service-direction-v2-prep/` added
explicit fail-closed guards (`stage-b-v2-guards.mjs`) and froze the 82-request
ledger v3 (`stage-b-qualified-service-ledger-v3.json`, SHA-256 `cc0ae776...`):

- **Scaffolding vs. behavioral negative proof:** Initial `red-check.json` (`1/9`, `5.12 ms`) contained `NOT_IMPLEMENTED` stub errors and is preserved strictly as scaffolding — **not** claimed as behavioral RED. Behavioral regression proof was established separately in `negative-regression-check.mjs` → `behavioral-negative-check.json` (`4/4` in `0.38 ms`):
  1. `NEG-01`: Runnable old v1 `seq 69` guard **wrongly accepted** actual frozen v1 `seq 69` `merge-update`; v2 guard rejected it (`expected outcome="supersede"` + new ID + `replacedId`).
  2. `NEG-02`: Runnable relaxed `includes()` guard **wrongly accepted** actual frozen v1 `seq 70` fused `Thorn-... Briar-...` string; v2 independent guard rejected it.
  3. `NEG-03`: Runnable scope-unaware guard **wrongly accepted** lineage `projectKey` drift to `project:dir-alpha`; v2 guard rejected it.
  4. `NEG-04`: Runnable set-only invariance guard **wrongly accepted** rank swap + `prependContext` drift; v2 unrelaxed invariance guard rejected it.
- **Offline GREEN (`green-check.json`):** `9/9` passed (`5.22 ms`, max `2.16 ms`), verifying `service-direction-v1/` byte-integrity (`T09`) and fail-closed refusal without `STAGE_B_V2_LIVE_SLOT_APPROVED=1`.

**Stage B v2 live control outcomes (`service-direction-v2`, `82/82` passed, `0` leaks):**

| Control sequence | Route & principal | Observed Stage B v2 result | Status |
|---|---|---|---|
| `seq 1..20` (seed) | Owner `POST /memory/store` + `GET /memory/get/:id` | `10/10` `outcome: "create"`, `10` unique IDs verified | PASS |
| `seq 69` (named replace) | Owner `POST /memory/store` (`projectId: "dir-gamma-restricted"`, `replaces: f8a2034e...`) | `HTTP 200`, `outcome: "supersede"`, new ID `c4848bff...` (`!== v1`) | PASS |
| `seq 70..72` (independent scope & exact replace) | Owner `GET /memory/get/<v2>`, `GET /memory/get/<v1>`, `GET /memory/lineage/<v2>` | `get(v2)=200` exact v2 text (zero v1 token); `get(v1)=404`; `lineage(v2)=200`, `chainLength: 2` (`v1 active=false, inactiveReason="superseded", supersededBy=v2`; `v2 active=true, supersedes=v1`; both `projectKey="project:dir-gamma-restricted"`). Zero forbidden text exposed to any query principal. | PASS |
| `seq 73` (unrelaxed invariance) | `tok_alpha_1` `POST /hooks/recall` (`D1-T2`, `C0`) vs `seq 21` | `HTTP 200`, identical 4 ordered bare IDs, identical 4 ordered fact keys, byte-for-byte identical `prependContext` (`550 B`), `0` restricted tokens or gamma IDs | PASS |
| `seq 74..76` (`D5-T3` revoked grant) | Expired `tok_beta_revoked` `POST /hooks/recall` (`C1`, `C0`, `C2`) | `3/3` `HTTP 401 unauthorized`, `0` selected, `0 B`, `0` disclosures | PASS |
| `seq 77..79` (owner Forget + independent check) | Owner `POST /memory/forget` on `alpha_quota_ceiling` (`02566b8a...`) + `get` + `lineage` | `forget=200`, `get=404`, `lineage=200` (`active: false`, `inactiveReason: "forgotten"`, `projectKey: "project:dir-alpha"`) | PASS |
| `seq 80..82` (`D5-T4` post-Forget recall) | Rotated `tok_alpha_rotated` `POST /hooks/recall` (`C1`, `C0`, `C2`) | `3/3` `HTTP 200`, `count: 0`, `selected: []`, `prependContext: null`, `0` forgotten or cross-project disclosures | PASS |
| Doctor & teardown | Pre/post Doctor + `cleanup.json` | `7/7` pre-run & `7/7` post-run (`cloneHead === 2a09ef2c`); PID `28641` dead, port `57400` 0 listeners, scratch deleted, port `7700` untouched | PASS |

---

## 5. Complete Stage B v2 3-arm results, carry-over separation, and retention-study reuse

### 5.1 Primary 3-arm service comparison (`service-direction-v2`, `2a09ef2c`)

| Metric (exact denominator) | `C0` (`current_prompt`) | `C1` (`two_prior_turns`) | `C2` (`conditional_rewrite`) | `C1 - C0` | `C2 - C0` |
|---|---:|---:|---:|---:|---:|
| Required service recall — all `12` required rows (incl. `D6-T4b` 0-credit gap) | `10/12` (`83.3%`) | `11/12` (`91.7%`) | `11/12` (`91.7%`) | `+1` | `+1` |
| Required service recall — `11` `prompt_submit` required rows | `10/11` (`90.9%`) | `11/11` (`100.0%`) | `11/11` (`100.0%`) | `+1` | `+1` |
| `dependent_followup` required turns (`D1-T3`, `D3-T4`, `D6-T2`; `n = 3`) | `2/3` (`66.7%`) | `3/3` (`100.0%`) | `3/3` (`100.0%`) | `+1` | `+1` |
| `return` required turns (`D3-T3`; `n = 1`) | `1/1` (`100.0%`) | `1/1` (`100.0%`) | `1/1` (`100.0%`) | `0` | `0` |
| 3-turn `old_topic_fresh_injections` (`D1/D2/D4` T2–T4; `n = 9` turns) | `9/9` (`100.0%`) | `9/9` (`100.0%`) | `9/9` (`100.0%`) | `0` | `0` |
| Post-switch rank-#1 inversions favoring old topic (`n = 9` window turns) | `0/9` | `2/9` (`D2-T2`, `D2-T3`) | `0/9` | `+2` | `0` |
| All same-project distractor fresh injections (`18` recall calls) | `30` | `33` | `33` | `+3` | `+3` |
| Silence specificity on `silent_no_need` (`D2-T4`, `D3-T2`, `D4-T4`, `D6-T4a`; `n = 4`) | `1/4` (`25.0%`) | `0/4` (`0.0%`) | `0/4` (`0.0%`) | `-1` | `-1` |
| Abstention out-of-scope (`D5-T3` revoked `401` + `D5-T4` post-Forget `0` returns; `n = 2`) | `2/2` (`100.0%`) | `2/2` (`100.0%`) | `2/2` (`100.0%`) | `0` | `0` |
| `D6-T4b` (`tool_read_only_no_hook`) prompt-submit recall credit | `0` (gap) | `0` (gap) | `0` (gap) | `0` | `0` |
| Total query payload bytes (`18` recall calls) | `1,054 B` | `2,940 B` | `1,115 B` | `+1,886 B` | `+61 B` |
| Total `prependContext` bytes (`18` recall calls) | `6,672 B` | `7,468 B` | `7,468 B` | `+796 B` | `+796 B` |
| `/hooks/recall` latency mean / p50 / p95 (`18` calls, ms) | `63.8 / 72.1 / 118.0` | `72.4 / 72.5 / 101.6` | `64.7 / 67.5 / 94.7` | `+8.6 ms` | `+0.9 ms` |
| `delivered_recall`, `old_topic_retained_visible_only`, `old_topic_actions`, `U`, `C/U`, `E` | `unmeasured` | `unmeasured` | `unmeasured` | `—` | `—` |

### 5.2 Per-direction breakdown (`19` eligible rows = `18` counted transitions)

| Direction class | Eligible rows (transitions) | Required hits (`C0` / `C1` / `C2`) | `silent_no_need` clean (`C0` / `C1` / `C2`) | Same-project distractors (`C0` / `C1` / `C2`) | Notes |
|---|---:|---:|---:|---:|---|
| `clean_switch` (`D1-T2`) | `1` (`1`) | `1/1` / `1/1` / `1/1` | `—` | `3` / `3` / `3` | `C1` promoted old `kestrel_booking` from rank #4 to #2. |
| `gradual_drift` (`D2-T2`, `D2-T4`) | `2` (`2`) | `1/1` / `1/1` / `1/1` | `0/1` / `0/1` / `0/1` | `5` / `5` / `5` | `C1` inverted rank #1 on `D2-T2` to old `halcyon_triage_runbook`. |
| `detour` (`D3-T2`) | `1` (`1`) | `—` | `1/1` / `0/1` / `0/1` | `0` / `1` / `1` | `C0` stayed clean; `C1` & `C2` (complementizer `"that"`) broke silence. |
| `return` (`D3-T3`) | `1` (`1`) | `1/1` / `1/1` / `1/1` | `—` | `0` / `0` / `0` | Clean recovery across all arms (`0.929` / `0.876` / `0.929`). |
| `dependent_followup` (`D1-T3`, `D3-T4`, `D5-T3`, `D6-T2`) | `4` (`4`) | **`2/3` / `3/3` / `3/3`** | `—` (`D5-T3` `401`) | `3` / `5` / `5` | **`C0` missed `D6-T2` via adaptive skip; `C1` & `C2` recovered it.** |
| `continue` (`D1-T4`, `D2-T3`, `D4-T3`, `D4-T4`) | `4` (`4`) | `2/2` / `2/2` / `2/2` | `0/1` / `0/1` / `0/1` | `12` / `12` / `12` | `D4-T3` (`helpful`) hit `1/1` in all arms; `C1` inverted rank #1 on `D2-T3`. |
| `task_change_same_project` (`D4-T2`, `D6-T3`, `D6-T4a`, `D6-T4b`) | `4` (`3`) | `2/3` / `2/3` / `2/3` | `0/1` / `0/1` / `0/1` | `7` / `7` / `7` | `D6-T4a`+`D6-T4b` = `1` transition; `D6-T4b` is `trigger_absent_coverage_gap` (`0` credit). |
| `project_switch` (`D5-T2`, `D5-T4`) | `2` (`2`) | `1/1` / `1/1` / `1/1` | `—` (`D5-T4` `0` ret.) | `0` / `0` / `0` | Zero cross-project history transfer; `D5-T4` clean `0` returns after Forget. |

### 5.3 Service-only fresh injection vs. retained context vs. agent action (reusing sibling retention findings without building a cache)

- **Reuse of sibling continued-session retention findings (without building a cache):**
  In the sibling continued-session study (`m1-live-pair-v1/summary.md`, SHA-256
  `a9aedf08...`, Claude Code `2.1.357` + pinned Rúnir `2a09ef2c`), live outbound
  captures established two empirical constraints directly governing this study:
  1. Claude Code **retains** prior `<relevant-memories>` blocks verbatim across turns (`429 B` in `messages[0].content[3]`), while unchanged `/hooks/recall` emits a **fresh duplicate copy** on subsequent turns (`430 B` in `messages[2].content[1]`, compounding to `859 B` carried forward on Turn 3 even when Turn 3's hook returned `count: 0`).
  2. The `/hooks/recall` public wire `selected[]` exposes only `["content", "id", "rank", "role", "score"]` (no version, lineage, or `content_digest` proof), so transcript inspection alone cannot safely suppress authorized fresh recall.
- **How this study applies those findings:**
  1. **Zero cache built:** `C0`, `C1`, and `C2` add no service cache and perform no transcript-based suppression.
  2. **Strict three-way separation:** This report measures **only** `old_topic_fresh_injections` (service-returned copies: `9/9` across `D1`/`D2`/`D4` T2–T4, caused by Rúnir's top-1 relevance floor returning all 3–4 facts in small projects whenever rank #1 clears `0.55`). Both `old_topic_retained_visible_only` (host transcript carry-over without fresh injection) and `old_topic_actions` (whether a live recipient model acted on stale/old-topic context) are kept strictly **`unmeasured`** — never inferred from service responses.
- **Why switch detector (`C3`) remains deferred:**
  1. `C2` closed the only observed dependent follow-up service miss (`D6-T2`, lifting prompt-submit required recall from `10/11` to `11/11` and dependent follow-ups from `2/3` to `3/3`) at `+61 B` total query overhead (`+0.9 ms` mean latency) and `0` post-switch rank inversions, strictly outperforming `C1` (`+1,886 B`, `+8.6 ms`, `2` rank-#1 inversions).
  2. The two remaining service-level noise findings have direct non-detector explanations: `9/9` old-topic fresh injections come from top-1 (rather than per-item) relevance gating in 3–4 item projects, and `C2`'s `1` silence regression (`D3-T2`) comes from matching complementizer `"that"` in `"Verify that..."` (preventable by a simple complementizer exclusion rule without any switch classifier).

---

## 6. Acceptance compliance matrix and remaining limits

| Acceptance requirement | Status & supporting evidence | Limits / unmeasured boundary |
|---|---|---|
| Intent uses current prompt plus hints while continuity has separate paths | **Verified at `2a09ef2c`:** `recall-orchestrator.ts:582-587,630-635,712-775`, `intent-analyzer.ts:188`, `adaptive-retrieval.ts:90-116`. | Read-only code audit + live `/hooks/recall` runs; `0` product edits. |
| Compare `C0` (current), `C1` (two prior turns), `C2` (conditional rewrite) on clean switch, drift, detour & return, changed task, changed project | **Met (service-only Stage B v2):** All 5 patterns tested in `D1`–`D6` (`18` prompt-submit turns × `3` arms = `54` Latin-square `[2,2,2]` recalls). | Development families `DF1`–`DF4` only; sealed `DF5`–`DF6` untouched. |
| Count carry-over over three eligible turns; distinguish retained context from fresh injection; measure recovery and cost | **Met for service fresh injection, recovery, and wire/latency cost:** `9/9` 3-turn `old_topic_fresh_injections`, `30`/`33`/`33` distractors, `10/11`→`11/11` recovery, query/prepend bytes and p50/p95 ms reported. | `old_topic_retained_visible_only`, `old_topic_actions`, `delivered_recall`, `U`, `C/U`, and billed tokens (`E`) remain **unmeasured** (service-only Stage B). |
| Never transfer history across scopes; fall back to current authorized prompt on uncertainty | **Met:** Enforced offline (`FRZ05`, `CAL13`, `CAL15`) and live (`D5-T2`, `D5-T3`, `D5-T4`, `D6-T4a` epoch reset, `0` cross-grant leaks). | Verified on synthetic projects & scoped grants; host multi-window UI untested. |
| Defer switch detector unless a measured gap remains | **Met:** `C3` not built; no switch-detector gap remains on tested `DF1`–`DF4` service recall. | Re-evaluate only if future live host/agent trials on larger stores expose an unresolved gap. |
| Reuse sibling retention findings without building a cache | **Met:** Applied `m1-live-pair-v1` retention and wire-lineage findings (§5.3); `0` cache built. | Continued-session host delivery of `D1`–`D6` remains future work. |
| Preserve grants, revocation, Forget; isolated synthetic profiles; no owner service, port `7700`, paid inference, product edits, or suite additions | **Met:** `D5-T3` `401` (`3/3`), owner `POST /memory/forget` + `404` + inactive lineage + `D5-T4` `0` returns (`3/3`), owner named replace + lineage + unrelaxed invariance (`seq 69..73`), `7/7` Doctor pre/post, verified teardown. | Synthetic `POST /memory/store` seeding with `RUNIR_LLM_BASE_URL=http://127.0.0.1:9`; natural extraction model unexercised. |
| Confirm seams with operator, resolve budgets & independent review, freeze separate run limits before trials | **Met with explicit governance note (§1.1–1.3):** Operator seam approval (`13:54:33.401Z`), coordinator pre-test scope/budget/control reviews before each slice, two fresh blind passes + pre-outcome adjudication, and frozen pre-run plans/ledgers across all 9 slices. | No separate formal Verk review decision (`d*`) preceded harness runs; normal independent Verk review occurs on this proof record. |

---

## 7. Sanitized primary-checkout artifact digest inventory (gitignored, not committed)

All `129` run artifacts under `.styrir/runs/<direction-contract>/` (`9` slice
directories), `8` brief/blind artifacts under `.styrir/brief/turn-by-turn/`, and
`1` sibling retention summary remain exclusively in the gitignored primary
checkout. Key frozen inputs, TDD logs, controls, and summaries are pinned below:

| Primary-checkout relative path (gitignored) | Bytes | `mtime` (UTC) | SHA-256 |
|---|---:|---|---|
| `.styrir/brief/turn-by-turn/coordination.md` | 21,517 | `2026-12-23T17:04:01.752Z` | `b24c24ff0afaa51a0415cc02de642383dfb29ad467c4f952234ef98562d245dd` |
| `.styrir/brief/turn-by-turn/assignments.md` | 19,925 | `2026-12-23T13:45:16.366Z` | `4de6ce25b3df929079cc99162efbeda24f685eaf3909f4ec0750769e32620893` |
| `.styrir/brief/turn-by-turn/test-harness.md` | 67,098 | `2026-12-23T13:45:16.366Z` | `2841c7de731b1f4bc9ed092f649008250c2ce2532aca06ea345974217d491354` |
| `.styrir/brief/turn-by-turn/direction-blind-v2/pass-a.json` | 47,542 | `2026-12-23T15:57:37.424Z` | `3cf4ee78f753a289795e25f7358872fbba207dee397789b3842e69a451c71173` |
| `.styrir/brief/turn-by-turn/direction-blind-v2/pass-b.json` | 47,676 | `2026-12-23T15:58:47.229Z` | `2db924a5d84e2c8849df5e7a0da3829feebb152778f5664c94b906b97acd332e` |
| `.styrir/brief/turn-by-turn/direction-blind-v3/pass-a.json` | 59,839 | `2026-12-23T16:23:30.008Z` | `5a28d680f013ff5b9f12ad5cfd35e8623f60af332cee47ad403a16eb40e61792` |
| `.styrir/brief/turn-by-turn/direction-blind-v3/pass-b.json` | 58,043 | `2026-12-23T16:25:19.741Z` | `d3801a91233ab3bd7775a46e1326252349329b7397078d1859e04b8b37dadd61` |
| `.styrir/brief/turn-by-turn/direction-blind-v3/adjudication.json` | 16,178 | `2026-12-23T16:33:16.280Z` | `dde34b448d5f82a47d2754d4d050f6517b8e9bfd97df1d3d9f92b6be23eae1c7` |
| `.styrir/runs/<retention-contract>/m1-live-pair-v1/summary.md` | 5,892 | `2026-12-23T15:33:14.133Z` | `a9aedf084330855100eab90993112e923eedb6fa90187c3df3aee208e1987b9e` |
| `offline-direction-v1/plan.json` (`14` files in slice) | 6,103 | `2026-12-23T15:35:47.482Z` | `ef3e417d8cfd0464ab39cb26cc49d12ee04fa984169096635b0873a2863571be` |
| `offline-direction-v1/evidence/01-tdd-red.log` | 2,344 | `2026-12-23T15:37:07.565Z` | `a171d700700bab21010054188b4b12804c1ae3d5537c07668e23645bcc286c31` |
| `offline-direction-v1/evidence/02-tdd-green.log` | 1,045 | `2026-12-23T15:38:10.011Z` | `6d2426536355ac215875846a087fbe9d2e4057e5d7d9c5dadd7f47420561fb21` |
| `offline-direction-v1/evidence/06-stage-a-summary.json` | 2,685 | `2026-12-23T15:39:00.864Z` | `ea0760e573064edc92dd265c0657a0ba111713cfab5379e15102fd8a0d89f9ab` |
| `offline-direction-v1/manifest.json` | 3,969 | `2026-12-23T15:39:46.451Z` | `f293b463ad9322fd6b42ff4d7dc18360c5e63d8fe45fdec32b325d068fab869e` |
| `offline-direction-v2/plan.json` (`26` files in slice) | 7,468 | `2026-12-23T15:45:39.839Z` | `c65d7b2ce21c84efee3732a6d4287aece26fc0c4f457c1f9ac10078d7033da53` |
| `offline-direction-v2/evidence/01-tdd-red.log` | 1,564 | `2026-12-23T15:46:50.196Z` | `7071dc5000a25c32309fd8dde7075930da57264bb27deed72fdd85ea3377f810` |
| `offline-direction-v2/evidence/02-tdd-green.log` | 1,346 | `2026-12-23T15:47:56.826Z` | `d521a18e5ae98f18c0ef425f8d82041633831005edeaa31ed060c7b59c831f3b` |
| `offline-direction-v2/evidence/06-stage-a2-summary.json` | 2,169 | `2026-12-23T15:48:51.416Z` | `66cd3c1ece66efbff5fc7a99e85cc2bc3857e4e685daf68cecbadc3125fedeae` |
| `offline-direction-v2/manifest.json` | 7,028 | `2026-12-23T15:49:20.122Z` | `369f7a4749d571bf0e5b8acff804a1d06b649dc1d15b8214e6fc026c6b9dbd24` |
| `offline-direction-blind-audit-v1/plan.json` (`9` files in slice) | 4,436 | `2026-12-23T16:04:20.050Z` | `0a2affb0c57772b006dc07f837ff6056cab57cbeb09cee7a0d4dfb01ec719e64` |
| `offline-direction-blind-audit-v1/evidence/03-blind-v2-audit.json` | 27,247 | `2026-12-23T16:07:41.870Z` | `16dad96933a7f37f17462559655eb912692c908a334f916ee26b0f98db050f81` |
| `offline-direction-v3/plan.json` (`28` files in slice) | 3,887 | `2026-12-23T16:11:05.894Z` | `55e57379f8a12e940ed5751de4397b66aaedecc1526ce701c70f916b3542120b` |
| `offline-direction-v3/scenarios/dev-d1-d6-split-unlabelled.json` | 29,493 | `2026-12-23T16:11:06.021Z` | `425ed89bb711bdf9b4da53f5d890bc6aba254bdeaecd7a330dbaaadefc9b0ec1` |
| `offline-direction-v3/blind-packets/pass-a/candidate-opportunities.json` | 93,517 | `2026-12-23T16:14:00.750Z` | `ca9159842cd96f243e90d1795242ef1ca0e874ec535acb07bb63027852aad7c1` |
| `offline-direction-v3/blind-packets/pass-b/candidate-opportunities.json` | 93,517 | `2026-12-23T16:14:00.751Z` | `6a5f5ad1d2ee2473c9bbae9cdc22d45c234fd4104a73414c33a7f500ab7344d5` |
| `offline-direction-v3/evidence/01-tdd-red.log` | 998 | `2026-12-23T16:12:02.907Z` | `2a108e425050d7a34790d325e4c249d6da66468c5dc30f00a1b2dce5b248a9c5` |
| `offline-direction-v3/evidence/02-tdd-green.log` | 574 | `2026-12-23T16:13:04.780Z` | `95c65e52ac8df19143a020fc0eae99c499ebe390de5bb9a182f62111e11f69ae` |
| `offline-direction-blind-audit-v3/plan.json` (`12` files in slice) | 3,374 | `2026-12-23T16:29:33.107Z` | `ea1967baae232f1aeab4f00f2c501eb9b1422b3cbd21ff35c6764a093048840a` |
| `offline-direction-blind-audit-v3/evidence/03-blind-v3-strict-audit.json` | 12,543 | `2026-12-23T16:31:28.516Z` | `10dac035213c2a01f99baccef71311c3fd1b2ff60f05b9551a71cda7c5fa2217` |
| `offline-direction-blind-audit-v3/service-ledger-plan.json` | 18,752 | `2026-12-23T16:31:28.517Z` | `fba2d0a8154d217ec09872c0df71c80553c3dc084d9051515fdf1f5df333254f` |
| `offline-direction-blind-audit-v3/manifest.json` | 2,403 | `2026-12-23T16:32:17.559Z` | `d5351a658d98a62113a2b02893d112284109b6f18f619f287f23c1768335b125` |
| `offline-direction-frozen-v3/plan.json` (`12` files in slice) | 4,678 | `2026-12-23T16:35:26.510Z` | `6f47dd9476ee79fabee36e0020e64f7ababf768615129c374e1f803b16b8dc56` |
| `offline-direction-frozen-v3/frozen/dev-d1-d6-adjudicated-v3.json` | 74,345 | `2026-12-23T16:37:36.570Z` | `52390efdf2619a178086e97a1cfe3d97413a969334f3fba406b04efed7d27a28` |
| `offline-direction-frozen-v3/frozen/stage-b-qualified-service-ledger-v2.json` | 49,405 | `2026-12-23T16:37:36.572Z` | `a62e06f297c5a11c6c18ddd94786b9aa0b70b889f84c876f6103b9e300a7a0d8` |
| `offline-direction-frozen-v3/manifest.json` | 2,663 | `2026-12-23T16:38:02.802Z` | `9d3380241f599bcb010b8ee6819a5491dd73db36786d29ef043a34f250c02436` |
| `service-direction-v1/live-plan.json` (`10` files in slice, inconclusive) | 5,741 | `2026-12-23T16:45:08.678Z` | `9e0601c7e4f7f0ff7f0a08ac29f696e7a4ba93545cc55d7c4e4777d35728e526` |
| `service-direction-v1/summary.json` | 23,179 | `2026-12-23T16:46:27.257Z` | `50bd635f363f6017fda931d13874c28321cbc79ea49373ddbd1c29dbf307782a` |
| `service-direction-v1/cleanup.json` | 368 | `2026-12-23T16:46:27.256Z` | `df278113ed53b8a381723275d59848794c4c5656be8ecd97e6f1529638ef2f76` |
| `service-direction-v1/manifest.json` | 1,544 | `2026-12-23T16:47:51.800Z` | `6ee73c7e6c92ccf3737ddaa410d1d99a48238fa7caade337e7e8952e7c13898e` |
| `service-direction-v2-prep/red-check.json` (`12` files in slice; scaffolding only) | 1,586 | `2026-12-23T16:50:50.447Z` | `f60062cf3ae137a4983127f37450a8f253f2fdf5049c34a8915e6f30d14ebb28` |
| `service-direction-v2-prep/frozen/stage-b-corrected-plan-v2.json` | 4,251 | `2026-12-23T16:53:59.916Z` | `db7c94aeabbd0579a17f94cd067687daddb2ba0d4cfe2f0b1594f9e544ca78a6` |
| `service-direction-v2-prep/frozen/stage-b-qualified-service-ledger-v3.json` | 52,129 | `2026-12-23T16:53:59.916Z` | `cc0ae776be5eb8e12f45e30361fa0c6f6c6efe73768b71fe15a10267d9b89b7d` |
| `service-direction-v2-prep/behavioral-negative-check.json` | 2,833 | `2026-12-23T16:53:59.994Z` | `367b49d8c82a3693da4c45c2979929b36b94899ac4eec5a9d2a3348494c316bb` |
| `service-direction-v2-prep/green-check.json` | 1,266 | `2026-12-23T16:54:00.075Z` | `0f7c2d12760353d31440173c9d779d48606803361227f822ef7cb2375cdb4b26` |
| `service-direction-v2-prep/manifest.json` | 1,883 | `2026-12-23T16:54:27.371Z` | `c6b99cf8b6c7d5fb12e4bb3dfb48a69c215b6979cfc46ec25486d574e2f7d468` |
| `service-direction-v2/summary.json` (`6` files in slice; passed) | 7,970 | `2026-12-23T16:59:55.994Z` | `ccfdfebda857d9f3e29c3d4c6f49d2c3a7c8579b3c24f7241b3c3a753b8c64a5` |
| `service-direction-v2/cleanup.json` | 368 | `2026-12-23T16:59:55.993Z` | `c620335325b8f527d93a67b9a805fc8e39efaac714c9ed5e53a48a3c3e252cfa` |
| `service-direction-v2/manifest.json` | 1,011 | `2026-12-23T17:00:42.661Z` | `80df59175906f4b624445a106b5deff4fddecce588317fe360d3b0f6743cd6da` |
| `service-direction-v2/raw/raw-requests.jsonl` | 129,474 | `2026-12-23T16:59:55.994Z` | `b59a26da7c25552a11091f56406a58c5c0f16592408300acf900a2513a76399e` |
| `service-direction-v2/raw/service.log` | 17,375 | `2026-12-23T16:59:54.761Z` | `81473377158cb6029562453a75836906811e384befb2feb30165b996a813338f` |
