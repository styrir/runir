# Rúnir Pi plugin

Rúnir thin client for Pi — lives in the product `plugins/` tree with Claude Code and Codex clients.

## Install

```bash
pi install <path-to-checkout>/plugins/runir-pi
```

Then reload Pi:

```text
/reload
```

## Extensions

- `runir-memory.ts` — Rúnir memory recall/capture for Pi sessions, with compact footer status, a `/runir` inspector, and OM compaction-projection lanes that re-anchor continuity across Pi context compaction.

Ouroboros integration is provided by the upstream Pi package, not this package:

```bash
pi install npm:pi-ouroboros
```

## Rúnir Memory

Local defaults:

```text
RUNIR_BASE=http://127.0.0.1:7700
RUNIR_USER_ID=<your-user-id>   (required in the process environment, otherwise Pi warns at startup and memory stays off)
```

`RUNIR_HOOK_TOKEN` (`rhk_<64-hex>`) is required for lifecycle hook endpoints (`/hooks/recall`, `/hooks/capture`, OM compaction lanes, `/om:ping`). `RUNIR_STORE_TOKEN` (`rst_<64-hex>`) is separately required for explicit saves (`runir_store`, `/runir remember` → `POST /memory/store`). Each credential is read from the Pi process environment first, then from an explicitly configured `RUNIR_ENV_FILE` (the extension never defaults to a service checkout `.env` and never falls back to owner `RUNIR_API_KEY`).

Pi's own names `RUNIR_PI_HOOK_TOKEN` and `RUNIR_PI_STORE_TOKEN` take precedence over the shared names whenever they are set, in the process environment or in `RUNIR_ENV_FILE`. Use them when your shell profile exports another agent's `RUNIR_HOOK_TOKEN` or `RUNIR_STORE_TOKEN`: the service refuses a token minted for a different client, so without them Pi would send that agent's token and get `403` on every recall and capture. When the Pi name is unset, the shared name is used as before. A malformed Pi value is refused and is not replaced by the shared one. `/om:ping` and `/runir:errors` name the variable that is missing or invalid and never print a token.

Keep owner `RUNIR_API_KEY` out of Pi environments and readable agent files. Unsandboxed Pi runs same-uid shells (*same-uid operator-equivalent*); leave restricted delivery off unless host isolation is separately proven.

Runtime UI:

```text
ᚱ ready      active, no visible recall details
ᚱ /runir     recall data exists; inspect with /runir
ᚱ skip       recall skipped by the local negative filter
ᚱ err /runir recall/capture error; inspect with /runir:errors
```

Automatic recall does not emit visible `[runir]` chat messages. Memory counts/content are shown only when you invoke the inspector.

Inspector commands:

```text
/runir
/runir:last
/runir:session
/runir:captures
/runir:errors
```

## OM Compaction Projection

Around Pi context compaction the extension asks Runir for a budget-fitted
continuity projection: a `pre_compaction` fetch is staged before compaction
(fallback), a `post_compaction_validation` recite-back fetched after
compaction replaces it, and whichever is staged is injected once into the
next turn's system prompt. Runir may honestly return nothing — then the
compaction proceeds without a projection.

A banded detector watches context usage and acts before Pi's own late
auto-compaction: at ~55% it flushes the full branch to capture (legacy
`RUNIR_PRECOMPACT_PERCENT` overrides this threshold), at ~70% it prepares a
projection for the compaction summarizer, and at ~85% — or past an absolute
token ceiling on huge context windows — it triggers compaction itself,
passing the prepared projection as summarizer focus. Triggering waits for
the agent run to finish (compaction aborts in-flight work).

```text
RUNIR_OM_SOFT_PERCENT=55
RUNIR_OM_PLAN_PERCENT=70
RUNIR_OM_FORCED_PERCENT=85
RUNIR_OM_FORCED_TOKEN_CEILING=200000
RUNIR_OM_PREPARED_FRESH_MS=120000
RUNIR_OM_PLAN_RETRY_MS=60000
RUNIR_OM_COMPACT_PENDING_TTL_MS=120000
```

```text
/om:ping           service reachability + authenticated hook check
/om:view           staged projection + OM traces (also /runir om)
/om:recall <id> [lineage]   fetch a stored memory by id (+ supersession chain)
/runir remember <text>      explicit user-scope store via POST /memory/store
```

