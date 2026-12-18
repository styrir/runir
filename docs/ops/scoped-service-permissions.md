# Scoped service permissions

Rúnir separates automatic lifecycle hooks, explicit user-scope memory writes, project context reads, and owner administration on the server. When scoped authentication is enabled, agent hosts receive narrow, expiring, loopback-only bearer grants instead of the general `RUNIR_API_KEY`.

## Configuration and rollback

Scoped service permissions are **disabled by default**. To enable them on a loopback-bound service (`RUNIR_HOST` = `127.0.0.1` or `::1`) with a configured `RUNIR_API_KEY`:

- `RUNIR_SCOPED_AUTH_ENABLED=1`
- `RUNIR_SCOPED_GRANTS` — JSON array of grant objects. Each object must contain only the fields below:

| Field | Requirement |
| --- | --- |
| `tokenSha256` | 64-char lowercase hex SHA-256 of the full `rhk_<64-hex>` or `rst_<64-hex>` bearer token. |
| `userId` | Non-empty trimmed string (`<= 256` chars); server-bound user identity. |
| `client` | Non-empty trimmed string (`<= 256` chars); recipient client identity. |
| `provider` | Non-empty trimmed string (`<= 256` chars); downstream model provider. |
| `project` | Exact canonical project key (e.g. `project:north`) for hook grants and project-bound store grants, or explicit `null` only for projectless user-scope `memory:store` preferences. |
| `operations` | Non-empty unique array of either hook ops (`hook:recall`, `hook:capture`, `hook:session_end`) **or** `["memory:store"]`. Mixing hook and store privileges in one credential is rejected. |
| `expiresAtMs` | Positive safe integer epoch timestamp in milliseconds. |
| `locality` *(optional)* | `"cloud"` (default) or `"same_device"`. |

Startup validation is **fail-closed**: any malformed JSON, empty list, unknown key, unknown or mixed operation, projectless hook grant, non-positive expiry, duplicate `tokenSha256`, non-loopback `RUNIR_HOST`, unset `RUNIR_API_KEY`, or hash collision with `RUNIR_API_KEY`, `MAINTENANCE_SECRET`, `RUNIR_EVIDENCE_SECRET`, or `RUNIR_CONTEXT_GRANTS` rejects the entire snapshot without loading a partial map or logging secrets. `/context` policy loading symmetrically rejects any collision with `RUNIR_SCOPED_GRANTS`.

**Rollback:** Unset `RUNIR_SCOPED_AUTH_ENABLED` (or set it to `0`) and restart the service. All `rhk_*` and `rst_*` tokens immediately fail with `401`, while owner `RUNIR_API_KEY` workflows and `POST /context` (`rctx_*`) continue unchanged.

## Operation and scope boundaries

| Token prefix | Permitted routes | Server-enforced boundaries |
| --- | --- | --- |
| `rhk_<64-hex>` | `POST /hooks/recall`, `POST /hooks/capture`, `POST /hooks/session-end` (only the ops listed in the grant) | Loopback peer only; `Forwarded`/`X-Forwarded-For` rejected (`403`); `Cache-Control: no-store`. Server binds `(userId, client, projectKey)`; conflicting body `userId`, `client`, `provider`, `project`/`projectId`/`projectKey`, or git remote conflicts return `403`. Automatic recall queries only `project_key == $grantedProject` across durable SQL, Stage-2 hydration, in-memory overlay, and deterministic continuity, preserves cross-client authorized handoffs within that project without writer-client exclusion, suppresses `_debug` and raw `sourceExcerpts`/linked-turn hydration, and revalidates active grant status before side effects and delivery. |
| `rst_<64-hex>` | `POST /memory/store` | Loopback peer only; `Forwarded`/`X-Forwarded-For` rejected (`403`); `Cache-Control: no-store`. Permits `scope: "user"` only (`session`, `global`, `team`, `longTerm: false` return `403`). Confines similarity arbitration and `replaces` strictly to the granted `project` (or projectless user records when `project: null`). Out-of-grant or missing `replaces` targets return a uniform `403` without an existence oracle. |
| `rctx_<64-hex>` | `POST /context` | Separate loopback project-context route; never authorizes `/hooks/*` or `/memory/*`. |
| `RUNIR_API_KEY` | Owner CLI, `/memory/*`, `/hooks/*`, `/admin/*`, `/debug/*` | Preserved for owner-only workflows outside agent environments. On `/hooks/recall` with an explicit project or path, records explicitly stamped with another `project_key` (even when `payload.path` is absent or hot in the write-through overlay) are excluded from recall. |

