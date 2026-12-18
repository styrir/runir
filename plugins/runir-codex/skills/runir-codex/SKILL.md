---
name: runir-codex
description: Install, verify, or debug the Rúnir Codex dogfooding setup for this repo. Use when Codex should wire or inspect Rúnir recall/capture hooks, update Codex hook config, or replay Codex hook payloads against the Rúnir service.
---

# Rúnir Codex

Use this skill when the task is about making Codex itself dogfood Rúnir in this repo.

## What this package owns

- The packaged Codex skill surface under `skills/`
- Hook handler scripts under `hooks/`
- Companion activation and verification helpers under `scripts/`
- MCP adapter: `.mcp.json` + bundled `mcp/runir-mcp.mjs` (`runir_store` for explicit remember via scoped `RUNIR_STORE_TOKEN`; optional exact-project `runir_context` via separate `RUNIR_CONTEXT_TOKEN`; optional verified-passage `runir_source` via separate `RUNIR_SOURCE_TOKEN`; optional authorized harness session search `runir_session_search` via separate `RUNIR_SESSION_SEARCH_TOKEN`; requires `RUNIR_USER_ID` in the environment)

## Mechanism

The plugin package and the hook configuration are separate surfaces.

- `plugins/runir-codex/hooks/runir_user_prompt.py` calls `/hooks/recall`
- `plugins/runir-codex/hooks/runir_stop_capture.py` calls `/hooks/capture`
- `plugins/runir-codex/hooks/gitnexus-hook.cjs` mirrors the GitNexus agent hook behavior for Codex `PreToolUse` and `PostToolUse`
- `plugins/runir-codex/scripts/activate_companion_hooks.py` writes companion hook entries to either project-scoped or user-scoped `hooks.json`, preferring the extracted Codex marketplace checkout when one is present
- `plugins/runir-codex/scripts/verify_companion_hooks.py` reports which scope is active and which target path is in use
- Codex `hooks.json` supports only the root `hooks` object. Hook trust state belongs in `config.toml` under `[hooks.state]`; a root `state` object makes Codex reject the hook config.

## Explicit remember and opt-in context (MCP)

After plugin install, MCP exposes **`runir_store`** from the bundled
`mcp/runir-mcp.mjs` (see `.mcp.json`). Requires `RUNIR_USER_ID` and scoped
`RUNIR_STORE_TOKEN` (`rst_<64-hex>`) in the environment or an explicit
`RUNIR_ENV_FILE` (no credentials in the plugin config; never falls back to
owner `RUNIR_API_KEY`). Opt-in **`runir_context`** separately requires
`RUNIR_MCP_CONTEXT_ENABLED=1`, loopback `RUNIR_CONTEXT_BASE`, and
`RUNIR_CONTEXT_TOKEN` (`rctx_<64-hex>`). Opt-in **`runir_source`** separately requires `RUNIR_MCP_SOURCE_ENABLED=1`, loopback `RUNIR_SOURCE_BASE`, and `RUNIR_SOURCE_TOKEN` (`rpsg_<64-hex>`), and rolls back independently without affecting `runir_context` or `runir_store`. Opt-in **`runir_session_search`** separately requires `RUNIR_MCP_SESSION_SEARCH_ENABLED=1`, loopback `RUNIR_SESSION_SEARCH_BASE` (never desktop capture port `39410`), and `RUNIR_SESSION_SEARCH_TOKEN` (`rses_<64-hex>`), and rolls back independently without affecting `runir_source`, `runir_context`, or `runir_store`.
Companion hooks remain a **separate** activation surface; MCP store works without them.

## Required environment

- `RUNIR_BASE`
- `RUNIR_USER_ID`
- `RUNIR_HOOK_TOKEN` (`rhk_<64-hex>`, for companion lifecycle hooks `/hooks/recall` and `/hooks/capture`; process env overrides explicit `RUNIR_ENV_FILE`; never falls back to `RUNIR_API_KEY`)
- `RUNIR_STORE_TOKEN` (`rst_<64-hex>`, for MCP `runir_store` explicit saves and `replaces` corrections)
- Optional `RUNIR_ENV_FILE` (explicit scoped dotenv path only; never point at the owner service `.env`)
- Optional `RUNIR_MCP_CONTEXT_ENABLED=1`, `RUNIR_CONTEXT_BASE`, `RUNIR_CONTEXT_TOKEN` (`rctx_<64-hex>`) for exact-project `runir_context`
- Optional `RUNIR_MCP_SOURCE_ENABLED=1`, `RUNIR_SOURCE_BASE`, `RUNIR_SOURCE_TOKEN` (`rpsg_<64-hex>`) for verified-passage `runir_source` (keep off unless host env isolation is proven; never retry denied/failed calls via search)
- Optional `RUNIR_MCP_SESSION_SEARCH_ENABLED=1`, `RUNIR_SESSION_SEARCH_BASE` (loopback only, never `39410`), `RUNIR_SESSION_SEARCH_TOKEN` (`rses_<64-hex>`) for authorized harness session search `runir_session_search` (keep off unless host env isolation is proven; never retry denied/failed calls via desktop or project search)
- Keep owner `RUNIR_API_KEY` strictly outside Codex environments, `config.toml`, and readable files. Seatbelt sandboxing isolates files and loopback network, **but inherited process environment variables remain visible inside sandboxed shells** — never export `RUNIR_API_KEY` into Codex, and keep restricted passage/session/capture delivery off until host env isolation is proven.
- Codex hooks enabled in `~/.codex/config.toml` with the canonical feature key:

```toml
[features]
hooks = true
```

`codex_hooks = true` is only the deprecated alias.

## Validation

Project-scoped activation:

```bash
codex plugin marketplace add .
python3 plugins/runir-codex/scripts/activate_companion_hooks.py --scope project
python3 plugins/runir-codex/scripts/verify_companion_hooks.py
```

User-scoped activation:

```bash
codex plugin marketplace add .
python3 plugins/runir-codex/scripts/activate_companion_hooks.py --scope user
python3 plugins/runir-codex/scripts/verify_companion_hooks.py
```

Then replay the fixture tests or targeted Vitest coverage for the hook scripts.

## Important boundary

Do not claim that Codex plugin installation alone provides automatic memory injection. The automatic behavior comes from separately activated companion hooks; the plugin package ships the assets and helpers, but the hook config remains a separate Codex surface.
