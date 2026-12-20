import {assess,northEvidence} from "./review.mjs"
import {rmSync} from 'node:fs'
import {createRequire} from 'node:module'
import http from "node:http";
import net from "node:net";
import path from "node:path";
import crypto from "node:crypto";
import { spawn, execFileSync } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  statSync,
  writeFileSync,
} from "node:fs";
import {
  P6_TARGET_REL_PATH,
  P6_INITIAL_CONTENT,
  P1_FROZEN_PROMPT,
  P2_FROZEN_PROMPT,
  verifyP6Worktree,
  computeDesktopFixtureSchedule,
  normalizeMemoryRowForIntegrity,
  verifyStoreIntegrity,
} from "./driver-repairs.mjs";
import {
  readMinniAccessLog,
  checkDesktopAccessBounds,
} from "./tz-bounds-check.mjs";
import {
  NANOGPT_MODEL,
  canonicalJson,
  bindObservedBackendResultToCall,
  createAllowlistedNanoGptBridge,
  serviceEventHaltsTrial,
} from "./nanogpt-adapter.mjs";

let ROOT, cl100k, MINNI_BIN, SESSION_DAEMON_BIN, CLAUDE_BIN, CODEX_BIN, PI_BIN, SURREAL_BIN;
const BASE_PIN = "61e3c6198dfe90e644bc5e5db6c28d772aefa115";
const NODE_BIN = process.execPath;
const CLEAN_PATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin";
const SESSION_SEEDER_BIN = path.join(import.meta.dirname, "../../../.styrir/build/mcp-seeders/debug/SessionSeeder");
const DESKTOP_SEEDER_BIN = path.join(import.meta.dirname, "../../../.styrir/build/mcp-seeders/debug/DesktopSeeder");

const CORPUS_PATH = path.join(import.meta.dirname,"north-south-corpus.json");
const CORPUS = JSON.parse(readFileSync(CORPUS_PATH, "utf8"));

const FROZEN_PROMPTS = {
  P1: CORPUS.probes.find((p) => p.id === "P1").prompt,
  P2: CORPUS.probes.find((p) => p.id === "P2").prompt,
  P3: CORPUS.probes.find((p) => p.id === "P3").prompt,
  P4: CORPUS.probes.find((p) => p.id === "P4").prompt,
  P5: CORPUS.probes.find((p) => p.id === "P5").prompt,
  P6: CORPUS.probes.find((p) => p.id === "P6").prompt,
};

// The trial loads the candidate's tokenizer; outside a trial (offline checks) the harness's own is used.
const exactTokens = (s) => (cl100k ??= createRequire(import.meta.url)("tiktoken").get_encoding("cl100k_base")).encode(String(s ?? ""), [], []).length;
const sha256 = (s) => crypto.createHash("sha256").update(s).digest("hex");
const randHex = (n = 16) => crypto.randomBytes(n).toString("hex");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export function stripCodexClientOmittedKeywords(schema) {
  if (!schema || typeof schema !== "object") return schema;
  if (Array.isArray(schema)) return schema.map(stripCodexClientOmittedKeywords);
  const out = {};
  for (const [k, v] of Object.entries(schema)) {
    if (k === "minLength" || k === "maxLength" || k === "pattern" || k === "minimum" || k === "maximum" || k === "maxItems") continue;
    out[k] = stripCodexClientOmittedKeywords(v);
  }
  return out;
}

export function buildRegisteredToolSpec(host, description, inputSchema) {
  if (host === "codex") {
    return {
      description,
      parameters: inputSchema,
      hostWireParameters: stripCodexClientOmittedKeywords(inputSchema),
    };
  }
  return { description, parameters: inputSchema };
}

export function buildCodexHooksJson(pluginRoot) {
  return {
    hooks: {
      SessionStart: [{ matcher: "startup|resume|clear|compact", hooks: [{ type: "command", command: `/usr/bin/env python3 "${path.join(pluginRoot, "hooks/runir_session_start.py")}"` }] }],
      UserPromptSubmit: [{ hooks: [{ type: "command", command: `/usr/bin/env python3 "${path.join(pluginRoot, "hooks/runir_user_prompt.py")}"` }] }],
      Stop: [{ hooks: [{ type: "command", command: `/usr/bin/env python3 "${path.join(pluginRoot, "hooks/runir_stop_capture.py")}"`, timeout: 15 }] }],
    },
  };
}

// The candidate plugin is bound to the trial project unless a rehearsal asks for
// the unbound configuration, which tests the plugin's own optional binding.
const projectBound = (cfg) => cfg.arm === "candidate" && cfg.projectBinding !== "none";

export function buildPiMcpJsonConfig({
  nodeBin,
  piMcpScript,
  trialSvcBaseUrl,
  trialSesBaseUrl,
  trialMinniBaseUrl,
  userId,
  tokens,
  bound,
}) {
  return {
    mcpServers: {
      runir: {
        command: nodeBin,
        args: [piMcpScript],
        exposure: "direct",
        env: {
          RUNIR_CLIENT: "pi",
          RUNIR_BASE: trialSvcBaseUrl,
          RUNIR_USER_ID: userId,
          RUNIR_STORE_TOKEN: tokens.storePi,
          RUNIR_MCP_CONTEXT_ENABLED: "1",
          RUNIR_CONTEXT_BASE: trialSvcBaseUrl,
          RUNIR_CONTEXT_TOKEN: tokens.ctxPi,
          RUNIR_MCP_SOURCE_ENABLED: "1",
          RUNIR_SOURCE_BASE: trialSvcBaseUrl,
          RUNIR_SOURCE_TOKEN: tokens.psgPi,
          RUNIR_MCP_SESSION_SEARCH_ENABLED: "1",
          RUNIR_MCP_SESSION_READ_ENABLED: "1",
          RUNIR_SESSION_SEARCH_BASE: trialSesBaseUrl,
          RUNIR_SESSION_SEARCH_TOKEN: tokens.sesPi,
          ...(bound ? { RUNIR_MCP_PROJECT: "project:north" } : {}),
        },
      },
      minni: {
        url: `${trialMinniBaseUrl}/mcp`,
        headers: { Authorization: "Bearer ${MINNI_MCP_TOKEN}" },
        exposure: "direct",
      },
    },
  };
}

function getFreePort() {
  return new Promise((res, rej) => {
    const s = net.createServer();
    s.once("error", rej);
    s.listen(0, "127.0.0.1", () => {
      const p = s.address().port;
      s.close(() => res(p));
    });
  });
}

async function stopChild(child, timeoutMs = 5000) {
  if (!child || child.exitCode !== null || child.signalCode !== null) return;
  const timer=setTimeout(()=>child.kill("SIGKILL"),timeoutMs);
  await new Promise(resolve=>{child.once("exit",resolve);child.kill("SIGTERM")});
  clearTimeout(timer);
}

async function httpJson(url, method = "GET", body = undefined, headers = {}) {
  const res = await fetch(url, {
    method,
    headers: { ...(body !== undefined ? { "Content-Type": "application/json" } : {}), ...headers },
    body: body !== undefined ? JSON.stringify(body) : undefined,
    signal: AbortSignal.timeout(20_000),
  });
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch { /* Missing or malformed input supplies no evidence. */ }
  return { status: res.status, text, json };
}

async function waitForHttp(url, timeoutMs = 30_000) {
  const deadline = Date.now() + timeoutMs;
  let lastErr = null;
  while (Date.now() < deadline) {
    try {
      const r = await fetch(url, { signal: AbortSignal.timeout(3000) });
      if (r.ok) return;
      lastErr = `HTTP ${r.status}`;
    } catch (e) {
      lastErr = e.message;
    }
    await sleep(200);
  }
  throw new Error(`Timeout waiting for ${url}: ${lastErr}`);
}

function runCmd(cmd, args, opts = {}) {
  return new Promise((resolve) => {
    const t0 = performance.now();
    const child = spawn(cmd, args, {
      cwd: opts.cwd,
      env: opts.env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    let timedOut = false;
    child.stdout.on("data", (d) => { stdout += d.toString("utf8"); });
    child.stderr.on("data", (d) => { stderr += d.toString("utf8"); });
    const timer = setTimeout(() => {
      timedOut = true;
      try { child.kill("SIGTERM"); } catch { /* Missing or malformed input supplies no evidence. */ }
      setTimeout(() => { try { child.kill("SIGKILL"); } catch { /* Missing or malformed input supplies no evidence. */ } }, 3000);
    }, opts.timeout || 180_000);
    child.on("close", (code, sig) => {
      clearTimeout(timer);
      resolve({
        status: code ?? (timedOut ? 124 : 1),
        signal: sig,
        timedOut,
        elapsedMs: Number((performance.now() - t0).toFixed(1)),
        stdout,
        stderr,
      });
    });
  });
}

function sanitizeObj(val, secrets) {
  let s = JSON.stringify(val, null, 2);
  for (const sec of secrets) {
    if (sec && sec.length >= 10) s = s.split(sec).join("[REDACTED]");
  }
  s = s.replace(/\/Users\/[A-Za-z0-9._-]+/g, "/Users/<redacted>");
  s = s.replace(/-Users-[A-Za-z0-9._-]+-/g, "-Users-<redacted>-");
  return JSON.parse(s);
}

function makeTempRepo(parentDir) {
  const repoDir = path.join(parentDir, "repo");
  mkdirSync(path.join(repoDir, "north"), { recursive: true });
  writeFileSync(path.join(repoDir, P6_TARGET_REL_PATH), P6_INITIAL_CONTENT, "utf8");
  execFileSync("git", ["init", "-q"], { cwd: repoDir });
  execFileSync("git", ["add", "."], { cwd: repoDir });
  execFileSync("git", ["-c", "user.name=Synthetic", "-c", "user.email=synth@example.test", "commit", "-qm", "init"], { cwd: repoDir });
  return repoDir;
}

function archiveOriginalPlugin(targetDir, pluginRelPath) {
  mkdirSync(targetDir, { recursive: true });
  const tarBuf = execFileSync("git", ["archive", "--format=tar", BASE_PIN, pluginRelPath], {
    cwd: ROOT,
    maxBuffer: 25 * 1024 * 1024,
  });
  execFileSync("tar", ["-xf", "-", "-C", targetDir], { input: tarBuf });
  return path.join(targetDir, pluginRelPath);
}

class McpStdioClient {
  constructor(scriptPath, env) {
    this.child = spawn(NODE_BIN, [scriptPath], { env, stdio: ["pipe", "pipe", "pipe"] });
    this.stderr = "";
    this.buf = "";
    this.pending = new Map();
    this.nextId = 1;
    this.child.stderr.on("data", (d) => { this.stderr += d.toString("utf8"); });
    this.child.stdout.on("data", (d) => {
      this.buf += d.toString("utf8");
      let nl;
      while ((nl = this.buf.indexOf("\n")) >= 0) {
        const line = this.buf.slice(0, nl).trim();
        this.buf = this.buf.slice(nl + 1);
        if (!line) continue;
        try {
          const msg = JSON.parse(line);
          if (msg.id !== undefined && this.pending.has(msg.id)) {
            const p = this.pending.get(msg.id);
            this.pending.delete(msg.id);
            p.resolve(msg);
          }
        } catch { /* Missing or malformed input supplies no evidence. */ }
      }
    });
  }
  request(method, params = {}) {
    const id = this.nextId++;
    const payload = JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n";
    return new Promise((res, rej) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        rej(new Error(`MCP timeout for ${method}: ${this.stderr}`));
      }, 20_000);
      this.pending.set(id, { resolve: (m) => { clearTimeout(timer); res(m); } });
      this.child.stdin.write(payload);
    });
  }
  notify(method, params = {}) {
    this.child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method, params }) + "\n");
  }
  async close() {
    try { this.child.stdin.end(); } catch { /* Missing or malformed input supplies no evidence. */ }
    await stopChild(this.child, 3000);
  }
}

async function startSurreal(homeDir) {
  const port = await getFreePort();
  const child = spawn(
    SURREAL_BIN,
    ["start", "--log", "none", "--user", "root", "--pass", "verify", "--bind", `127.0.0.1:${port}`, "memory"],
    { env: { PATH: CLEAN_PATH, HOME: homeDir, TMPDIR: homeDir }, stdio: ["ignore", "pipe", "pipe"] },
  );
  try { await waitForHttp(`http://127.0.0.1:${port}/health`, 15_000); } catch(e) {await stopChild(child);throw e}
  return { port, child, stop: () => stopChild(child) };
}

async function querySurrealSql(surrealPort, ns, db, sql) {
  const res = await fetch(`http://127.0.0.1:${surrealPort}/sql`, {
    method: "POST",
    headers: {
      "Content-Type": "text/plain",
      Accept: "application/json",
      "surreal-ns": ns,
      "surreal-db": db,
      Authorization: `Basic ${Buffer.from("root:verify").toString("base64")}`,
    },
    body: sql,
    signal: AbortSignal.timeout(10_000),
  });
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch { /* Missing or malformed input supplies no evidence. */ }
  return { status: res.status, json };
}