The `runir_recall` LLM tool and `/om:recall` command expand stored memory ids
over owner-only deep-read routes (`GET /memory/get/:id`, `GET /memory/lineage/:id`).
Because scoped agent credentials cannot access those routes and Pi runs in an
unsandboxed same-uid shell, `runir_recall` / `/om:recall` stay registered but
**disabled by default** in scoped sessions. Enabling them requires explicit
opt-in `RUNIR_PI_OWNER_ID_READ=1` with `RUNIR_API_KEY` in process env only
(never `RUNIR_ENV_FILE`, never `rhk_`/`rst_`/`rctx_` tokens) in a dedicated
owner session. Superseded ids report their supersession chain (with the current
state marked) instead of a false not-found.

The `runir_store` LLM tool stores durable text when the user asks to remember
or save something (`text`, optional `scope: user|session`, optional `replaces`).
Explicit writes require `RUNIR_USER_ID` and scoped `RUNIR_STORE_TOKEN` (`rst_<64-hex>`)
— no default tenant and no fallback to `RUNIR_API_KEY`. On a scoped-auth service,
`rst_` grants permit `scope: "user"` only (`scope: "session"` returns `403`). Session
scope also requires a real Pi session file id.

Tuning (env, defaults shown):

```text
RUNIR_OM_PRE_BUDGET_TOKENS=1000
RUNIR_OM_POST_BUDGET_TOKENS=500
RUNIR_OM_RECALL_TIMEOUT_MS=4000
RUNIR_OM_STAGED_TTL_MS=900000
RUNIR_OM_DISABLED=1   # kill switch for the OM lanes only
```

## Opt-in Scoped MCP Readers & Separate Desktop Recall

`plugins/runir-pi/mcp/runir-mcp.mjs` ships the same byte-identical canonical
stdio MCP adapter as `plugins/runir-claudecode` and `plugins/runir-codex`.
Pi's built-in MCP client (`~/.pi/agent/mcp.json`, or `--agent-dir <dir>/mcp.json`)
supports both stdio `runir-mcp.mjs` and the separate Streamable HTTP desktop
server (`minni`) with `exposure: "direct"` (keep Project, Session, and Desktop
off by default outside explicit opt-in sessions):

```json
{
  "mcpServers": {
    "runir": {
      "command": "node",
      "args": ["<path-to-checkout>/plugins/runir-pi/mcp/runir-mcp.mjs"],
      "exposure": "direct",
      "env": {
        "RUNIR_CLIENT": "pi",
        "RUNIR_BASE": "http://127.0.0.1:7700",
        "RUNIR_USER_ID": "<your-user-id>",
        "RUNIR_STORE_TOKEN": "<rst_...>",
        "RUNIR_MCP_PROJECT": "project:<exact-logical-key>",
        "RUNIR_MCP_CONTEXT_ENABLED": "1",
        "RUNIR_CONTEXT_BASE": "http://127.0.0.1:7700",
        "RUNIR_CONTEXT_TOKEN": "<rctx_...>",
        "RUNIR_MCP_SOURCE_ENABLED": "1",
        "RUNIR_SOURCE_BASE": "http://127.0.0.1:7700",
        "RUNIR_SOURCE_TOKEN": "<rpsg_...>",
        "RUNIR_MCP_SESSION_SEARCH_ENABLED": "1",
        "RUNIR_MCP_SESSION_READ_ENABLED": "1",
        "RUNIR_SESSION_SEARCH_BASE": "http://127.0.0.1:<session-port>",
        "RUNIR_SESSION_SEARCH_TOKEN": "<rses_...>"
      }
    },
    "minni": {
      "url": "http://127.0.0.1:<minni-port>/mcp",
      "headers": {
        "Authorization": "Bearer ${MINNI_MCP_TOKEN}"
      },
      "exposure": "direct"
    }
  }
}
```

- Pair with the packaged skill `plugins/runir-pi/skills/runir-search/SKILL.md`.
- `RUNIR_MCP_PROJECT` advertises the exact canonical project key in server
  instructions and tool descriptions; calls naming any other key (including an
  MCP `runir_store` `project`) fail closed (`*_denied`) before reaching the
  service and are never silently normalized. `runir_session_search` is the
  exception: it is deliberately global and takes `project` only to narrow.
- With `RUNIR_CLIENT` set to `pi`, the bundled MCP `runir_store` follows the
  same rule: `RUNIR_PI_STORE_TOKEN` wins over `RUNIR_STORE_TOKEN` when set. The
  Claude Code and Codex copies set other clients and read only the shared name.
- Roll back any surface independently by setting its `RUNIR_MCP_*_ENABLED=0`,
  removing `minni` from `mcp.json`, or passing `--no-mcp` while keeping the
  `runir-memory.ts` extension and `runir_store` operational.
- Unsandboxed Pi runs same-uid shells; keep restricted Project, Session, and
  Desktop grants off unless host isolation is separately established.
