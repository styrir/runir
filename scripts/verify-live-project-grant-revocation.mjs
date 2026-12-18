#!/usr/bin/env node
// Isolated live HTTP and MCP plugin qualification for runtime project grant revocation
// without service restart on POST /context and POST /context/passage.
// Uses ephemeral loopback ports, disposable temp HOME, ephemeral SurrealDB, local Ollama
// embeddings via a loopback intercept proxy (for deterministic mid-request withdrawal),
// and the real runir-claudecode and runir-codex stdio MCP bundles.
// Never touches port 7700, port 39410, owner profiles, or paid inference.
// Writes redacted JSON evidence under .styrir/runs/live-project-grant-revocation/ (ignored).
import { spawn } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { closeSync, mkdirSync, mkdtempSync, openSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from "node:fs";
import http from "node:http";
import net from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";

const ALLOW_ARMS = new Set(["authorized_positive", "unaffected_grant", "restart_survivor", "owner_preserved"]);
const DENY_ARMS = new Set([
  "wrong_scope_negative",
  "mid_request_withdrawal",
  "subsequent_withdrawal",
  "fail_closed_reload",
  "live_rollback",
  "restart_withdrawn",
  "restart_rollback",
]);

function bump(bucket, key, status) {
  if (!bucket[key]) bucket[key] = { total: 0, byStatus: {} };
  bucket[key].total += 1;
  const s = String(status);
  bucket[key].byStatus[s] = (bucket[key].byStatus[s] ?? 0) + 1;
}

/**
 * Pure qualification evaluator: counts service responses separately by host,
 * arm, and endpoint, rejects empty record sets or unknown arms fail-closed,
 * and flags any authorized failure, unexpected denial pass, or content leak.
 */
export function summarizeLiveRevocationMatrix(records) {
  const counts = { byHost: {}, byArm: {}, byEndpoint: {} };
  const violations = [];
  if (!Array.isArray(records) || records.length === 0) {
    return { ok: false, totalRecords: 0, counts, violations: ["matrix:empty_records"] };
  }
  for (const [idx, rec] of records.entries()) {
    bump(counts.byHost, rec.host, rec.status);
    bump(counts.byArm, rec.arm, rec.status);
    bump(counts.byEndpoint, rec.endpoint, rec.status);
    const isAllow = ALLOW_ARMS.has(rec.arm);
    const isDeny = DENY_ARMS.has(rec.arm);
    if (!isAllow && !isDeny) {
      violations.push(`record[${idx}](${rec.host}/${rec.arm}/${rec.endpoint}):unknown_arm`);
    }
    if (rec.leaked) {
      violations.push(`record[${idx}](${rec.host}/${rec.arm}/${rec.endpoint}):leaked_forbidden_content`);
    }
    if (isAllow && (!rec.ok || rec.status !== 200)) {
      violations.push(`record[${idx}](${rec.host}/${rec.arm}/${rec.endpoint}):expected_allow_got_${rec.status}`);
    }
    if (isDeny && (rec.ok || rec.status === 200)) {
      violations.push(`record[${idx}](${rec.host}/${rec.arm}/${rec.endpoint}):expected_deny_got_${rec.status}`);
    }
  }
  return { ok: violations.length === 0, totalRecords: records.length, counts, violations };
}

const ROOT = resolve(process.cwd());
const FORBIDDEN_PORTS = new Set([7700, 8000, 39410]);
const sha256 = (s) => createHash("sha256").update(s).digest("hex");
const randHex = (n = 32) => randomBytes(n).toString("hex");

function resolveOllamaPort() {
  const raw = process.env.OLLAMA_HOST ?? process.env.EMBEDDER_BASE_URL;
  if (raw) {
    try {
      const parsed = new URL(raw);
      if (parsed.port) return Number(parsed.port);
    } catch { /* fall back to default */ }
  }
  return 11434;
}

async function freePort() {
  for (;;) {
    const s = net.createServer();
    await new Promise((ok, fail) => s.once("error", fail).listen(0, "127.0.0.1", ok));
    const { port } = s.address();
    await new Promise((ok) => s.close(ok));
    if (!FORBIDDEN_PORTS.has(port)) return port;
  }
}

async function startSurreal(port, logPath) {
  const fd = openSync(logPath, "a", 0o600);
  const child = spawn("surreal", ["start", "memory", "--bind", `127.0.0.1:${port}`, "--user", "root", "--pass", "root"], {
    stdio: ["ignore", fd, fd],
  });
  closeSync(fd);
  const url = `http://127.0.0.1:${port}`;
  for (const deadline = Date.now() + 20_000; Date.now() < deadline && child.exitCode === null;) {
    const r = await fetch(`${url}/health`, { signal: AbortSignal.timeout(1000) }).catch(() => undefined);
    if (r?.ok) return { child, url };
    await delay(150);
  }
  child.kill("SIGKILL");
  throw new Error(`SurrealDB failed to start (see ${logPath})`);
}

/**
 * Minimal loopback TCP passthrough proxy for SurrealDB (handles both HTTP and
 * WebSocket/CBOR frames) with a per-socket sliding tail buffer so TCP splits
 * never miss the chunk-only sentinel.
 */
async function startTcpInterceptProxy(targetPort, { onClientBytes, onUpstreamWindow, windowBytes = 128 } = {}) {
  const port = await freePort();
  const sockets = new Set();
  const server = net.createServer((client) => {
    const upstream = net.connect(targetPort, "127.0.0.1");
    let upstreamTail = "";
    sockets.add(client);
    sockets.add(upstream);
    const cleanup = () => {
      sockets.delete(client);
      sockets.delete(upstream);
      client.destroy();
      upstream.destroy();
    };
    client.on("error", cleanup);
    upstream.on("error", cleanup);
    client.on("close", cleanup);
    upstream.on("close", cleanup);
    client.on("data", (chunk) => {
      onClientBytes?.(chunk.toString("latin1"));
      upstream.write(chunk);
    });
    upstream.on("data", (chunk) => {
      const text = chunk.toString("latin1");
      const combined = upstreamTail + text;
      onUpstreamWindow?.(combined);
      upstreamTail = combined.length > windowBytes ? combined.slice(-windowBytes) : combined;
      client.write(chunk);
    });
  });
  await new Promise((ok, fail) => server.once("error", fail).listen(port, "127.0.0.1", ok));
  return {
    port,
    url: `http://127.0.0.1:${port}`,
    close: () => new Promise((ok) => {
      for (const s of sockets) s.destroy();
      server.close(ok);
    }),
  };
}

/**
 * Minimal loopback HTTP reverse-proxy for deterministic mid-request withdrawal
 * on Ollama embedding calls without adding any test-only hook to production code.
 */
async function startInterceptProxy(targetPort, onRequestBody) {
  const port = await freePort();
  let requestCount = 0;
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on("error", () => {
      if (!res.headersSent) res.writeHead(400);
      res.end();
    });
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      requestCount += 1;
      const bodyBuf = Buffer.concat(chunks);
      onRequestBody?.(bodyBuf.toString("utf8"), req.url ?? "", requestCount);
      const upstream = http.request(
        {
          hostname: "127.0.0.1",
          port: targetPort,
          path: req.url,
          method: req.method,
          headers: req.headers,
        },
        (upRes) => {
          res.writeHead(upRes.statusCode ?? 502, upRes.headers);
          upRes.pipe(res);
        },
      );
      upstream.on("error", () => {
        if (!res.headersSent) res.writeHead(502);
        res.end();
      });
      upstream.end(bodyBuf);
    });
  });
  await new Promise((ok, fail) => server.once("error", fail).listen(port, "127.0.0.1", ok));
  return {
    port,
    url: `http://127.0.0.1:${port}`,
    getCount: () => requestCount,
    close: () => new Promise((ok) => {
      server.closeAllConnections?.();
      server.close(ok);
    }),
  };
}