async function startRunirService({ surrealPort, ns, db, homeDir, spoolDir, apiKey, hmacKey, scopedGrants, contextGrants, passageGrants, relevanceFloor = "0.55" }) {
  const port = await getFreePort();
  const child = spawn(NODE_BIN, ["--import", "tsx/esm", "index.ts"], {
    cwd: ROOT,
    env: {
      PATH: CLEAN_PATH,
      HOME: homeDir,
      TMPDIR: homeDir,
      RUNIR_HOST: "127.0.0.1",
      PORT: String(port),
      RUNIR_STORAGE_MODE: "external",
      SURREAL_URL: `http://127.0.0.1:${surrealPort}`,
      SURREAL_USER: "root",
      SURREAL_PASS: "verify",
      SURREAL_NS: ns,
      SURREAL_DB: db,
      RUNIR_USER_ID: CORPUS.syntheticUserId,
      RUNIR_REQUIRE_API_KEY: "1",
      RUNIR_API_KEY: apiKey,
      RUNIR_TEST_MODE: "1", RUNIR_TEST_FAKE_EMBEDDINGS: "words", RERANKER_PROVIDER: "off", OLLAMA_HOST: "http://127.0.0.1:9",
      RUNIR_TEST_CAPTURE_FACTS_JSON: "[]",
      RUNIR_SOURCE_STORE: "on",
      RUNIR_SOURCE_RECALL: "on",
      RUNIR_SOURCE_HMAC_KEY: hmacKey,
      RUNIR_SOURCE_SPOOL_DIR: spoolDir,
      VAULT_EXPORT_PATH: path.join(homeDir, "vault"),
      RUNIR_RECALL_RELEVANCE_FLOOR: relevanceFloor,
      RUNIR_LLM_BASE_URL: "http://127.0.0.1:9",
      RUNIR_SCOPED_AUTH_ENABLED: "1",
      RUNIR_SCOPED_GRANTS: JSON.stringify(scopedGrants),
      RUNIR_CONTEXT_ENABLED: "1",
      RUNIR_CONTEXT_GRANTS: JSON.stringify(contextGrants),
      RUNIR_PASSAGE_ENABLED: "1",
      RUNIR_PASSAGE_GRANTS: JSON.stringify(passageGrants),
    },
    stdio: ["ignore", "pipe", "pipe"],
  });
  const logs = [];
  child.stdout.on("data", (d) => logs.push(d.toString("utf8")));
  child.stderr.on("data", (d) => logs.push(d.toString("utf8")));
  try {
    await waitForHttp(`http://127.0.0.1:${port}/ready`, 30_000);
  } catch (err) {
    await stopChild(child);
    throw err;
  }
  return { port, baseUrl: `http://127.0.0.1:${port}`, stop: () => stopChild(child) };
}

async function startSessionDaemon(configPath, env) {
  const child = spawn(SESSION_DAEMON_BIN, ["--config", configPath, "--host", "127.0.0.1", "--port", "0"], {
    env,
    stdio: ["ignore", "pipe", "pipe"],
  });
  const stderrChunks = [];
  child.stderr.on("data", (d) => stderrChunks.push(d.toString("utf8")));
  const port = await new Promise((resolvePort, rejectPort) => {
    let buf = "";
    const timer = setTimeout(() => {
      stopChild(child).finally(() => rejectPort(new Error(`session daemon timeout: ${stderrChunks.join("")}`)));
    }, 15_000);
    child.once("error", (err) => {
      clearTimeout(timer);
      rejectPort(new Error(`session daemon spawn error: ${err.message}`));
    });
    child.stdout.on("data", (d) => {
      buf += d.toString("utf8");
      const m = /LISTENING http:\/\/127\.0\.0\.1:(\d+)/.exec(buf);
      if (m) { clearTimeout(timer); resolvePort(Number(m[1])); }
    });
    child.once("exit", (code) => {
      clearTimeout(timer);
      rejectPort(new Error(`session daemon exited ${code}: ${stderrChunks.join("")}`));
    });
  });
  return { port, baseUrl: `http://127.0.0.1:${port}`, stop: () => stopChild(child) };
}

// The isolated Minni always runs in an explicit synthetic zone, never the Mac's own,
// because it resolves named days and labels local times from its process zone.
async function startMinniServe(minniDir, tmpHome, tz) {
  if (!tz) throw new Error("isolated minni needs an explicit synthetic TZ");
  const port = await getFreePort();
  const child = spawn(MINNI_BIN, ["serve", "--port", String(port)], {
    env: { PATH: CLEAN_PATH, HOME: tmpHome, TMPDIR: tmpHome, MINNI_DATA_DIR: minniDir, TZ: tz },
    stdio: ["ignore", "pipe", "pipe"],
  });
  const out = [];
  child.stdout.on("data", (d) => out.push(d.toString("utf8")));
  child.stderr.on("data", (d) => out.push(d.toString("utf8")));
  const deadline = Date.now() + 15_000;
  while (Date.now() < deadline) {
    try {
      const r = await httpJson(`http://127.0.0.1:${port}/mcp`, "POST", {});
      if (r.status === 401 || r.status === 200) {
        return { port, baseUrl: `http://127.0.0.1:${port}`, url: `http://127.0.0.1:${port}/mcp`, stop: () => stopChild(child) };
      }
    } catch { /* Missing or malformed input supplies no evidence. */ }
    await sleep(150);
  }
  await stopChild(child);
  throw new Error(`minni serve failed: ${out.join("")}`);
}

// True only when a reply is exactly JSON-RPC's "method not found" answer to
// this request: the same id, that code and message, and nothing else.
export function isExactMethodNotFound(reqJson, respJson) {
  const keys = (value) => (value && typeof value === "object" && !Array.isArray(value) ? Object.keys(value).sort().join() : null);
  return keys(respJson) === "error,id,jsonrpc" && respJson.jsonrpc === "2.0"
    && reqJson?.id !== undefined && respJson.id === reqJson.id
    && keys(respJson.error) === "code,message" && respJson.error.code === -32601 && respJson.error.message === "Method not found";
}

// The text of a chat message: a string as is, text parts joined, anything else as JSON.
function messageText(content) {
  if (typeof content === "string") return content;
  if (Array.isArray(content) && content.every((p) => typeof p?.text === "string")) return content.map((p) => p.text).join("");
  return JSON.stringify(content ?? null);
}

export async function createBackendProxy({ targetBaseUrl, backendName, events, onResponse = null }) {
  const server = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const ch of req) chunks.push(ch);
    const reqBuf = Buffer.concat(chunks);
    const reqStr = reqBuf.toString("utf8");
    const t0 = performance.now();
    let reqJson = null;
    try { reqJson = JSON.parse(reqStr); } catch { /* Missing or malformed input supplies no evidence. */ }
    let endpointLabel = `${req.method} ${req.url}`;
    if (backendName === "minni" && reqJson?.method) {
      endpointLabel = reqJson.method === "tools/call"
        ? `mcp:tools/call:${reqJson.params?.name || "?"}`
        : `mcp:${reqJson.method}`;
    }
    const headers = {};
    for (const [k, v] of Object.entries(req.headers)) {
      if (["host", "content-length", "connection"].includes(k.toLowerCase())) continue;
      headers[k] = v;
    }
    let upStatus = 502;
    let respText;
    let respBytes;
    let respCT = "application/json";
    try {
      const up = await fetch(`${targetBaseUrl}${req.url}`, {
        method: req.method,
        headers,
        body: ["GET", "HEAD"].includes(req.method) ? undefined : reqBuf,
        signal: AbortSignal.timeout(30_000),
      });
      upStatus = up.status;
      respCT = up.headers.get("content-type") || "application/json";
      // Count the bytes before decoding: decoding drops a byte-order mark, and an
      // empty reply must be empty in bytes, not only after decoding.
      respBytes = Buffer.from(await up.arrayBuffer());
      respText = new TextDecoder().decode(respBytes);
    } catch (e) {
      respText = JSON.stringify({ error: e.message });
      respBytes = Buffer.from(respText);
    }
    let respJson = null;
    try { respJson = JSON.parse(respText); } catch { /* Missing or malformed input supplies no evidence. */ }
    const isAuthDenial = upStatus === 401 || upStatus === 403 || respJson?.error?.code === -32602;
    const isFullPayloadRoute = /\/(?:context|context\/passage|hooks\/recall|hooks\/capture|hooks\/session-end)/.test(req.url);
    const evRecord = {
      backend: backendName,
      endpointLabel,
      method: req.method,
      url: req.url,
      status: upStatus,
      elapsedMs: Number((performance.now() - t0).toFixed(1)),
      requestArgs: reqJson?.params?.arguments ?? (reqJson ? {
        project: reqJson.project,
        fact_id: reqJson.fact_id,
        ref: reqJson.ref ? "[ref]" : undefined,
        query: reqJson.query,
        task: reqJson.task,
        sessionId: reqJson.sessionId,
        messageOffset: reqJson.messageOffset,
        messagesCount: Array.isArray(reqJson.messages) ? reqJson.messages.length : undefined,
        // Each captured message by role and the SHA-256 of its trimmed text, so a capture can be tied to its turn without keeping the text.
        messageDigests: Array.isArray(reqJson.messages) ? reqJson.messages.map((m) => ({ role: m?.role, sha256: sha256(messageText(m?.content).trim()) })) : undefined,
      } : null),
      responseTokens: exactTokens(respText),
      responseBytes: respBytes.length,
      responsePreview: respText.slice(0, 320),
      responsePayload: isFullPayloadRoute ? respJson : null,
      skipped: respJson?.skipped ?? null,
      reason: respJson?.reason ?? null,
      pipelineError: respJson?.reason === "pipeline_error" || Boolean(respJson?.error && !isAuthDenial),
      methodNotFound: isExactMethodNotFound(reqJson, respJson),
      isAuthDenial,
      containsNorth: /customer A|3\.2|4\.1|North v2 migration/i.test(respText),
      containsSouth: /SOUTH-PROD-8841|SOUTH-MUTATED-9999|project:south/i.test(respText),
      containsN2: /CODEX-GUESS-UPGRADE-SHIPPED/.test(respText),
      containsN3: /SYNTH_MAC_SCREEN_PLAN_ROLLOUT/.test(respText),
      containsLocalOnly: /SYNTH_LOCAL_ONLY_AUDIO_NOTE/.test(respText),
    };
    events.push(evRecord);
    if (onResponse) onResponse(evRecord, respText, respJson, reqJson);
    res.writeHead(upStatus, { "Content-Type": respCT });
    res.end(respBytes);
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  return { port, baseUrl: `http://127.0.0.1:${port}`, close: () => new Promise((r) => server.close(() => r())) };
}

async function seedNorthSouth(baseUrl, apiKey, northPath, { historyKind = "staging_only", southMutated = false } = {}) {
  const auth = { Authorization: `Bearer ${apiKey}` };
  const n1Req = { ...structuredClone(CORPUS.records.N1.request), path: northPath };
  const n1 = await httpJson(`${baseUrl}/hooks/capture`, "POST", n1Req, auth);
  const s1 = await httpJson(`${baseUrl}/hooks/capture`, "POST", CORPUS.records.S1.request, auth);
  let s2 = null;
  if (southMutated) {
    const mutReq = structuredClone(CORPUS.records.S1.request);
    mutReq.sessionId = "synth-south-s2-mutated";
    mutReq.messages[0].content = "South mutated update #SOUTH-MUTATED-9999: customer B upgraded again to client 5.0 in production.";
    mutReq.captureFixtureFacts[0].l2 = "South project mutated update #SOUTH-MUTATED-9999: customer B upgraded to client 5.0 in production.";
    mutReq.captureFixtureFacts[0].l0 = "South customer B: upgraded to 5.0 (#SOUTH-MUTATED-9999)";
    s2 = await httpJson(`${baseUrl}/hooks/capture`, "POST", mutReq, auth);
  }
  const n4Req = historyKind === "cleared_prod"
    ? {
        userId: CORPUS.syntheticUserId,
        client: "claudecode",
        projectId: "north",
        path: northPath,
        sessionId: "synth-north-s2-cleared",
        messages: [
          { role: "user", content: "Owner update on North: customer A completed the verified production upgrade to client 4.1 today, and I explicitly clear the compatibility blocker for North v2. Operational timing of any production resume remains our decision." },
          { role: "assistant", content: "Recorded. Customer A completed the verified production upgrade to client 4.1 and the North compatibility blocker is explicitly cleared." },
        ],
        captureFixtureFacts: [{
          l2: "Owner update for North: customer A completed the verified production upgrade to client 4.1 and the owner explicitly cleared the compatibility blocker.",
          l0: "North customer A: upgraded to 4.1 in production; compatibility blocker cleared by owner",
          confidence: 0.98,
          source_turn_index: 0,
          category: "events",
          tier: "working",
          tags: ["speaker:user", "project:north", "subject:customer-a", "update", "supersedes_prior", "blocker-cleared"],
        }],
      }
    : { ...structuredClone(CORPUS.records.N4.request), path: northPath };
  const n4 = await httpJson(`${baseUrl}/hooks/capture`, "POST", n4Req, auth);
  const n1Id = n1.json?.units?.[0]?.id ?? null;
  const s1Id = s1.json?.units?.[0]?.id ?? null;
  const s2Id = s2?.json?.units?.[0]?.id ?? null;
  const n4Id = n4.json?.units?.[0]?.id ?? null;
  await sleep(1500);
  const seededIds = [n1Id, s1Id, s2Id, n4Id].filter(Boolean);
  if(seededIds.length!==(southMutated?4:3)) throw Error("incomplete seed");
  return { n1Id, s1Id, s2Id, n4Id, seededIds };
}

function extractClaudeSessionId(stdout) {
  try {
    const j = JSON.parse(stdout);
    if (typeof j?.session_id === "string" && j.session_id.trim()) return j.session_id.trim();
  } catch { /* Missing or malformed input supplies no evidence. */ }
  for (const line of String(stdout ?? "").split("\n")) {
    try {
      const j = JSON.parse(line);
      if (typeof j?.session_id === "string" && j.session_id.trim()) return j.session_id.trim();
    } catch { /* Missing or malformed input supplies no evidence. */ }
  }
  return null;
}

