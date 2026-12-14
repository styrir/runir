import { describe, expect, it } from "vitest";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { existsSync } from "node:fs";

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
  async function exchange(messages: object[], cancelled = 0) {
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
        requests.push({
          url: req.url,
          method: req.method,
          body: raw ? JSON.parse(raw) : undefined,
        });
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
    await new Promise<void>((r) => server.listen(0, "127.0.0.1", () => r()));
    const port = (server.address() as { port: number }).port;

    const child = spawn(process.execPath, [artifact], {
      env: {
        RUNIR_BASE: `http://127.0.0.1:${port}`,
        RUNIR_API_KEY: "harness-key",
        RUNIR_USER_ID: "harness-user",
        RUNIR_CLIENT: "claude",
        RUNIR_ENV_FILE: "",
      },
      stdio: ["pipe", "pipe", "pipe"],
      timeout: 5000,
    });

    let stdout = "";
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
      { id: "probe", result: { ...complete, supportedVersions: supported, capabilities: { tools: {} } } },
      { id: 2, error: expect.anything() }, invalid(3), invalid(4), invalid(5), invalid(6),
      { id: 7, result: { ...complete, isError: true } }, { id: 8, error: { code: -32601 } },
      { id: 9, result: { ...complete, tools: [{ name: "runir_store" }] } },
      { id: 10, result: { ...complete, content } },
      { id: 12, error: { code: -32022, data: { supported, requested: "2099-01-01" } } },
    ]);
    expect(requests).toEqual([{ url: "/memory/store", method: "POST",
      body: { text: store.arguments.text, userId: "harness-user", client: "claude", scope: "user" } }]);
    const inline = await exchange([rpc("direct", "tools/call", { ...store, _meta: meta })]);
    expect(inline.replies).toEqual([{ jsonrpc: "2.0", id: "direct", result: { ...complete, content } }]);
    expect(inline.requests).toEqual(requests);
  });
});
