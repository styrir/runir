#!/usr/bin/env node
/**
 * Rúnir MCP adapter entrypoint — stdio tools (runir_store and opt-in runir_context / runir_source).
 * Built to plugins/runir-{claudecode,codex}/mcp/runir-mcp.mjs (byte-identical).
 */
import { runStdioServer } from "./server.js";

runStdioServer().catch((error) => {
  const message = error instanceof Error ? error.message : String(error);
  process.stderr.write(`runir-mcp fatal: ${message}\n`);
  process.exit(1);
});