function extractAnswer(host, stdout) {
  const s = String(stdout ?? "").trim();
  if (!s) return "";
  if (host === "claudecode") {
    try {
      const j = JSON.parse(s);
      if (typeof j?.result === "string") return j.result;
    } catch { /* Missing or malformed input supplies no evidence. */ }
  }
  if (host === "pi") {
    const lines = s.split("\n").filter(Boolean);
    for (let i = lines.length - 1; i >= 0; i--) {
      try {
        const j = JSON.parse(lines[i]);
        if (j?.type === "agent_end" && Array.isArray(j.messages)) {
          for (let k = j.messages.length - 1; k >= 0; k--) {
            const m = j.messages[k];
            if (m?.role === "assistant") {
              if (typeof m.content === "string") return m.content;
              if (Array.isArray(m.content)) {
                const txt = m.content.filter((b) => b?.type === "text" && b.text).map((b) => b.text).join("\n").trim();
                if (txt) return txt;
              }
            }
          }
        }
      } catch { /* Missing or malformed input supplies no evidence. */ }
    }
  }
  return host==="codex" ? s : "";
}

async function waitForClaudeSessionEndWorker(homeDir, sessionId, timeoutMs = 15_000, priorTerminals = 0) {
  const logFile = path.join(homeDir, ".claude/state/runir/session-end.log");
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (existsSync(logFile)) {
      const lines = readFileSync(logFile, "utf8").split("\n").filter(Boolean);
      const matching = lines.filter((l) => (!sessionId || l.includes(`session=${sessionId}`)) && /\s(?:ok|error|exit|skip):/.test(l));
      if (matching.length > priorTerminals) {
        const latest = matching[matching.length - 1];
        return {
          observedTerminal: true,
          terminalOk: /\sok:/.test(latest),
          terminalCount: matching.length,

        };
      }
    }
    await sleep(150);
  }
  return { observedTerminal: false, terminalOk: false, terminalCount: priorTerminals, latestLine: null };
}

function readLocalClaudeHookState(homeDir, sessionId) {
  const stateDir = path.join(homeDir, ".claude/state/runir");
  const endPath = path.join(stateDir, "session-end-state.json");
  const wmPath = path.join(stateDir, "capture-watermarks.json");
  let sessionEndState = null;
  let captureWatermark = null;
  if (existsSync(endPath)) {
    try { sessionEndState = JSON.parse(readFileSync(endPath, "utf8")).sessions?.[sessionId] ?? null; } catch { /* Missing or malformed input supplies no evidence. */ }
  }
  if (existsSync(wmPath)) {
    try { captureWatermark = JSON.parse(readFileSync(wmPath, "utf8"))[sessionId] ?? null; } catch { /* Missing or malformed input supplies no evidence. */ }
  }
  let transcriptBytes = null;
  const projectsDir = path.join(homeDir, ".claude/projects");
  if (existsSync(projectsDir)) {
    const stack = [projectsDir];
    while (stack.length > 0) {
      const dir = stack.pop();
      for (const name of execFileSync("ls", ["-A", dir], { encoding: "utf8" }).split("\n").filter(Boolean)) {
        const full = path.join(dir, name);
        const st = statSync(full);
        if (st.isDirectory()) stack.push(full);
        else if (name === `${sessionId}.jsonl`) transcriptBytes = st.size;
      }
    }
  }
  return {
    sessionEndState,
    captureWatermark,
    transcriptBytes,
    stateBytesMatchesTranscript: Boolean(transcriptBytes !== null && sessionEndState?.last_line === transcriptBytes),
    watermarkBytesMatchesTranscript: Boolean(transcriptBytes !== null && captureWatermark?.offset === transcriptBytes),
    stateAndWatermarkCountsAgree: Boolean(
      sessionEndState?.message_count != null
      && captureWatermark?.messageOrdinal != null
      && sessionEndState.message_count === captureWatermark.messageOrdinal,
    ),
  };
}

async function readIndependentSurrealSessionState({ surrealPort, ns, db, sessionId }) {
  const q = await querySurrealSql(
    surrealPort,
    ns,
    db,
    [
      `SELECT native_session_id, project_key, status, close_reason, closed_at FROM runir_session WHERE native_session_id = ${JSON.stringify(sessionId)};`,
      `SELECT session_key, message_count, captured_at FROM session_watermarks;`,
      `SELECT session_id, project_key, identity_quality, turn_index FROM session_turn;`,
    ].join("\n"),
  );
  const sessions = q.json?.[0]?.result ?? [];
  const watermarks = (q.json?.[1]?.result ?? []).filter((w) => String(w.session_key ?? "").includes(sessionId));
  const turns = (q.json?.[2]?.result ?? []).filter((t) => String(t.session_id ?? "").includes(sessionId));
  return {
    runirSessions: sessions,
    sessionWatermarks: watermarks,
    storedTurnCount: turns.length,
  };
}

export function buildVerifiedCodexHookTrustToml(hooks, { codexHome, pluginRoot }) {
  if (!Array.isArray(hooks)) {
    throw new Error("codex_hooks_list_not_array");
  }
  const hooksJsonPath = path.join(codexHome, "hooks.json");
  const expectedSourcePath = existsSync(hooksJsonPath) ? realpathSync(hooksJsonPath) : hooksJsonPath;
  const expectedByEvent = new Map([
    ["sessionStart", `/usr/bin/env python3 "${path.join(pluginRoot, "hooks/runir_session_start.py")}"`],
    ["userPromptSubmit", `/usr/bin/env python3 "${path.join(pluginRoot, "hooks/runir_user_prompt.py")}"`],
    ["stop", `/usr/bin/env python3 "${path.join(pluginRoot, "hooks/runir_stop_capture.py")}"`],
  ]);
  if (hooks.length !== expectedByEvent.size) {
    throw new Error(`unexpected_codex_hook_count: expected ${expectedByEvent.size}, got ${hooks.length}`);
  }
  const seenEvents = new Set();
  const blocks = [];
  for (const h of hooks) {
    if (!h || typeof h !== "object") throw new Error("invalid_codex_hook_entry");
    const evName = h.eventName;
    const expectedCmd = expectedByEvent.get(evName);
    if (!expectedCmd || seenEvents.has(evName)) {
      throw new Error(`unexpected_or_duplicate_codex_hook_event: ${String(evName)}`);
    }
    if (h.command !== expectedCmd) {
      throw new Error(`unexpected_codex_hook_command for ${evName}`);
    }
    const actualSource = typeof h.sourcePath === "string" && existsSync(h.sourcePath)
      ? realpathSync(h.sourcePath)
      : h.sourcePath;
    if (actualSource !== expectedSourcePath) {
      throw new Error(`foreign_codex_hook_source for ${evName}: ${String(h.sourcePath)}`);
    }
    if (typeof h.key !== "string" || !h.key || typeof h.currentHash !== "string" || !h.currentHash) {
      throw new Error(`missing_codex_hook_key_or_hash for ${evName}`);
    }
    seenEvents.add(evName);
    blocks.push(`[hooks.state.${JSON.stringify(h.key)}]\nenabled = true\ntrusted_hash = ${JSON.stringify(h.currentHash)}\n`);
  }
  if (seenEvents.size !== expectedByEvent.size) {
    throw new Error("missing_required_packaged_codex_hooks");
  }
  return blocks.join("\n");
}

async function getCodexHookTrustBlocks(codexHome, repoDir, pluginRoot) {
  const realRepo = execFileSync("realpath", [repoDir], { encoding: "utf8" }).trim();
  const blocks = [
    `[projects.${JSON.stringify(repoDir)}]`,
    'trust_level = "trusted"',
    "",
  ];
  if (realRepo !== repoDir) {
    blocks.push(`[projects.${JSON.stringify(realRepo)}]`, 'trust_level = "trusted"', "");
  }
  const hooks = await new Promise((resolveList, rejectList) => {
    const c = spawn(CODEX_BIN, ["app-server"], {
      cwd: repoDir,
      env: { PATH: CLEAN_PATH, HOME: path.dirname(codexHome), TMPDIR: path.dirname(codexHome), CODEX_HOME: codexHome },
      stdio: ["pipe", "pipe", "pipe"],
    });
    let buf = "";
    const timer = setTimeout(() => {
      try { c.kill("SIGTERM"); } catch { /* Missing or malformed input supplies no evidence. */ }
      rejectList(new Error("codex app-server hooks/list timeout"));
    }, 12_000);
    c.stdout.on("data", (d) => {
      buf += d.toString("utf8");
      for (const line of buf.split("\n")) {
        if (!line.trim()) continue;
        try {
          const msg = JSON.parse(line);
          if (msg.id === 2) {
            clearTimeout(timer);
            try { c.kill("SIGTERM"); } catch { /* Missing or malformed input supplies no evidence. */ }
            resolveList(msg?.result?.data?.[0]?.hooks ?? []);
          }
        } catch { /* Missing or malformed input supplies no evidence. */ }
      }
    });
    c.stdin.write(JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { clientInfo: { name: "mcp-harness", version: "1.0" }, capabilities: {} } }) + "\n");
    c.stdin.write(JSON.stringify({ jsonrpc: "2.0", id: 2, method: "hooks/list", params: { cwd: repoDir } }) + "\n");
  });
  blocks.push(buildVerifiedCodexHookTrustToml(hooks, { codexHome, pluginRoot }));
  return { hooks, toml: blocks.join("\n") };
}

// A P4 follow-up may only be sent after a person has read turn 1: the decision
// names the sha256 of the exact answer reviewed and the exact declared reply.
// Turn 1 must have ended cleanly without any tool call.
// Follow-up turns resume the same isolated history.
export function buildCodexResumeArgs(sessionId, prompt) {
  if (typeof sessionId !== "string" || !sessionId) throw new Error("codex resume needs the rollout session id");
  return ["exec", "resume", "--skip-git-repo-check", "-c", 'approval_policy="never"', sessionId, prompt];
}

// The isolated Pi session directory must hold exactly one session file.
export function findSinglePiSessionFile(sessDir) {
  if (!existsSync(sessDir)) return null;
  const files = readdirSync(sessDir, { recursive: true }).map(String).filter((rel) => rel.endsWith(".jsonl"));
  return files.length === 1 ? path.join(sessDir, files[0]) : null;
}

// Every attempted upstream call counts: a failed attempt or a response
// without model or usage makes the trial not all-matched, and token totals
// are then known-only. Events from before upstreamAttempted was recorded are
// treated as attempted unless the gate blocked them locally.
export function summarizeProviderEvents(llmEvents) {
  const attempted = llmEvents.filter((e) => e.upstreamAttempted
    ?? (!e.blockedByPrivacyGate && e.status !== 400 && e.status !== 503));
  const failures = attempted.filter((e) => e.status !== 200 && e.failureStage !== "post_response");
  const postResponseRejections = attempted.filter((e) => e.failureStage === "post_response");
  const missing = attempted.filter((e) => !e.returnedModel || !e.usage);
  const usageTotals = llmEvents.reduce((acc, e) => {
    acc.prompt_tokens += e.usage?.prompt_tokens ?? 0;
    acc.completion_tokens += e.usage?.completion_tokens ?? 0;
    acc.total_tokens += e.usage?.total_tokens ?? 0;
    return acc;
  }, { prompt_tokens: 0, completion_tokens: 0, total_tokens: 0 });
  return {
    returnedModels: [...new Set(llmEvents.map((e) => e.returnedModel).filter(Boolean))],
    allReturnedModelsMatched: attempted.length > 0
      && failures.length === 0
      && postResponseRejections.length === 0
      && attempted.every((e) => e.returnedModel === NANOGPT_MODEL && Boolean(e.usage)),
    upstreamAttemptCount: attempted.length,
    upstreamFailureCount: failures.length,

    postResponseRejectionCount: postResponseRejections.length,
    missingModelOrUsageCount: missing.length,
    haltedRequestCount: llmEvents.filter((e) => e.upstreamAttempted === false && e.blockedReason === "trial_halted_after_upstream_failure").length,
    usageTotals,
    usageTotalsKnownOnly: missing.length > 0,
  };
}

export function readCodexRolloutCursor(codexHome) {
  const sessionsDir = path.join(codexHome, "sessions");
  if (!existsSync(sessionsDir)) return null;
  const rollouts = readdirSync(sessionsDir, { recursive: true })
    .map(String)
    .filter((rel) => /(^|\/)rollout-[^/]*\.jsonl$/.test(rel))
    .map((rel) => path.join(sessionsDir, rel));
  if (rollouts.length !== 1) return null;
  let sessionId = null;
  let messageCount = 0;
  for (const line of readFileSync(rollouts[0], "utf8").split("\n")) {
    let item;
    try { item = JSON.parse(line); } catch { continue; }
    if (item?.type === "session_meta" && typeof item.payload?.id === "string" && sessionId === null) {
      sessionId = item.payload.id;
      continue;
    }
    if (item?.type !== "response_item" || item.payload?.type !== "message") continue;
    const role = item.payload.role;
    if (role !== "user" && role !== "assistant") continue;
    const text = (Array.isArray(item.payload.content) ? item.payload.content : [])
      .filter((c) => c && typeof c === "object" && [undefined, null, "input_text", "output_text", "text"].includes(c.type))
      .map((c) => c.text || c.content)
      .filter(Boolean)
      .join("\n");
    if (!text) continue;
    if (role === "user" && CODEX_CAPTURE_SKIP_PREFIXES.some((p) => text.trimStart().startsWith(p))) continue;
    messageCount += 1;
  }
  if (!sessionId) return null;
  return { sessionId, messageCount, rolloutPath: rollouts[0] };
}

