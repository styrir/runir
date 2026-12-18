/** Optional installed smoke. See docs/ops/mcp-compatibility.md for isolated dependencies. */
import assert from "node:assert/strict";
import { once } from "node:events";
import { createServer } from "node:http";
import { createContextAuthority } from "../src/app/context-authority.js";
import { createProjectContextService } from "../src/app/project-context.js";

const legacy = "2024-11-05", modern = "2026-07-28";
const token = `rctx_${"a".repeat(64)}`;
const storeToken = `rst_${"b".repeat(64)}`;
const input = { project: "project:alpha", task: "resume", token_budget: 128 };
const fact = { text: "🧭 fixture", source: { type: "semiote", id: "north" } };
const envelope = (truncated: boolean) => JSON.stringify({ ok: true, value: { items: truncated ? [] : [fact], truncated } });

type Invocation = { args: string[]; cwd: string; env: Record<string, string> };
type Call = (name: string, args: object) => Promise<{ content: { text: string }[]; isError?: boolean }>;

export async function qualifyClients(host: string, inv: Invocation, home: string) {
  // Pi's stdio transport inherits the parent environment. This is a standalone
  // smoke process; strip it before loading either optional client.
  process.env = { HOME: home, PATH: process.env.PATH };
  const deps = new URL("../.styrir/tmp/clients/node_modules/", import.meta.url);
  const load = (path: string) => import(new URL(path, deps).href);
  const { Client } = await load("@modelcontextprotocol/client/dist/index.mjs");
  const { StdioClientTransport } = await load("@modelcontextprotocol/client/dist/stdio.mjs");
  const pi = await load("@earendil-works/pi-coding-agent/dist/extensions/mcp/runtime.js");

  // Real grant, assembly and token accounting; fixture HTTP listener and ranked reader.
  const auth = createContextAuthority();
  const principal = { principalRef: "smoke", userId: "fixture", client: host, provider: "fixture" };
  const session = auth.bindSession({}, principal);
  auth.grant({ ...principal, project: input.project });
  const service = createProjectContextService(auth.withContext, async () => ({
    hits: [{ userId: principal.userId, project: input.project, active: true, scope: "user", score: 1,
      text: fact.text, id: fact.source.id, sourceType: "semiote" }], hasMore: false,
  }));
  assert.deepEqual(await service.assemble(session, { ...input, token_budget: 14 }), { ok: false, code: "context_invalid" });
  const receipts: unknown[] = [];
  const server = createServer(async (req, res) => {
    let raw = "";
    for await (const chunk of req.setEncoding("utf8")) raw += chunk;
    const body = JSON.parse(raw);
    const context = req.url === "/context";
    const authorized = req.headers.authorization === `Bearer ${context ? token : storeToken}`;
    receipts.push([req.method, req.url, authorized, body]);
    if (!authorized) return res.writeHead(403).end();
    if (context && body.task === "offline") return req.socket.destroy();
    const result = context ? await service.assemble(session, body) : { success: true, id: "stored", outcome: "create" };
    res.writeHead(200, { "Content-Type": "application/json" }).end(JSON.stringify(result));
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const failures: string[] = [];
  try {
    const address = server.address();
    assert(address && typeof address !== "string");
    const base = `http://127.0.0.1:${address.port}`;
    const config = (enabled: boolean) => ({
      command: process.execPath, args: inv.args, cwd: inv.cwd,
      env: { ...inv.env, HOME: home, RUNIR_BASE: base, RUNIR_STORE_TOKEN: storeToken, RUNIR_USER_ID: principal.userId,
        RUNIR_CONTEXT_BASE: base, RUNIR_CONTEXT_TOKEN: token, RUNIR_MCP_CONTEXT_ENABLED: enabled ? "1" : "0" },
    });
    async function exercise(call: Call, enabled: boolean) {
      receipts.length = 0;
      const expected: unknown[] = [];
      if (enabled) {
        const context = (fields = {}) => call("runir_context", { ...input, ...fields });
        const low = await context({ token_budget: 14 });
        assert(low.isError && low.content[0].text.includes("context_invalid"));
        for (const budget of [15, 128]) {
          const result = await context({ token_budget: budget });
          assert(!result.isError);
          assert.deepEqual(result.content, [{ type: "text", text: envelope(budget === 15) }]);
          expected.push(["POST", "/context", true, { ...input, token_budget: budget }]);
        }
        const down = await context({ task: "offline" });
        assert(down.isError && down.content[0].text.includes("context_unavailable: check the local"));
        expected.push(["POST", "/context", true, { ...input, task: "offline" }]);
      }
      const store = await call("runir_store", { text: "fixture" });
      assert(!store.isError && store.content[0].text === "Remembered (new): stored");
      expected.push(["POST", "/memory/store", true, { text: "fixture", userId: principal.userId, client: host, scope: "user" }]);
      assert.deepEqual(receipts, expected);
    }
    function checkList(tools: { name: string; inputSchema: { properties: Record<string, { minimum?: number }> } }[], enabled: boolean) {
      assert.deepEqual(tools.map(t => t.name), enabled ? ["runir_store", "runir_context"] : ["runir_store"]);
      if (enabled) assert.equal(tools[1].inputSchema.properties.token_budget.minimum, 15);
    }
    for (const revision of [legacy, modern]) {
      const pinned = revision === modern;
      for (const enabled of [true, false]) {
        const label = `${host} ${revision} ${enabled ? "opt-in" : "rollback"}`;
        const connection = new pi.McpServerConnection({
          entry: { name: "runir", config: { ...config(enabled), protocol: pinned ? modern : "auto" } },
          cwd: inv.cwd, createTransport: pi.createDefaultTransport, onTools: () => {},
        });
        try {
          assert.equal((await connection.getClient()).protocolVersion, revision);
          checkList(connection.tools, enabled);
          await exercise((name, args) => connection.callTool(name, args, {}), enabled);
          console.log(`  PASS Pi runtime: ${label}`);
        } finally {
          await connection.close();
        }
        const sdk = new Client({ name: "installed-smoke", version: "1" }, {
          versionNegotiation: { mode: pinned ? { pin: modern } : "legacy" },
        });
        const transport = new StdioClientTransport(config(enabled));
        // Observe wire payloads before connect() so legacy initialize and SDK fallbacks are captured.
        let rawDiscovery: Record<string, unknown> | undefined;
        const legacyReplies: Record<string, unknown>[] = [];
        let handler = transport.onmessage;
        Object.defineProperty(transport, "onmessage", {
          configurable: true,
          get: () => handler,
          set: (fn: typeof handler) => {
            handler = fn ? (msg, extra) => {
              const res = (msg as { result?: Record<string, unknown> }).result;
              if (res && "supportedVersions" in res) rawDiscovery = res;
              if (!pinned && res) legacyReplies.push(res);
              fn(msg, extra);
            } : fn;
          },
        });
        try {
          await sdk.connect(transport);
          assert.equal(sdk.getNegotiatedProtocolVersion(), revision);
          if (!pinned) {
            assert(legacyReplies.some((res) => res.protocolVersion === legacy), "missing legacy initialize wire reply");
          }
          if (pinned) {
            const discovery = await sdk.discover();
            assert.deepEqual(discovery.supportedVersions, [modern, legacy]);
            assert.equal(rawDiscovery?.resultType, "complete");
            assert.equal(rawDiscovery?.ttlMs, 0);
            assert.equal(rawDiscovery?.cacheScope, "private");
            console.log(`  PASS reference discovery: ${label}`);
          }
          // Direct calls and SDK validation of tools/list are separate compatibility boundaries.
          await exercise((name, args) => sdk.callTool({ name, arguments: args }), enabled);
          console.log(`  PASS reference calls: ${label}`);
          const list = await sdk.listTools();
          checkList(list.tools, enabled);
          assert.equal(list.cacheScope, pinned ? "private" : undefined);
          assert.equal(list.ttlMs, pinned ? 0 : undefined);
          if (!pinned) {
            for (const res of legacyReplies) {
              for (const key of ["resultType", "ttlMs", "cacheScope", "_meta"]) {
                assert.equal(key in res, false, `legacy reply leaked modern field ${key}`);
              }
            }
          }
          console.log(`  PASS reference list: ${label}`);
        } catch (cause) {
          failures.push(`reference client: ${label}: ${String(cause)}`);
        } finally {
          await sdk.close();
        }
        if (pinned) {
          const direct = new Client({ name: "installed-smoke-no-discover", version: "1" }, {
            versionNegotiation: { mode: { pin: modern } },
          });
          try {
            await direct.connect(new StdioClientTransport(config(enabled)));
            assert.equal(direct.getNegotiatedProtocolVersion(), modern);
            const list = await direct.listTools();
            checkList(list.tools, enabled);
            assert.equal(list.cacheScope, "private");
            assert.equal(list.ttlMs, 0);
            await exercise((name, args) => direct.callTool({ name, arguments: args }), enabled);
            console.log(`  PASS reference direct (skip discovery): ${label}`);
          } catch (cause) {
            failures.push(`reference direct: ${label}: ${String(cause)}`);
          } finally {
            await direct.close();
          }
        }
      }
    }
  } finally {
    server.close();
  }
  if (failures.length) throw new Error(failures.join("\n"));
}