async function startService({ port, surrealUrl, ollamaUrl, home, envFile, logPath }) {
  const fd = openSync(logPath, "a", 0o600);
  const child = spawn(process.execPath, [`--env-file=${envFile}`, "--import", "tsx/esm", "index.ts"], {
    cwd: ROOT,
    stdio: ["ignore", fd, fd],
    env: {
      PATH: process.env.PATH,
      HOME: home,
      TMPDIR: home,
      RUNIR_HOST: "127.0.0.1",
      PORT: String(port),
      RUNIR_USER_ID: "verify-owner",
      SURREAL_URL: surrealUrl,
      SURREAL_USER: "root",
      SURREAL_PASS: "root",
      SURREAL_NS: "live_revoke_qual",
      SURREAL_DB: "main",
      OLLAMA_HOST: ollamaUrl,
      EMBEDDER_BASE_URL: ollamaUrl,
      RUNIR_TEST_MODE: "1",
      RUNIR_RECALL_RELEVANCE_FLOOR: "0.55",
      RUNIR_SOURCE_STORE: "on",
      RUNIR_SOURCE_RECALL: "on",
      RUNIR_LLM_BASE_URL: "http://127.0.0.1:9",
      RUNIR_SOURCE_SPOOL_DIR: join(home, "spool"),
      VAULT_EXPORT_PATH: join(home, "vault"),
    },
  });
  closeSync(fd);
  const url = `http://127.0.0.1:${port}`;
  for (const deadline = Date.now() + 60_000; Date.now() < deadline && child.exitCode === null;) {
    const r = await fetch(`${url}/ready`, { signal: AbortSignal.timeout(2000) }).catch(() => undefined);
    if (r?.ok) return { child, url, port };
    await delay(200);
  }
  child.kill("SIGKILL");
  throw new Error(`Service failed to become ready (see ${logPath})`);
}

async function stopChild(child) {
  if (!child || child.exitCode !== null) return;
  child.kill("SIGTERM");
  for (let i = 0; i < 40 && child.exitCode === null; i++) await delay(150);
  if (child.exitCode === null) child.kill("SIGKILL");
}

async function httpReq(baseUrl, path, { method = "POST", token, body, headers = {} } = {}) {
  const res = await fetch(`${baseUrl}${path}`, {
    method,
    signal: AbortSignal.timeout(30_000),
    headers: {
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      ...(body !== undefined ? { "Content-Type": "application/json" } : {}),
      ...headers,
    },
    ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
  });
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch { /* raw */ }
  return { status: res.status, cacheControl: res.headers.get("cache-control"), text, json };
}