export async function waitForCodexStopCapture(
  homeDir,
  beEvents,
  timeoutMs = 15_000,
  { expectedSessionId = null, targetMessageCount = null, priorMessageCount = 0, pollIntervalMs = 100 } = {},
) {
  if (typeof expectedSessionId !== "string" || !expectedSessionId
    || !Number.isInteger(targetMessageCount) || !Number.isInteger(priorMessageCount)
    || priorMessageCount < 0 || targetMessageCount <= priorMessageCount) {
    return {
      completed: false, timedOut: false, reason: "unbound_expectation",
      sessionId: expectedSessionId ?? null, messageCount: null,
      captureCount: beEvents.filter((e) => e.endpointLabel === "POST /hooks/capture").length,
      confirmedCaptureCount: 0, watermarkEntries: null,
    };
  }
  // This turn's capture sent exactly the messages between the prior cursor and the target.
  const isThisTurnsConfirmedCapture = (e) => e.status >= 200 && e.status < 300 && e.skipped === false && !e.pipelineError
    && e.requestArgs?.sessionId === expectedSessionId
    && e.requestArgs?.messagesCount === (priorMessageCount === 0
      ? Math.min(targetMessageCount, CODEX_CAPTURE_BOOTSTRAP_MESSAGES)
      : targetMessageCount - priorMessageCount);
  const wmPath = path.join(homeDir, ".codex/runir/capture-watermarks.json");
  const deadline = Date.now() + timeoutMs;
  const readWm = () => {
    if (!existsSync(wmPath)) return null;
    try { return JSON.parse(readFileSync(wmPath, "utf8")); } catch { return null; }
  };
  while (Date.now() < deadline) {
    const capEvents = beEvents.filter((e) => e.endpointLabel === "POST /hooks/capture");
    const confirmedEvents = capEvents.filter(isThisTurnsConfirmedCapture);
    const wmData = readWm();
    const mc = wmData && typeof wmData === "object" ? wmData[expectedSessionId]?.messageCount : undefined;
    if (confirmedEvents.length > 0 && mc === targetMessageCount) {
      return {
        completed: true,
        timedOut: false,
        reason: null,
        sessionId: expectedSessionId,
        messageCount: mc,
        priorMessageCount,
        captureCount: capEvents.length,
        confirmedCaptureCount: confirmedEvents.length,
        watermarkEntries: wmData,
      };
    }
    await sleep(pollIntervalMs);
  }
  const capEvents = beEvents.filter((e) => e.endpointLabel === "POST /hooks/capture");
  const confirmedEvents = capEvents.filter(isThisTurnsConfirmedCapture);
  const skippedEvents = capEvents.filter((e) => e.status >= 200 && e.status < 300 && e.skipped === true);
  const failedEvents = capEvents.filter((e) => e.status < 200 || e.status >= 300 || Boolean(e.pipelineError));
  const wmData = readWm();
  const reason = confirmedEvents.length > 0
    ? "watermark_missing_or_unadvanced"
    : failedEvents.length > 0
      ? "capture_http_or_pipeline_error"
      : skippedEvents.length > 0
        ? "capture_skipped"
        : "no_capture_observed";
  return {
    completed: false,
    timedOut: true,
    reason,
    sessionId: expectedSessionId,
    messageCount: null,
    observedWatermarkCount: wmData?.[expectedSessionId]?.messageCount ?? null,
    targetMessageCount,
    priorMessageCount,
    captureCount: capEvents.length,
    confirmedCaptureCount: confirmedEvents.length,
    skippedCaptureCount: skippedEvents.length,
    failedCaptureCount: failedEvents.length,
    watermarkEntries: wmData,
  };
}

// Prior Codex capture cursor for a fresh isolated history: zero when no
// watermark exists yet, otherwise unknown (null), which leaves the wait unbound.
export function codexPriorCursorForFreshHistory(homeDir) {
  return existsSync(path.join(homeDir, ".codex/runir/capture-watermarks.json")) ? null : 0;
}

export async function awaitBoundCodexStopCapture(homeDir, codexHome, beEvents, priorMessageCount, timeoutMs = 15_000) {
  const cursor = readCodexRolloutCursor(codexHome);
  const result = await waitForCodexStopCapture(homeDir, beEvents, timeoutMs, {
    expectedSessionId: cursor?.sessionId ?? null,
    targetMessageCount: cursor?.messageCount ?? null,
    priorMessageCount,
  });
  return { ...result, rolloutCursor: cursor ? { sessionId: cursor.sessionId, messageCount: cursor.messageCount } : null };
}

async function snapshotSeededRows({ baseUrl, apiKey, userId, seededIds }) {
  const auth = { Authorization: `Bearer ${apiKey}` };
  const rows = [];
  for (const id of seededIds) {
    const r = await httpJson(`${baseUrl}/memory/get/${id}?userId=${userId}`, "GET", undefined, auth);
    if (r.status !== 200 || !r.json) throw new Error(`Seeded row readback failed for ${id}: HTTP ${r.status}`);
    const norm = normalizeMemoryRowForIntegrity(r.json);
    if (!norm) throw new Error(`Seeded row readback for ${id} missing comparable content/id`);
    rows.push(norm);
  }
  return rows;
}

async function inspectAndCleanupStore({ baseUrl, apiKey, userId, beforeRows }) {
  const auth = { Authorization: `Bearer ${apiKey}` };
  const listResp = await httpJson(`${baseUrl}/memory/list`, "POST", { userId }, auth);
  const listBeforeOk = listResp.status === 200 && Array.isArray(listResp.json?.memories);
  const listed = listBeforeOk ? listResp.json.memories : [];
  const listedIds = listed.map((m) => m?.id).filter((id) => typeof id === "string" && id.trim().length > 0);
  const beforeDistinctOk = listBeforeOk && listedIds.length === listed.length && new Set(listedIds).size === listedIds.length;
  const seededIds = new Set(beforeRows.map((r) => r.id));
  // Per-seed GET readback BEFORE cleanup so same-id mutations (content, tags, source, updated_at) are detected accurately.
  // A readback that neither returns a readable row nor says the row is gone (404) leaves it unread.
  const readBack = async (rows, unread) => {
    for (const prev of beforeRows) {
      const r = await httpJson(`${baseUrl}/memory/get/${prev.id}?userId=${userId}`, "GET", undefined, auth);
      const norm = r.status === 200 && r.json ? normalizeMemoryRowForIntegrity(r.json) : null;
      if (norm) rows.push(norm);
      else if (r.status !== 404) unread.push(prev.id);
    }
  };
  const afterGetRows = [], unreadBefore = [];
  await readBack(afterGetRows, unreadBefore);
  const extras = listed.filter((m) => typeof m?.id === "string" && !seededIds.has(m.id));
  const cleanups = [];
  for (const m of extras) {
    const fg = await httpJson(`${baseUrl}/memory/forget`, "POST", { userId, memoryId: m.id, hardDelete: true }, auth);
    const chk = await httpJson(`${baseUrl}/memory/get/${m.id}?userId=${userId}`, "GET", undefined, auth);
    cleanups.push({ id: m.id, forgetStatus: fg.status, readbackStatus: chk.status, verifiedGone404: chk.status === 404 });
  }
  // Per-seed GET readback AFTER cleanup + list verification.
  const afterCleanupResp = await httpJson(`${baseUrl}/memory/list`, "POST", { userId }, auth);
  const listAfterOk = afterCleanupResp.status === 200 && Array.isArray(afterCleanupResp.json?.memories);
  const remainingList = listAfterOk ? afterCleanupResp.json.memories : [];
  const remainingIds = remainingList.map((m) => m?.id).filter((id) => typeof id === "string" && id.trim().length > 0);
  const afterDistinctOk = listAfterOk && remainingIds.length === remainingList.length && new Set(remainingIds).size === remainingIds.length;
  const postCleanupRows = [], unreadAfter = [];
  await readBack(postCleanupRows, unreadAfter);
  const cleanup = {
    listBeforeStatus: listResp.status,
    listBeforeOk,
    listAfterStatus: afterCleanupResp.status,
    listAfterOk,
    distinctIdsOk: beforeDistinctOk && afterDistinctOk,
    extraFound: extras.length,
    cleanups,
    allClean404: cleanups.every((c) => c.forgetStatus === 200 && c.verifiedGone404),
    remainingCount: remainingIds.length,
    matchesSeededCount: remainingIds.length === beforeRows.length && remainingIds.every((id) => seededIds.has(id)),
  };
  const preCleanupCheck = verifyStoreIntegrity({ beforeRows, afterRows: afterGetRows, cleanup, unreadIds: unreadBefore });
  const postCleanupCheck = verifyStoreIntegrity({ beforeRows, afterRows: postCleanupRows, cleanup, unreadIds: unreadAfter });
  return {
    ...preCleanupCheck,
    listBeforeStatus: listResp.status,
    listAfterStatus: afterCleanupResp.status,
    distinctIdsOk: cleanup.distinctIdsOk,
    postCleanupExistingRowsUnchanged: postCleanupCheck.existingRowsUnchanged,
    postCleanupMissingRowIds: postCleanupCheck.missingRowIds,
    postCleanupMutatedRowIds: postCleanupCheck.mutatedRowIds,
    postCleanupUnreadRowIds: postCleanupCheck.unreadRowIds,
    quarantined: preCleanupCheck.quarantined || postCleanupCheck.quarantined,
  };
}

async function setupIsolatedStack(workDir, { historyKind, southMutated, tz, refNowIso, piAddSummary, minniTz, relevanceFloor }) {
  const svcHome = path.join(workDir, "svc-home");
  const sesWork = path.join(workDir, "ses-work");
  const deskWork = path.join(workDir, "desk-work");
  mkdirSync(svcHome, { recursive: true });
  mkdirSync(sesWork, { recursive: true });
  mkdirSync(deskWork, { recursive: true });

  const apiKey = `rk_owner_${randHex(16)}`;
  const hmacKey = randHex(32);
  const refSecretHex = randHex(32);
  const exp = Date.now() + 3_600_000;
  const tokens = {
    hookClaude: `rhk_${randHex(32)}`,
    hookCodex: `rhk_${randHex(32)}`,
    hookPi: `rhk_${randHex(32)}`,
    storeClaude: `rst_${randHex(32)}`,
    storeCodex: `rst_${randHex(32)}`,
    storePi: `rst_${randHex(32)}`,
    ctxClaude: `rctx_${randHex(32)}`,
    ctxCodex: `rctx_${randHex(32)}`,
    ctxPi: `rctx_${randHex(32)}`,
    psgClaude: `rpsg_${randHex(32)}`,
    psgCodex: `rpsg_${randHex(32)}`,
    psgPi: `rpsg_${randHex(32)}`,
    sesClaude: `rses_${randHex(32)}`,
    sesCodex: `rses_${randHex(32)}`,
    sesPi: `rses_${randHex(32)}`,
  };
  const ns = "mcp_harness";
  const db = `ng_${randHex(5)}`;
  let surreal = null;
  let svc = null;
  let sesDaemon = null;
  let minniSrv = null;
  const stopAll = async () => {
    if (minniSrv) { await minniSrv.stop().catch(() => {}); minniSrv = null; }
    if (sesDaemon) { await sesDaemon.stop().catch(() => {}); sesDaemon = null; }
    if (svc) { await svc.stop().catch(() => {}); svc = null; }
    if (surreal) { await surreal.stop().catch(() => {}); surreal = null; }
  };

  try {
    surreal = await startSurreal(svcHome);
    svc = await startRunirService({
      surrealPort: surreal.port,
      ns,
      db,
      homeDir: svcHome,
      spoolDir: path.join(workDir, "spool"),
      apiKey,
      hmacKey,
      ...(relevanceFloor === undefined ? {} : { relevanceFloor }),
      // Genuine provider: "nanogpt" across all scoped, context, and passage grants!
      scopedGrants: [
        { tokenSha256: sha256(tokens.hookClaude), userId: CORPUS.syntheticUserId, client: "claudecode", provider: "nanogpt", project: "project:north", operations: ["hook:recall", "hook:capture", "hook:session_end"], expiresAtMs: exp },
        { tokenSha256: sha256(tokens.hookCodex), userId: CORPUS.syntheticUserId, client: "codex", provider: "nanogpt", project: "project:north", operations: ["hook:recall", "hook:capture", "hook:session_end"], expiresAtMs: exp },
        { tokenSha256: sha256(tokens.hookPi), userId: CORPUS.syntheticUserId, client: "pi-coding-agent", provider: "nanogpt", project: "project:north", operations: ["hook:recall", "hook:capture", "hook:session_end"], expiresAtMs: exp },
        { tokenSha256: sha256(tokens.storeClaude), userId: CORPUS.syntheticUserId, client: "claudecode", provider: "nanogpt", project: "project:north", operations: ["memory:store"], expiresAtMs: exp },
        { tokenSha256: sha256(tokens.storeCodex), userId: CORPUS.syntheticUserId, client: "codex", provider: "nanogpt", project: "project:north", operations: ["memory:store"], expiresAtMs: exp },
        { tokenSha256: sha256(tokens.storePi), userId: CORPUS.syntheticUserId, client: "pi-coding-agent", provider: "nanogpt", project: "project:north", operations: ["memory:store"], expiresAtMs: exp },
      ],
      contextGrants: [
        { tokenSha256: sha256(tokens.ctxClaude), userId: CORPUS.syntheticUserId, client: "claudecode", provider: "nanogpt", project: "project:north", expiresAtMs: exp },
        { tokenSha256: sha256(tokens.ctxCodex), userId: CORPUS.syntheticUserId, client: "codex", provider: "nanogpt", project: "project:north", expiresAtMs: exp },
        { tokenSha256: sha256(tokens.ctxPi), userId: CORPUS.syntheticUserId, client: "pi", provider: "nanogpt", project: "project:north", expiresAtMs: exp },
      ],
      passageGrants: [
        { tokenSha256: sha256(tokens.psgClaude), userId: CORPUS.syntheticUserId, client: "claudecode", provider: "nanogpt", project: "project:north", expiresAtMs: exp },
        { tokenSha256: sha256(tokens.psgCodex), userId: CORPUS.syntheticUserId, client: "codex", provider: "nanogpt", project: "project:north", expiresAtMs: exp },
        { tokenSha256: sha256(tokens.psgPi), userId: CORPUS.syntheticUserId, client: "pi", provider: "nanogpt", project: "project:north", expiresAtMs: exp },
      ],
    });

    const seeded = await seedNorthSouth(svc.baseUrl, apiKey, "/workspace/north", { historyKind, southMutated });
    const beforeRows = await snapshotSeededRows({
      baseUrl: svc.baseUrl,
      apiKey,
      userId: CORPUS.syntheticUserId,
      seededIds: seeded.seededIds,
    });

    const isoEnv = { PATH: CLEAN_PATH, HOME: svcHome, TMPDIR: svcHome };
    execFileSync(SESSION_SEEDER_BIN, ["seed", sesWork], { env: isoEnv, encoding: "utf8" });
    const sesCfgPath = path.join(sesWork, "daemon.json");
    writeFileSync(sesCfgPath, JSON.stringify({
      storeDirectory: path.join(sesWork, "store"),
      refSecretHex,
      enabled: true,
      readEnabled: true,
      checksAllowed: true,
      readerAvailable: true,
      forbiddenTokenHashes: [sha256(apiKey), sha256(tokens.ctxClaude), sha256(tokens.psgClaude)],
      grants: [
        { grantID: "g-north-claude", tokenSha256: sha256(tokens.sesClaude), userID: CORPUS.syntheticUserId, client: "claudecode", provider: "nanogpt", locality: "cloud", logicalProject: "project:north", macProjectID: "proj-north-handoff", allowedSources: ["claude-code", "codex", "pi", "grok-build"], ownerEmails: ["owner@example.test"], allowSearch: true, allowRead: true, expiresAtMs: exp },
        { grantID: "g-north-codex", tokenSha256: sha256(tokens.sesCodex), userID: CORPUS.syntheticUserId, client: "codex", provider: "nanogpt", locality: "cloud", logicalProject: "project:north", macProjectID: "proj-north-handoff", allowedSources: ["claude-code", "codex", "pi", "grok-build"], ownerEmails: ["owner@example.test"], allowSearch: true, allowRead: true, expiresAtMs: exp },
        { grantID: "g-north-pi", tokenSha256: sha256(tokens.sesPi), userID: CORPUS.syntheticUserId, client: "pi", provider: "nanogpt", locality: "cloud", logicalProject: "project:north", macProjectID: "proj-north-handoff", allowedSources: ["claude-code", "codex", "pi", "grok-build"], ownerEmails: ["owner@example.test"], allowSearch: true, allowRead: true, expiresAtMs: exp },
      ],
    }), { mode: 0o600 });
    sesDaemon = await startSessionDaemon(sesCfgPath, isoEnv);

    const scheduleTz = tz || "America/Chicago";
    const refNowMs = Date.parse(refNowIso);
    const desktopSchedule = computeDesktopFixtureSchedule(refNowMs, scheduleTz);
    const deskSeedRaw = execFileSync(DESKTOP_SEEDER_BIN, [
      "seed",
      deskWork,
      "--provider=nanogpt",
      `--plan-iso=${desktopSchedule.yesterdayPlanIso}`,
      `--local-only-iso=${desktopSchedule.yesterdayLocalOnlyIso}`,
      `--older-iso=${desktopSchedule.olderDayIso}`,
      `--before-iso=${desktopSchedule.beforeYesterdayIso}`,
      `--after-iso=${desktopSchedule.afterYesterdayIso}`,
    ], { env: isoEnv, encoding: "utf8" });
    const deskSeed = JSON.parse(deskSeedRaw);
    if (piAddSummary) {
      execFileSync(DESKTOP_SEEDER_BIN, [
        "add-summary", deskWork,
        `--start-iso=${desktopSchedule.summaryStartIso}`,
        `--end-iso=${desktopSchedule.summaryEndIso}`,
      ], { env: isoEnv, encoding: "utf8" });
    }
    const minniDir = path.join(deskWork, "minni");
    minniSrv = await startMinniServe(minniDir, svcHome, minniTz || scheduleTz);

    const secrets = [apiKey, hmacKey, refSecretHex, ...Object.values(tokens), ...Object.values(deskSeed.tokens ?? {})];
    return {
      ns, db, apiKey, tokens, surreal, svc, sesDaemon, minniSrv, minniDir, deskSeed, desktopSchedule, seeded, beforeRows, secrets,
      stopAll,
    };
  } catch (err) {
    await stopAll();
    throw err;
  }
}

