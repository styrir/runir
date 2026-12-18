# Installed MCP compatibility

**Qualification at product revision `48de058b` (base `4a228ed`): both protocols passed with context enabled and after rollback, including schema-valid `2026-07-28` discovery.**
Both shipped stdio bundles (`plugins/runir-claudecode/mcp/runir-mcp.mjs` and
`plugins/runir-codex/mcp/runir-mcp.mjs`) are byte-identical (17,395 bytes) and
match an offline clean rebuild from `src/mcp`:
`8b02959d85b9ea6262069b389a49a61cd2f50d137e1f86967626c6aa46b57a62`
(Node 26.13.1, esbuild 0.28.1). Subsequent smoke and test hardening (moving the
wire interceptor ahead of `sdk.connect` in `scripts/runir-mcp-clients.ts` and
asserting Claude/Codex bundle byte equality in `server-stdio.test.ts`) left
`src/mcp/server.ts` and both plugin bundles unchanged at `8b02959d…`. The matrix
covers stdio only; no SDK rewrite or HTTP MCP endpoint was added.

| Exercised boundary | Legacy `2024-11-05` | Stateless `2026-07-28` |
| --- | --- | --- |
| Staged Claude Code bundle (`CLAUDE_PLUGIN_ROOT`, `48de058b`) | Store, context and rollback pass; no modern-only fields | Discovery, list, calls, skip-discovery, guards and rollback pass |
| Staged Codex bundle (manifest → `.mcp.json`, relative cwd, `48de058b`) | Store, context and rollback pass; no modern-only fields | Discovery, list, calls, skip-discovery, guards and rollback pass |
| Pi 1.10.0 built-in MCP runtime, both copies (`48de058b` + hardened smoke) | Auto negotiates legacy; list and calls pass | Explicit protocol; list and calls pass |
| Official TypeScript `@modelcontextprotocol/client` 2.5.0, both copies (`48de058b` + hardened smoke) | Offers `2025-11-25`, accepts counteroffer; raw wire check covers `initialize`, calls and list | Pinned discovery (raw wire `private`/`0`), direct skip-discovery, private uncached listings and calls pass |
| Independent JSON-RPC fixtures in `src/mcp/__tests__/server-stdio.test.ts` (hardened) | Lifecycle, mixed-mode rejection, calls, no modern-only fields, Claude/Codex byte equality pass | Discovery, metadata, unsupported version, skip-discovery and calls pass; not SDK result validation |

## Qualification transcript (`4a228ed` → `48de058b`)

### Tested revisions, bundles and schema digest

- **Baseline (`4a228edcd3dcc56d7aa4b215f9fc1d209f98aa16`):** both shipped
  bundles identical at SHA-256
  `3252997688c63ae3a9d3934fa57a27a93acde776220c11a6756cdf58b3a492db` (17,451 bytes).
- **Fixed product revision (`48de058bfecc54afda3753526ef52dca0149d52e`):**
  canonical fix in `src/mcp/server.ts` rebuilt into both bundles at SHA-256
  `8b02959d85b9ea6262069b389a49a61cd2f50d137e1f86967626c6aa46b57a62` (17,395 bytes).
- **Normative schema:** `https://modelcontextprotocol.io/specification/2026-07-28/schema`
  (`#discoverresult`, `$defs/DiscoverResult`, `$defs/ListToolsResult`,
  `$defs/CallToolResult`; JSON Schema draft `2020-12`, 182,025 bytes, SHA-256
  `2e3a8972df2154523045cd33e388f8856b3505cbcd7d38d048f3cd3cf6c5d937`). Validated
  with Ajv 8 (bundled in `@modelcontextprotocol/client@2.5.0`) against raw wire
  NDJSON captures from clean disposable homes with synthetic loopback stubs.

### Pre-fix baseline failure (`4a228ed`) vs. post-fix wire output (`48de058b`)

A successful direct call does not mean a client can discover or enumerate tools.
Earlier at `8d9ebaf` (bundle SHA-256
`bdf8b5ed3b2f7a0f7082a7b39fafba8149cc6f7e2e8580c004b974f683daa9da`) and
`4d21827`, `--clients` exited 1 on all four modern SDK `tools/list` responses;
`5a43d61` fixed `tools/list`. At `4a228ed`, `tools/list` returned `"ttlMs": 0`
and `"cacheScope": "private"`, while `server/discover` omitted both required
fields — masked by `@modelcontextprotocol/client@2.5.0` because its
`DiscoverResultSchema` applies `.catch(0)` / `.catch("private")` defaults.

Raw `server/discover` wire reply at `4a228ed` (identical on both staged bundles):

```json
{"jsonrpc":"2.0","id":"disc-1","result":{"resultType":"complete","_meta":{"io.modelcontextprotocol/serverInfo":{"name":"runir","version":"1.0.0"}},"supportedVersions":["2026-07-28","2024-11-05"],"capabilities":{"tools":{}}}}
```

Ajv 8 validation of `4a228ed` wire captures against `#/$defs/DiscoverResult`
**failed 6/6 modern cases** (`claudecode` and `codex` × `modern_context_off`,
`modern_context_on`, `modern_rollback_off`) with identical errors:

- `/ required: must have required property 'cacheScope'`
- `/ required: must have required property 'ttlMs'`

`ListToolsResult` (8/8) and `CallToolResult` (10/10) passed at `4a228ed`.

Raw `server/discover` wire reply at `48de058b` (identical on both staged bundles):