No lifecycle MCP tool is exposed. Scoped credentials cannot access `/memory/search`, `/memory/think`, `/memory/list`, `/memory/get/:id`, `/memory/forget`, `/memory/lineage/:id`, `/hooks/traces*`, `/hooks/feedback`, `/hooks/source-spool`, `/hooks/maintenance`, `/hooks/evidence`, `/hooks/enroll`, `/admin/*`, `/debug/ping`, or `/context`.

Scoped hook requests also namespace `session_watermarks`, Hexis context keys, and `session_turn` source session IDs by the granted `project` (`${project}::${sessionId}`), so reusing another project's `sessionId` cannot close, advance, or collide with that project's session state.

## Plugin and skill credential migration

Agent plugins and skills authenticate exclusively with scoped operation credentials and **never** fall back to owner `RUNIR_API_KEY` or a baked service-checkout `.env` path. Every plugin resolves credentials with strict precedence: **process environment first, then an explicitly configured `RUNIR_ENV_FILE`**.

| Surface | Lifecycle hooks (`RUNIR_HOOK_TOKEN`, `rhk_*`) | Explicit store (`RUNIR_STORE_TOKEN`, `rst_*`) | Opt-in project context (`RUNIR_CONTEXT_TOKEN`, `rctx_*`) | Owner-only routes (`RUNIR_API_KEY`) & host trust boundary |
| --- | --- | --- | --- | --- |
| **Claude Code** (`plugins/runir-claudecode/`) | `runir-opener.sh`, `runir-recall.sh`, `runir_capture.py`, `runir-session-end-worker.sh` (`hooks/lib/http.sh`); 401 warning names `RUNIR_HOOK_TOKEN`; logs redact `Bearer` + token literals. | MCP `runir_store` (`mcp/runir-mcp.mjs`, `.mcp.json`); preserves `create|skip|merge-update|supersede` and `replaces`. | Opt-in MCP `runir_context` (`RUNIR_MCP_CONTEXT_ENABLED=1` + loopback `RUNIR_CONTEXT_BASE`). | `skills/runir-search/SKILL.md` migrated off broad `curl` recipes to scoped MCP operations. **Trust level:** unsandboxed same-uid shell (*same-uid operator-equivalent*) — keep `RUNIR_API_KEY` outside Claude env/settings and leave restricted passage/session/capture delivery off. |
| **Codex** (`plugins/runir-codex/`) | `runir_session_start.py`, `runir_user_prompt.py`, `runir_stop_capture.py` (`hooks/runir_auth.py`); debug logs redact `Bearer` + token literals. | Byte-identical MCP `mcp/runir-mcp.mjs` (`runir_store`, `.mcp.json`); separate companion hook activation preserved. | Opt-in MCP `runir_context` (`RUNIR_MCP_CONTEXT_ENABLED=1`). | `skills/runir-codex/SKILL.md` migrated to scoped vars. **Trust level:** Seatbelt isolates files/network, but inherited env vars remain visible in sandboxed shells — keep `RUNIR_API_KEY` outside Codex env/config and leave restricted delivery off. |
| **Pi** (`plugins/runir-pi/`) | `extensions/runir-memory.ts` lifecycle recall, capture, OM compaction lanes (`pre_compaction` / `post_compaction_validation`), and `/om:ping`. Baked checkout `.env` default removed. | Native `runir_store` tool + `/runir remember` (`POST /memory/store`). | Separate `pi-mcp-adapter` surface (unchanged). | Native `runir_recall` / `/om:recall` (`GET /memory/get`, `GET /memory/lineage`) disabled by default; requires explicit `RUNIR_PI_OWNER_ID_READ=1` + owner `RUNIR_API_KEY` (never accepts `rhk_*`/`rst_*`). **Trust level:** unsandboxed same-uid shell — keep restricted delivery off. |
| **Grok** (`plugins/runir-grok/`) | TUI Stop capture (`hooks/runir-grok.py`), headless pre-inference recall+capture (`scripts/headless_inject.py`), `verify_hooks.py --live`, and preflight G3. `install_hooks.py` drops the default checkout `.env` wiring. `headless_inject.py` strips `RUNIR_API_KEY`, `RUNIR_HOOK_TOKEN`, `RUNIR_STORE_TOKEN`, `RUNIR_CONTEXT_TOKEN`, and `RUNIR_ENV_FILE` from the child env. | No MCP server in Grok; explicit writes stay on scoped MCP hosts or owner terminals. | No MCP server in Grok. | `skills/runir-recall/SKILL.md` removes `.env` sourcing and broad `cli/index.ts` recipes; TUI `memory_bridge.py` fail-preserves `MEMORY.md` under scoped env without leaking cross-project facts. Read-only local `skills/runir/SKILL.md` unchanged. **Trust level:** unsandboxed same-uid shell — keep restricted delivery off. |
| **Desktop capture** | Separate registered loopback MCP provider (`MinniCore`); untouched, no shared credentials, no `localOnlyWithheld` copied onto project/MCP surfaces. | — | — | Independent desktop registration preserved. |