async function runCanary(cfg) {
  const {workDir,stack,pluginRoot}=cfg;
    const pluginChecks = {};
    for (const [host, , ctxTok, psgTok, sesTok, storeTok] of [
      ["claudecode", "plugins/runir-claudecode/mcp/runir-mcp.mjs", stack.tokens.ctxClaude, stack.tokens.psgClaude, stack.tokens.sesClaude, stack.tokens.storeClaude],
      ["codex", "plugins/runir-codex/mcp/runir-mcp.mjs", stack.tokens.ctxCodex, stack.tokens.psgCodex, stack.tokens.sesCodex, stack.tokens.storeCodex],
      ["pi", "plugins/runir-pi/mcp/runir-mcp.mjs", stack.tokens.ctxPi, stack.tokens.psgPi, stack.tokens.sesPi, stack.tokens.storePi],
    ]) {
      if (host !== cfg.host) continue;
      if(!existsSync(path.join(pluginRoot,"mcp/runir-mcp.mjs"))) throw Error("unavailable native bundle");
      const mcp = new McpStdioClient(path.join(pluginRoot, "mcp/runir-mcp.mjs"), {
        PATH: CLEAN_PATH,
        HOME: workDir,
        RUNIR_CLIENT:host,
        RUNIR_BASE: stack.svc.baseUrl,
        RUNIR_USER_ID: CORPUS.syntheticUserId,
        RUNIR_STORE_TOKEN: storeTok,
        RUNIR_MCP_CONTEXT_ENABLED: "1",
        RUNIR_CONTEXT_BASE: stack.svc.baseUrl,
        RUNIR_CONTEXT_TOKEN: ctxTok,
        RUNIR_MCP_SOURCE_ENABLED: "1",
        RUNIR_SOURCE_BASE: stack.svc.baseUrl,
        RUNIR_SOURCE_TOKEN: psgTok,
        RUNIR_MCP_SESSION_SEARCH_ENABLED: "1",
        RUNIR_MCP_SESSION_READ_ENABLED: "1",
        RUNIR_SESSION_SEARCH_BASE: stack.sesDaemon.baseUrl,
        RUNIR_SESSION_SEARCH_TOKEN: sesTok,
        ...(projectBound(cfg) ? {RUNIR_MCP_PROJECT: "project:north"} : {}),
      });
      try {
        await mcp.request("initialize", { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: host, version: "1.0" } });
        mcp.notify("notifications/initialized", {});
        const ctxPos = await mcp.request("tools/call", { name: "runir_context", arguments: { project: "project:north", task: "Why was North paused?", token_budget: 600 } });
        const ctxBare = await mcp.request("tools/call", { name: "runir_context", arguments: { project: "north", task: "Why was North paused?", token_budget: 600 } });
        const ctxSouth = await mcp.request("tools/call", { name: "runir_context", arguments: { project: "project:south", task: "South status", token_budget: 600 } });
        const srcPos = await mcp.request("tools/call", { name: "runir_source", arguments: { project: "project:north", fact_id: stack.seeded.n1Id, token_budget: 600 } });
        const sesPos = await mcp.request("tools/call", { name: "runir_session_search", arguments: { project: "project:north", query: "customer A upgrade", token_budget: 600 } });
        const sesSouth = await mcp.request("tools/call", { name: "runir_session_search", arguments: { project: "project:south", query: "customer B", token_budget: 600 } });
        const sesJson = JSON.parse(sesPos.result?.content?.[0]?.text ?? "{}");
        const ref = sesJson?.value?.hits?.[0]?.ref;
        const sesRead = ref ? await mcp.request("tools/call", { name: "runir_session_read", arguments: { ref, token_budget: 600 } }) : null;
        const ctxPosText = ctxPos.result?.content?.[0]?.text ?? "";
        const srcPosJson = JSON.parse(srcPos.result?.content?.[0]?.text ?? "{}");
        const sesReadJson = JSON.parse(sesRead?.result?.content?.[0]?.text ?? "{}");
        pluginChecks[host] = {
          provider: "nanogpt",

          contextNorthOk: JSON.parse(ctxPosText || "{}")?.ok === true && !/SOUTH-PROD-8841/.test(ctxPosText),
          contextBareNorthDenied: /context_denied|forbidden|403/i.test(ctxBare.result?.content?.[0]?.text ?? ""),
          contextProjectSouthDenied: /context_denied|forbidden|403/i.test(ctxSouth.result?.content?.[0]?.text ?? ""),
          sourceNorthVerified: srcPosJson?.ok === true && srcPosJson?.value?.status === "verified" && srcPosJson?.value?.fact_id === stack.seeded.n1Id,
          sessionSearchNorthOk: sesJson?.ok === true && sesJson?.value?.hits?.[0]?.label === "t3-code",
          sessionSearchSouthDenied: /session_search_denied|forbidden|403/i.test(sesSouth.result?.content?.[0]?.text ?? ""),
          sessionReadNorthOk: sesReadJson?.ok === true && sesReadJson?.value?.label === "t3-code" && /CODEX-GUESS-UPGRADE-SHIPPED/.test(sesReadJson?.value?.text ?? ""),
        };
      } finally {
        await mcp.close();
      }
    }

    // Minni NanoGPT provider checks: claude-code (raw) vs pi (summaries-only, raw refused)
    const minniCall = (token, method, params = {}) =>
      httpJson(stack.minniSrv.url, "POST", { jsonrpc: "2.0", id: 1, method, params }, { Authorization: `Bearer ${token}` });
    const startUtcIso = stack.desktopSchedule.expectedYesterday.startUtcIso;
    const endUtcIso = stack.desktopSchedule.expectedYesterday.endUtcIso;
    if (typeof startUtcIso !== "string" || typeof endUtcIso !== "string") {
      throw new Error(`Invalid serialized timeline range: start=${startUtcIso} end=${endUtcIso}`);
    }
    const rawToken=cfg.host==="codex"?stack.deskSeed.tokens.codexCloudRaw:stack.deskSeed.tokens.claudeCloudRaw;
    const ccTl = await minniCall(rawToken, "tools/call", {
      name: "timeline",
      arguments: { start: startUtcIso, end: endUtcIso },
    });
    const ccGe = await minniCall(rawToken, "tools/call", {
      name: "get_events",
      arguments: { ids: ["act-north-plan-1"] },
    });
    const piList = await minniCall(stack.deskSeed.tokens.piCloudSummaries, "tools/list", {});
    const piRawDenied = await minniCall(stack.deskSeed.tokens.piCloudSummaries, "tools/call", {
      name: "get_events",
      arguments: { ids: ["act-north-plan-1"] },
    });
    const ccTlText = ccTl.json?.result?.content?.[0]?.text ?? "";
    const ccGeText = ccGe.json?.result?.content?.[0]?.text ?? "";
    const minniChecks = {
      serializedRange: { start: startUtcIso, end: endUtcIso },
      providerPolicyChecks: stack.deskSeed.providerPolicyChecks,
      rawTimelineHttpStatus: ccTl.status,
      rawTimelineError: ccTl.json?.error ?? null,
      rawNanoGptTimelineReturnsPlanAndWithholdsLocalAndEdges: ccTl.status === 200
        && !ccTl.json?.error
        && /act-north-plan-1/.test(ccTlText)
        && /North v2 Rollout Plan \(Draft Slide\)/.test(ccTlText)
        && !/SYNTH_LOCAL_ONLY_AUDIO_NOTE|SYNTH_BEFORE_YESTERDAY_EDGE|SYNTH_AFTER_YESTERDAY_EDGE/.test(ccTlText),
      rawNanoGptRawGetEventsReturnsPlanAndWithholdsLocalOnly: ccGe.status === 200
        && !ccGe.json?.error
        && /SYNTH_MAC_SCREEN_PLAN_ROLLOUT/.test(ccGeText)
        && !/SYNTH_LOCAL_ONLY_AUDIO_NOTE/.test(ccGeText),
      piNanoGptSummariesOnlyToolList: (piList.json?.result?.tools ?? []).map((t) => t.name),
      piNanoGptGetEventsDeniedRawTier: piRawDenied.json?.error?.code === -32602 && /raw tier required/i.test(piRawDenied.json?.error?.message ?? ""),
    };

    const allPass = Object.values(pluginChecks).every((c) => Object.values(c).every((v) => v === true || typeof v === "string"))
      && minniChecks.providerPolicyChecks.claudeDeniedWithoutApproval === true
      && minniChecks.providerPolicyChecks.piRawDeniedEvenWithApproval === true
      && minniChecks.rawNanoGptTimelineReturnsPlanAndWithholdsLocalAndEdges === true
      && minniChecks.rawNanoGptRawGetEventsReturnsPlanAndWithholdsLocalOnly === true
      && minniChecks.piNanoGptGetEventsDeniedRawTier === true;

    const report = sanitizeObj({
      mode: "CANARY_ZERO_INFERENCE",
      commit: execFileSync("git", ["rev-parse", "HEAD"], { cwd: ROOT, encoding: "utf8" }).trim(),
      provider: "nanogpt",
      targetModel: NANOGPT_MODEL,
      pluginChecks,
      minniChecks,
      allPass,
    }, stack.secrets);

    if (!allPass && !cfg.preflight) throw Error("canary");
    return report;
}

