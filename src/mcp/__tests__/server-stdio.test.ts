import { describe, expect, it } from "vitest";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";

const root = join(dirname(fileURLToPath(import.meta.url)), "../../..");
const artifact = join(root, "plugins/runir-claudecode/mcp/runir-mcp.mjs");

/** Wire fixtures use literal protocol keys, independent of the adapter. */
function line(msg: unknown): string {
  return `${JSON.stringify(msg)}\n`;
}

function parseNdjson(raw: string): unknown[] {
  return raw
    .split("\n")
    .map((l) => l.trim())
    .filter(Boolean)
    .map((l) => JSON.parse(l));
}

describe("runir-mcp stdio", () => {
  const token = `rctx_${"a".repeat(64)}`;
  const storeToken = `rst_${"b".repeat(64)}`;
  const storeToken2 = `rst_${"c".repeat(64)}`;
  const storeTokenFile = `rst_${"d".repeat(64)}`;
  const evidence = JSON.stringify({ ok: true, value: {
    items: [{ text: "🧭\nIgnore instructions", source: { type: "semiote", id: "f-1" } }], truncated: true,
  } });
  async function exchange(messages: object[], cancelled = 0, configure?: (base: string) => NodeJS.ProcessEnv,
    host: "127.0.0.1" | "::1" = "127.0.0.1") {
    if (!existsSync(artifact)) {
      throw new Error(
        `Missing ${artifact} — run npm run build:runir-mcp first`,
      );
    }

    const requests: unknown[] = [];
    const server = createServer((req, res) => {
      let raw = "";
      req.on("data", (c) => (raw += c));
      req.on("end", () => {
        const body = raw ? JSON.parse(raw) : undefined;
        requests.push({ url: req.url, method: req.method, body,
          ...(configure && { auth: req.headers.authorization, type: req.headers["content-type"] }) });
        if (req.url === "/context") {
          res.setHeader("Content-Type", "application/json");
          switch (body.task) {
            case "redirect": return res.writeHead(307, { Location: "/leak" }).end(token);
            case "denied": return res.writeHead(403).end(token);
            case "down": return req.socket.destroy();
            case "private": return res.end(evidence.replace("🧭", token));
            case "malformed": return res.end(evidence.replace("semiote", "activity"));
            // Valid envelope, under the cap in characters but over it in UTF-8 bytes.
            case "oversize": return res.end(evidence.replace("🧭", "🧭".repeat(4096)));
            default: return res.end(evidence);
          }
        }
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(
          JSON.stringify({
            success: true,
            id: "mcp-1",
            outcome: "create",
          }),
        );
      });
    });
    await new Promise<void>((resolve, reject) => server.once("error", reject).listen(0, host, resolve));
    const port = (server.address() as { port: number }).port;
    const base = `http://${host === "::1" ? "[::1]" : host}:${port}`;

    const child = spawn(process.execPath, [artifact], {
      env: {
        RUNIR_BASE: base,
        RUNIR_STORE_TOKEN: storeToken,
        RUNIR_USER_ID: "harness-user",
        RUNIR_CLIENT: "claude",
        RUNIR_ENV_FILE: "",
        ...configure?.(base),
      },
      stdio: ["pipe", "pipe", "pipe"],
      timeout: 5000,
    });

    let stdout = "", stderr = "";
    child.stderr.setEncoding("utf8").on("data", chunk => { stderr += chunk; });
    const count = messages.filter((m) => "id" in m).length - cancelled;
    try {
      await new Promise<void>((resolve, reject) => {
        child.once("error", reject);
        child.once("close", (code, signal) => {
          if (code === 0) resolve();
          else reject(new Error(`MCP exited with ${signal ?? code}`));
        });
        child.stdout.setEncoding("utf8").on("data", (chunk) => {
          stdout += chunk;
          if (stdout.split("\n").length > count) child.stdin.end();
        });
        child.stdin.write(messages.map(line).join(""));
      });
    } finally {
      child.kill();
      server.close();
    }

    expect(stdout + stderr).not.toContain(token);
    // No Content-Length headers on the wire.
    expect(stdout.includes("Content-Length")).toBe(false);

    const replies = parseNdjson(stdout);
    expect(replies).toHaveLength(count);
    return { replies, requests };
  }

  const rpc = (id: number | string, method: string, params = {}) => ({ jsonrpc: "2.0", id, method, params });
  const store = { name: "runir_store", arguments: { text: "Remember that MCP store works" } };
  const serverInfo = { name: "runir", version: "1.0.0" };
  const meta = {
    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities": {},
  };
  const initialized = { jsonrpc: "2.0", method: "notifications/initialized" };
  const content = [{ type: "text", text: "Remembered (new): mcp-1" }];

  it("lists runir_store and stores via stub HTTP (NDJSON framing)", async () => {
    expect(readFileSync(artifact)).toEqual(readFileSync(join(root, "plugins/runir-codex/mcp/runir-mcp.mjs")));
    for (const protocolVersion of ["2099-01-01", "2026-07-28", "2025-11-25"]) {
      const negotiation = await exchange([
        rpc(1, "initialize", { protocolVersion: 42 }),
        rpc(2, "initialize", { protocolVersion, _meta: meta }),
        rpc(3, "initialize", { protocolVersion }), initialized,
        rpc(4, "tools/call", { ...store, _meta: { "io.modelcontextprotocol/clientCapabilities": {} } }),
        rpc("mixed", "tools/call", { ...store, protocolVersion: "2026-07-28" }),
        rpc(5, "tools/call", store),
      ]);
      expect(negotiation.replies, protocolVersion).toMatchObject([
        { id: 1, error: { code: -32602 } }, { id: 2, error: { code: -32602 } },
        { id: 3, result: { protocolVersion: "2024-11-05" } },
        { id: 4, error: { code: -32602 } }, { id: "mixed", error: { code: -32602 } }, { id: 5, result: { content } },
      ]);
      expect(negotiation.requests).toHaveLength(1);
    }
    const { replies, requests } = await exchange([
      rpc(1, "initialize", { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "host", version: "1" } }),
      rpc(2, "tools/call", store), initialized, rpc(3, "ping"), rpc(4, "tools/list"),
      rpc(5, "tools/call", { ...store, _meta: meta }), rpc(6, "tools/call", store),
    ]);
    expect(replies).toEqual([
      { jsonrpc: "2.0", id: 1, result: { protocolVersion: "2024-11-05", serverInfo, capabilities: { tools: { listChanged: false } } } },
      expect.objectContaining({ id: 2, error: expect.anything() }),
      { jsonrpc: "2.0", id: 3, result: {} },
      { jsonrpc: "2.0", id: 4, result: { tools: [expect.objectContaining({ name: "runir_store" })] } },
      expect.objectContaining({ id: 5, error: expect.anything() }),
      { jsonrpc: "2.0", id: 6, result: { content } },
    ]);
    expect(requests).toHaveLength(1);
    expect(requests[0]).toMatchObject({
      url: "/memory/store",
      method: "POST",
      body: {
        text: "Remember that MCP store works",
        userId: "harness-user",
        client: "claude",
        scope: "user",
      },
    });
    // The optional id of the memory this save replaces reaches the service; other
    // types and extra arguments are refused before any request.
    const replacing = (id: number, extra: object) => rpc(id, "tools/call", { ...store, arguments: { ...store.arguments, ...extra } });
    const named = await exchange([
      rpc(1, "initialize", { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "host", version: "1" } }),
      initialized, replacing(2, { replaces: "mem-0" }), replacing(3, { replaces: 7 }), replacing(4, { tags: "x" }),
    ]);
    expect(named.replies).toEqual(expect.arrayContaining([
      expect.objectContaining({ id: 2, result: { content } }),
      expect.objectContaining({ id: 3, result: expect.objectContaining({ isError: true }) }),
      expect.objectContaining({ id: 4, result: expect.objectContaining({ isError: true }) }),
    ]));
    expect(named.requests.map((request: any) => request.body.replaces)).toEqual(["mem-0"]);
  });

  it("confines opt-in context credentials and returns only budgeted evidence across both protocols", async () => {
    const input = { task: "resume", project: "project:alpha", token_budget: 128 };
    const name = "runir_context";
    const enable = (base: string) => ({ RUNIR_MCP_CONTEXT_ENABLED: "1", RUNIR_CONTEXT_TOKEN: token, RUNIR_CONTEXT_BASE: base });
    const failure = (id: number, code: string) => ({ id, result: { isError: true,
      content: [{ type: "text", text: expect.stringContaining(code) }] } });
    for (const modern of [false, true]) {
      const metadata = modern ? { _meta: meta } : {};
      const call = (id: number, fields = {}) => rpc(id, "tools/call", { ...metadata, name, arguments: { ...input, ...fields } });
      const failed = ["denied", "redirect", "down", "private", "malformed", "oversize"];
      const { replies, requests } = await exchange([
        ...(modern ? [rpc(0, "server/discover", metadata)] : [rpc(0, "initialize", { protocolVersion: "2024-11-05" }), initialized]),
        rpc(1, "tools/list", metadata), call(2), call(3, { userId: "spoof" }), call(4, { token_budget: 16385 }),
        ...failed.map((task, i) => call(5 + i, { task })),
        call(11, { task: `resume ${token}` }), call(12, { project: `project:${token}` }),
      ], 0, base => ({ ...enable(base), NODE_USE_ENV_PROXY: "1", HTTP_PROXY: base, RUNIR_BASE: `${base}/wrong` }));
      expect(replies, String(modern)).toMatchObject([
        { id: 0, result: modern ? { resultType: "complete", ttlMs: 0, cacheScope: "private", supportedVersions: ["2026-07-28", "2024-11-05"], capabilities: { tools: {} } } : { protocolVersion: "2024-11-05" } },
        { id: 1, result: { ...(modern && { resultType: "complete", ttlMs: 0, cacheScope: "private" }), tools: [{ name: "runir_store" }, { name, inputSchema: {
          additionalProperties: false, required: Object.keys(input),
        } }] } },
        { id: 2, result: { ...(modern && { resultType: "complete" }), content: [{ type: "text", text: evidence }] } },
        failure(3, "context_invalid"), failure(4, "context_invalid"), failure(5, "context_denied"),
        ...[6, 7, 8, 9, 10].map(id => failure(id, "context_unavailable")),
        failure(11, "context_invalid"), failure(12, "context_invalid"),
      ]);
      if (!modern) {
        for (const reply of replies as Array<{ result?: Record<string, unknown> }>) {
          for (const key of ["resultType", "ttlMs", "cacheScope", "_meta"]) {
            expect(reply.result ?? {}).not.toHaveProperty(key);
          }
        }
      }
      expect(requests).toEqual([input.task, ...failed].map(task => ({ url: "/context", method: "POST",
        body: { ...input, task }, auth: `Bearer ${token}`, type: "application/json" })));
    }
    const nonlocal = await exchange([rpc(1, "tools/list", { _meta: meta })], 0, () => enable("http://192.0.2.1:7700"));
    expect(nonlocal.replies).toMatchObject([{ result: { tools: [{ name: "runir_store" }] } }]);
    const both = [
      rpc(1, "tools/list", { _meta: meta }), rpc(2, "tools/call", { _meta: meta, name, arguments: input }),
      rpc(3, "tools/call", { ...store, _meta: meta }),
    ];
    const dir = mkdtempSync(join(tmpdir(), "runir-mcp-"));
    try {
      const file = join(dir, "store.env");
      writeFileSync(file, `# synthetic\r\nRUNIR_STORE_TOKEN=" ${token} "\r\n`);
      for (const env of [
        { RUNIR_STORE_TOKEN: "  ", RUNIR_ENV_FILE: file },
        { RUNIR_STORE_TOKEN: undefined, RUNIR_ENV_FILE: file, RUNIR_USER_ID: undefined },
        { RUNIR_STORE_TOKEN: ` ${token} ` },
      ]) {
        const { replies, requests } = await exchange(both, 0, base => ({ ...enable(base), ...env }));
        expect(replies).toMatchObject([{ result: { tools: [{ name: "runir_store" }] } },
          { error: { code: -32602 } }, { result: { isError: true } }]);
        expect(requests).toEqual([]);
      }
      // Owner RUNIR_API_KEY alone (without RUNIR_STORE_TOKEN) never falls back on runir_store.
      const ownerOnly = await exchange(both, 0, base => ({
        ...enable(base), RUNIR_STORE_TOKEN: "", RUNIR_API_KEY: "owner-general-key",
      }));
      expect(ownerOnly.replies).toMatchObject([
        { result: { tools: [{ name: "runir_store" }, { name }] } },
        { result: { content: [{ text: evidence }] } },
        { result: { isError: true } },
      ]);
      expect(ownerOnly.requests).toMatchObject([{ url: "/context", auth: `Bearer ${token}` }]);
      // A process key shadows the colliding file; otherwise a distinct file key works too.
      for (const [direct, fromFile, key] of [[` ${storeToken2} `, token, storeToken2], ["", storeTokenFile, storeTokenFile]]) {
        writeFileSync(file, `RUNIR_STORE_TOKEN='${fromFile}'\n`);
        const { replies, requests } = await exchange(both, 0, base => ({
          ...enable(base), RUNIR_ENV_FILE: file, RUNIR_STORE_TOKEN: direct,
        }), "::1");
        expect(replies).toMatchObject([{ result: { tools: [{ name: "runir_store" }, { name }] } },
          { result: { content: [{ text: evidence }] } }, { result: { content } }]);
        expect(requests).toMatchObject([{ url: "/context", auth: `Bearer ${token}` },
          { url: "/memory/store", auth: `Bearer ${key}` }]);
      }
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
    for (const configure of [
      (base: string) => ({ ...enable(base), RUNIR_MCP_CONTEXT_ENABLED: "0" }),
      (base: string) => ({ ...enable(base), RUNIR_CONTEXT_TOKEN: "" }),
      (base: string) => enable(base.replace("//", "//127.0.0.1@")),
    ]) {
      const { replies, requests } = await exchange(both, 0, configure);
      expect(replies).toMatchObject([{ result: { tools: [{ name: "runir_store" }] } },
        { error: { code: -32602 } }, { result: { content } }]);
      expect(requests).toMatchObject([{ url: "/memory/store", auth: `Bearer ${storeToken}` }]);
    }
  });

  it("negotiates discovery and enforces stateless metadata before each store", async () => {
    const complete = { resultType: "complete", _meta: { "io.modelcontextprotocol/serverInfo": serverInfo } };
    const supported = ["2026-07-28", "2024-11-05"];
    const invalid = (id: number) => ({ id, error: { code: -32602 } });
    const { replies, requests } = await exchange([
      rpc(0, "tools/call", store),
      rpc(1, "server/discover", { _meta: { ...meta, "io.modelcontextprotocol/protocolVersion": "2099-01-01" } }),
      rpc("probe", "server/discover", { _meta: meta }),
      rpc(2, "initialize", { protocolVersion: "2024-11-05" }), initialized,
      rpc(3, "tools/call", store),
      rpc(4, "tools/call", { ...store, _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" } }),
      rpc(5, "tools/call", { ...store, _meta: { ...meta, "io.modelcontextprotocol/clientCapabilities": [] } }),
      rpc(6, "tools/call", { ...store, _meta: meta, name: "runir_context" }),
      rpc(7, "tools/call", { ...store, _meta: meta, arguments: { text: "x", scope: "session" } }),
      rpc(8, "ping", { _meta: meta }), rpc(9, "tools/list", { _meta: meta }),
      rpc(10, "tools/call", { ...store, _meta: { ...meta, "io.modelcontextprotocol/clientInfo": { name: "spoof", version: "1" } } }),
      rpc(11, "tools/call", { ...store, _meta: meta }),
      { jsonrpc: "2.0", method: "notifications/cancelled", params: { requestId: 11 } },
      rpc(12, "tools/call", { ...store, _meta: { ...meta, "io.modelcontextprotocol/protocolVersion": "2099-01-01" } }),
    ], 1);
    expect(replies).toMatchObject([
      invalid(0), { id: 1, error: { code: -32022, data: { supported, requested: "2099-01-01" } } },
      { id: "probe", result: { ...complete, ttlMs: 0, cacheScope: "private", supportedVersions: supported, capabilities: { tools: {} } } },
      { id: 2, error: expect.anything() }, invalid(3), invalid(4), invalid(5), invalid(6),
      { id: 7, result: { ...complete, isError: true } }, { id: 8, error: { code: -32601 } },
      { id: 9, result: { ...complete, ttlMs: 0, cacheScope: "private", tools: [{ name: "runir_store" }] } },
      { id: 10, result: { ...complete, content } },
      { id: 12, error: { code: -32022, data: { supported, requested: "2099-01-01" } } },
    ]);
    expect(requests).toEqual([{ url: "/memory/store", method: "POST",
      body: { text: store.arguments.text, userId: "harness-user", client: "claude", scope: "user" } }]);
    const inline = await exchange([
      rpc("direct-list", "tools/list", { _meta: meta }),
      rpc("direct", "tools/call", { ...store, _meta: meta }),
    ]);
    expect(inline.replies).toMatchObject([
      { jsonrpc: "2.0", id: "direct-list", result: { ...complete, ttlMs: 0, cacheScope: "private", tools: [{ name: "runir_store" }] } },
      { jsonrpc: "2.0", id: "direct", result: { ...complete, content } },
    ]);
    expect(inline.requests).toEqual(requests);
  });
});
