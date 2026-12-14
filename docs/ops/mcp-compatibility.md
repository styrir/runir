# Installed MCP compatibility

**Qualification at `5a43d61`: both protocols passed with context enabled and after rollback.**
The shipped Claude Code and Codex files matched a clean rebuild:
`3378dbd375c3ebfed34ff2aca0fb5c44f8f125e1312a9da4b093cefdf92cdbb4`
(Node 26.13.1, esbuild 0.28.1). The matrix covers stdio, not HTTP MCP.

| Exercised boundary | Legacy `2024-11-05` | Stateless `2026-07-28` |
| --- | --- | --- |
| Staged Claude Code bundle (`CLAUDE_PLUGIN_ROOT`) | Store, context and rollback pass | Pi and reference client pass |
| Staged Codex bundle (manifest → `.mcp.json`, relative cwd) | Store, context and rollback pass | Pi and reference client pass |
| Pi 1.10.0 built-in MCP runtime, both copies | Auto negotiates legacy; list and calls pass | Explicit protocol; list and calls pass |
| Official TypeScript `@modelcontextprotocol/client` 2.5.0, both copies | Offers `2025-11-25`, accepts counteroffer; list and calls pass | Pinned discovery, private immediately stale listings and calls pass |
| Independent JSON-RPC fixtures in `src/mcp/__tests__/server-stdio.test.ts` | Lifecycle, mixed-mode rejection and calls pass | Discovery, metadata, unsupported version and calls pass; not SDK result validation |

A successful direct call does not mean a client can enumerate tools. The strict
`--clients` run exited 1 on all four modern SDK listings at both `8d9ebaf`
(bundle SHA-256 `bdf8b5ed3b2f7a0f7082a7b39fafba8149cc6f7e2e8580c004b974f683daa9da`)
and `4d21827`. The [listing fix](../release/2026-12-14-mcp-tools-list.md)
sets `ttlMs: 0` and `cacheScope: private` for modern clients only. At `5a43d61`
the strict run passed all eight combinations of package, protocol and opt-in
state for each client. The SDK check also verifies both fields are absent on
legacy responses.

No Claude Code or Codex host session,
marketplace installation, third-party Pi MCP extension or model was tested:
the smoke resolves staged manifests and launches the actual package executables
through the named clients. Pi's native `mcp list` also showed two tools enabled
and one after rollback in a disposable home (auto on Claude, pinned on Codex).
The Pi memory extension is separate; it does not register `runir_context`.

## Wire contract

- Legacy: send `initialize` with version, capabilities and client info. Accept
  `2024-11-05` or disconnect. A future offer gets a counteroffer, not permission
  to speak that future protocol. Send `notifications/initialized` before tools.
  The default installed smoke also exercises the historical empty handshake.
- Modern: use a fresh process, no initialize. `server/discover` reports both
  revisions. Include `io.modelcontextprotocol/protocolVersion` and
  `io.modelcontextprotocol/clientCapabilities` in `params._meta` on **each**
  request, even without discovery. Success carries `resultType: complete` and
  server info. Unknown inline revisions return `-32022`; missing or mixed
  negotiation fields return `-32602` before service access.
- The client smoke uses a disposable loopback HTTP listener, real context
  authority, assembly and token counting, a synthetic ranked reader and stub
  store. It checks the advertised minimum and accepts 15 (empty truncated
  envelope), rejects 14 before HTTP, and returns sourced evidence at 128.
  A dropped socket must produce actionable `context_unavailable`, not a search
  or retry. It verifies exact requests, distinct bearer credentials and store
  after failure. The bundle has no DB dependency. Route authorization is tested
  separately in `src/__tests__/project-context.test.ts`.
- To roll back, remove the adapter enable flag and recipient token, restart
  stdio, then list again. The smoke restarts with flag `0` and the other
  settings intact to isolate the switch. Store remains available. No hook or
  service change is required. See [local setup](../../README.md#local-project-context-opt-in).

## Reproduce from a clean checkout

After `npm ci`, use a fresh ignored workspace. No user config, live service or
real credentials are required. The optional pinned clients stay out of product
dependencies. Before staging, the installed smoke compares both packages with
one another and with an offline scratch rebuild. A negative control combining
`4d21827` sources with the identical but stale `8d9ebaf` pair failed before
launch. Do not rebuild in place first: that would mask stale packages.

```bash
set -eu
mkdir -p .styrir/tmp
scratch=$(mktemp -d "$PWD/.styrir/tmp/qualification.XXXXXX")
isolated() { env -i HOME="$scratch" PATH="$PWD/node_modules/.bin:$PATH" "$@"; }
isolated vitest run src/mcp/__tests__/server-stdio.test.ts src/__tests__/project-context.test.ts
isolated npm run test:hooks:contract:local
isolated npm run test:hooks:contract:codex:local
isolated npm install --prefix .styrir/tmp/clients --ignore-scripts --no-audit --no-fund \
  @modelcontextprotocol/client@2.5.0 @earendil-works/pi-coding-agent@1.10.0
isolated npm run test:runir-mcp:installed -- --clients
```

Both local hook contracts passed unchanged. The separate Pi stub harnesses
(`plugins/runir-pi/test/run.sh`, with `pi-tui` resolved from the isolated Pi
install) passed OM4 18/18, OM5 19/19, OM6 14/14 and store 24/24. Do not run
`*-live-smoke.mjs` as part of this check.
