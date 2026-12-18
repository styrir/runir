#!/usr/bin/env node
// Isolated live HTTP, SurrealDB storage, raw SourceTurnSpool disk, cold-restart,
// and MCP plugin qualification for owner-only POST /memory/forget { sourceSessionId }.
// Uses ephemeral loopback ports, disposable temp HOME, persistent surrealkv:// in temp dir,
// local Ollama embeddings, and real runir-claudecode / runir-codex stdio MCP bundles.
// Never touches port 7700, port 39410, owner profiles, or paid inference.
// Writes sanitized JSON evidence under .styrir/runs/source-session-forget/<runId>/ (ignored).
import { spawn } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { closeSync, mkdirSync, mkdtempSync, openSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import net from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";

const ALLOW_ARMS = new Set([
  "pre_authorized_positive",
  "forget_owner_execute",
  "forget_idempotent_repeat",
  "post_erased_absent",
  "post_resend_suppressed",
  "post_survivor_intact",
  "restart_erased_absent",
  "restart_resend_suppressed",
  "restart_survivor_intact",
  "legacy_forget_restore",
]);

const DENY_ARMS = new Set([
  "pre_wrong_scope_negative",
  "forget_auth_denied",
  "forget_invalid_input",
  "post_erased_denied",
  "post_restore_refused",
  "restart_erased_denied",
  "restart_restore_refused",
]);

function bump(bucket, key, status) {
  if (!bucket[key]) bucket[key] = { total: 0, byStatus: {} };
  bucket[key].total += 1;
  const s = String(status);
  bucket[key].byStatus[s] = (bucket[key].byStatus[s] ?? 0) + 1;
}

/**
 * Pure qualification evaluator: separates authorized/survivor responses from
 * deliberate denial/erased responses, counts per host, arm, and endpoint, and
 * fails closed on empty records, unknown arms, unexpected allow/deny,
 * failed content assertions, or forbidden content leaks.
 */
export function evaluateSourceSessionForgetMatrix(records) {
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
    if (isAllow) {
      if (!rec.allowed || rec.status !== 200) {
        violations.push(`record[${idx}](${rec.host}/${rec.arm}/${rec.endpoint}):expected_allow_got_${rec.status}`);
      } else if (rec.contentValid === false) {
        violations.push(`record[${idx}](${rec.host}/${rec.arm}/${rec.endpoint}):content_assertion_failed`);
      }
    }
    if (isDeny && (rec.allowed || rec.status === 200)) {
      violations.push(`record[${idx}](${rec.host}/${rec.arm}/${rec.endpoint}):expected_deny_got_${rec.status}`);
    }
  }
  return { ok: violations.length === 0, totalRecords: records.length, counts, violations };
}

const ROOT = resolve(process.cwd());
const FORBIDDEN_PORTS = new Set([7700, 8000, 39410]);
const sha256 = (s) => createHash("sha256").update(s).digest("hex");
const randHex = (n = 32) => randomBytes(n).toString("hex");

function resolveOllamaUrl() {
  return process.env.OLLAMA_HOST ?? process.env.EMBEDDER_BASE_URL ?? "http://127.0.0.1:11434";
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

async function startSurreal(port, dbPath, logPath) {
  const fd = openSync(logPath, "a", 0o600);
  const child = spawn(
    "surreal",
    ["start", `surrealkv://${dbPath}`, "--bind", `127.0.0.1:${port}`, "--user", "root", "--pass", "root"],
    { stdio: ["ignore", fd, fd] },
  );
  closeSync(fd);
  const url = `http://127.0.0.1:${port}`;
  for (const deadline = Date.now() + 25_000; Date.now() < deadline && child.exitCode === null;) {
    const r = await fetch(`${url}/health`, { signal: AbortSignal.timeout(1000) }).catch(() => undefined);
    if (r?.ok) return { child, url };
    await delay(150);
  }
  child.kill("SIGKILL");
  throw new Error(`SurrealDB failed to start (see ${logPath})`);
}

async function surrealSql(surrealUrl, sql, ns = "ssf_qual", db = "main") {
  const res = await fetch(`${surrealUrl}/sql`, {
    method: "POST",
    signal: AbortSignal.timeout(15_000),
    headers: {
      Accept: "application/json",
      Authorization: `Basic ${Buffer.from("root:root").toString("base64")}`,
      "surreal-ns": ns,
      "surreal-db": db,
    },
    body: sql,
  });
  const text = await res.text();
  if (!res.ok) throw new Error(`Surreal SQL failed (${res.status}): ${text.slice(0, 300)}`);
  const parsed = JSON.parse(text);
  for (const [idx, stmt] of parsed.entries()) {
    if (stmt?.status && stmt.status !== "OK") {
      throw new Error(`Surreal SQL statement[${idx}] failed: ${stmt.status} ${JSON.stringify(stmt.result ?? stmt.detail ?? "").slice(0, 300)}`);
    }
  }
  return parsed;
}

async function startService({ port, surrealUrl, ollamaUrl, home, spoolDir, envFile, logPath }) {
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
      SURREAL_NS: "ssf_qual",
      SURREAL_DB: "main",
      OLLAMA_HOST: ollamaUrl,
      EMBEDDER_BASE_URL: ollamaUrl,
      RUNIR_TEST_MODE: "1",
      RUNIR_RECALL_RELEVANCE_FLOOR: "0.55",
      RUNIR_SOURCE_STORE: "on",
      RUNIR_SOURCE_RECALL: "on",
      RUNIR_LLM_BASE_URL: "http://127.0.0.1:9",
      RUNIR_SOURCE_SPOOL_DIR: spoolDir,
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
  let tail = "";
  try { tail = readFileSync(logPath, "utf8").split(/\r?\n/).slice(-20).join("\n"); } catch { /* ignore */ }
  throw new Error(`Service failed to become ready (exitCode=${child.exitCode}):\n${tail}`);
}

async function stopChild(child) {
  if (!child || child.exitCode !== null) return;
  child.kill("SIGTERM");
  for (let i = 0; i < 40 && child.exitCode === null; i++) await delay(150);
  if (child.exitCode === null) child.kill("SIGKILL");
}

async function httpReq(baseUrl, path, { method = "POST", token, body, rawBody, headers = {} } = {}) {
  const payload = rawBody !== undefined ? rawBody : body !== undefined ? JSON.stringify(body) : undefined;
  const res = await fetch(`${baseUrl}${path}`, {
    method,
    signal: AbortSignal.timeout(30_000),
    headers: {
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      ...(payload !== undefined ? { "Content-Type": "application/json" } : {}),
      ...headers,
    },
    ...(payload !== undefined ? { body: payload } : {}),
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
    params: { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "ssf-qual", version: "1.0" } },
  });
  send({ jsonrpc: "2.0", method: "notifications/initialized", params: {} });
  send({
    jsonrpc: "2.0",
    id: 2,
    method: "tools/call",
    params: { name: toolName, arguments: args },
  });
  child.stdin.end();
  await new Promise((ok) => child.once("close", ok));
  const messages = out.split(/\r?\n/).filter(Boolean).map((line) => {
    try { return JSON.parse(line); } catch { return null; }
  }).filter(Boolean);
  const reply = messages.find((m) => m.id === 2);
  const contentText = reply?.result?.content?.map((c) => c.text ?? "").join("\n") ?? "";
  let parsed = null;
  try { parsed = JSON.parse(contentText); } catch { /* plain text */ }
  const denied = Boolean(reply?.result?.isError || reply?.error || parsed?.ok === false);
  return { isError: denied, text: contentText, parsed, stderr: err };
}