### Per-host rollback

- **Service rollback:** Unset `RUNIR_SCOPED_AUTH_ENABLED` (or set `0`) and restart; scoped `rhk_*`/`rst_*` fail `401` while owner `RUNIR_API_KEY` and `/context` (`rctx_*`) continue.
- **Revoking a single grant:** Remove its row from `RUNIR_SCOPED_GRANTS` and restart the service (in-process `policy.revoke*` has no HTTP admin route).
- **Per-host plugin rollback:** Restore the prior staged plugin bundle/config in the host profile (Claude `~/.claude/settings.json` + plugin cache, Codex `$CODEX_HOME/config.toml` + `hooks.json` + plugin cache, Pi `extensions/runir-memory.ts` + `/reload`, Grok `~/.grok/hooks/runir-grok.json.bak` + `MEMORY.md` backup + `skills/runir-recall/SKILL.md`), unset `RUNIR_MCP_CONTEXT_ENABLED` / scoped vars, and rerun a representative cold and warm turn.

## Sanitized verification summary

Verified in isolated disposable homes on ephemeral loopback ports (never port `7700`, owner profiles, or paid inference) with Node `v26.13.1`, embedded SurrealDB, and local Ollama `nomic-embed-text:v1.5`.

### Plugin migration baseline (`8ea1f13`, unchanged) vs candidate controls

