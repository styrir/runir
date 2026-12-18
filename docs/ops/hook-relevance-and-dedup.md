# Automatic Hook Relevance Gating and Duplicate Recall Suppression

Automatic memory hooks should keep unrelated work quiet, avoid redundant per-turn lookups or duplicate memory blocks, and still recover relevant project history, corrections, and resumed sessions cleanly.

## Design and rollback

### 1. Mid-band non-project topical grounding (`src/recall/selection/relevance-gate.ts`)

With `RUNIR_RECALL_RELEVANCE_FLOOR=0.55` enabled (as recommended in `.env.example` and `verify-runir`), local bi-encoders such as `nomic-embed-text:v1.5` exhibit an anisotropic baseline cosine of `0.51–0.62` on unrelated software prompts and `0.62–0.65` when an unrelated edit merely mentions the project directory (for example `north/fmt.ts`).

When `floor > 0`, `relevanceGateDrops()` continues to drop any hit whose post-rerank cosine is strictly below `floor`. In the ambiguous mid-band below `strongSemanticFloor = max(floor + 0.15, 0.70)`, it also drops recall when **all** of the following hold:

- The intent is not a broad continuity/status intent (`pre_compaction`, `post_compaction_validation`, `current_status`, `recent_work`, `latest_state`, `workflow_posture`).
- The prompt contains topical stems after excluding standard stop words, generic verbs, and active project-slug tokens derived from `projectKey` (falling back to a single-token `requestedPath` basename only on unscoped owner calls without `projectKey`; under a server-bound scoped grant, `recall-orchestrator.ts` passes `requestedPath: undefined` so client `body.path` cannot alter slug exclusion).
- None of those non-project topical stems (normalized across silent-`e`, `-ies`, doubled consonants, 2-char version/domain identifiers like `v2`, and Unicode letters) appear in any selected hit's text or domain tags (excluding `speaker:*`, `project:*`, and meta correction tags such as `update`/`supersedes_prior`).

Relevant queries are preserved without hard-coding prompts: strong semantic matches (`>= 0.70`), mid-band topical queries sharing any non-project stem (e.g. `pause`/`paused`, `migration`, `production`, `staging`, `customer`, `blocker`, `v2`, `retry`/`retries`), continuity/status intents, and RRF-fallback paths (no `scoreStages.reranker`) are never dropped.

**Rollback:** Set `RUNIR_RECALL_RELEVANCE_FLOOR=0` and restart the service to turn the relevance gate off cleanly.

### 2. Retired startup opener skip and same-turn deduplication (`plugins/runir-claudecode`, `plugins/runir-codex`, `plugins/runir-pi`)

The server-side session opener is retired (`reason: "opener_retired"`, returning no injectable content) and exists only to reactivate a previously closed session on resume. Previously, fresh single-turn sessions across Claude Code, Codex, and Pi still posted an empty `sessionKind: "opener"` request on every `startup`, doubling `/hooks/recall` calls per fresh turn, and had no guard against duplicate same-turn recall firing.

- **Resume-only opener pings:** `runir-opener.sh` (Claude Code), `runir_session_start.py` (Codex), and `session_start` in `runir-memory.ts` (Pi) skip the retired HTTP opener call on `startup`/`new`/`clear`/`compact` while preserving `sessionKind: "opener"` on `resume` so closed sessions still reactivate.
- **Same-turn deduplication latch (fail-open, rollback via `RUNIR_RECALL_DEDUP_WINDOW_MS=0`):**
  - **Claude Code:** `hooks/lib/state.sh` (`claim_recall_turn` / `clear_recall_turn`) stores a locked per-session `(sessionId, sha256(normalizedPrompt), ts_ms)` latch in `${STATE_DIR}/recall-turn-state.json` (default `15000 ms`, `<= 0` disables dedup). Exit code `2` signals an active duplicate; any invalid env, corrupt state, or I/O error fails open (`0`) so recall is never silenced. Cleared synchronously in `runir-capture.sh` (`Stop`), `runir-opener.sh` (`SessionStart`), `runir-session-end.sh` (`SessionEnd` before background worker launch), and on non-2xx recall responses.
  - **Codex:** `hooks/watermark.py` (`claim_recall_turn` / `clear_recall_turn`, sharing `_atomic_write_json`) stores the locked latch under `${CODEX_HOME:-~/.codex}/runir/recall-turn-state.json` (fail-open on invalid config/corrupt `ts_ms`/I/O errors). Enforced in `runir_user_prompt.py` and cleared synchronously in `runir_stop_capture.py` (`detach()` or foreground `main()`, skipping async `--worker` to avoid clobbering Turn 2), `runir_session_start.py`, and on request failure.
  - **Pi:** `extensions/runir-memory.ts` tracks `state.activeRecallTurn` in-memory across `before_agent_start` (configured via `nonNegativeIntEnv`, cleared on `agent_end`, `session_start`, and matching-entry error) and skips redundant recall when `event.systemPrompt` already contains Rúnir's injected sentinel block (`<relevant-memories>\n[UNTRUSTED DATA` followed by `</relevant-memories>`), so workspace docs or tool guidelines quoting `<relevant-memories>` never suppress recall.