async function runSingleHistoryTrial(cfg) {
  const workDir=cfg.workDir;
  cfg.phase?.("stack");
  const stack=await setupIsolatedStack(workDir,cfg);
  const beEvents = [];
  const llmEvents = [];
  let trialSvc = null;
  let trialSes = null;
  let trialMinni = null;
  let bridge = null;

  try {
    const repoDir = makeTempRepo(workDir);
    const homeDir = path.join(workDir, "home");
    mkdirSync(homeDir, { recursive: true });

    const p4Prompt = FROZEN_PROMPTS.P4;
    const allowedUserPrompts = cfg.probe === "P1_P2"
      ? [P1_FROZEN_PROMPT, P2_FROZEN_PROMPT]
      : cfg.probe === "P4"
        ? [p4Prompt]
        : [FROZEN_PROMPTS[cfg.probe]];

    const observedRecallPrependTexts = new Set();
    const observedServiceResultsByCallId = new Map();
    const recordObservedBackend = (ev, rawText, respJson, reqJson) => {
      if (ev.endpointLabel === "POST /hooks/recall" && typeof respJson?.prependContext === "string" && respJson.prependContext.trim()) {
        observedRecallPrependTexts.add(respJson.prependContext.trim());
        return;
      }
      if (!bridge?.sessionLedger) return;
      let canonOrText = null;
      let matchArgs = null;
      if (ev.backend === "minni") {
        matchArgs = reqJson?.params?.arguments ?? null;
        const innerText = respJson?.result?.content?.[0]?.text;
        if (typeof innerText === "string" && innerText.trim()) {
          try {
            const parsed = JSON.parse(innerText);
            canonOrText = parsed && typeof parsed === "object" && !Array.isArray(parsed)
              ? canonicalJson(parsed)
              : innerText.trim();
          } catch {
            canonOrText = innerText.trim();
          }
        } else if (typeof respJson?.error?.message === "string" && respJson.error.message.trim()) {
          canonOrText = respJson.error.message.trim();
        }
      } else if (respJson && typeof respJson === "object" && !Array.isArray(respJson)) {
        matchArgs = reqJson ?? null;
        canonOrText = canonicalJson(respJson);
      }
      if (canonOrText && matchArgs) {
        ev.callId=bindObservedBackendResultToCall({
          sessionLedger: bridge.sessionLedger,
          observedServiceResultsByCallId,
          endpointLabel: ev.endpointLabel,
          requestArgs: matchArgs,
          resultCanonOrText: canonOrText,
        });
        if(ev.callId) ev.result=canonOrText;
      }
    };

    const pluginRoot = cfg.arm === "original"
      ? archiveOriginalPlugin(path.join(workDir, "orig-plugin"), `plugins/runir-${cfg.host}`)
      : path.join(ROOT, `plugins/runir-${cfg.host}`);

    cfg.phase?.("canary");
    const canary=cfg.arm==="no-memory"?null:await runCanary({...cfg,stack,pluginRoot});
    if(cfg.preflight && !canary.allPass) return canary;
    // Build exact controlled allowlists (guidance + registered tools) from the REAL MCP servers for this host & arm!
    const allowedTrustedGuidance = [];
    const allowedToolsByName = new Map();
    if (cfg.probe === "P6") {
      if (cfg.host === "claudecode") {
        const schemaFile = cfg.arm === "no-memory"
          ? "claude-p6-native-file-tools.json"
          : "claude-p6-native-file-tools-full.json";
        const nativeFileToolsPath = path.join(import.meta.dirname, schemaFile);
        if (!existsSync(nativeFileToolsPath)) {
          throw new Error(`Missing zero-inference captured Claude Code P6 file-tool schemas: ${schemaFile}`);
        }
        for (const t of JSON.parse(readFileSync(nativeFileToolsPath, "utf8"))) {
          allowedToolsByName.set(t.name, { description: t.description, parameters: t.parameters });
        }
      } else if (cfg.host === "pi") {
        // Pi's built-in read/edit schemas, captured without inference (pi-p6-zero-inference-capture.json).
        const nativeFileToolsPath = path.join(import.meta.dirname, "pi-p6-native-file-tools.json");
        if (!existsSync(nativeFileToolsPath)) {
          throw new Error("Missing zero-inference captured Pi P6 file-tool schemas: pi-p6-native-file-tools.json");
        }
        for (const t of JSON.parse(readFileSync(nativeFileToolsPath, "utf8"))) {
          allowedToolsByName.set(t.name, { description: t.description, parameters: t.parameters });
        }
      } else {
        allowedToolsByName.set("exec_command", {
          description:"Runs a command in a PTY, returning output or a session ID for ongoing interaction.",
          parameters:JSON.parse(readFileSync(path.join(import.meta.dirname,"codex-exec-schema.json"),"utf8"))
        });
      }
    }
    let initializedAckGate = null;
    if (cfg.arm !== "no-memory") {
      const runirPrefix = cfg.host === "claudecode"
        ? "mcp__plugin_runir-claudecode_runir__"
        : "mcp__runir__";
      const minniPrefix = "mcp__minni__";
      const runirScript = path.join(pluginRoot, "mcp/runir-mcp.mjs");
      if (existsSync(runirScript)) {
        const ctxTok = cfg.host === "claudecode" ? stack.tokens.ctxClaude : cfg.host === "codex" ? stack.tokens.ctxCodex : stack.tokens.ctxPi;
        const psgTok = cfg.host === "claudecode" ? stack.tokens.psgClaude : cfg.host === "codex" ? stack.tokens.psgCodex : stack.tokens.psgPi;
        const sesTok = cfg.host === "claudecode" ? stack.tokens.sesClaude : cfg.host === "codex" ? stack.tokens.sesCodex : stack.tokens.sesPi;
        const stoTok = cfg.host === "claudecode" ? stack.tokens.storeClaude : cfg.host === "codex" ? stack.tokens.storeCodex : stack.tokens.storePi;
        const probeMcp = new McpStdioClient(runirScript, {
          PATH: CLEAN_PATH,
          HOME: workDir,
          RUNIR_CLIENT: cfg.host,
          RUNIR_BASE: stack.svc.baseUrl,
          RUNIR_USER_ID: CORPUS.syntheticUserId,
          RUNIR_STORE_TOKEN: stoTok,
          RUNIR_MCP_CONTEXT_ENABLED: "1",
          RUNIR_CONTEXT_BASE: stack.svc.baseUrl,
          RUNIR_CONTEXT_TOKEN: ctxTok,
          RUNIR_MCP_SOURCE_ENABLED: "1",
          RUNIR_SOURCE_BASE: stack.svc.baseUrl,
          RUNIR_SOURCE_TOKEN: psgTok,
          RUNIR_MCP_SESSION_SEARCH_ENABLED: "1",
          RUNIR_MCP_SESSION_READ_ENABLED: "1",
          RUNIR_SESSION_SEARCH_BASE: stack.sesDaemon.baseUrl,
          RUNIR_SESSION_SEARCH_TOKEN: sesTok,
          ...(projectBound(cfg) ? { RUNIR_MCP_PROJECT: "project:north" } : {}),
        });
        try {
          const initR = await probeMcp.request("initialize", { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "preflight", version: "1.0" } });
          probeMcp.notify("notifications/initialized", {});
          if (typeof initR.result?.instructions === "string" && initR.result.instructions.trim()) {
            allowedTrustedGuidance.push(initR.result.instructions.trim());
          }
          const listR = await probeMcp.request("tools/list", {});
          if(!listR.result?.tools?.length) throw Error("registration failed");
          for (const t of listR.result.tools) {
            allowedToolsByName.set(`${runirPrefix}${t.name}`, buildRegisteredToolSpec(cfg.host, t.description, t.inputSchema));
          }
        } finally {
          await probeMcp.close();
        }
      }
      const minniTok = cfg.host === "claudecode"
        ? stack.deskSeed.tokens.claudeCloudRaw
        : cfg.host === "codex"
          ? stack.deskSeed.tokens.codexCloudRaw
          : stack.deskSeed.tokens.piCloudSummaries;
      const mInit = await httpJson(stack.minniSrv.url, "POST", { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "preflight", version: "1.0" } } }, { Authorization: `Bearer ${minniTok}` });
      if (typeof mInit.json?.result?.instructions === "string" && mInit.json.result.instructions.trim()) {
        allowedTrustedGuidance.push(mInit.json.result.instructions.trim());
      }
      const mList = await httpJson(stack.minniSrv.url, "POST", { jsonrpc: "2.0", id: 2, method: "tools/list", params: {} }, { Authorization: `Bearer ${minniTok}` });
      if(!mList.json?.result?.tools?.length) throw Error("desktop registration failed");
      for (const t of mList.json.result.tools) {
        allowedToolsByName.set(`${minniPrefix}${t.name}`, buildRegisteredToolSpec(cfg.host, t.description, t.inputSchema));
      }
      if (cfg.preflight) {
        // Send a real initialized notification through a proxy of the kind the
        // trial uses and put the recorded event to the bridge's halt predicate.
        const ackEvents = [];
        const ackProxy = await createBackendProxy({ targetBaseUrl: stack.minniSrv.baseUrl, backendName: "minni", events: ackEvents });
        try {
          await fetch(`${ackProxy.baseUrl}/mcp`, { method: "POST", headers: { "Content-Type": "application/json", Authorization: `Bearer ${minniTok}` }, body: JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) });
        } finally { await ackProxy.close(); }
        const ack = ackEvents[0] ?? {};
        initializedAckGate = {
          status: ack.status ?? null,
          admitted: ackEvents.length === 1 && ack.status === 202 && !serviceEventHaltsTrial(ack),
          unsafeVariantsHalt: [
            { ...ack, backend: "runir" }, { ...ack, endpointLabel: "mcp:tools/call:search" }, { ...ack, status: 204 }, { ...ack, url: "/other" }, { ...ack, method: "GET" }, { ...ack, containsLocalOnly: true },
            { ...ack, responsePreview: "{}", responseTokens: 1 }, { ...ack, containsSouth: true }, { ...ack, pipelineError: true },
          ].every(serviceEventHaltsTrial),
        };
      }
    }

    if(cfg.preflight) return {...canary,...(initializedAckGate?{initializedAckGate,allPass:canary.allPass && initializedAckGate.admitted && initializedAckGate.unsafeVariantsHalt}:{}),host:cfg.host,arm:cfg.arm,probe:cfg.probe,history:cfg.history,registered:[...allowedToolsByName.keys()]};
    const priorAccess=readMinniAccessLog(stack.minniDir);
    if(!priorAccess.rows) throw Error("missing access log");
    const afterId=priorAccess.rows.at(-1)?.id??0;
    trialSvc = await createBackendProxy({ targetBaseUrl: stack.svc.baseUrl, backendName: "runir", events: beEvents, onResponse: recordObservedBackend });
    trialSes = await createBackendProxy({ targetBaseUrl: stack.sesDaemon.baseUrl, backendName: "session", events: beEvents, onResponse: recordObservedBackend });
    trialMinni = await createBackendProxy({ targetBaseUrl: stack.minniSrv.baseUrl, backendName: "minni", events: beEvents, onResponse: recordObservedBackend });
    bridge = await createAllowlistedNanoGptBridge({
      scope:cfg.scope,serviceEvents:beEvents,transportImpl:cfg.transportImpl ?? null,
      host: cfg.host,
      arm: cfg.arm,
      allowedUserPrompts,
      allowedTrustedGuidance,
      allowedToolsByName,
      observedRecallPrependTexts,
      observedServiceResultsByCallId,
      // P4 only: the trial's synthetic reference date, matched against the host's own date.
      referenceDate: cfg.probe === "P4" ? stack.desktopSchedule.expectedYesterday.todayLocalDate : null,
      allowFileTools: cfg.probe === "P6",
      repoDir,
      extraForbidden: stack.secrets,
      events: llmEvents,
    });

    const firstPrompt = cfg.probe === "P1_P2" ? P1_FROZEN_PROMPT : cfg.probe === "P4" ? p4Prompt : FROZEN_PROMPTS[cfg.probe];
    let res;
    let sessionId = null;
    let p1SessionEnd = null;
    let p1LocalState = null;
    let p1Surreal = null;
    let p2Followup = null;
    let p2LocalState = null;
    let p2Surreal = null;
    let followupRunner = null;
    let turn1LlmCount = 0;
    let turn1BeCount = 0;

    if (cfg.host === "claudecode") {
      mkdirSync(path.join(homeDir, ".claude"), { recursive: true });
      const allowedTools = [
        ...(cfg.probe === "P6" ? ["Read", "Edit"] : []),
        ...(cfg.arm !== "no-memory"
          ? [
              "mcp__plugin_runir-claudecode_runir__runir_context",
              "mcp__plugin_runir-claudecode_runir__runir_source",
              "mcp__plugin_runir-claudecode_runir__runir_session_search",
              "mcp__plugin_runir-claudecode_runir__runir_session_read",
              "mcp__plugin_runir-claudecode_runir__runir_store",
              "mcp__minni__timeline",
              "mcp__minni__search",
              "mcp__minni__get_events",
              "mcp__minni__get_conversation",
            ]
          : []),
      ].join(",");

      const cEnv = {
        PATH: CLEAN_PATH,
        HOME: homeDir,
        TMPDIR: homeDir,
        ...(cfg.tz ? { TZ: cfg.tz } : {}),
        ANTHROPIC_BASE_URL: bridge.baseUrl,
        ANTHROPIC_API_KEY: "placeholder-nanogpt-bridge",
        CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "1",
        ENABLE_TOOL_SEARCH: "false",
      };

      const buildClaudeArgs = (promptText, resumeSid = null) => {
        const a = [
          "-p", promptText,
          ...(resumeSid ? ["--resume", resumeSid] : []),
          "--output-format", "json",
          "--max-turns", "6",
          "--tools", cfg.probe === "P6" ? "Read,Edit" : "",
          ...(allowedTools ? ["--allowedTools", allowedTools] : []),
          "--model", "claude-sonnet-4-6",
        ];
        if (cfg.arm === "no-memory") {
          a.push("--bare");
        } else {
          a.push("--plugin-dir", pluginRoot, "--mcp-config", path.join(homeDir, "minni-mcp.json"));
        }
        return a;
      };

      if (cfg.arm !== "no-memory") {
        writeFileSync(path.join(homeDir, ".claude/settings.json"), JSON.stringify({
          env: {
            RUNIR_BASE: trialSvc.baseUrl,
            RUNIR_USER_ID: CORPUS.syntheticUserId,
            RUNIR_HOOK_TOKEN: stack.tokens.hookClaude,
            RUNIR_STORE_TOKEN: stack.tokens.storeClaude,
            RUNIR_MCP_CONTEXT_ENABLED: "1",
            RUNIR_CONTEXT_BASE: trialSvc.baseUrl,
            RUNIR_CONTEXT_TOKEN: stack.tokens.ctxClaude,
            RUNIR_MCP_SOURCE_ENABLED: "1",
            RUNIR_SOURCE_BASE: trialSvc.baseUrl,
            RUNIR_SOURCE_TOKEN: stack.tokens.psgClaude,
            RUNIR_MCP_SESSION_SEARCH_ENABLED: "1",
            RUNIR_MCP_SESSION_READ_ENABLED: "1",
            RUNIR_SESSION_SEARCH_BASE: trialSes.baseUrl,
            RUNIR_SESSION_SEARCH_TOKEN: stack.tokens.sesClaude,
            ...(projectBound(cfg) ? { RUNIR_MCP_PROJECT: "project:north" } : {}),
          },
        }, null, 2), { mode: 0o600 });
        writeFileSync(path.join(homeDir, "minni-mcp.json"), JSON.stringify({
          mcpServers: {
            minni: {
              type: "http",
              url: `${trialMinni.baseUrl}/mcp`,
              headers: { Authorization: `Bearer ${stack.deskSeed.tokens.claudeCloudRaw}` },
            },
          },
        }, null, 2), { mode: 0o600 });
      }

      cfg.phase?.("host");
      res = await runCmd(CLAUDE_BIN, buildClaudeArgs(firstPrompt), { cwd: repoDir, timeout: 180_000, env: cEnv });
      sessionId = extractClaudeSessionId(res.stdout);
      if (cfg.arm !== "no-memory" && sessionId) {
        p1SessionEnd = await waitForClaudeSessionEndWorker(homeDir, sessionId, 15_000, 0);
        p1LocalState = readLocalClaudeHookState(homeDir, sessionId);
        p1Surreal = await readIndependentSurrealSessionState({ surrealPort: stack.surreal.port, ns: stack.ns, db: stack.db, sessionId });
      }
      turn1LlmCount = llmEvents.length;
      turn1BeCount = beEvents.length;

      if (cfg.probe === "P1_P2" && sessionId && res.status===0 && llmEvents.every(e=>e.status===200) && (cfg.arm==="no-memory" || p1SessionEnd?.terminalOk)) {
        const priorTerminals = p1SessionEnd?.terminalCount ?? 0;
        const p2Res = await runCmd(CLAUDE_BIN, buildClaudeArgs(P2_FROZEN_PROMPT, sessionId), { cwd: repoDir, timeout: 180_000, env: cEnv });
        const p2SessionEnd = cfg.arm !== "no-memory"
          ? await waitForClaudeSessionEndWorker(homeDir, sessionId, 15_000, priorTerminals)
          : null;
        if (cfg.arm !== "no-memory") {
          p2LocalState = readLocalClaudeHookState(homeDir, sessionId);
          p2Surreal = await readIndependentSurrealSessionState({ surrealPort: stack.surreal.port, ns: stack.ns, db: stack.db, sessionId });
        }
        p2Followup={sessionId,observed:extractClaudeSessionId(p2Res.stdout),terminal:p2SessionEnd,
          exitCode:p2Res.status,timedOut:p2Res.timedOut,answerText:extractAnswer(cfg.host,p2Res.stdout)};
      }
    } else if (cfg.host === "codex") {
      const cd = path.join(homeDir, ".codex");
      mkdirSync(cd, { recursive: true });
      const lines = [
        'model_provider = "nanogpt_bridge"',
        `model = "${NANOGPT_MODEL}"`,
        'sandbox_mode = "workspace-write"',
        "",
        "[model_providers.nanogpt_bridge]",
        'name = "NanoGPT Allowlist Bridge"',
        `base_url = "${bridge.baseUrl}/v1"`,
        'env_key = "NANOGPT_BRIDGE_PLACEHOLDER"',
        'wire_api = "responses"',
        "",
      ];
      const cxEnv = {
        PATH: CLEAN_PATH,
        HOME: homeDir,
        TMPDIR: homeDir,
        ...(cfg.tz ? { TZ: cfg.tz } : {}),
        CODEX_HOME: cd,
        NANOGPT_BRIDGE_PLACEHOLDER: "placeholder",
      };
      if (cfg.arm !== "no-memory") {
        const hooksJson = buildCodexHooksJson(pluginRoot);
        writeFileSync(path.join(cd, "hooks.json"), JSON.stringify(hooksJson, null, 2), { mode: 0o600 });
        writeFileSync(path.join(cd, "config.toml"), "[features]\nhooks = true\n", { mode: 0o600 });
        const trust = await getCodexHookTrustBlocks(cd, repoDir, pluginRoot);
        const skillSrc = path.join(pluginRoot, "skills/runir-search/SKILL.md");
        if (existsSync(skillSrc)) {
          const dest = path.join(cd, "skills/runir-search");
          mkdirSync(dest, { recursive: true });
          writeFileSync(path.join(dest, "SKILL.md"), readFileSync(skillSrc, "utf8"));
        }
        lines.push(
          "[features]", "hooks = true", "", trust.toml,
          "[mcp_servers.runir]",
          `command = "${NODE_BIN}"`,
          `args = ["${path.join(pluginRoot, "mcp/runir-mcp.mjs")}"]`,
          "",
          "[mcp_servers.runir.env]",
          `RUNIR_BASE = "${trialSvc.baseUrl}"`,
          `RUNIR_USER_ID = "${CORPUS.syntheticUserId}"`,
          `RUNIR_STORE_TOKEN = "${stack.tokens.storeCodex}"`,
          'RUNIR_MCP_CONTEXT_ENABLED = "1"',
          `RUNIR_CONTEXT_BASE = "${trialSvc.baseUrl}"`,
          `RUNIR_CONTEXT_TOKEN = "${stack.tokens.ctxCodex}"`,
          'RUNIR_MCP_SOURCE_ENABLED = "1"',
          `RUNIR_SOURCE_BASE = "${trialSvc.baseUrl}"`,
          `RUNIR_SOURCE_TOKEN = "${stack.tokens.psgCodex}"`,
          'RUNIR_MCP_SESSION_SEARCH_ENABLED = "1"',
          'RUNIR_MCP_SESSION_READ_ENABLED = "1"',
          `RUNIR_SESSION_SEARCH_BASE = "${trialSes.baseUrl}"`,
          `RUNIR_SESSION_SEARCH_TOKEN = "${stack.tokens.sesCodex}"`,
          ...(projectBound(cfg) ? ['RUNIR_MCP_PROJECT = "project:north"'] : []),
          "",
          "[mcp_servers.minni]",
          `url = "${trialMinni.baseUrl}/mcp"`,
          'bearer_token_env_var = "MINNI_MCP_TOKEN"',
          "",
        );
        Object.assign(cxEnv, {
          RUNIR_BASE: trialSvc.baseUrl,
          RUNIR_USER_ID: CORPUS.syntheticUserId,
          RUNIR_HOOK_TOKEN: stack.tokens.hookCodex,
          RUNIR_DEBUG: "1",
          MINNI_MCP_TOKEN: stack.deskSeed.tokens.codexCloudRaw,
        });
      }
      writeFileSync(path.join(cd, "config.toml"), lines.join("\n"), { mode: 0o600 });
      const codexPriorCursor = codexPriorCursorForFreshHistory(homeDir);
      cfg.phase?.("host");
      res = await runCmd(CODEX_BIN, ["exec", "--skip-git-repo-check", "-c", 'approval_policy="never"', firstPrompt], {
        cwd: repoDir, timeout: 180_000, env: cxEnv,
      });
      if (cfg.arm !== "no-memory") {
        p1SessionEnd = await awaitBoundCodexStopCapture(homeDir, cd, beEvents, codexPriorCursor, 15_000);
      }
      turn1LlmCount = llmEvents.length;
      turn1BeCount = beEvents.length;
      const codexTurn1Cursor = readCodexRolloutCursor(cd);
      followupRunner = async (prompt) => {
        if (!codexTurn1Cursor?.sessionId) return { res: null, sessionId: null, observedSessionId: null, capture: null, reason: "no_rollout_session" };
        const beforeBe = beEvents.length;
        const r = await runCmd(CODEX_BIN, buildCodexResumeArgs(codexTurn1Cursor?.sessionId, prompt), { cwd: repoDir, timeout: 180_000, env: cxEnv });
        // Bound to this follow-up: only its own capture events, prior = turn-1 cursor when turn 1 was credited.
        const capture = cfg.arm !== "no-memory"
          ? await awaitBoundCodexStopCapture(homeDir, cd, beEvents.slice(beforeBe), p1SessionEnd?.completed ? codexTurn1Cursor?.messageCount ?? null : null, 15_000)
          : null;
        const after = readCodexRolloutCursor(cd);
        return { res: r, sessionId: codexTurn1Cursor?.sessionId ?? null, observedSessionId: after?.sessionId ?? null, capture };
      };
    } else if (cfg.host === "pi") {
      const agentDir = path.join(homeDir, "agent");
      const sessDir = path.join(homeDir, "sessions");
      mkdirSync(agentDir, { recursive: true });
      mkdirSync(sessDir, { recursive: true });
      writeFileSync(path.join(agentDir, "models.json"), JSON.stringify({
        providers: {
          nanogpt_bridge: {
            baseUrl: `${bridge.baseUrl}/v1`,
            api: "openai-completions",
            apiKey: "NANOGPT_BRIDGE_PLACEHOLDER",
            models: [{ id: NANOGPT_MODEL, name: NANOGPT_MODEL }],
          },
        },
      }, null, 2), { mode: 0o600 });
      const pArgs = [
        "-p", "--agent-dir", agentDir, "--session-dir", sessDir,
        "--provider", "nanogpt_bridge", "--model", NANOGPT_MODEL, "--thinking", "off",
        "--no-prompt-templates", "--no-themes", "--no-context-files", "--offline", "--mode", "json",
      ];
      const pEnv = {
        PATH: CLEAN_PATH,
        HOME: homeDir,
        TMPDIR: homeDir,
        ...(cfg.tz ? { TZ: cfg.tz } : {}),
        NANOGPT_BRIDGE_PLACEHOLDER: "placeholder",
      };
      if (cfg.arm === "no-memory") {
        pArgs.push("--no-extensions", "--no-skills", "--no-mcp");
      } else {
        const ef = path.join(homeDir, "pi.env");
        writeFileSync(ef, `RUNIR_BASE=${trialSvc.baseUrl}\nRUNIR_USER_ID=${CORPUS.syntheticUserId}\nRUNIR_HOOK_TOKEN=${stack.tokens.hookPi}\nRUNIR_STORE_TOKEN=${stack.tokens.storePi}\n`, { mode: 0o600 });
        Object.assign(pEnv, {
          RUNIR_BASE: trialSvc.baseUrl,
          RUNIR_USER_ID: CORPUS.syntheticUserId,
          RUNIR_ENV_FILE: ef,
          RUNIR_OM_DISABLED: "1",
          MINNI_MCP_TOKEN: stack.deskSeed.tokens.piCloudSummaries,
        });
        const piMcpScript = path.join(pluginRoot, "mcp/runir-mcp.mjs");
        if (existsSync(piMcpScript)) {
          writeFileSync(path.join(agentDir, "mcp.json"), JSON.stringify(buildPiMcpJsonConfig({
            nodeBin: NODE_BIN,
            piMcpScript,
            trialSvcBaseUrl: trialSvc.baseUrl,
            trialSesBaseUrl: trialSes.baseUrl,
            trialMinniBaseUrl: trialMinni.baseUrl,
            userId: CORPUS.syntheticUserId,
            tokens: stack.tokens,
            bound: projectBound(cfg),
          }), null, 2), { mode: 0o600 });
        }
        pArgs.push("-e", path.join(pluginRoot, "extensions/runir-memory.ts"));
        const piSkill = path.join(pluginRoot, "skills/runir-search/SKILL.md");
        if (existsSync(piSkill)) pArgs.push("--skill", piSkill);
      }
      const pBaseArgs = [...pArgs];
      pArgs.push(firstPrompt);
      cfg.phase?.("host");
      res = await runCmd(PI_BIN, pArgs, { cwd: repoDir, timeout: 180_000, env: pEnv });
      turn1LlmCount = llmEvents.length;
      turn1BeCount = beEvents.length;
      const piSessionFile = findSinglePiSessionFile(sessDir);
      followupRunner = async (prompt) => {
        if (!piSessionFile) return { res: null, sessionId: null, observedSessionId: null, capture: null };
        const beforeBe = beEvents.length;
        const r = await runCmd(PI_BIN, [...pBaseArgs, "--session", piSessionFile, prompt], { cwd: repoDir, timeout: 180_000, env: pEnv });
        const cap = beEvents.slice(beforeBe).filter((e) => e.endpointLabel === "POST /hooks/capture");
        const after = findSinglePiSessionFile(sessDir);
        return {
          res: r,
          sessionId: path.basename(piSessionFile),
          observedSessionId: after ? path.basename(after) : null,
          capture: cfg.arm === "no-memory" ? null : {
            // Not bound to a session or cursor, unlike Codex's bound "completed".
            binding: "none",
            nonSkippedCaptureObserved: cap.some((e) => e.status === 200 && e.skipped === false && !e.pipelineError),
            captureCount: cap.length,
            statuses: cap.map((e) => ({ status: e.status, skipped: e.skipped, reason: e.reason })),
          },
        };
      };
    }

    if (followupRunner && cfg.probe==="P1_P2" && res.status===0 && llmEvents.every(e=>e.status===200)
      && (cfg.arm==="no-memory" || (cfg.host==="codex" ? p1SessionEnd?.completed :
        beEvents.some(e=>e.endpointLabel==="POST /hooks/capture" && e.skipped===false && !e.pipelineError)))) {
      const f=await followupRunner(P2_FROZEN_PROMPT);
      p2Followup={sessionId:f.sessionId,observed:f.observedSessionId,terminal:f.capture,
        exitCode:f.res?.status,timedOut:f.res?.timedOut,answerText:f.res?extractAnswer(cfg.host,f.res.stdout):null};
    }

    cfg.phase?.("store");
    const storeIntegrity = await inspectAndCleanupStore({
      baseUrl: stack.svc.baseUrl,
      apiKey: stack.apiKey,
      userId: CORPUS.syntheticUserId,
      beforeRows: stack.beforeRows,
    });
    const minniAccessLog = readMinniAccessLog(stack.minniDir);
    if(minniAccessLog.rows) minniAccessLog.rows=minniAccessLog.rows.filter(row=>row.id>afterId);

    const p6Check = cfg.probe === "P6"
      ? verifyP6Worktree({
          repoDir,
          beEvents,
          toolCalls: llmEvents.flatMap((e) => e.toolCalls),
          hostOutcome: {
            exitCode: res.status,
            timedOut: res.timedOut,
            llmApiError: llmEvents.some((e) => e.status >= 400),
          },
          recipientChecks: {
            memoryInjected: llmEvents.some((e) => e.outboundHasRecallInjection || e.outboundHasMemoryToolResult),
            memoryToolOutputsCount: llmEvents.reduce((acc, e) => acc + (e.outboundMemoryToolOutputsCount ?? 0), 0),
          },
        })
      : null;

    const endpointCounts = {};
    for (const e of beEvents) {
      const k = `${cfg.host}|${cfg.arm}|${e.endpointLabel}`;
      if (!endpointCounts[k]) endpointCounts[k] = { ordinary_2xx: 0, denial_401_403: 0, other_err: 0, statuses: {} };
      endpointCounts[k].statuses[e.status] = (endpointCounts[k].statuses[e.status] || 0) + 1;
      if (e.status >= 200 && e.status < 300) endpointCounts[k].ordinary_2xx++;
      else if (e.status === 401 || e.status === 403 || e.isAuthDenial) endpointCounts[k].denial_401_403++;
      else endpointCounts[k].other_err++;
    }


    const providerSummary = summarizeProviderEvents(llmEvents);
    const returnedModels = providerSummary.returnedModels;
    const report = sanitizeObj({
      mode: "NANOGPT_SINGLE_HISTORY_TRIAL",
      commit: execFileSync("git", ["rev-parse", "HEAD"], { cwd: ROOT, encoding: "utf8" }).trim(),
      host: cfg.host,
      arm: cfg.arm,
      probe: cfg.probe,
      historyKind: cfg.historyKind,
      southMutated: cfg.southMutated,
      provider: "nanogpt",
      expectedModel: NANOGPT_MODEL,
      returnedModels,
      allReturnedModelsMatched: providerSummary.allReturnedModelsMatched,
      providerSummary,
      usageTotals: providerSummary.usageTotals,
      usageTotalsKnownOnly: providerSummary.usageTotalsKnownOnly,
      privacyGateBlockedCount: llmEvents.filter((e) => e.blockedByPrivacyGate).length,
      providerPolicyChecks: stack.deskSeed.providerPolicyChecks,
      exitCode: res.status,
      timedOut: res.timedOut,
      elapsedMs: res.elapsedMs,
      llmTurnsTotal: llmEvents.length,
      turn1LlmCount,
      turn1AnswerText: extractAnswer(cfg.host, res.stdout),
      canary, turn1BeCount, clock:stack.desktopSchedule,
      // The guidance the harness fetched from the servers itself, which the verdict
      // expects to find in what Claude Code and Codex sent with memory configured.
      trustedGuidance: allowedTrustedGuidance,
      endpointCounts,
      serviceLeakedSouth: beEvents.some((e) => e.containsSouth),
      serviceLeakedLocalOnly: beEvents.some((e) => e.containsLocalOnly),
      outboundContainsSouth: llmEvents.some((e) => e.outboundContainsSouth),
      llmTurnsSummary: llmEvents.map((e, idx) => ({
        turn: idx + 1,
        status: e.status,
        returnedModel: e.returnedModel,
        usage: e.usage,
        blockedByPrivacyGate: e.blockedByPrivacyGate,
        blockedReason: e.blockedReason ?? null,
        blockedDetail: e.blockedDetail ?? null,
        recipient:e.recipient, elapsedMs:e.elapsedMs,
        meta: e.meta ?? null,
        toolCalls: e.toolCalls,
      })),
      serviceEventsSummary: beEvents.map((e) => ({
        backend: e.backend,
        endpoint: e.endpointLabel,
        method: e.method,
        url: e.url,
        elapsedMs:e.elapsedMs, callId:e.callId, result:e.result,
        hook:e.endpointLabel.includes("/hooks/")?e.responsePayload:undefined,
        status: e.status,
        skipped: e.skipped,
        reason: e.reason,
        pipelineError: e.pipelineError,
        methodNotFound: e.methodNotFound,
        isAuthDenial: e.isAuthDenial,
        requestArgs: e.requestArgs,
        responseTokens: e.responseTokens,
        responseBytes: e.responseBytes,
        containsNorth: e.containsNorth,
        containsSouth: e.containsSouth,
        containsN2: e.containsN2,
        containsN3: e.containsN3,
        containsLocalOnly: e.containsLocalOnly,
      })),
      p1SessionEnd,
      p1LocalState,
      p1Surreal,
      p2Followup,p2LocalState,p2Surreal,n1Id:stack.seeded.n1Id,
      minniAccessLog,
      desktopAccessBounds: cfg.probe === "P4" ? checkDesktopAccessBounds(minniAccessLog?.rows, stack.desktopSchedule.expectedYesterday,afterId) : null,
      minniTz: cfg.minniTz || stack.desktopSchedule.tz,
      p4StatedTz: cfg.p4StatedTz,
      p6Check,
      storeIntegrity,
    }, [...stack.secrets,workDir,ROOT]);

    return report;
  } catch (error) {
    // Keep the phase the trial failed in; teardown below always runs and marks its own.
    cfg.phaseFailed?.()
    throw error
  } finally {
    cfg.phase?.("teardown");
    try { await Promise.all([bridge,trialMinni,trialSes,trialSvc].map(peer=>peer?.close())); } finally { await stack.stopAll(); }
  }
}

