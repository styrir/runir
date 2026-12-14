# MCP tool listing: reference client qualification

`@modelcontextprotocol/client` 2.5.0 discovered both adapters at `8d9ebaf`
but rejected their modern tool lists before a call could run. At `68cebb87`
the same client listed and called the advertised tools in both protocols,
with context enabled and disabled. This checks the tracked bundles, not an
installed host or its configuration.

## Wire contract

The [published client](https://registry.npmjs.org/@modelcontextprotocol/client/-/client-2.5.0.tgz)
contains the 2026-07-28 wire schemas in `dist/src-4TMN2cj3.mjs`.
`ListToolsResultSchema` (lines 2859–2864) and the `tools/list` dispatch entry
(lines 3120–3125) both require these **result** fields alongside `tools`:

```js
ttlMs: z.number().int().min(0),
cacheScope: z.enum(["public", "private"]),
```

The client declarations (`dist/client-Ckpl5_R4.d.mts:520–525,1003–1012`)
explain the choice: `0` is immediately stale, not a ban on writing a cache
entry. `private` forbids reuse across authorization contexts. The list depends
on local opt-in. The legacy schema (`dist/src-4TMN2cj3.mjs:1084`) requires
neither directive; the check below asserts the exact legacy result keys.

## Reproduce from the repository root

Run this Bash block with both commits available (Node 26.13.1, npm 11.20.0).
Only the isolated SDK install needs the registry. The client runs with a new
home and a synthetic HTTP server on an ephemeral loopback port. The two
artifacts per revision must match the recorded SHA-256 before execution.

```bash
(
set -eu
mkdir -p .styrir/tmp
root=$PWD
work=$(mktemp -d "$root/.styrir/tmp/list.XXXXXXXX")
cd "$work"
mkdir home
env -i HOME="$work/home" PATH="$PATH" npm install --prefix . --ignore-scripts \
  --no-audit --no-fund @modelcontextprotocol/client@2.5.0
env -i HOME="$work/home" PATH="$PATH" ROOT="$root" node --input-type=module <<'JS'
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import { writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { resolve } from 'node:path';
import { Client } from '@modelcontextprotocol/client';
import { StdioClientTransport } from '@modelcontextprotocol/client/stdio';

const before = '8d9ebaf614b9148b2c890d0836716ad792b85994';
const after = '68cebb870110fdb8f4d491508000231669a37015';
const revisions = new Map([
  [before, 'bdf8b5ed3b2f7a0f7082a7b39fafba8149cc6f7e2e8580c004b974f683daa9da'],
  [after, 'fd6c2a8df7424aeeab621eaad587ddb551df45becdc5ece0ef1f264518bcaf9b'],
]);
const evidence = JSON.stringify({ok:true, value:{items:[], truncated:false}});
const calls = [];
const server = createServer(async (req, res) => {
  let body = '';
  for await (const chunk of req) body += chunk;
  calls.push([req.method, req.url, JSON.parse(body)]);
  res.writeHead(200, {'Content-Type':'application/json'});
  res.end(req.url === '/context' ? evidence : JSON.stringify({success:true, id:'fixture', outcome:'create'}));
});
server.listen(0, '127.0.0.1');
await once(server, 'listening');
const base = `http://127.0.0.1:${server.address().port}`;
const modern = '2026-07-28', legacy = '2024-11-05';

async function check(bundle, revision, version, enabled) {
  const mode = version === modern ? {pin:modern} : 'legacy';
  const client = new Client({name:'qualification', version:'1'}, {versionNegotiation:{mode}});
  const transport = new StdioClientTransport({command:process.execPath, args:[bundle], env:{
    HOME:process.env.HOME, RUNIR_BASE:base, RUNIR_ENV_FILE:'', RUNIR_USER_ID:'sample',
    RUNIR_API_KEY:'synthetic', RUNIR_CLIENT:'claude', RUNIR_CONTEXT_BASE:base,
    RUNIR_MCP_CONTEXT_ENABLED:enabled ? '1' : '0', RUNIR_CONTEXT_TOKEN:'rctx_' + 'b'.repeat(64),
  }});
  try {
    await client.connect(transport);
    // Observe the response before the SDK normalizes it; leave validation to the client.
    const receive = transport.onmessage;
    let listing;
    transport.onmessage = (msg, ...args) => {
      if (msg.result?.tools) listing = msg.result;
      return receive(msg, ...args);
    };
    if (version === modern) {
      const discovery = await client.discover();
      assert.ok(discovery.supportedVersions.includes(modern) && discovery.capabilities.tools);
    }
    assert.equal(client.getNegotiatedProtocolVersion(), version);
    if (revision === before) {
      await assert.rejects(client.listTools(), error => {
        console.log(error.message);
        return error.message.startsWith('Invalid result for tools/list:') &&
          error.message.includes('"ttlMs"') && error.message.includes('"cacheScope"');
      });
      assert.deepEqual(Object.keys(listing).sort(), ['_meta','resultType','tools']);
      return;
    }
    const result = await client.listTools();
    assert.deepEqual(result.tools.map(t => t.name), enabled ? ['runir_store','runir_context'] : ['runir_store']);
    if (version === modern) {
      assert.equal(listing.resultType, 'complete');
      assert.equal(listing.ttlMs, 0);
      assert.equal(listing.cacheScope, 'private');
    } else assert.deepEqual(Object.keys(listing), ['tools']);
    assert.deepEqual(calls, []);
    const store = await client.callTool({name:'runir_store', arguments:{text:'sample'}});
    assert.equal(store.content[0].text, 'Remembered (new): fixture');
    assert.deepEqual(calls.shift(), ['POST','/memory/store',
      {text:'sample', userId:'sample', client:'claude', scope:'user'}]);
    if (enabled) {
      const input = {task:'sample', project:'project:fixture', token_budget:128};
      const context = await client.callTool({name:'runir_context', arguments:input});
      assert.equal(context.content[0].text, evidence);
      assert.deepEqual(calls.shift(), ['POST','/context',input]);
    }
  } finally { await client.close(); }
}

try {
  for (const [revision, digest] of revisions) {
    for (const plugin of ['codex','claudecode']) {
      const path = `plugins/runir-${plugin}/mcp/runir-mcp.mjs`;
      const bytes = execFileSync('git', ['-C', process.env.ROOT, 'show', `${revision}:${path}`]);
      assert.equal(createHash('sha256').update(bytes).digest('hex'), digest);
      const bundle = resolve(`${revision}-${plugin}.mjs`);
      writeFileSync(bundle, bytes);
      for (const version of revision === before ? [modern] : [modern, legacy]) {
        for (const enabled of [false, true]) {
          await check(bundle, revision, version, enabled);
          assert.deepEqual(calls, []);
          console.log(revision.slice(0,8), plugin, version, enabled ? 'on' : 'off',
            revision === before ? 'EXPECTED REJECTION' : 'PASS');
        }
      }
    }
  }
} finally { server.close(); }
JS
)
```

## Observed output

The SDK printed this error for each baseline listing (shown once):

```text
Invalid result for tools/list: [
  {
    "expected": "number",
    "code": "invalid_type",
    "path": [
      "ttlMs"
    ],
    "message": "Invalid input: expected number, received undefined"
  },
  {
    "code": "invalid_value",
    "values": [
      "public",
      "private"
    ],
    "path": [
      "cacheScope"
    ],
    "message": "Invalid option: expected one of \"public\"|\"private\""
  }
]
```

```text
8d9ebaf6 codex 2026-07-28 off EXPECTED REJECTION
8d9ebaf6 codex 2026-07-28 on EXPECTED REJECTION
8d9ebaf6 claudecode 2026-07-28 off EXPECTED REJECTION
8d9ebaf6 claudecode 2026-07-28 on EXPECTED REJECTION
68cebb87 codex 2026-07-28 off PASS
68cebb87 codex 2026-07-28 on PASS
68cebb87 codex 2024-11-05 off PASS
68cebb87 codex 2024-11-05 on PASS
68cebb87 claudecode 2026-07-28 off PASS
68cebb87 claudecode 2026-07-28 on PASS
68cebb87 claudecode 2024-11-05 off PASS
68cebb87 claudecode 2024-11-05 on PASS
```