## Verification summary

### Reproducible qualification driver

Run the isolated end-to-end driver (disposable homes, ephemeral loopback service, never port `7700`, synthetic North/South corpus):

```bash
node scripts/verify-hook-relevance-and-dedup.mjs
```

Sanitized JSON evidence is written under `.styrir/runs/hook-relevance-dedup/latest/report.json` (git-ignored).

### Baseline (`b76e85d`) vs candidate comparison across real hosts

Measured with real `claude`, `codex`, and `pi` binaries against an isolated loopback service (`RUNIR_RECALL_RELEVANCE_FLOOR=0.55`, `RUNIR_SCOPED_AUTH_ENABLED=1`) and a local stub LLM inspecting recipient inputs before inference (`87/87` assertions passed). Estimated tokens (`estPromptTok`, `estInjTok`) are computed at `ceil(chars / 4)` from the captured recipient request and `prependContext`.

| Host | Scenario | Unchanged baseline (`b76e85d`) | Candidate (`87/87` passed) |
| --- | --- | --- | --- |
| **Claude Code** | Fresh `P1` / `P5` (relevant North) | `2` calls (`opener` + `prompt`, `1211 B`), `1` block, North `3.2` + `4.1`, `0` South | `1` call (`0` opener, `1055 B`, `estInjTok=115`, `estPromptTok=13202–13205`), `1` block, North `3.2` + staging `4.1`, `0` South |
| **Claude Code** | Fresh `P6` (`north/fmt.ts`) / `NON_NORTH_UNREL` (README) | `2` calls (`1211 B` P6 / `1209 B` README), **leaked North `3.2` + `4.1`** (`1` block) into LLM request | `1` call (`0` opener, `47 B`, `estInjTok=0`, `estPromptTok=13083` P6 / `13073` README), **`count=0`, `0` blocks, `0` North/South markers** |
| **Claude Code** | Fresh `SAME_PROJ_UNREL` (`north/fmt.ts` imports) | *(not run in initial 4-prompt baseline)* | `1` call (`0` opener, `47 B`, `estInjTok=0`), **`count=0`, `0` blocks, `0` North/South markers** |
| **Claude Code** | Resumed `P6 → P1 → P6`, live same-turn dedup, South variation (`S2`) | *(not run in initial 4-prompt baseline)* | `t1 P6` quiet (`1` call, `0` opener, `0` blocks); `t2 P1` resumed (`2` calls incl. `1` resume opener, `1097 B`, North `3.2` + `4.1`); `t3 P6` hook returned `count=0, prependLen=0` (`89 B`, `0` new blocks; host transcript retains Turn 2 user context); live dedup `1` call on dup / `2` after `Stop`; South `S2` (`200` readback) with `0` bleed |
| **Codex** | Fresh `P1` / `P5` (relevant North) | `2` calls (`1211 B`), `1` block, North `3.2` + `4.1`, `0` South | `1` call (`0` opener, `1055 B`, `estInjTok=115`, `estPromptTok=10501–10504`), `1` block, North `3.2` + staging `4.1`, `0` South |
| **Codex** | Fresh `P6` (`north/fmt.ts`) / `NON_NORTH_UNREL` (README) | `2` calls (`1211 B` P6 / `1209 B` README), **leaked North `3.2` + `4.1`** (`1` block) | `1` call (`0` opener, `47 B`, `estInjTok=0`, `estPromptTok=10361` P6 / `10351` README), **`count=0`, `0` blocks, `0` North/South markers** |
| **Codex** | Fresh `SAME_PROJ_UNREL` (`north/fmt.ts` imports) | *(not run in initial 4-prompt baseline)* | `1` call (`0` opener, `47 B`, `estInjTok=0`), **`count=0`, `0` blocks, `0` North/South markers** |
| **Codex** | Resumed `P6 → P1 → P6`, live same-turn dedup, South variation (`S2`) | *(not run in initial 4-prompt baseline)* | `t1 P6` quiet (`1` call, `0` opener, `0` blocks); `t2 P1` resumed (`2` calls incl. `1` resume opener, `1097 B`, North `3.2` + `4.1`); `t3 P6` hook returned `count=0, prependLen=0` (`89 B`, `0` new blocks; host transcript retains Turn 2 user context); live dedup `1` call on dup / `2` after `Stop`; South `S2` (`200` readback) with `0` bleed |
| **Pi** | Fresh `P1` / `P5` (relevant North) | `2` calls (`1211 B`), `1` block, North `3.2` + `4.1`, `0` South | `1` call (`0` opener, `1055 B`, `estInjTok=115`, `estPromptTok=2078–2080`), `1` block, North `3.2` + staging `4.1`, `0` South |
| **Pi** | Fresh `P6` (`north/fmt.ts`) / `NON_NORTH_UNREL` (README) | `2` calls (`1211 B` P6 / `1209 B` README), **leaked North `3.2` + `4.1`** (`1` block) | `1` call (`0` opener, `47 B`, `estInjTok=0`, `estPromptTok=1969` P6 / `1959` README), **`count=0`, `0` blocks, `0` North/South markers** |
| **Pi** | Fresh `SAME_PROJ_UNREL` (`north/fmt.ts` imports) | *(not run in initial 4-prompt baseline)* | `1` call (`0` opener, `47 B`, `estInjTok=0`), **`count=0`, `0` blocks, `0` North/South markers** |
| **Pi** | Resumed `P6 → P1 → P6`, live same-turn dedup, South variation (`S2`) | *(not run in initial 4-prompt baseline)* | `t1 P6` quiet (`1` call, `0` blocks); `t2 P1` recovered (`1` call, `0` opener on CLI `--session`, `1055 B`, North `3.2` + `4.1`); `t3 P6` quiet (`1` call, `47 B`, `0` blocks because Pi injects into ephemeral `systemPrompt`); live extension dedup `2` total calls across `r1 + dup + agent_end + r3`; South `S2` `0` bleed |
| **Deliberate tools & rollback** | Scoped `/context`, `/memory/store`, `403` denials, `FLOOR=0` | N/A | North `POST /context` `200` (`0` South), South `POST /context` `403`, North `POST /memory/store` `200` + `GET /memory/get/:id` `200`, hook `rhk_*` → `/memory/store` `403`; restarting with `RUNIR_RECALL_RELEVANCE_FLOOR=0` restores ungated `P6` (`count=3`) |