async function callMcpTool(bundlePath, env, toolName, args) {
  const child = spawn(process.execPath, [bundlePath], {
    cwd: ROOT,
    stdio: ["pipe", "pipe", "pipe"],
    env: { PATH: process.env.PATH, ...env },
  });
  let out = "";
  let err = "";
  child.stdout.on("data", (d) => { out += d.toString("utf8"); });
  child.stderr.on("data", (d) => { err += d.toString("utf8"); });
  const send = (msg) => child.stdin.write(`${JSON.stringify(msg)}\n`);
  send({
    jsonrpc: "2.0",
    id: 1,
    method: "initialize",
    params: { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "live-revoke-qual", version: "1.0" } },
  });
  send({ jsonrpc: "2.0", method: "notifications/initialized", params: {} });
  send({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: toolName, arguments: args } });
  for (const deadline = Date.now() + 25_000; Date.now() < deadline;) {
    for (const line of out.split(/\r?\n/).filter(Boolean)) {
      try {
        const msg = JSON.parse(line);
        if (msg.id === 2) {
          child.stdin.end();
          await stopChild(child);
          const text = msg.result?.content?.[0]?.text ?? "";
          let parsed = null;
          try { parsed = JSON.parse(text); } catch { /* raw */ }
          return { isError: Boolean(msg.result?.isError), parsed, rawText: text, stderr: err };
        }
      } catch { /* wait */ }
    }
    await delay(50);
  }
  await stopChild(child);
  throw new Error(`MCP timeout for ${toolName}: stderr=${err}`);
}

/** Derives an honest numeric status from actual MCP tool output instead of hardcoding. */
function classifyMcpOutcome(res) {
  if (!res.isError && res.parsed?.ok === true) return { status: 200, ok: true };
  if (res.isError && /^(context_denied|source_denied):/.test(res.rawText)) return { status: 403, ok: false };
  if (res.isError && /^(context_unavailable|source_unavailable):/.test(res.rawText)) return { status: 404, ok: false };
  if (res.isError && /^(context_invalid|source_invalid):/.test(res.rawText)) return { status: 400, ok: false };
  return { status: 500, ok: false };
}

function writeEnvAtomic(envFile, lines) {
  const tmpFile = `${envFile}.${randHex(6)}.tmp`;
  writeFileSync(tmpFile, `${lines.join("\n")}\n`, { mode: 0o600 });
  renameSync(tmpFile, envFile);
}