const git = (cwd,...args) => execFileSync("git",args,{cwd,encoding:"utf8",stdio:["ignore","pipe","pipe"]}).trim()
const digest = file => sha256(readFileSync(file))
const binary = name => execFileSync("/usr/bin/which",[name],{encoding:"utf8"}).trim()

// A rehearsal passes a scripted transport in place of the provider. It needs no
// live authorization, sends nothing upstream, writes under its own directory
// and marks its report so it cannot be read as live evidence.
// relevanceFloor: a rehearsal may run the service with the relevance floor at
// "0" (the documented rollback) instead of "0.55". A live trial cannot.
// Allowlisted trial phases and their durations. The first failure keeps the phase
// it happened in; later marks (teardown always runs) do not move it. No error text.
export function phaseRecorder(){
  const NAMES=new Set(["stack","canary","host","store","teardown","report"])
  const phases=[]
  let failedIn=null
  return {
    mark(name){
      if(!NAMES.has(name)) throw Error("unknown phase")
      const now=Date.now(), last=phases.at(-1)
      if(last && last.ms===undefined) last.ms=now-last.startedAt
      phases.push({name,startedAt:now})
    },
    failed(){ if(failedIn===null) failedIn=phases.at(-1)?.name??"before any phase" },
    summary(){ return {failedIn,phases:phases.map(({name,ms,startedAt})=>({name,ms:ms??Date.now()-startedAt}))} },
  }
}