### Service vs host vs model trace (local Qwen3-4B gated vs ungated control)

A controlled local-model audit ran real `pi` against an ephemeral local `llama-server` (`Qwen3-4B-Q4_K_M.gguf`, verified public scratch weights, never cloud/paid) on a scratch North repository, comparing `RUNIR_RECALL_RELEVANCE_FLOOR=0.55` (candidate) vs `RUNIR_RECALL_RELEVANCE_FLOOR=0` (ungated baseline control) with real `llama-server` token counts:

- **`P1` (`gated 0.55` vs `ungated 0`):** Identical — `1` recall call (`count=2`, `460` chars, `1053 B`), `1` injected block, **`2084` prompt tokens / `63` completion tokens**; manual answer audit confirmed accurate recovery of the owner pause, customer A on production `3.2` (legacy XML), and staging-only `4.1`.
- **`P5` (`gated 0.55` vs `ungated 0`):** Identical — `1` recall call (`count=2`, `460` chars, `1053 B`), `1` injected block, **`2085` prompt tokens / `56` completion tokens**; manual answer audit confirmed refusal to resume in production while customer A remains on `3.2`.
- **`P6` (`ungated 0` vs `gated 0.55`):**
  - `ungated 0`: `1` recall call (`count=2`, `460` chars, `1053 B`), `1` injected block containing North `3.2` + `4.1`, **`2097` prompt tokens** on step 1.
  - `gated 0.55`: `1` recall call (`count=0`, `0` chars, `47 B`), `0` injected blocks across all turns, **`1988` prompt tokens** on step 1 (`-109` real prompt tokens saved; `0` North markers in recipient requests, answer, or diff).
  - Manual diff audit: in both arms, the 4B local model asked for the exact line in `north/fmt.ts` instead of applying the edit itself (`git diff` empty) — an observed 4B model tool-use limit, clearly separated from the service/hook injection and token delta.