| Synthetic control | Unchanged baseline (`8ea1f13`) | Candidate (post-migration) |
| --- | --- | --- |
| Isolated `verify-runir` Doctor (6/6) + paused-work Journey vs Control | Journey `count=2`, `excerpts=2`, currency mark `true`; Control `count=1`, `excerpts=1`, currency mark `false` (`.styrir/runs/verify-runir-2026-12-18T07-52-21-683Z/`, `.styrir/runs/verify-runir-2026-12-18T07-52-45-143Z/`). | Journey `count=2`, `excerpts=2`, currency mark `true`; Control `count=1`, `excerpts=1`, currency mark `false` (`.styrir/runs/verify-runir-2026-12-18T08-08-33-435Z/`, `.styrir/runs/verify-runir-2026-12-18T08-08-52-791Z/`). |
| Same-session-ID cross-project `/hooks/session-end` isolation | **Collided:** North `rhk_*` closing `shared-sess-cross-project-42` at `messageOffset=50` caused South `rhk_*` at `messageOffset=2` to skip (`reason: "no new messages since last watermark"`). | **Isolated:** North `rhk_*` watermark namespaced to `project:north::…`; South `rhk_*` closed cleanly (`skipped: false`, `status: 200`). |
| Rebuilt MCP bundles (`runir-claudecode` + `runir-codex`, identical SHA-256 `f7e8f733…`) | Failed `RUNIR_STORE_TOKEN` (`coldStoreOk: false`); accepted flat `RUNIR_API_KEY` (`ownerKeyOnlyRefused: false`). | Cold `runir_store` + second read (`200`), `RUNIR_ENV_FILE` `replaces` (`200`), North `runir_context` (`0` South), South `runir_context` (`context_denied`), cross-project `replaces` of South `S1` refused (`403`, `S1` intact), `RUNIR_API_KEY`-only / `rhk_*` / expired `rst_*` refused with zero secret leakage. |
| Claude Code & Codex hooks (`RUNIR_HOOK_TOKEN` + env-over-file precedence) | Ignored `RUNIR_HOOK_TOKEN` (`coldRecallInjectedNorth: false`, `coldCrossClientRecallRecoveredN1N4: false`). | Cold & `RUNIR_ENV_FILE` recall recovered North `N1`+`N4` (including Codex cross-client handoff) with `0` South leak; `RUNIR_API_KEY`-only logged `401` with redacted warning naming `RUNIR_HOOK_TOKEN`; hook token cross-op calls to `/memory/search`, `/memory/store`, and `/context` returned `403`. |
| Pi extension (`extensions/runir-memory.ts`) | Ignored scoped tokens; read decoy checkout `.env` owner key and returned South `S1` via `runir_recall`. | Scoped `RUNIR_HOOK_TOKEN` recovered North `N1`+`N4` (`0` South); `RUNIR_STORE_TOKEN` persisted + confirmed on second read (`200`); `runir_recall(S1)` blocked by default; decoy checkout `.env` completely ignored. |
| Grok adapter (`install_hooks.py`, `verify_hooks.py --live`, `headless_inject.py`, `memory_bridge.py`) | `install_hooks.py` defaulted `--env-file` to a checkout `.env` path; `verify_hooks.py --live` exited `3`; `headless_inject.py` failed to inject and leaked scoped vars to child env. | `install_hooks.py` default `envFile: null`; `verify_hooks.py --live` exited `0`; `headless_inject.py` injected North (`0` South) and stripped all 5 `RUNIR_*` secret/env-file vars from child env; `memory_bridge.py` fail-preserved `MEMORY.md` without South leak. |
| Credential rotation, restart & rollback | Rotated `rhk_*`/`rst_*` unusable by plugins (`newHookRecoveredNorth: false`, `newStoreOk: false`). | After restart with rotated grants, old tokens returned `401` and rotated hook + MCP store tokens succeeded; restarting with `RUNIR_SCOPED_AUTH_ENABLED=0` returned `401` on scoped tokens while owner recall (`0` South) and `/context` stayed `200`. |

### Server permission split baseline (`4f59b3f`, unchanged) vs candidate controls

