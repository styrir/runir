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

## Sanitized verification summary

Verified in isolated disposable homes on ephemeral loopback ports (never port `7700`, owner profiles, or paid inference) with Node `v26.13.1`, embedded SurrealDB, and local Ollama `nomic-embed-text:v1.5`.

### Baseline (`4f59b3f`, unchanged) vs candidate controls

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

### Scope and limits

- Service-layer verification uses synthetic `captureFixtureFacts` and disposable stores; it does not prove plugin/skill migration, installed-host isolation, Mac session stores, or live model answers.
- Ignored raw verification logs and JSON reports remain under `.styrir/runs/` and `.styrir/analysis/replay-harness/` and are not committed.