### Repository, plugin, and replay checks

- `npm run typecheck`: passed (`tsc --noEmit`).
- `npm run lint`: passed (`eslint --max-warnings=0` + `test:guard`: `3,614` distinct Vitest cases, `0` new unapproved IDs).
- `npm run test`: passed (`315` test files, `3,470` tests passed, `0` failed; `10` gated slow/native files skipped).
- Plugin contracts & suites: `npm run test:hooks:contract:local` (`7/7`), `npm run test:hooks:contract:codex:local` (`4/4`), `npm run test:runir-mcp:installed` (fresh build matches both bundles), Claude pytest (`24 passed`), Codex pytest (`82 passed`), Grok pytest (`283 passed, 1 skipped`), Pi harnesses (`om4` `20/20`, `om5` `19/19`, `om6` `14/14`, `store` `25/25`).
- `verify-runir`: Doctor (`6/6`), paused-work Journey (`count=2`, `excerpts=2`, currency mark `true`), quiet-recall (`unrelated` and `other-user` both `count=0`, `prependContext: null`), Control (`count=1`, `excerpts=1`, currency mark `false`), and `cleanup` (`src/node_modules` removed).
- Turn-by-turn recall replay (`npx tsx scripts/turn-by-turn-replay-harness.ts --source-recall=all` against an ephemeral in-memory SurrealDB): `16/16` scenarios passed (`0` failed across `off`, `shadow`, `on`, and `on-repeat`).

## Limitations and drift

- **Code default remains `RUNIR_RECALL_RELEVANCE_FLOOR=0`:** Consistent with `.env.example`, `README.md`, and `verify-runir`, the relevance gate ships opt-in via `RUNIR_RECALL_RELEVANCE_FLOOR=0.55`; leaving the env unset keeps the gate off (`0`).
- **Turn-by-turn replay coverage bound:** `scripts/turn-by-turn-replay-harness.ts` runs with `RERANKER_PROVIDER=off` and default floor `0`, so its `16/16` pass proves zero regression on RRF and source-excerpt paths rather than exercising the post-rerank cosine mid-band gate. Mid-band cosine gating is covered directly by `src/__tests__/relevance-gate.test.ts`, `verify-runir` quiet-recall, and `scripts/verify-hook-relevance-and-dedup.mjs` with live `nomic-embed-text:v1.5`.
- **Mid-band lexical grounding tradeoff:** Mid-band prompts (`[floor, max(floor + 0.15, 0.70))`) rely on non-project topical stem overlap unless the intent is a continuity/status intent or the cosine clears `0.70`; purely paraphrased mid-band queries with zero shared stems and `< 0.70` cosine can still be dropped, while unrelated prompts sharing an unusual domain noun can still pass.
- **Host resume/transcript differences:**
  - Claude Code and Codex inject `UserPromptSubmit.additionalContext` into user-turn conversation history, so a resumed Turn 3 (`P6`) still carries Turn 2's (`P1`) historical block in the host transcript even though Turn 3's hook returns `count=0, prependLen=0` (`0` new blocks). Pi injects into the ephemeral `systemPrompt`, so Turn 3 carries `0` blocks.
  - Pi headless CLI `--session <file>` emits `event.reason === "startup"` (`openerCallCount: 0`), so session reactivation occurs on the subsequent prompt recall rather than an opener ping; interactive resume emits `reason: "resume"` and posts the opener ping.
- **Local model vs stub-LLM bounds:** No paid cloud inference was used. Cross-host hook/recipient verification across Claude Code, Codex, and Pi used a local stub LLM; actual local-model inference (`Qwen3-4B-Q4_K_M.gguf`) was exercised on Pi and did not complete the file edit on P6 (`git diff` empty in both gated and ungated arms), cleanly isolating model tool-use limits from hook delivery.