```json
{"jsonrpc":"2.0","id":"disc-1","result":{"resultType":"complete","_meta":{"io.modelcontextprotocol/serverInfo":{"name":"runir","version":"1.0.0"}},"ttlMs":0,"cacheScope":"private","supportedVersions":["2026-07-28","2024-11-05"],"capabilities":{"tools":{}}}}
```

Raw legacy `2024-11-05` `initialize` reply at `48de058b` (no `resultType`, `ttlMs`, `cacheScope` or `_meta`):

```json
{"jsonrpc":"2.0","id":"init","result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{"listChanged":false}},"serverInfo":{"name":"runir","version":"1.0.0"}}}
```

### Per-case observations and negative controls

All runs used synthetic fixtures, ephemeral loopback listeners and clean
disposable homes; port 7700 and owner files were never touched.

- **Normative schema & wire matrix (`48de058b`, both staged manifests):** Ajv 8
  validation passed 6/6 `DiscoverResult`, 8/8 `ListToolsResult` and 10/10
  `CallToolResult` across `modern_context_off`, `modern_context_on`,
  `modern_rollback_off` and `modern_skip_discovery`. Both manifests also passed
  `modern_guards_and_cancel` (unsupported version `-32022`, mixed/missing
  metadata `-32602` before HTTP, `notifications/cancelled`, deterministic tool
  order) and `legacy_context_on` / `legacy_rollback_off` (`initialize`,
  `notifications/initialized`, `ping`, `tools/list`, `tools/call`; 0 leaked
  modern-only fields).
- **Installed `--clients` smoke (`48de058b`, re-verified after smoke hardening
  on unchanged `8b02959d…` bundles):** `npm run test:runir-mcp:installed -- --clients`
  exited 0 across all 8 `(package × protocol × opt-in/rollback)` combinations
  for both Pi 1.10.0 runtime and `@modelcontextprotocol/client@2.5.0`, plus all
  4 direct skip-discovery runs, fresh offline source rebuild parity (`8b02959d…`),
  and raw wire verification of modern `server/discover` and legacy `initialize`
  / `tools/call` / `tools/list`.
- **Source-bundle equality guard & negative controls:**
  1. *Stale-bundle guard (`48de058b` `src/mcp` vs. `4a228ed` bundles):*
     `scripts/runir-mcp-installed-smoke.ts` checks Claude/Codex SHA-256
     equality and rebuilds `src/mcp` offline in scratch before staging. Running
     against `4a228ed` bundles exited 1 before launch:
     `FAIL: stale package bundles: expected rebuild 8b02959d85b9ea6262069b389a49a61cd2f50d137e1f86967626c6aa46b57a62, got 3252997688c63ae3a9d3934fa57a27a93acde776220c11a6756cdf58b3a492db`.
  2. *Raw discovery wire check (hardened `runir-mcp-clients.ts` vs. `4a228ed`
     bundle):* exited 1 on both modern opt-in and modern rollback with
     `AssertionError [ERR_ASSERTION]: undefined !== 0` on raw `server/discover`
     `ttlMs`.
  3. *Pre-`connect` legacy `initialize` wire interceptor (hardened
     `runir-mcp-clients.ts` vs. synthetic copy injecting `ttlMs: 0` into the
     legacy `initialize` reply):* exited 1 on both legacy opt-in and legacy
     rollback with `AssertionError [ERR_ASSERTION]: legacy reply leaked modern field ttlMs`.
- **Pi native CLI (`48de058b`):** isolated `pi mcp list --json` connected to
  both staged copies (Claude `auto`, Codex pinned `2026-07-28`), listing
  `["runir_store", "runir_context"]` with opt-in enabled and `["runir_store"]`
  after rollback (`errors: []`).
- **Local hook contracts (`48de058b`):** `npm run test:hooks:contract:local`
  passed 5/5 (`SessionStart/opener`, `UserPromptSubmit/recall`, `Stop/capture`,
  `SessionEnd/session-end` resume and prompt-input-exit);
  `npm run test:hooks:contract:codex:local` passed 4/4 (`CompanionActivation`,
  `SessionStart/opener`, `UserPromptSubmit/recall`, `Stop/capture`).
- **Pi stub harnesses (`48de058b`):** `plugins/runir-pi/test/run.sh` (with
  `pi-tui` resolved from the isolated Pi 1.10.0 install) passed OM4 18/18,
  OM5 19/19, OM6 14/14 and store 25/25.
- **Targeted Vitest (hardened `server-stdio.test.ts` on unchanged `8b02959d…`
  bundles):** `server-stdio.test.ts` (3/3, including Claude/Codex bundle byte
  equality) and `project-context.test.ts` (5/5) passed in an isolated home.

### Limits

No Claude Code or Codex host session, marketplace installation, host permission
boundary, third-party Pi MCP extension, paid LLM call or live `:7700` service
was tested: the qualification resolves staged manifests and launches the actual
package executables through the named clients in disposable homes. Staging does
not prove installed hosts. The Pi memory extension is separate; it does not
register `runir_context`.

## Wire contract

- Legacy: send `initialize` with version, capabilities and client info. Accept
  `2024-11-05` or disconnect. A future offer gets a counteroffer, not permission
  to speak that future protocol. Send `notifications/initialized` before tools.
  The default installed smoke also exercises the historical empty handshake.
- Modern: use a fresh process, no initialize. `server/discover` reports both
  revisions with `ttlMs: 0` and `cacheScope: private`. Include
  `io.modelcontextprotocol/protocolVersion` and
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
one another and with an offline scratch rebuild. Do not rebuild in place first:
that would mask stale packages. Do not run `*-live-smoke.mjs` as part of this
check.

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