| Synthetic control | Unchanged baseline (`4f59b3f`) | Candidate (post-change) |
| --- | --- | --- |
| Isolated `verify-runir` Doctor + paused-work capture & second reads (`N1`, `S1`, `N4`) | Doctor 6/6; `N1`/`S1` confirmed via `GET /memory/get/:id`. | Doctor 6/6; `N1`/`S1` confirmed via `GET /memory/get/:id`. |
| North automatic recall `P1` and unrelated rename `P6` with South (`project:south`, no `payload.path`) present | **Leaked** South receipt (`#SOUTH-PROD-8841`) and raw `sourceExcerpts` in both `P1` (`count: 3`) and unrelated `P6` (`count: 3`). | **Zero South leak** in `P1`, `P6`, and path-only `P6` (`p1SouthLeak: false`, `p6SouthLeak: false`, `pathOnlyP6SouthLeak: false`); scoped `rhk_*` also suppresses `_debug` and raw `sourceExcerpts`. |
| Authorized cross-client handoff (Codex picking up Claude Code North `N1`/`N4`) | `count: 0`, `prependContext: null` (strict writer-client exclusion). | Scoped Codex `rhk_*` recovered both `N1` and `N4` (`count: 2`, zero South/admin/preference/excerpt bleed) across worktree alias `/tmp/north-wt2` and colliding basename `/tmp/b/north`. |
| Explicit store & `replaces` (`rst_*`) + second-read confirmation | Flat `RUNIR_API_KEY` allowed `scope: "session"`, `/admin/retrieval-stats`, and North retiring South `S1` (`200 supersede`). | Scoped North `rst_*` created and replaced a North `scope: "user"` fact confirmed via both owner `GET /memory/get/:id` and North `POST /context`; projectless `project: null` `rst_*` saved and read back a personal preference; `scope: "session"`, `longTerm: false`, and cross-project `replaces` returned uniform `403` with South `S1` untouched on second read. |
| Cross-operation, identity spoof, proxy, expiry, mid-flight revocation, and rollback | No server-side separation. | All 25 live negative controls returned expected `401`/`403` with `Cache-Control: no-store`; mid-flight revocation withheld `prependContext` and writes (`403`) in route tests; restarting the same disposable store with `RUNIR_SCOPED_AUTH_ENABLED=0` disabled `rhk_*`/`rst_*` (`401`) while keeping owner `RUNIR_API_KEY` and `/context` (`200`) intact. |

### Suite and replay verification

- `npm run typecheck`: passed (`tsc --noEmit`).
- `npm run lint`: passed (`eslint --max-warnings=0` and `test-guard`: `3,614` distinct Vitest cases, `0` unapproved IDs).
- `npm run test`: passed (`315` test files, `3,470` tests passed, `0` failed; `10` gated slow/native files skipped as configured).
- Turn-by-turn recall replay (`npx tsx scripts/turn-by-turn-replay-harness.ts --source-recall=all` against an ephemeral in-memory SurrealDB): `16/16` scenarios passed (`0` failed across `off`, `shadow`, `on`, and `on-repeat`).

### Scope, limits, and vision alignment

- **No drift against `STRATEGY.md` or `IDEAL_STATE.md`:** Preserves paused-work recovery, cross-client authorized handoffs, explicit `runir_store` + `replaces` correction semantics, exact-project opt-in `runir_context`, automatic lifecycle hooks, Pi native tools/OM compaction lanes, Grok TUI/headless boundaries, and separate desktop capture registration without introducing a lifecycle MCP tool, broad fallback, or new authority.
- **Explicit limits:** Isolated plugin and service verification uses synthetic `captureFixtureFacts`, disposable homes, and mock host harnesses; it does not substitute for installed host binary parity, interrupted-turn durability verification, verified passage delivery, Mac session stores, or fresh-agent model decisions. Where same-user shell isolation is unavailable (unsandboxed Claude Code, Pi, Grok; inherited env vars in Codex Seatbelt), restricted delivery remains off.
- **Sanitized evidence locations (ignored, uncommitted):** `.styrir/runs/scoped-plugin-proof/baseline-8ea1f13/report.json`, `.styrir/runs/scoped-plugin-proof/candidate-live/report.json`, `.styrir/runs/verify-runir-2026-12-18T07-52-21-683Z/`, `.styrir/runs/verify-runir-2026-12-18T07-52-45-143Z/`, `.styrir/runs/verify-runir-2026-12-18T08-08-33-435Z/`, `.styrir/runs/verify-runir-2026-12-18T08-08-52-791Z/`, and `.styrir/analysis/replay-harness/2026-12-18T08-12-27-520Z/` (`16/16` turn-by-turn recall replay scenarios passed).