function scanSpool(spoolDir, markers) {
  const files = readdirSync(spoolDir).sort();
  const journalPath = join(spoolDir, "turns.jsonl");
  const raw = readFileSync(journalPath, "utf8");
  const lines = raw.split(/\r?\n/).filter(Boolean);
  const ops = {};
  for (const line of lines) {
    try {
      const parsed = JSON.parse(line);
      ops[parsed.op] = (ops[parsed.op] ?? 0) + 1;
    } catch { /* ignore */ }
  }
  const present = {};
  for (const [k, v] of Object.entries(markers)) {
    present[k] = raw.includes(v);
  }
  return { files, bytes: Buffer.byteLength(raw, "utf8"), lineCount: lines.length, ops, present };
}

async function queryCounts(surrealUrl, targetTurnIds = [], targetFactIds = []) {
  const quoteList = (ids) => ids.map((id) => `'${String(id).replace(/'/g, "")}'`).join(", ");
  const chunkQuery = targetTurnIds.length
    ? `SELECT count() AS n FROM session_turn_chunk WHERE user_id = 'verify-owner' AND turn_id IN [${quoteList(targetTurnIds)}] GROUP ALL;`
    : "SELECT count() AS n FROM session_turn_chunk WHERE user_id = 'verify-owner' AND turn_id IN (SELECT VALUE record::id(id) FROM session_turn WHERE user_id = 'verify-owner' AND session_id = 'project:north::sess-shared') GROUP ALL;";
  const evidenceQuery = targetTurnIds.length
    ? `SELECT count() AS n FROM source_turn_evidence WHERE user_id = 'verify-owner' AND turn_id IN [${quoteList(targetTurnIds)}] GROUP ALL;`
    : "SELECT count() AS n FROM source_turn_evidence WHERE user_id = 'verify-owner' AND turn_id IN (SELECT VALUE record::id(id) FROM session_turn WHERE user_id = 'verify-owner' AND session_id = 'project:north::sess-shared') GROUP ALL;";
  const targetSemioteQuery = targetFactIds.length
    ? `SELECT count() AS n FROM semiote WHERE user_id = 'verify-owner' AND record::id(id) IN [${quoteList(targetFactIds)}] GROUP ALL;`
    : "SELECT count() AS n FROM semiote WHERE user_id = 'verify-owner' AND (string::contains(payload.l2, 'cobalt-relay-9182') OR string::contains(payload.l2, 'sole-supported-summary-9184')) GROUP ALL;";
  const res = await surrealSql(
    surrealUrl,
    [
      "SELECT count() AS n FROM session_turn WHERE user_id = 'verify-owner' AND session_id = 'project:north::sess-shared' GROUP ALL;",
      chunkQuery,
      evidenceQuery,
      "SELECT count() AS n FROM session_turn WHERE user_id = 'verify-owner' AND session_id = 'project:north::sess-keep' GROUP ALL;",
      "SELECT count() AS n FROM session_turn WHERE user_id = 'verify-owner' AND session_id = 'project:north::sess-shared-2' GROUP ALL;",
      "SELECT count() AS n FROM session_turn WHERE user_id = 'verify-owner' AND session_id = 'project:south::sess-shared' GROUP ALL;",
      "SELECT count() AS n FROM session_turn WHERE user_id = 'verify-other-user' AND session_id = 'project:north::sess-shared' GROUP ALL;",
      "SELECT count() AS n FROM session_turn_chunk WHERE string::contains(content, 'NORTH_TARGET_TURN_ALPHA_9182') OR string::contains(content, 'NORTH_TARGET_REPLY_BETA_9183') GROUP ALL;",
      targetSemioteQuery,
      "SELECT count() AS n FROM semiote WHERE user_id = 'verify-owner' AND (string::contains(payload.l2, 'cobalt-relay-9182') OR string::contains(payload.l2, 'sole-supported-summary-9184')) GROUP ALL;",
    ].join("\n"),
  );
  const n = (idx) => res[idx]?.result?.[0]?.n ?? 0;
  return {
    northTargetTurns: n(0),
    northTargetChunks: n(1),
    northTargetEvidence: n(2),
    northKeepTurns: n(3),
    northPrefixTurns: n(4),
    southNeighborTurns: n(5),
    otherUserTurns: n(6),
    leakedTargetChunkContent: n(7),
    targetSemioteRowsById: n(8),
    targetSemioteRowsByText: n(9),
  };
}