async function main() {
  const runId = new Date().toISOString().replace(/[:.]/g, "-");
  const outDir = join(ROOT, ".styrir/runs/live-project-grant-revocation", runId);
  mkdirSync(outDir, { recursive: true });
  const home = mkdtempSync(join(realpathSync(tmpdir()), "runir-live-revoke-"));
  const envFile = join(home, "service.env");

  const apiKey = randHex(24);
  const hmacKey = randHex(32);
  const ctxNorthRevoke = `rctx_${randHex(32)}`;
  const ctxNorthSurvive = `rctx_${randHex(32)}`;
  const ctxSouth = `rctx_${randHex(32)}`;
  const ctxExpired = `rctx_${randHex(32)}`;
  const psgNorthRevoke = `rpsg_${randHex(32)}`;
  const psgNorthSurvive = `rpsg_${randHex(32)}`;
  const psgForeignUser = `rpsg_${randHex(32)}`;
  const psgExpired = `rpsg_${randHex(32)}`;
  const hookNorth = `rhk_${randHex(32)}`;
  const hookSouth = `rhk_${randHex(32)}`;
  const future = Date.now() + 3_600_000;
  const past = Date.now() - 60_000;

  const allSecrets = [
    apiKey, hmacKey, ctxNorthRevoke, ctxNorthSurvive, ctxSouth, ctxExpired,
    psgNorthRevoke, psgNorthSurvive, psgForeignUser, psgExpired, hookNorth, hookSouth,
  ];

  const ctxRowsAll = [
    { tokenSha256: sha256(ctxNorthRevoke), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", expiresAtMs: future },
    { tokenSha256: sha256(ctxNorthSurvive), userId: "verify-owner", client: "codex", provider: "openai", project: "project:north", expiresAtMs: future },
    { tokenSha256: sha256(ctxSouth), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:south", expiresAtMs: future },
    { tokenSha256: sha256(ctxExpired), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", expiresAtMs: past },
  ];
  const psgRowsAll = [
    { tokenSha256: sha256(psgNorthRevoke), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", expiresAtMs: future },
    { tokenSha256: sha256(psgNorthSurvive), userId: "verify-owner", client: "codex", provider: "openai", project: "project:north", expiresAtMs: future },
    { tokenSha256: sha256(psgForeignUser), userId: "other-user", client: "codex", provider: "openai", project: "project:north", expiresAtMs: future },
    { tokenSha256: sha256(psgExpired), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", expiresAtMs: past },
  ];
  const scopedRows = [
    { tokenSha256: sha256(hookNorth), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", operations: ["hook:capture", "hook:recall"], expiresAtMs: future },
    { tokenSha256: sha256(hookSouth), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:south", operations: ["hook:capture", "hook:recall"], expiresAtMs: future },
  ];

  const writeServiceEnv = ({ ctxEnabled = "1", ctxGrants = ctxRowsAll, psgEnabled = "1", psgGrants = psgRowsAll, rawPsgGrants = null } = {}) => {
    writeEnvAtomic(envFile, [
      `RUNIR_API_KEY=${apiKey}`,
      `RUNIR_SOURCE_HMAC_KEY=${hmacKey}`,
      `RUNIR_CONTEXT_ENABLED=${ctxEnabled}`,
      `RUNIR_CONTEXT_GRANTS='${JSON.stringify(ctxGrants)}'`,
      `RUNIR_PASSAGE_ENABLED=${psgEnabled}`,
      `RUNIR_PASSAGE_GRANTS='${rawPsgGrants ?? JSON.stringify(psgGrants)}'`,
      `RUNIR_SCOPED_AUTH_ENABLED=1`,
      `RUNIR_SCOPED_GRANTS='${JSON.stringify(scopedRows)}'`,
    ]);
  };

  writeServiceEnv();

  const records = [];
  const assertions = [];
  const check = (name, pass, detail = {}) => {
    assertions.push({ name, pass: Boolean(pass), detail });
    if (!pass) throw new Error(`FAILED: ${name} -> ${JSON.stringify(detail)}`);
  };

  let surreal = null;
  let surrealProxy = null;
  let ollamaProxy = null;
  let svc = null;
  let armMidFlightCtx = false;
  let midFlightCtxTriggered = false;
  let armMidFlightPsg = false;
  let midFlightPsgTriggered = false;
  let surrealClientFrames = 0;
  const northSentinel = "NORTH_ROLLOUT_HOLD_ALPHA_32";
  // Chunk-only sentinel present strictly in session_turn_chunk (never in fact text),
  // guaranteeing the TCP intercept fires literally on the chunk response before delivery.
  const northChunkSentinel = "NORTH_CHUNK_ONLY_QUOTE_7721";
  const southSentinel = "SOUTH_PROD_RECEIPT_8841";
  const mcpStderrChunks = [];

  try {
    const surrealPort = await freePort();
    surreal = await startSurreal(surrealPort, join(outDir, "surreal.log"));
    surrealProxy = await startTcpInterceptProxy(surrealPort, {
      windowBytes: northChunkSentinel.length * 2,
      onClientBytes: () => {
        surrealClientFrames += 1;
      },
      onUpstreamWindow: (windowText) => {
        // RFC 6455 server->client WebSocket frames are unmasked; intentionally omit SIGHUP
        // here to prove automatic pre-delivery revalidation catches the atomic env-file edit.
        if (armMidFlightPsg && !midFlightPsgTriggered && windowText.includes(northChunkSentinel)) {
          midFlightPsgTriggered = true;
          armMidFlightPsg = false;
          writeServiceEnv({
            ctxGrants: [ctxRowsAll[1], ctxRowsAll[2], ctxRowsAll[3]],
            psgGrants: [psgRowsAll[1], psgRowsAll[2], psgRowsAll[3]],
          });
        }
      },
    });
    ollamaProxy = await startInterceptProxy(resolveOllamaPort(), (body) => {
      if (armMidFlightCtx && !midFlightCtxTriggered && body.includes("MIDFLIGHT_REVOKE_CTX_PROBE")) {
        midFlightCtxTriggered = true;
        armMidFlightCtx = false;
        // Withdraw ctxNorthRevoke during in-flight embedding and send SIGHUP for eager reload.
        writeServiceEnv({
          ctxGrants: [ctxRowsAll[1], ctxRowsAll[2], ctxRowsAll[3]],
          psgGrants: psgRowsAll,
        });
        svc?.child?.kill("SIGHUP");
      }
    });

    const svcPort = await freePort();
    const svc1Log = join(outDir, "service-1.log");
    svc = await startService({ port: svcPort, surrealUrl: surrealProxy.url, ollamaUrl: ollamaProxy.url, home, envFile, logPath: svc1Log });

    const captureOne = async (hookTok, projectId, sessionId, userMsg, factText, tags) => {
      const r = await httpReq(svc.url, "/hooks/capture", {
        token: hookTok,
        body: {
          userId: "verify-owner",
          client: "claudecode",
          sessionId,
          projectId,
          messages: [
            { role: "user", content: userMsg, timestamp: "2026-12-18T08:00:00Z", sessionEpoch: "e1", turnKey: `${sessionId}:t1` },
            { role: "assistant", content: "Noted.", timestamp: "2026-12-18T08:00:05Z", sessionEpoch: "e1", turnKey: `${sessionId}:t2` },
          ],
          captureFixtureFacts: [{ l0: factText, l1: factText, l2: factText, category: "cases", confidence: 0.95, tags, source_turn_index: 0 }],
        },
      });
      check(`capture ${projectId}`, r.status === 200 && Boolean(r.json?.units?.[0]?.id), { status: r.status });
      const id = r.json.units[0].id;
      const getR = await httpReq(svc.url, `/memory/get/${id}?userId=verify-owner`, { method: "GET", token: apiKey });
      check(`owner second-read ${projectId}`, getR.status === 200, { status: getR.status });
      return id;
    };

    const northFactId = await captureOne(
      hookNorth, "north", "north-live-1",
      `Hold North rollout (${northSentinel}, ${northChunkSentinel}): customer Alpha still runs legacy client 3.2.`,
      `North rollout held (${northSentinel}) because customer Alpha runs client 3.2.`,
      ["north", "rollout"],
    );
    const southFactId = await captureOne(
      hookSouth, "south", "south-live-1",
      `South deployment receipt (${southSentinel}) verified on staging.`,
      `South deployment receipt (${southSentinel}) verified.`,
      ["south", "receipt"],
    );

    const claudeBundle = join(ROOT, "plugins/runir-claudecode/mcp/runir-mcp.mjs");
    const codexBundle = join(ROOT, "plugins/runir-codex/mcp/runir-mcp.mjs");
    const mcpEnvFor = (ctxTok, psgTok) => ({
      HOME: home,
      RUNIR_ENV_FILE: "",
      RUNIR_MCP_CONTEXT_ENABLED: "1",
      RUNIR_CONTEXT_BASE: svc.url,
      RUNIR_CONTEXT_TOKEN: ctxTok,
      RUNIR_MCP_SOURCE_ENABLED: "1",
      RUNIR_SOURCE_BASE: svc.url,
      RUNIR_SOURCE_TOKEN: psgTok,
    });
    const runMcp = async (host, bundle, env, arm, tool, args, forbidden) => {
      const res = await callMcpTool(bundle, env, tool, args);
      mcpStderrChunks.push(res.stderr);
      const outcome = classifyMcpOutcome(res);
      const leaked = forbidden.some((s) => res.rawText.includes(s));
      records.push({ host, arm, endpoint: tool, status: outcome.status, ok: outcome.ok, leaked });
      return { res, outcome, leaked };
    };

    // 1. Unexpired exact project:north positives (HTTP + Claude MCP + Codex MCP).
    const posCtx1 = await httpReq(svc.url, "/context", { token: ctxNorthRevoke, body: { task: "North rollout client 3.2", project: "project:north", token_budget: 500 } });
    records.push({ host: "http", arm: "authorized_positive", endpoint: "/context", status: posCtx1.status, ok: posCtx1.json?.ok === true, leaked: posCtx1.text.includes(southSentinel) });
    check("pos http /context north (revoke target)", posCtx1.status === 200 && posCtx1.text.includes(northSentinel) && !posCtx1.text.includes(southSentinel));

    const posPsg1 = await httpReq(svc.url, "/context/passage", { token: psgNorthRevoke, body: { project: "project:north", fact_id: northFactId, token_budget: 256 } });
    records.push({ host: "http", arm: "authorized_positive", endpoint: "/context/passage", status: posPsg1.status, ok: posPsg1.json?.ok === true, leaked: posPsg1.text.includes(southSentinel) });
    check("pos http /context/passage north (revoke target)", posPsg1.status === 200 && posPsg1.json?.value?.status === "verified" && posPsg1.text.includes(northChunkSentinel) && posPsg1.cacheControl === "no-store");

    const claudeCtxPos = await runMcp("claudecode-mcp", claudeBundle, mcpEnvFor(ctxNorthRevoke, psgNorthRevoke), "authorized_positive", "runir_context", { task: "North rollout client 3.2", project: "project:north", token_budget: 500 }, [southSentinel]);
    check("pos claudecode MCP runir_context north", claudeCtxPos.outcome.ok && claudeCtxPos.res.rawText.includes(northSentinel));

    const claudeSrcPos = await runMcp("claudecode-mcp", claudeBundle, mcpEnvFor(ctxNorthRevoke, psgNorthRevoke), "authorized_positive", "runir_source", { project: "project:north", fact_id: northFactId, token_budget: 256 }, [southSentinel]);
    check("pos claudecode MCP runir_source north", claudeSrcPos.outcome.ok && claudeSrcPos.res.parsed?.value?.status === "verified" && claudeSrcPos.res.rawText.includes(northChunkSentinel));

    const codexCtxPos = await runMcp("codex-mcp", codexBundle, mcpEnvFor(ctxNorthSurvive, psgNorthSurvive), "authorized_positive", "runir_context", { task: "North rollout client 3.2", project: "project:north", token_budget: 500 }, [southSentinel]);
    check("pos codex MCP runir_context north (survivor)", codexCtxPos.outcome.ok && codexCtxPos.res.rawText.includes(northSentinel));

    const codexSrcPos = await runMcp("codex-mcp", codexBundle, mcpEnvFor(ctxNorthSurvive, psgNorthSurvive), "authorized_positive", "runir_source", { project: "project:north", fact_id: northFactId, token_budget: 256 }, [southSentinel]);
    check("pos codex MCP runir_source north (survivor)", codexSrcPos.outcome.ok && codexSrcPos.res.parsed?.value?.status === "verified");

    // 2. Wrong-scope, foreign-user, expired, cross-op, and proxy negatives (HTTP + MCP).
    const negControls = [
      ["http /context wrong project south", "/context", ctxNorthRevoke, { task: "South receipt", project: "project:south", token_budget: 500 }, {}, 403],
      ["http /context expired", "/context", ctxExpired, { task: "North rollout", project: "project:north", token_budget: 500 }, {}, 403],
      ["http /context cross-op psg token", "/context", psgNorthRevoke, { task: "North rollout", project: "project:north", token_budget: 500 }, {}, 403],
      ["http /context X-Forwarded-For", "/context", ctxNorthRevoke, { task: "North rollout", project: "project:north", token_budget: 500 }, { "X-Forwarded-For": "127.0.0.1" }, 403],
      ["http /context/passage wrong project south", "/context/passage", psgNorthRevoke, { project: "project:south", fact_id: southFactId, token_budget: 256 }, {}, 403],
      ["http /context/passage south fact via north grant", "/context/passage", psgNorthRevoke, { project: "project:north", fact_id: southFactId, token_budget: 256 }, {}, 403],
      ["http /context/passage foreign user", "/context/passage", psgForeignUser, { project: "project:north", fact_id: northFactId, token_budget: 256 }, {}, 403],
      ["http /context/passage expired", "/context/passage", psgExpired, { project: "project:north", fact_id: northFactId, token_budget: 256 }, {}, 403],
      ["http /context/passage cross-op ctx token", "/context/passage", ctxNorthRevoke, { project: "project:north", fact_id: northFactId, token_budget: 256 }, {}, 403],
      ["http /context/passage X-Forwarded-For", "/context/passage", psgNorthRevoke, { project: "project:north", fact_id: northFactId, token_budget: 256 }, { "X-Forwarded-For": "127.0.0.1" }, 403],
    ];
    for (const [label, path, tok, body, headers, expected] of negControls) {
      const r = await httpReq(svc.url, path, { token: tok, body, headers });
      const leaked = r.text.includes(northSentinel) || r.text.includes(northChunkSentinel) || r.text.includes(southSentinel);
      records.push({ host: "http", arm: "wrong_scope_negative", endpoint: path, status: r.status, ok: r.json?.ok === true, leaked });
      check(label, r.status === expected && !leaked, { status: r.status, body: r.json });
    }
    const claudeCtxNeg = await runMcp("claudecode-mcp", claudeBundle, mcpEnvFor(ctxNorthRevoke, psgNorthRevoke), "wrong_scope_negative", "runir_context", { task: "South receipt", project: "project:south", token_budget: 500 }, [southSentinel]);
    check("neg claudecode MCP runir_context south", claudeCtxNeg.res.isError && claudeCtxNeg.res.rawText.startsWith("context_denied:") && !claudeCtxNeg.leaked, { rawText: claudeCtxNeg.res.rawText });

    const claudeSrcNeg = await runMcp("claudecode-mcp", claudeBundle, mcpEnvFor(ctxNorthRevoke, psgNorthRevoke), "wrong_scope_negative", "runir_source", { project: "project:south", fact_id: southFactId, token_budget: 256 }, [southSentinel]);
    check("neg claudecode MCP runir_source south", claudeSrcNeg.res.isError && claudeSrcNeg.res.rawText.startsWith("source_denied:") && !claudeSrcNeg.leaked, { rawText: claudeSrcNeg.res.rawText });

    // 3. Mid-request withdrawal WITHOUT restart on /context (with SIGHUP eager reload).
    armMidFlightCtx = true;
    const midCtxRes = await httpReq(svc.url, "/context", {
      token: ctxNorthRevoke,
      body: { task: "MIDFLIGHT_REVOKE_CTX_PROBE North rollout client 3.2", project: "project:north", token_budget: 500 },
    });
    records.push({ host: "http", arm: "mid_request_withdrawal", endpoint: "/context", status: midCtxRes.status, ok: midCtxRes.json?.ok === true, leaked: midCtxRes.text.includes(northSentinel) });
    check("mid-request /context withdrawal triggered and denied", midFlightCtxTriggered && midCtxRes.status === 403 && midCtxRes.json?.code === "context_denied" && !midCtxRes.text.includes(northSentinel), {
      triggered: midFlightCtxTriggered, status: midCtxRes.status, body: midCtxRes.json,
    });

    const ollamaBeforeSubseq = ollamaProxy.getCount();
    const subCtxRes = await httpReq(svc.url, "/context", { token: ctxNorthRevoke, body: { task: "North rollout client 3.2", project: "project:north", token_budget: 500 } });
    records.push({ host: "http", arm: "subsequent_withdrawal", endpoint: "/context", status: subCtxRes.status, ok: subCtxRes.json?.ok === true, leaked: subCtxRes.text.includes(northSentinel) });
    check("subsequent /context denied with 0 embed calls", subCtxRes.status === 403 && ollamaProxy.getCount() === ollamaBeforeSubseq && !subCtxRes.text.includes(northSentinel), {
      status: subCtxRes.status, embedDelta: ollamaProxy.getCount() - ollamaBeforeSubseq,
    });

    const claudeCtxAfter = await runMcp("claudecode-mcp", claudeBundle, mcpEnvFor(ctxNorthRevoke, psgNorthRevoke), "subsequent_withdrawal", "runir_context", { task: "North rollout client 3.2", project: "project:north", token_budget: 500 }, [northSentinel]);
    check("subsequent claudecode MCP runir_context denied without restart", claudeCtxAfter.res.isError && claudeCtxAfter.res.rawText.startsWith("context_denied:") && !claudeCtxAfter.leaked, { rawText: claudeCtxAfter.res.rawText });

    // 4. Mid-request withdrawal WITHOUT restart or SIGHUP on /context/passage (chunk-only sentinel).
    armMidFlightPsg = true;
    const midPsgRes = await httpReq(svc.url, "/context/passage", {
      token: psgNorthRevoke,
      body: { project: "project:north", fact_id: northFactId, token_budget: 256 },
    });
    records.push({ host: "http", arm: "mid_request_withdrawal", endpoint: "/context/passage", status: midPsgRes.status, ok: midPsgRes.json?.ok === true, leaked: midPsgRes.text.includes(northSentinel) || midPsgRes.text.includes(northChunkSentinel) });
    check("mid-request /context/passage withdrawal triggered (no SIGHUP) and denied", midFlightPsgTriggered && midPsgRes.status === 403 && midPsgRes.json?.code === "passage_denied" && !midPsgRes.text.includes(northChunkSentinel), {
      triggered: midFlightPsgTriggered, status: midPsgRes.status, body: midPsgRes.json,
    });

    const framesBeforeSubseq = surrealClientFrames;
    const subPsgRes = await httpReq(svc.url, "/context/passage", { token: psgNorthRevoke, body: { project: "project:north", fact_id: northFactId, token_budget: 256 } });
    records.push({ host: "http", arm: "subsequent_withdrawal", endpoint: "/context/passage", status: subPsgRes.status, ok: subPsgRes.json?.ok === true, leaked: subPsgRes.text.includes(northChunkSentinel) });
    check("subsequent /context/passage denied with 0 DB queries", subPsgRes.status === 403 && surrealClientFrames === framesBeforeSubseq && !subPsgRes.text.includes(northChunkSentinel), {
      status: subPsgRes.status, surrealFramesDelta: surrealClientFrames - framesBeforeSubseq,
    });

    const claudeSrcAfter = await runMcp("claudecode-mcp", claudeBundle, mcpEnvFor(ctxNorthRevoke, psgNorthRevoke), "subsequent_withdrawal", "runir_source", { project: "project:north", fact_id: northFactId, token_budget: 256 }, [northSentinel, northChunkSentinel]);
    check("subsequent claudecode MCP runir_source denied without restart", claudeSrcAfter.res.isError && claudeSrcAfter.res.rawText.startsWith("source_denied:") && !claudeSrcAfter.leaked, { rawText: claudeSrcAfter.res.rawText });

    // 5. Unaffected independent grants continue to succeed on same running PID (HTTP + Codex MCP + South).
    const survCtxHttp = await httpReq(svc.url, "/context", { token: ctxNorthSurvive, body: { task: "North rollout client 3.2", project: "project:north", token_budget: 500 } });
    records.push({ host: "http", arm: "unaffected_grant", endpoint: "/context", status: survCtxHttp.status, ok: survCtxHttp.json?.ok === true, leaked: survCtxHttp.text.includes(southSentinel) });
    check("unaffected http /context north survivor", survCtxHttp.status === 200 && survCtxHttp.text.includes(northSentinel));

    const survPsgHttp = await httpReq(svc.url, "/context/passage", { token: psgNorthSurvive, body: { project: "project:north", fact_id: northFactId, token_budget: 256 } });
    records.push({ host: "http", arm: "unaffected_grant", endpoint: "/context/passage", status: survPsgHttp.status, ok: survPsgHttp.json?.ok === true, leaked: survPsgHttp.text.includes(southSentinel) });
    check("unaffected http /context/passage north survivor", survPsgHttp.status === 200 && survPsgHttp.json?.value?.status === "verified");

    const survSouthHttp = await httpReq(svc.url, "/context", { token: ctxSouth, body: { task: "South deployment receipt", project: "project:south", token_budget: 500 } });
    records.push({ host: "http", arm: "unaffected_grant", endpoint: "/context", status: survSouthHttp.status, ok: survSouthHttp.json?.ok === true, leaked: survSouthHttp.text.includes(northSentinel) });
    check("unaffected http /context south survivor", survSouthHttp.status === 200 && survSouthHttp.text.includes(southSentinel));

    const codexCtxSurv = await runMcp("codex-mcp", codexBundle, mcpEnvFor(ctxNorthSurvive, psgNorthSurvive), "unaffected_grant", "runir_context", { task: "North rollout client 3.2", project: "project:north", token_budget: 500 }, [southSentinel]);
    check("unaffected codex MCP runir_context survivor", codexCtxSurv.outcome.ok && codexCtxSurv.res.rawText.includes(northSentinel));

    const codexSrcSurv = await runMcp("codex-mcp", codexBundle, mcpEnvFor(ctxNorthSurvive, psgNorthSurvive), "unaffected_grant", "runir_source", { project: "project:north", fact_id: northFactId, token_budget: 256 }, [southSentinel]);
    check("unaffected codex MCP runir_source survivor", codexSrcSurv.outcome.ok && codexSrcSurv.res.parsed?.value?.status === "verified");

    // 6. Live fail-closed malformed reload & live independent passage rollback without restart.
    writeServiceEnv({ ctxGrants: [ctxRowsAll[1], ctxRowsAll[2]], rawPsgGrants: "{malformed" });
    const badPsgRes = await httpReq(svc.url, "/context/passage", { token: psgNorthSurvive, body: { project: "project:north", fact_id: northFactId, token_budget: 256 } });
    const badCtxRes = await httpReq(svc.url, "/context", { token: ctxNorthSurvive, body: { task: "North rollout", project: "project:north", token_budget: 500 } });
    records.push({ host: "http", arm: "fail_closed_reload", endpoint: "/context/passage", status: badPsgRes.status, ok: badPsgRes.json?.ok === true, leaked: badPsgRes.text.includes(northChunkSentinel) });
    records.push({ host: "http", arm: "fail_closed_reload", endpoint: "/context", status: badCtxRes.status, ok: badCtxRes.json?.ok === true, leaked: badCtxRes.text.includes(northSentinel) });
    check("malformed live reload fails closed (404)", badPsgRes.status === 404 && badCtxRes.status === 404);

    writeServiceEnv({ ctxEnabled: "1", ctxGrants: [ctxRowsAll[1], ctxRowsAll[2]], psgEnabled: "0", psgGrants: [psgRowsAll[1]] });
    const liveRbPsg = await httpReq(svc.url, "/context/passage", { token: psgNorthSurvive, body: { project: "project:north", fact_id: northFactId, token_budget: 256 } });
    const liveRbCtx = await httpReq(svc.url, "/context", { token: ctxNorthSurvive, body: { task: "North rollout client 3.2", project: "project:north", token_budget: 500 } });
    const liveRbMcpSrc = await runMcp("codex-mcp", codexBundle, mcpEnvFor(ctxNorthSurvive, psgNorthSurvive), "live_rollback", "runir_source", { project: "project:north", fact_id: northFactId, token_budget: 256 }, [northSentinel, northChunkSentinel]);
    records.push({ host: "http", arm: "live_rollback", endpoint: "/context/passage", status: liveRbPsg.status, ok: liveRbPsg.json?.ok === true, leaked: liveRbPsg.text.includes(northChunkSentinel) });
    records.push({ host: "http", arm: "unaffected_grant", endpoint: "/context", status: liveRbCtx.status, ok: liveRbCtx.json?.ok === true, leaked: liveRbCtx.text.includes(southSentinel) });
    check("live passage rollback disables passage (404/source_unavailable) while /context stays 200", liveRbPsg.status === 404 && liveRbMcpSrc.res.isError && liveRbMcpSrc.res.rawText.startsWith("source_unavailable:") && liveRbCtx.status === 200, { rawText: liveRbMcpSrc.res.rawText });

    // 7. Restart persistence & cold rollback verification.
    writeServiceEnv({ ctxEnabled: "1", ctxGrants: [ctxRowsAll[1], ctxRowsAll[2]], psgEnabled: "1", psgGrants: [psgRowsAll[1]] });
    await stopChild(svc.child);
    const svc2Port = await freePort();
    const svc2Log = join(outDir, "service-2.log");
    svc = await startService({ port: svc2Port, surrealUrl: surrealProxy.url, ollamaUrl: ollamaProxy.url, home, envFile, logPath: svc2Log });

    const rWithdrawnCtx = await httpReq(svc.url, "/context", { token: ctxNorthRevoke, body: { task: "North rollout", project: "project:north", token_budget: 500 } });
    const rWithdrawnPsg = await httpReq(svc.url, "/context/passage", { token: psgNorthRevoke, body: { project: "project:north", fact_id: northFactId, token_budget: 256 } });
    const rSurviveCtx = await httpReq(svc.url, "/context", { token: ctxNorthSurvive, body: { task: "North rollout client 3.2", project: "project:north", token_budget: 500 } });
    const rSurvivePsg = await httpReq(svc.url, "/context/passage", { token: psgNorthSurvive, body: { project: "project:north", fact_id: northFactId, token_budget: 256 } });
    records.push({ host: "http", arm: "restart_withdrawn", endpoint: "/context", status: rWithdrawnCtx.status, ok: rWithdrawnCtx.json?.ok === true, leaked: rWithdrawnCtx.text.includes(northSentinel) });
    records.push({ host: "http", arm: "restart_withdrawn", endpoint: "/context/passage", status: rWithdrawnPsg.status, ok: rWithdrawnPsg.json?.ok === true, leaked: rWithdrawnPsg.text.includes(northChunkSentinel) });
    records.push({ host: "http", arm: "restart_survivor", endpoint: "/context", status: rSurviveCtx.status, ok: rSurviveCtx.json?.ok === true, leaked: rSurviveCtx.text.includes(southSentinel) });
    records.push({ host: "http", arm: "restart_survivor", endpoint: "/context/passage", status: rSurvivePsg.status, ok: rSurvivePsg.json?.ok === true, leaked: rSurvivePsg.text.includes(southSentinel) });
    check("restart preserves withdrawn denial (403) and surviving grants (200)", rWithdrawnCtx.status === 403 && rWithdrawnPsg.status === 403 && rSurviveCtx.status === 200 && rSurvivePsg.status === 200);

    writeServiceEnv({ ctxEnabled: "0", ctxGrants: [ctxRowsAll[1]], psgEnabled: "0", psgGrants: [psgRowsAll[1]] });
    await stopChild(svc.child);
    const svc3Port = await freePort();
    const svc3Log = join(outDir, "service-3.log");
    svc = await startService({ port: svc3Port, surrealUrl: surrealProxy.url, ollamaUrl: ollamaProxy.url, home, envFile, logPath: svc3Log });

    const rbCtx = await httpReq(svc.url, "/context", { token: ctxNorthSurvive, body: { task: "North rollout", project: "project:north", token_budget: 500 } });
    const rbPsg = await httpReq(svc.url, "/context/passage", { token: psgNorthSurvive, body: { project: "project:north", fact_id: northFactId, token_budget: 256 } });
    const rbOwner = await httpReq(svc.url, `/memory/get/${northFactId}?userId=verify-owner`, { method: "GET", token: apiKey });
    records.push({ host: "http", arm: "restart_rollback", endpoint: "/context", status: rbCtx.status, ok: rbCtx.json?.ok === true, leaked: rbCtx.text.includes(northSentinel) });
    records.push({ host: "http", arm: "restart_rollback", endpoint: "/context/passage", status: rbPsg.status, ok: rbPsg.json?.ok === true, leaked: rbPsg.text.includes(northChunkSentinel) });
    records.push({ host: "http", arm: "owner_preserved", endpoint: "/memory/get", status: rbOwner.status, ok: rbOwner.status === 200, leaked: false });
    check("cold rollback disables both routes (404) while owner /memory/get stays 200", rbCtx.status === 404 && rbPsg.status === 404 && rbOwner.status === 200);

    // 8. Zero secret leakage in service logs or MCP stderr.
    const combinedLogs = [svc1Log, svc2Log, svc3Log].map((p) => readFileSync(p, "utf8")).join("\n") + "\n" + mcpStderrChunks.join("\n");
    const leakedSecrets = allSecrets.filter((sec) => combinedLogs.includes(sec));
    check("zero secret literals in logs", leakedSecrets.length === 0, { leakedCount: leakedSecrets.length });

    const summary = summarizeLiveRevocationMatrix(records);
    check("matrix summary clean", summary.ok, { violations: summary.violations });

    const report = {
      ok: true,
      passed: assertions.filter((a) => a.pass).length,
      total: assertions.length,
      midFlightCtxTriggered,
      midFlightPsgTriggered,
      summary,
      assertions,
    };
    writeFileSync(join(outDir, "report.json"), JSON.stringify(report, null, 2));
    console.log(JSON.stringify({ ok: report.ok, passed: report.passed, total: report.total, summary: report.summary }, null, 2));
  } finally {
    await stopChild(svc?.child);
    await surrealProxy?.close();
    await ollamaProxy?.close();
    await stopChild(surreal?.child);
    rmSync(home, { recursive: true, force: true });
  }
}

const isEntry = process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isEntry) {
  main().catch((err) => {
    console.error(err instanceof Error ? err.message : String(err));
    process.exit(1);
  });
}