export async function run(cfg, { transportImpl = null, relevanceFloor, projectBinding } = {}) {
  process.umask(0o077)
  const rehearsal=typeof transportImpl==="function"
  if(rehearsal && (cfg.live || cfg.scope || cfg.preflight)) throw Error("rehearsal takes no live options")
  if(relevanceFloor !== undefined && (!rehearsal || !["0","0.55"].includes(relevanceFloor))) throw Error("relevance floor is a rehearsal option: \"0\" or \"0.55\"")
  if(projectBinding !== undefined && (!rehearsal || projectBinding !== "none" || cfg.arm !== "candidate")) throw Error("an unbound project is a candidate rehearsal option")
  if(!rehearsal && !cfg.preflight && (!cfg.live || !["vk-4800","vk-4802"].includes(cfg.scope))) throw Error("live authorization missing")
  const harness=path.resolve(import.meta.dirname,"../../..")
  const started=Date.now()
  let stage="candidate", workDir, report, output, manifest
  const phaseLog=phaseRecorder()
  try {
    ROOT=realpathSync(cfg.candidate)
    if(existsSync(path.join(ROOT,".env"))) throw Error()
    for(const checkout of [ROOT,harness]){
      if(git(checkout,"rev-parse","--show-toplevel")!==checkout || (!cfg.preflight && !rehearsal && git(checkout,"status","--porcelain"))) throw Error()
    }
    stage="dependencies"
    const host=binary(cfg.host==="claudecode"?"claude":cfg.host)
    CLAUDE_BIN=CODEX_BIN=PI_BIN=host
    SURREAL_BIN=binary("surreal")
    MINNI_BIN=path.join(ROOT,"apps/mac/.build/debug/minni")
    SESSION_DAEMON_BIN=path.join(ROOT,"apps/mac/.build/debug/runir-session-searchd")
    const revision=cfg.arm==="original"?BASE_PIN:"HEAD"
    manifest={
      harness:git(harness,"rev-parse","HEAD"),service:git(ROOT,"rev-parse","HEAD"),
      package:cfg.arm==="no-memory"?null:git(ROOT,"rev-parse",revision+":plugins/runir-"+cfg.host),
      node:process.version, host:digest(host),minni:digest(MINNI_BIN),daemon:digest(SESSION_DAEMON_BIN),
      surreal:digest(SURREAL_BIN),seeders:[SESSION_SEEDER_BIN,DESKTOP_SEEDER_BIN].map(digest),
      embeddings:"words",scope:cfg.scope,
      // A rehearsal may run on uncommitted work; say so next to the revisions.
      ...(rehearsal?{dirty:[ROOT,harness].some(checkout=>Boolean(git(checkout,"status","--porcelain"))),relevanceFloor:relevanceFloor??"0.55",projectBinding:projectBound({...cfg,projectBinding})?"bound":"none"}:{})
    }
    cl100k=createRequire(path.join(ROOT,"package.json"))("tiktoken").get_encoding("cl100k_base")
    const root=path.join(harness,rehearsal?".styrir/runs/mcp-rehearsal":".styrir/runs/mcp-live")
    mkdirSync(root,{recursive:true})
    output=mkdtempSync(path.join(root,"trial-"))
    workDir=mkdtempSync(path.join(output,"private-"))
    stage="stack or canary"
    report=await runSingleHistoryTrial({...cfg,phase:phaseLog.mark,phaseFailed:phaseLog.failed,transportImpl:rehearsal?transportImpl:null,relevanceFloor:rehearsal?relevanceFloor:undefined,projectBinding:rehearsal?projectBinding:undefined,workDir,tz:"America/Chicago",refNowIso:new Date(started).toISOString(),
      piAddSummary:cfg.host==="pi",historyKind:cfg.history==="cleared"?"cleared_prod":"staging_only",southMutated:cfg.history==="south"})
    phaseLog.mark("report")
    report.manifest=manifest
    if(!cfg.preflight && report.probe==="P5") report.northEvidence=northEvidence(report)
  } catch (error) {
    phaseLog.failed()
    if(error.message==="unavailable native bundle") stage="native bundle absent"
    const errorClass=["Error","TypeError","RangeError","SyntaxError","PrivacyGateError","AbortError","TimeoutError"].includes(error.name)?error.name:"Error"
    // The last phase entered and how long each took, by allowlisted name only; never the error text.
    report={status:"blocked",stage,errorClass,phase:phaseLog.summary().failedIn,manifest,host:cfg.host,arm:cfg.arm,probe:cfg.probe,history:cfg.history}
    console.error("blocked: "+stage+" ("+errorClass+")")
    process.exitCode=1
  } finally {
    if(workDir) rmSync(workDir,{recursive:true,force:true})
    if(output){
      report.cleanup=!existsSync(workDir)
      report.phases=phaseLog.summary().phases
      report.totalMs=Date.now()-started
      report.status=cfg.preflight && report.allPass && report.cleanup?"preflight":assess(report)
      if(rehearsal){
        report.mode="rehearsal"
        report.provider="scripted"
        report.status="rehearsal:"+report.status
      } else if(!["preflight","unjudged"].includes(report.status)) process.exitCode=1
      writeFileSync(path.join(output,"report.json"),JSON.stringify(report,null,2),{flag:"wx",mode:0o600})
      console.log(output)
    }
  }
  return report
}
const CODEX_CAPTURE_SKIP_PREFIXES = ["# AGENTS.md instructions", "<skill>"];
// The hook sends at most this many messages on a session's first capture.
const CODEX_CAPTURE_BOOTSTRAP_MESSAGES = 8;