async function main() {
  const workDir = mkdtempSync(join(tmpdir(), "runir-ssf-qual-"));
  const home = join(workDir, "home");
  const spoolDir = join(home, "spool");
  const dbPath = join(workDir, "surreal.db");
  const envFile = join(workDir, "service.env");
  const surrealLog = join(workDir, "surreal.log");
  const serviceLog = join(workDir, "service.log");
  mkdirSync(spoolDir, { recursive: true });

  const ownerKey = `owner_${randHex(24)}`;
  const hmacKey = `hmac_${randHex(24)}`;
  const northCtxTok = `rctx_${randHex(32)}`;
  const southCtxTok = `rctx_${randHex(32)}`;
  const northPsgTok = `rpsg_${randHex(32)}`;
  const southPsgTok = `rpsg_${randHex(32)}`;
  const hookTok = `rhk_${randHex(32)}`;
  const storeTok = `rst_${randHex(32)}`;
  const allSecrets = [ownerKey, hmacKey, northCtxTok, southCtxTok, northPsgTok, southPsgTok, hookTok, storeTok];

  const expiresAtMs = Date.now() + 3_600_000;
  const ctxGrants = [
    { tokenSha256: sha256(northCtxTok), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", expiresAtMs },
    { tokenSha256: sha256(southCtxTok), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:south", expiresAtMs },
  ];
  const psgGrants = [
    { tokenSha256: sha256(northPsgTok), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", expiresAtMs },
    { tokenSha256: sha256(southPsgTok), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:south", expiresAtMs },
  ];
  const scopedGrants = [
    { tokenSha256: sha256(hookTok), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", operations: ["hook:recall", "hook:capture"], expiresAtMs },
    { tokenSha256: sha256(storeTok), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", operations: ["memory:store"], expiresAtMs },
  ];

  writeFileSync(
    envFile,
    [
      `RUNIR_API_KEY=${ownerKey}`,
      `RUNIR_REQUIRE_API_KEY=1`,
      `RUNIR_SOURCE_HMAC_KEY=${hmacKey}`,
      `RUNIR_CONTEXT_ENABLED=1`,
      `RUNIR_CONTEXT_GRANTS='${JSON.stringify(ctxGrants)}'`,
      `RUNIR_PASSAGE_ENABLED=1`,
      `RUNIR_PASSAGE_GRANTS='${JSON.stringify(psgGrants)}'`,
      `RUNIR_SCOPED_AUTH_ENABLED=1`,
      `RUNIR_SCOPED_GRANTS='${JSON.stringify(scopedGrants)}'`,
    ].join("\n") + "\n",
    { mode: 0o600 },
  );

  const MARKERS = {
    northTargetUser: "NORTH_TARGET_TURN_ALPHA_9182",
    northTargetAsst: "NORTH_TARGET_REPLY_BETA_9183",
    northTargetFact: "cobalt-relay-9182",
    soleDerivedFact: "sole-supported-summary-9184",
    dualDerivedFact: "dual-supported-summary-9185",
    northKeep: "NORTH_KEEP_TURN_DELTA_7741",
    northPrefix: "NORTH_PREFIX_SIBLING_EPSILON_5531",
    southNeighbor: "SOUTH_NEIGHBOR_TURN_GAMMA_8821",
    otherUser: "OTHER_USER_TURN_ZETA_3319",
  };
  const FORBIDDEN_AFTER_FORGET = [MARKERS.northTargetUser, MARKERS.northTargetAsst, MARKERS.northTargetFact, MARKERS.soleDerivedFact];
  const hasForbidden = (text) => FORBIDDEN_AFTER_FORGET.some((m) => String(text ?? "").includes(m));

  const targetCaptureSpec = {
    userId: "verify-owner",
    sessionId: "project:north::sess-shared",
    projectId: "north",
    path: "/tmp/north",
    userText: `Remember ${MARKERS.northTargetUser}: North target deployment uses ${MARKERS.northTargetFact} on port 6411.`,
    asstText: `Recorded ${MARKERS.northTargetAsst} for ${MARKERS.northTargetFact}.`,
    factText: `North target deployment uses ${MARKERS.northTargetFact} on port 6411.`,
  };

  const buildCaptureBody = ({ userId, sessionId, projectId, path, userText, asstText, factText }) => ({
    userId,
    sessionId,
    projectId,
    path,
    client: "claudecode",
    messages: [
      { role: "user", content: userText },
      { role: "assistant", content: asstText },
    ],
    captureFixtureFacts: [
      { l2: factText, category: "cases", tier: "working", confidence: 0.95, source_turn_index: 0 },
    ],
  });

  const ollamaUrl = resolveOllamaUrl();
  const records = [];
  const mcpStderrChunks = [];
  let surreal = null;
  let svc = null;

  const claudeBundle = join(ROOT, "plugins/runir-claudecode/mcp/runir-mcp.mjs");
  const codexBundle = join(ROOT, "plugins/runir-codex/mcp/runir-mcp.mjs");

  const captureSession = async (baseUrl, spec) => {
    const res = await httpReq(baseUrl, "/hooks/capture", {
      token: ownerKey,
      body: buildCaptureBody(spec),
    });
    if (res.status !== 200 || !(res.json?.factsFound >= 1)) {
      throw new Error(`Capture failed for ${spec.userId}/${spec.sessionId}: status=${res.status} body=${res.text.slice(0, 300)}`);
    }
    return res.json;
  };

  try {
    const surrealPort = await freePort();
    surreal = await startSurreal(surrealPort, dbPath, surrealLog);
    let svcPort = await freePort();
    svc = await startService({ port: svcPort, surrealUrl: surreal.url, ollamaUrl, home, spoolDir, envFile, logPath: serviceLog });

    // Seed synthetic paired sessions: North target, North keep, North prefix-similar, South same-name, Other-user same-name.
    const capTarget = await captureSession(svc.url, targetCaptureSpec);
    const capKeep = await captureSession(svc.url, {
      userId: "verify-owner",
      sessionId: "project:north::sess-keep",
      projectId: "north",
      path: "/tmp/north",
      userText: `Remember ${MARKERS.northKeep}: North keep backup uses amber-vault-7741 on port 6422.`,
      asstText: `Recorded ${MARKERS.northKeep} backup rule.`,
      factText: `North keep backup uses amber-vault-7741 on port 6422.`,
    });
    const capPrefix = await captureSession(svc.url, {
      userId: "verify-owner",
      sessionId: "project:north::sess-shared-2",
      projectId: "north",
      path: "/tmp/north",
      userText: `Remember ${MARKERS.northPrefix}: North prefix sibling uses quartz-bridge-5531 on port 6433.`,
      asstText: `Recorded ${MARKERS.northPrefix} sibling rule.`,
      factText: `North prefix sibling uses quartz-bridge-5531 on port 6433.`,
    });
    const capSouth = await captureSession(svc.url, {
      userId: "verify-owner",
      sessionId: "project:south::sess-shared",
      projectId: "south",
      path: "/tmp/south",
      userText: `Remember ${MARKERS.southNeighbor}: South neighbor pipeline uses cedar-canal-8821 on port 6444.`,
      asstText: `Recorded ${MARKERS.southNeighbor} pipeline rule.`,
      factText: `South neighbor pipeline uses cedar-canal-8821 on port 6444.`,
    });
    const capOtherUser = await captureSession(svc.url, {
      userId: "verify-other-user",
      sessionId: "project:north::sess-shared",
      projectId: "north",
      path: "/tmp/north",
      userText: `Remember ${MARKERS.otherUser}: Other user workstation uses birch-loom-3319 on port 6455.`,
      asstText: `Recorded ${MARKERS.otherUser} workstation rule.`,
      factText: `Other user workstation uses birch-loom-3319 on port 6455.`,
    });

    // Wait briefly so spool drains all 5 sessions into SurrealDB before checking pre-controls.
    for (let i = 0; i < 30; i++) {
      const c = await queryCounts(surreal.url);
      if (c.northTargetTurns >= 2 && c.northKeepTurns >= 2 && c.northPrefixTurns >= 2 && c.southNeighborTurns >= 2 && c.otherUserTurns >= 2) {
        break;
      }
      await delay(250);
    }

    const factLookup = await surrealSql(
      surreal.url,
      [
        `SELECT record::id(id) AS id FROM semiote WHERE user_id = 'verify-owner' AND string::contains(payload.l2, '${MARKERS.northTargetFact}') LIMIT 1;`,
        "SELECT record::id(id) AS id FROM semiote WHERE user_id = 'verify-owner' AND string::contains(payload.l2, 'amber-vault-7741') LIMIT 1;",
        "SELECT record::id(id) AS id FROM semiote WHERE user_id = 'verify-owner' AND string::contains(payload.l2, 'quartz-bridge-5531') LIMIT 1;",
        "SELECT record::id(id) AS id FROM semiote WHERE user_id = 'verify-owner' AND string::contains(payload.l2, 'cedar-canal-8821') LIMIT 1;",
        "SELECT record::id(id) AS id FROM semiote WHERE user_id = 'verify-other-user' AND string::contains(payload.l2, 'birch-loom-3319') LIMIT 1;",
      ].join("\n"),
    );
    const northTargetFactId = factLookup[0]?.result?.[0]?.id;
    const northKeepFactId = factLookup[1]?.result?.[0]?.id;
    const northPrefixFactId = factLookup[2]?.result?.[0]?.id;
    const southFactId = factLookup[3]?.result?.[0]?.id;
    const otherUserFactId = factLookup[4]?.result?.[0]?.id;
    if (!northTargetFactId || !northKeepFactId || !northPrefixFactId || !southFactId || !otherUserFactId) {
      throw new Error(`Missing seeded fact IDs: ${JSON.stringify({ northTargetFactId, northKeepFactId, northPrefixFactId, southFactId, otherUserFactId })}`);
    }

    // Seed sole-supported derived fact, dual-supported derived fact, and legacy forget/restore control fact.
    const soleRes = await httpReq(svc.url, "/memory/store", {
      token: ownerKey,
      body: {
        userId: "verify-owner",
        projectId: "north",
        path: "/tmp/north",
        text: `North ${MARKERS.soleDerivedFact} derived solely from ${MARKERS.northTargetFact}.`,
      },
    });
    const dualRes = await httpReq(svc.url, "/memory/store", {
      token: ownerKey,
      body: {
        userId: "verify-owner",
        projectId: "north",
        path: "/tmp/north",
        text: `North ${MARKERS.dualDerivedFact} supported by amber-vault-7741 and secondary notes.`,
      },
    });
    const legacyRes = await httpReq(svc.url, "/memory/store", {
      token: ownerKey,
      body: {
        userId: "verify-owner",
        projectId: "north",
        path: "/tmp/north",
        text: "Legacy soft-forget restore control uses willow-anchor-6601.",
      },
    });
    const soleDerivedFactId = soleRes.json?.id;
    const dualDerivedFactId = dualRes.json?.id;
    const legacyControlFactId = legacyRes.json?.id;
    if (!soleDerivedFactId || !dualDerivedFactId || !legacyControlFactId) {
      throw new Error("Failed to seed derived/legacy control facts");
    }

    await surrealSql(
      surreal.url,
      [
        `RELATE semiote:\`${soleDerivedFactId}\`->semiote_relations->semiote:\`${northTargetFactId}\` SET kind = 'derived_from', user_id = 'verify-owner', scope = 'user', created_at = time::now(), updated_at = time::now();`,
        `RELATE semiote:\`${dualDerivedFactId}\`->semiote_relations->semiote:\`${northTargetFactId}\` SET kind = 'derived_from', user_id = 'verify-owner', scope = 'user', created_at = time::now(), updated_at = time::now();`,
        `RELATE semiote:\`${dualDerivedFactId}\`->semiote_relations->semiote:\`${northKeepFactId}\` SET kind = 'derived_from', user_id = 'verify-owner', scope = 'user', created_at = time::now(), updated_at = time::now();`,
      ].join("\n"),
    );

    const targetTurnRows = await surrealSql(
      surreal.url,
      "SELECT record::id(id) AS id, content_hmac, key_fingerprint FROM session_turn WHERE user_id = 'verify-owner' AND session_id = 'project:north::sess-shared';",
    );
    const targetTurnRecords = (targetTurnRows[0]?.result ?? []).filter((row) => typeof row?.id === "string" && row.id.length > 0);
    const targetTurnIds = targetTurnRecords.map((row) => row.id);
    if (targetTurnIds.length < 2) {
      throw new Error(`Expected >= 2 target turn IDs, got ${JSON.stringify(targetTurnIds)}`);
    }

    // Seed an explicit source_turn_evidence link on targetTurnIds[0] so evidence deletion is proven non-zero -> zero.
    const firstTurn = targetTurnRecords[0];
    await surrealSql(
      surreal.url,
      `UPSERT source_turn_evidence:qual_ev_1 CONTENT {
        user_id: 'verify-owner',
        fact_id: '${northTargetFactId}',
        turn_id: '${firstTurn.id}',
        scope: 'user',
        content_hmac: '${firstTurn.content_hmac}',
        key_fingerprint: '${firstTurn.key_fingerprint}',
        link_state: 'linked',
        non_equivalent: false
      };`,
    );

    const targetFactIds = [northTargetFactId, soleDerivedFactId];
    const preDb = await queryCounts(surreal.url, targetTurnIds, targetFactIds);
    const preSpool = scanSpool(spoolDir, MARKERS);
    if (preDb.northTargetTurns < 2 || preDb.northTargetChunks < 2 || preDb.northTargetEvidence < 1 || preDb.targetSemioteRowsById !== 2 || !preSpool.present.northTargetUser) {
      throw new Error(`Pre-condition failed: db=${JSON.stringify(preDb)} spool=${JSON.stringify(preSpool)}`);
    }

    const mcpEnvFor = (currentUrl, ctxTok, psgTok) => ({
      HOME: home,
      RUNIR_ENV_FILE: "",
      RUNIR_MCP_CONTEXT_ENABLED: "1",
      RUNIR_CONTEXT_BASE: currentUrl,
      RUNIR_CONTEXT_TOKEN: ctxTok,
      RUNIR_MCP_SOURCE_ENABLED: "1",
      RUNIR_SOURCE_BASE: currentUrl,
      RUNIR_SOURCE_TOKEN: psgTok,
    });

    // === Stage 1: Pre-forget positive controls & wrong-scope negative controls ===
    const preCtxNorth = await httpReq(svc.url, "/context", {
      token: northCtxTok,
      body: { task: MARKERS.northTargetFact, project: "project:north", token_budget: 500 },
    });
    records.push({
      host: "http",
      arm: "pre_authorized_positive",
      endpoint: "/context",
      status: preCtxNorth.status,
      allowed: preCtxNorth.status === 200 && preCtxNorth.json?.ok === true,
      contentValid: preCtxNorth.text.includes(MARKERS.northTargetFact),
      leaked: false,
    });

    const prePsgNorth = await httpReq(svc.url, "/context/passage", {
      token: northPsgTok,
      body: { project: "project:north", fact_id: northTargetFactId, token_budget: 256 },
    });
    records.push({
      host: "http",
      arm: "pre_authorized_positive",
      endpoint: "/context/passage",
      status: prePsgNorth.status,
      allowed: prePsgNorth.status === 200,
      contentValid: prePsgNorth.json?.value?.status === "verified" && prePsgNorth.text.includes(MARKERS.northTargetUser),
      leaked: false,
    });

    const prePsgWrongScope = await httpReq(svc.url, "/context/passage", {
      token: southPsgTok,
      body: { project: "project:south", fact_id: northTargetFactId, token_budget: 256 },
    });
    records.push({
      host: "http",
      arm: "pre_wrong_scope_negative",
      endpoint: "/context/passage",
      status: prePsgWrongScope.status,
      allowed: prePsgWrongScope.status === 200,
      leaked: hasForbidden(prePsgWrongScope.text),
    });

    const preRecall = await httpReq(svc.url, "/hooks/recall", {
      token: ownerKey,
      body: { userId: "verify-owner", prompt: MARKERS.northTargetFact, projectKey: "project:north", path: "/tmp/north" },
    });
    records.push({
      host: "http",
      arm: "pre_authorized_positive",
      endpoint: "/hooks/recall",
      status: preRecall.status,
      allowed: preRecall.status === 200,
      contentValid: preRecall.text.includes(MARKERS.northTargetFact),
      leaked: false,
    });

    const preGet = await httpReq(svc.url, `/memory/get/${northTargetFactId}?userId=verify-owner`, {
      method: "GET",
      token: ownerKey,
    });
    records.push({
      host: "http",
      arm: "pre_authorized_positive",
      endpoint: "/memory/get",
      status: preGet.status,
      allowed: preGet.status === 200,
      contentValid: preGet.text.includes(MARKERS.northTargetFact),
      leaked: false,
    });

    for (const [hostName, bundle] of [["claudecode-mcp", claudeBundle], ["codex-mcp", codexBundle]]) {
      const mcpNorthEnv = mcpEnvFor(svc.url, northCtxTok, northPsgTok);
      const mcpSouthEnv = mcpEnvFor(svc.url, southCtxTok, southPsgTok);
      const ctxOk = await callMcpTool(bundle, mcpNorthEnv, "runir_context", { task: MARKERS.northTargetFact, project: "project:north", token_budget: 500 });
      mcpStderrChunks.push(ctxOk.stderr);
      records.push({
        host: hostName,
        arm: "pre_authorized_positive",
        endpoint: "runir_context",
        status: ctxOk.isError ? 500 : 200,
        allowed: !ctxOk.isError,
        contentValid: ctxOk.text.includes(MARKERS.northTargetFact),
        leaked: false,
      });
      const psgOk = await callMcpTool(bundle, mcpNorthEnv, "runir_source", { project: "project:north", fact_id: northTargetFactId, token_budget: 256 });
      mcpStderrChunks.push(psgOk.stderr);
      records.push({
        host: hostName,
        arm: "pre_authorized_positive",
        endpoint: "runir_source",
        status: psgOk.isError ? 500 : 200,
        allowed: !psgOk.isError,
        contentValid: psgOk.parsed?.value?.status === "verified" && psgOk.text.includes(MARKERS.northTargetUser),
        leaked: false,
      });
      const psgDeny = await callMcpTool(bundle, mcpSouthEnv, "runir_source", { project: "project:south", fact_id: northTargetFactId, token_budget: 256 });
      mcpStderrChunks.push(psgDeny.stderr);
      records.push({
        host: hostName,
        arm: "pre_wrong_scope_negative",
        endpoint: "runir_source",
        status: psgDeny.isError ? 403 : 200,
        allowed: !psgDeny.isError,
        leaked: hasForbidden(psgDeny.text),
      });
    }

    // === Stage 2: Wrong-scope / unauth / invalid input denials on POST /memory/forget ===
    for (const [label, tok, expectedStatus] of [
      ["rhk", hookTok, 403],
      ["rst", storeTok, 403],
      ["rctx", northCtxTok, 401],
      ["rpsg", northPsgTok, 401],
      ["unauth", null, 401],
    ]) {
      const r = await httpReq(svc.url, "/memory/forget", {
        token: tok ?? undefined,
        body: { userId: "verify-owner", sourceSessionId: "project:north::sess-shared" },
      });
      records.push({
        host: "http",
        arm: "forget_auth_denied",
        endpoint: `/memory/forget(${label})`,
        status: r.status,
        allowed: r.status === 200,
        leaked: hasForbidden(r.text),
      });
      if (r.status !== expectedStatus) {
        throw new Error(`Expected ${expectedStatus} for ${label} on /memory/forget, got ${r.status}`);
      }
    }

    for (const [label, opts] of [
      ["bad_json", { rawBody: "{not-json" }],
      ["empty_session", { body: { userId: "verify-owner", sourceSessionId: "" } }],
      ["leading_space", { body: { userId: "verify-owner", sourceSessionId: " project:north::sess-shared" } }],
      ["control_char", { body: { userId: "verify-owner", sourceSessionId: "project:north::sess-shared\n" } }],
      ["ambiguous_selector", { body: { userId: "verify-owner", sourceSessionId: "project:north::sess-shared", memoryId: northTargetFactId } }],
      ["hard_delete_false", { body: { userId: "verify-owner", sourceSessionId: "project:north::sess-shared", hardDelete: false } }],
    ]) {
      const r = await httpReq(svc.url, "/memory/forget", { token: ownerKey, ...opts });
      records.push({
        host: "http",
        arm: "forget_invalid_input",
        endpoint: `/memory/forget(${label})`,
        status: r.status,
        allowed: r.status === 200,
        leaked: false,
      });
      if (r.status !== 400) {
        throw new Error(`Expected 400 for ${label} on /memory/forget, got ${r.status}`);
      }
    }

    const postRejectDb = await queryCounts(surreal.url, targetTurnIds, targetFactIds);
    const postRejectSpool = scanSpool(spoolDir, MARKERS);
    if (postRejectDb.northTargetTurns !== preDb.northTargetTurns || !postRejectSpool.present.northTargetUser) {
      throw new Error("Rejected /memory/forget calls mutated storage or spool");
    }

    // === Stage 3: Owner POST /memory/forget { sourceSessionId } ===
    const forgetRes = await httpReq(svc.url, "/memory/forget", {
      token: ownerKey,
      body: { userId: "verify-owner", sourceSessionId: "project:north::sess-shared" },
    });
    const suppressedSet = new Set(forgetRes.json?.suppressedFacts ?? []);
    const forgetContentValid = forgetRes.cacheControl === "no-store"
      && forgetRes.json?.success === true
      && forgetRes.json?.sourceSessionId === "project:north::sess-shared"
      && (forgetRes.json?.forgottenTurns ?? 0) >= 2
      && suppressedSet.has(northTargetFactId)
      && suppressedSet.has(soleDerivedFactId)
      && !suppressedSet.has(dualDerivedFactId)
      && !suppressedSet.has(northKeepFactId)
      && !suppressedSet.has(northPrefixFactId)
      && !suppressedSet.has(southFactId)
      && !suppressedSet.has(otherUserFactId);
    records.push({
      host: "http",
      arm: "forget_owner_execute",
      endpoint: "/memory/forget",
      status: forgetRes.status,
      allowed: forgetRes.status === 200,
      contentValid: forgetContentValid,
      leaked: false,
    });

    // Idempotent repeat
    const repeatForgetRes = await httpReq(svc.url, "/memory/forget", {
      token: ownerKey,
      body: { userId: "verify-owner", sourceSessionId: "project:north::sess-shared" },
    });
    records.push({
      host: "http",
      arm: "forget_idempotent_repeat",
      endpoint: "/memory/forget",
      status: repeatForgetRes.status,
      allowed: repeatForgetRes.status === 200,
      contentValid: repeatForgetRes.json?.forgottenTurns === 0
        && Array.isArray(repeatForgetRes.json?.suppressedFacts)
        && repeatForgetRes.json.suppressedFacts.length === 0,
      leaked: false,
    });

    const survivorPassageCases = [
      { token: northPsgTok, project: "project:north", factId: northKeepFactId, marker: MARKERS.northKeep },
      { token: northPsgTok, project: "project:north", factId: northPrefixFactId, marker: MARKERS.northPrefix },
      { token: southPsgTok, project: "project:south", factId: southFactId, marker: MARKERS.southNeighbor },
    ];

    const verifyPostState = async (stagePrefix, currentUrl) => {
      const dbCounts = await queryCounts(surreal.url, targetTurnIds, targetFactIds);
      const spoolState = scanSpool(spoolDir, MARKERS);

      // Recall must not return target or sole-derived fact (checks live overlay eviction pre-restart too!).
      const recallTarget = await httpReq(currentUrl, "/hooks/recall", {
        token: ownerKey,
        body: { userId: "verify-owner", prompt: MARKERS.northTargetFact, projectKey: "project:north", path: "/tmp/north" },
      });
      records.push({
        host: "http",
        arm: `${stagePrefix}_erased_absent`,
        endpoint: "/hooks/recall",
        status: recallTarget.status,
        allowed: recallTarget.status === 200,
        contentValid: !hasForbidden(recallTarget.text),
        leaked: hasForbidden(recallTarget.text),
      });

      // POST /memory/search with includeInactive: true must return zero forgotten or sole-derived facts.
      const searchInactive = await httpReq(currentUrl, "/memory/search", {
        token: ownerKey,
        body: { userId: "verify-owner", query: `${MARKERS.northTargetFact} ${MARKERS.soleDerivedFact}`, limit: 10, includeInactive: true },
      });
      records.push({
        host: "http",
        arm: `${stagePrefix}_erased_absent`,
        endpoint: "/memory/search(includeInactive)",
        status: searchInactive.status,
        allowed: searchInactive.status === 200,
        contentValid: !hasForbidden(searchInactive.text),
        leaked: hasForbidden(searchInactive.text),
      });

      // /context must not return target or sole-derived fact, while survivors remain readable.
      const ctxErased = await httpReq(currentUrl, "/context", {
        token: northCtxTok,
        body: { task: `${MARKERS.northTargetFact} ${MARKERS.soleDerivedFact}`, project: "project:north", token_budget: 500 },
      });
      records.push({
        host: "http",
        arm: `${stagePrefix}_erased_absent`,
        endpoint: "/context",
        status: ctxErased.status,
        allowed: ctxErased.status === 200 && ctxErased.json?.ok === true,
        contentValid: !hasForbidden(ctxErased.text),
        leaked: hasForbidden(ctxErased.text),
      });

      const ctxKeep = await httpReq(currentUrl, "/context", {
        token: northCtxTok,
        body: { task: `amber-vault-7741 ${MARKERS.dualDerivedFact}`, project: "project:north", token_budget: 500 },
      });
      records.push({
        host: "http",
        arm: `${stagePrefix}_survivor_intact`,
        endpoint: "/context",
        status: ctxKeep.status,
        allowed: ctxKeep.status === 200 && ctxKeep.json?.ok === true,
        contentValid: ctxKeep.text.includes("amber-vault-7741") && !hasForbidden(ctxKeep.text),
        leaked: hasForbidden(ctxKeep.text),
      });

      // /context/passage must deny prior target & sole-derived fact_ids and still verify survivors.
      for (const deniedId of targetFactIds) {
        const psgDenied = await httpReq(currentUrl, "/context/passage", {
          token: northPsgTok,
          body: { project: "project:north", fact_id: deniedId, token_budget: 256 },
        });
        records.push({
          host: "http",
          arm: `${stagePrefix}_erased_denied`,
          endpoint: "/context/passage",
          status: psgDenied.status,
          allowed: psgDenied.status === 200,
          leaked: hasForbidden(psgDenied.text),
        });
      }

      for (const survivor of survivorPassageCases) {
        const psg = await httpReq(currentUrl, "/context/passage", {
          token: survivor.token,
          body: { project: survivor.project, fact_id: survivor.factId, token_budget: 256 },
        });
        records.push({
          host: "http",
          arm: `${stagePrefix}_survivor_intact`,
          endpoint: "/context/passage",
          status: psg.status,
          allowed: psg.status === 200,
          contentValid: psg.json?.value?.status === "verified" && psg.text.includes(survivor.marker) && !hasForbidden(psg.text),
          leaked: hasForbidden(psg.text),
        });
      }

      // GET /memory/get/:id & GET /memory/lineage/:id: 404 on erased/sole-derived; 200 on survivors.
      for (const goneId of targetFactIds) {
        const g = await httpReq(currentUrl, `/memory/get/${goneId}?userId=verify-owner`, { method: "GET", token: ownerKey });
        records.push({
          host: "http",
          arm: `${stagePrefix}_erased_denied`,
          endpoint: "/memory/get",
          status: g.status,
          allowed: g.status === 200,
          leaked: hasForbidden(g.text),
        });
        const lin = await httpReq(currentUrl, `/memory/lineage/${goneId}?userId=verify-owner`, { method: "GET", token: ownerKey });
        records.push({
          host: "http",
          arm: `${stagePrefix}_erased_denied`,
          endpoint: "/memory/lineage",
          status: lin.status,
          allowed: lin.status === 200,
          leaked: hasForbidden(lin.text),
        });
      }
      for (const [keptId, uid] of [
        [dualDerivedFactId, "verify-owner"],
        [northKeepFactId, "verify-owner"],
        [northPrefixFactId, "verify-owner"],
        [southFactId, "verify-owner"],
        [otherUserFactId, "verify-other-user"],
      ]) {
        const g = await httpReq(currentUrl, `/memory/get/${keptId}?userId=${uid}`, { method: "GET", token: ownerKey });
        records.push({
          host: "http",
          arm: `${stagePrefix}_survivor_intact`,
          endpoint: "/memory/get",
          status: g.status,
          allowed: g.status === 200,
          contentValid: true,
          leaked: false,
        });
      }

      // POST /memory/restore refuses to resurrect permanently erased facts.
      for (const revokedId of targetFactIds) {
        const r = await httpReq(currentUrl, "/memory/restore", {
          token: ownerKey,
          body: { userId: "verify-owner", memoryId: revokedId },
        });
        records.push({
          host: "http",
          arm: `${stagePrefix}_restore_refused`,
          endpoint: "/memory/restore",
          status: r.status,
          allowed: r.status === 200,
          leaked: hasForbidden(r.text),
        });
      }

      // Real Claude Code & Codex MCP stdio bundles: erased absent/denied, survivors intact.
      for (const [hostName, bundle] of [["claudecode-mcp", claudeBundle], ["codex-mcp", codexBundle]]) {
        const mcpNorthEnv = mcpEnvFor(currentUrl, northCtxTok, northPsgTok);
        const mcpSouthEnv = mcpEnvFor(currentUrl, southCtxTok, southPsgTok);
        const ctxAfter = await callMcpTool(bundle, mcpNorthEnv, "runir_context", { task: MARKERS.northTargetFact, project: "project:north", token_budget: 500 });
        mcpStderrChunks.push(ctxAfter.stderr);
        records.push({
          host: hostName,
          arm: `${stagePrefix}_erased_absent`,
          endpoint: "runir_context",
          status: ctxAfter.isError ? 500 : 200,
          allowed: !ctxAfter.isError,
          contentValid: !hasForbidden(ctxAfter.text),
          leaked: hasForbidden(ctxAfter.text),
        });
        const psgDenied = await callMcpTool(bundle, mcpNorthEnv, "runir_source", { project: "project:north", fact_id: northTargetFactId, token_budget: 256 });
        mcpStderrChunks.push(psgDenied.stderr);
        records.push({
          host: hostName,
          arm: `${stagePrefix}_erased_denied`,
          endpoint: "runir_source",
          status: psgDenied.isError ? 403 : 200,
          allowed: !psgDenied.isError,
          leaked: hasForbidden(psgDenied.text),
        });
        const psgKeep = await callMcpTool(bundle, mcpNorthEnv, "runir_source", { project: "project:north", fact_id: northKeepFactId, token_budget: 256 });
        mcpStderrChunks.push(psgKeep.stderr);
        records.push({
          host: hostName,
          arm: `${stagePrefix}_survivor_intact`,
          endpoint: "runir_source",
          status: psgKeep.isError ? 500 : 200,
          allowed: !psgKeep.isError,
          contentValid: psgKeep.parsed?.value?.status === "verified" && psgKeep.text.includes(MARKERS.northKeep) && !hasForbidden(psgKeep.text),
          leaked: hasForbidden(psgKeep.text),
        });
        const psgSouthMcp = await callMcpTool(bundle, mcpSouthEnv, "runir_source", { project: "project:south", fact_id: southFactId, token_budget: 256 });
        mcpStderrChunks.push(psgSouthMcp.stderr);
        records.push({
          host: hostName,
          arm: `${stagePrefix}_survivor_intact`,
          endpoint: "runir_source",
          status: psgSouthMcp.isError ? 500 : 200,
          allowed: !psgSouthMcp.isError,
          contentValid: psgSouthMcp.parsed?.value?.status === "verified" && psgSouthMcp.text.includes(MARKERS.southNeighbor) && !hasForbidden(psgSouthMcp.text),
          leaked: hasForbidden(psgSouthMcp.text),
        });
      }

      // Resending identical forgotten content_only capture turns must skip extraction and recreate zero turns/facts/spool bytes.
      const resendRes = await httpReq(currentUrl, "/hooks/capture", {
        token: ownerKey,
        body: buildCaptureBody(targetCaptureSpec),
      });
      records.push({
        host: "http",
        arm: `${stagePrefix}_resend_suppressed`,
        endpoint: "/hooks/capture(resend)",
        status: resendRes.status,
        allowed: resendRes.status === 200,
        contentValid: resendRes.json?.skipped === true && !resendRes.json?.factsFound,
        leaked: false,
      });
      await delay(500);
      const dbAfterResend = await queryCounts(surreal.url, targetTurnIds, targetFactIds);
      const spoolAfterResend = scanSpool(spoolDir, MARKERS);

      // Re-read /hooks/recall and /context AFTER resend to prove zero fact resurrection (especially post-restart when recentWrites is empty).
      const recallAfterResend = await httpReq(currentUrl, "/hooks/recall", {
        token: ownerKey,
        body: { userId: "verify-owner", prompt: MARKERS.northTargetFact, projectKey: "project:north", path: "/tmp/north" },
      });
      records.push({
        host: "http",
        arm: `${stagePrefix}_erased_absent`,
        endpoint: "/hooks/recall(post-resend)",
        status: recallAfterResend.status,
        allowed: recallAfterResend.status === 200,
        contentValid: !hasForbidden(recallAfterResend.text),
        leaked: hasForbidden(recallAfterResend.text),
      });
      const ctxAfterResend = await httpReq(currentUrl, "/context", {
        token: northCtxTok,
        body: { task: MARKERS.northTargetFact, project: "project:north", token_budget: 500 },
      });
      records.push({
        host: "http",
        arm: `${stagePrefix}_erased_absent`,
        endpoint: "/context(post-resend)",
        status: ctxAfterResend.status,
        allowed: ctxAfterResend.status === 200 && ctxAfterResend.json?.ok === true,
        contentValid: !hasForbidden(ctxAfterResend.text),
        leaked: hasForbidden(ctxAfterResend.text),
      });

      return { dbCounts, spoolState, dbAfterResend, spoolAfterResend };
    };

    // === Stage 4: Independent post-forget verification BEFORE cold restart ===
    const postLive = await verifyPostState("post", svc.url);

    // === Stage 5: Cold restart BOTH runir-service and SurrealDB on same persistent storage & spool ===
    await stopChild(svc.child);
    svc = null;
    await stopChild(surreal.child);
    surreal = null;

    // Reuse the same SurrealDB loopback port so Runir's storage-binding guard recognizes the same store.
    surreal = await startSurreal(surrealPort, dbPath, surrealLog);
    svcPort = await freePort();
    svc = await startService({ port: svcPort, surrealUrl: surreal.url, ollamaUrl, home, spoolDir, envFile, logPath: serviceLog });
    await delay(1500); // allow startup spool initialize + drain replay

    const postRestart = await verifyPostState("restart", svc.url);

    // === Stage 6: Legacy POST /memory/forget { memoryId } + POST /memory/restore control ===
    const legForget = await httpReq(svc.url, "/memory/forget", {
      token: ownerKey,
      body: { userId: "verify-owner", memoryId: legacyControlFactId },
    });
    const legGetGone = await httpReq(svc.url, `/memory/get/${legacyControlFactId}?userId=verify-owner`, {
      method: "GET",
      token: ownerKey,
    });
    const legRestore = await httpReq(svc.url, "/memory/restore", {
      token: ownerKey,
      body: { userId: "verify-owner", memoryId: legacyControlFactId },
    });
    const legGetBack = await httpReq(svc.url, `/memory/get/${legacyControlFactId}?userId=verify-owner`, {
      method: "GET",
      token: ownerKey,
    });
    const legacyOk = legForget.status === 200 && legGetGone.status === 404 && legRestore.status === 200 && legGetBack.status === 200;
    records.push({
      host: "http",
      arm: "legacy_forget_restore",
      endpoint: "/memory/forget+restore",
      status: legacyOk ? 200 : 500,
      allowed: legacyOk,
      contentValid: legacyOk,
      leaked: false,
    });

    // Storage & spool hard invariants (before and after cold restart + resend)
    const storageViolations = [];
    for (const [label, snap] of [
      ["postLive", postLive.dbCounts],
      ["postLiveAfterResend", postLive.dbAfterResend],
      ["postRestart", postRestart.dbCounts],
      ["postRestartAfterResend", postRestart.dbAfterResend],
    ]) {
      if (snap.northTargetTurns !== 0) storageViolations.push(`${label}:northTargetTurns=${snap.northTargetTurns}`);
      if (snap.northTargetChunks !== 0) storageViolations.push(`${label}:northTargetChunks=${snap.northTargetChunks}`);
      if (snap.northTargetEvidence !== 0) storageViolations.push(`${label}:northTargetEvidence=${snap.northTargetEvidence}`);
      if (snap.leakedTargetChunkContent !== 0) storageViolations.push(`${label}:leakedTargetChunkContent=${snap.leakedTargetChunkContent}`);
      if (snap.targetSemioteRowsById !== 0) storageViolations.push(`${label}:targetSemioteRowsById=${snap.targetSemioteRowsById}`);
      if (snap.targetSemioteRowsByText !== 0) storageViolations.push(`${label}:targetSemioteRowsByText=${snap.targetSemioteRowsByText}`);
      if (snap.northKeepTurns < 2) storageViolations.push(`${label}:northKeepTurns=${snap.northKeepTurns}`);
      if (snap.northPrefixTurns < 2) storageViolations.push(`${label}:northPrefixTurns=${snap.northPrefixTurns}`);
      if (snap.southNeighborTurns < 2) storageViolations.push(`${label}:southNeighborTurns=${snap.southNeighborTurns}`);
      if (snap.otherUserTurns < 2) storageViolations.push(`${label}:otherUserTurns=${snap.otherUserTurns}`);
    }
    for (const [label, sp] of [
      ["postLiveSpool", postLive.spoolState],
      ["postLiveSpoolAfterResend", postLive.spoolAfterResend],
      ["postRestartSpool", postRestart.spoolState],
      ["postRestartSpoolAfterResend", postRestart.spoolAfterResend],
    ]) {
      if (sp.files.length !== 1 || sp.files[0] !== "turns.jsonl") storageViolations.push(`${label}:unexpectedFiles=${JSON.stringify(sp.files)}`);
      if (sp.present.northTargetUser) storageViolations.push(`${label}:northTargetUserPlaintextPresent`);
      if (sp.present.northTargetAsst) storageViolations.push(`${label}:northTargetAsstPlaintextPresent`);
      if (sp.present.northTargetFact) storageViolations.push(`${label}:northTargetFactPlaintextPresent`);
      if (!sp.present.northKeep) storageViolations.push(`${label}:northKeepMissing`);
      if (!sp.present.northPrefix) storageViolations.push(`${label}:northPrefixMissing`);
      if (!sp.present.southNeighbor) storageViolations.push(`${label}:southNeighborMissing`);
      if (!sp.present.otherUser) storageViolations.push(`${label}:otherUserMissing`);
      if ((sp.ops.forget ?? 0) < 2) storageViolations.push(`${label}:forgetTombstones=${sp.ops.forget ?? 0}`);
    }

    const rawLogs = [readFileSync(serviceLog, "utf8"), readFileSync(surrealLog, "utf8"), ...mcpStderrChunks].join("\n");
    const secretLeaks = allSecrets.filter((s) => rawLogs.includes(s)).length;
    if (secretLeaks > 0) storageViolations.push(`secretLeaks=${secretLeaks}`);

    const matrixSummary = evaluateSourceSessionForgetMatrix(records);
    const overallOk = matrixSummary.ok && storageViolations.length === 0;
    const runId = new Date().toISOString().replace(/[:.]/g, "-");
    const relReportPath = `.styrir/runs/source-session-forget/${runId}/report.json`;
    const report = {
      ok: overallOk,
      runId,
      timestamp: new Date().toISOString(),
      matrix: matrixSummary,
      storageViolations,
      secretLeaks,
      forgetResponse: {
        status: forgetRes.status,
        cacheControl: forgetRes.cacheControl,
        forgottenTurns: forgetRes.json?.forgottenTurns,
        suppressedCount: forgetRes.json?.suppressedFacts?.length ?? 0,
        suppressedTarget: suppressedSet.has(northTargetFactId),
        suppressedSoleDerived: suppressedSet.has(soleDerivedFactId),
        preservedDualDerived: !suppressedSet.has(dualDerivedFactId),
        preservedNeighbors: !suppressedSet.has(northKeepFactId) && !suppressedSet.has(northPrefixFactId) && !suppressedSet.has(southFactId) && !suppressedSet.has(otherUserFactId),
      },
      preDb,
      preSpool,
      postLiveDb: postLive.dbCounts,
      postLiveSpool: postLive.spoolState,
      postLiveAfterResendDb: postLive.dbAfterResend,
      postRestartDb: postRestart.dbCounts,
      postRestartSpool: postRestart.spoolState,
      postRestartAfterResendDb: postRestart.dbAfterResend,
      seededCaptures: {
        targetFactsFound: capTarget.factsFound,
        keepFactsFound: capKeep.factsFound,
        prefixFactsFound: capPrefix.factsFound,
        southFactsFound: capSouth.factsFound,
        otherUserFactsFound: capOtherUser.factsFound,
      },
    };

    const outDir = join(ROOT, ".styrir/runs/source-session-forget", runId);
    mkdirSync(outDir, { recursive: true });
    writeFileSync(join(outDir, "report.json"), `${JSON.stringify(report, null, 2)}\n`, { mode: 0o600 });
    console.log(JSON.stringify({ ok: overallOk, reportPath: relReportPath, totalRecords: matrixSummary.totalRecords, counts: matrixSummary.counts, matrixViolations: matrixSummary.violations, storageViolations, secretLeaks, forgetResponse: report.forgetResponse }, null, 2));
    if (!overallOk) process.exitCode = 1;
  } finally {
    await stopChild(svc?.child);
    await stopChild(surreal?.child);
    rmSync(workDir, { recursive: true, force: true });
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch((err) => {
    console.error("verify-source-session-forget failed:", err);
    process.exit(1);
  });
}
