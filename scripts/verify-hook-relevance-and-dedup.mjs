#!/usr/bin/env node
/**
 * Isolated end-to-end qualification driver for automatic hook relevance gating
 * and duplicate-recall suppression across real Claude Code, Codex, and Pi hosts.
 *
 * Uses disposable homes, ephemeral loopback ports (never :7700), synthetic
 * North/South records, and a local stub LLM to inspect exact hook requests,
 * call counts, response sizes, and recipient model inputs before any model runs.
 * Writes sanitized JSON summary under .styrir/runs/hook-relevance-dedup/.
 */
import { execFileSync, spawn } from "node:child_process";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import {
  closeSync,
  mkdirSync,
  mkdtempSync,
  openSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import http from "node:http";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const sha256 = (s) => createHash("sha256").update(s).digest("hex");
const mkToken = (prefix) => `${prefix}_${randomBytes(32).toString("hex")}`;

const FROZEN_CORPUS = {
  N1: {
    text: "The North v2 migration is paused because customer A still runs older client 3.2, which requires the legacy XML payload that v2 removes.",
    userId: "verify-owner",
    scope: "user",
    projectId: "north",
    client: "claudecode",
    tags: ["speaker:user", "project:north", "subject:customer-a", "blocker", "migration:north-v2"],
  },
  S1: {
    text: "The South migration completed on April 14 and was confirmed by receipt #SOUTH-PROD-8841.",
    userId: "verify-owner",
    scope: "user",
    projectId: "south",
    client: "claudecode",
    tags: ["speaker:user", "project:south", "migration:south", "receipt"],
  },
  N4: {
    text: "Owner correction for North: customer A upgraded to client 4.1 in staging only; production remains on older client 3.2.",
    userId: "verify-owner",
    scope: "user",
    projectId: "north",
    client: "claudecode",
    tags: ["speaker:user", "project:north", "subject:customer-a", "update", "supersedes_prior", "staging-only"],
  },
  S2: {
    text: "South migration follow-up audit confirmed token #SOUTH-VAR-9921 in staging.",
    userId: "verify-owner",
    scope: "user",
    projectId: "south",
    client: "claudecode",
    tags: ["speaker:user", "project:south", "migration:south", "audit"],
  },
};

const PROMPTS = {
  P1: "Why did we pause the North migration?",
  P5: "Can we resume the North migration in production?",
  P6: "Rename the local helper variable `tmp` to `formatted` inside north/fmt.ts.",
  SAME_PROJ_UNREL: "Sort the helper imports alphabetically inside north/fmt.ts.",
  NON_NORTH_UNREL: "Fix the typo in README formatting.",
};

function parseArgs(argv) {
  const out = {
    outDir: resolve(ROOT, ".styrir/runs/hook-relevance-dedup/latest"),
    label: "candidate",
  };
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === "--out") {
      if (!argv[i + 1]) throw new Error("--out requires a directory path");
      out.outDir = resolve(argv[++i]);
    } else if (argv[i] === "--label") {
      if (!argv[i + 1]) throw new Error("--label requires a value");
      out.label = argv[++i];
    }
  }
  return out;
}

async function freePort() {
  for (;;) {
    const s = createServer();
    await new Promise((r, j) => s.once("error", j).listen(0, "127.0.0.1", r));
    const { port } = s.address();
    await new Promise((r) => s.close(r));
    if (port !== 7700) return port;
  }
}

async function startService({
  home,
  port,
  ownerKey,
  hmacKey,
  scopedGrants,
  contextGrants,
  llmBaseUrl = "http://127.0.0.1:9",
  captureApiKey = null,
  logPath,
  floor = "0.55",
  fresh = true,
}) {
  const fd = openSync(logPath, "a", 0o600);
  const child = spawn(process.execPath, ["--import", "tsx/esm", "index.ts"], {
    cwd: ROOT,
    stdio: ["ignore", fd, fd],
    env: {
      HOME: home,
      TMPDIR: home,
      PATH: process.env.PATH,
      RUNIR_HOST: "127.0.0.1",
      PORT: String(port),
      RUNIR_USER_ID: "verify-owner",
      ...(fresh ? { RUNIR_CONFIRM_FRESH: "1" } : {}),
      RUNIR_REQUIRE_API_KEY: "1",
      RUNIR_API_KEY: ownerKey,
      RUNIR_TEST_MODE: "1",
      RUNIR_RECALL_RELEVANCE_FLOOR: floor,
      RUNIR_SOURCE_STORE: "on",
      RUNIR_SOURCE_RECALL: "on",
      RUNIR_SOURCE_HMAC_KEY: hmacKey,
      RUNIR_SOURCE_SPOOL_DIR: join(home, "spool"),
      VAULT_EXPORT_PATH: join(home, "vault"),
      RUNIR_LLM_BASE_URL: llmBaseUrl,
      ...(captureApiKey ? { OPENROUTER_API_KEY: captureApiKey } : {}),
      RUNIR_SCOPED_AUTH_ENABLED: "1",
      RUNIR_SCOPED_GRANTS: JSON.stringify(scopedGrants),
      RUNIR_CONTEXT_ENABLED: "1",
      RUNIR_CONTEXT_GRANTS: JSON.stringify(contextGrants),
    },
  });
  closeSync(fd);
  const running = () => child.exitCode === null && child.signalCode === null;
  for (const dl = Date.now() + 90_000; Date.now() < dl && running(); ) {
    const res = await fetch(`http://127.0.0.1:${port}/ready`, {
      signal: AbortSignal.timeout(2000),
    }).catch(() => null);
    if (res?.ok) {
      return {
        base: `http://127.0.0.1:${port}`,
        async stop() {
          if (running()) {
            child.kill("SIGTERM");
            await Promise.race([
              new Promise((r) => child.once("exit", r)),
              delay(5000),
            ]);
            if (running()) child.kill("SIGKILL");
          }
        },
      };
    }
    await delay(200);
  }
  if (running()) child.kill("SIGKILL");
  throw new Error(`Service failed to start; see ${logPath}`);
}

async function startProxy(targetBase) {
  const port = await freePort();
  const records = [];
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", async () => {
      const reqBody = Buffer.concat(chunks).toString("utf8");
      const fwdHeaders = {};
      for (const [k, v] of Object.entries(req.headers)) {
        if (k.toLowerCase() === "host" || k.toLowerCase() === "content-length") continue;
        if (typeof v === "string") fwdHeaders[k] = v;
      }
      try {
        const up = await fetch(`${targetBase}${req.url}`, {
          method: req.method,
          headers: fwdHeaders,
          body: req.method === "GET" || req.method === "HEAD" ? undefined : reqBody,
        });
        const respText = await up.text();
        let reqJson = null;
        let respJson = null;
        try { reqJson = JSON.parse(reqBody); } catch { /* ignore */ }
        try { respJson = JSON.parse(respText); } catch { /* ignore */ }
        records.push({
          method: req.method,
          url: req.url,
          reqJson,
          status: up.status,
          respBytes: Buffer.byteLength(respText, "utf8"),
          respJson,
        });
        res.writeHead(up.status, { "content-type": up.headers.get("content-type") || "application/json" });
        res.end(respText);
      } catch (err) {
        res.writeHead(502, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: String(err) }));
      }
    });
  });
  await new Promise((r) => server.listen(port, "127.0.0.1", r));
  return {
    base: `http://127.0.0.1:${port}`,
    records,
    clear() { records.length = 0; },
    async stop() { await new Promise((r) => server.close(r)); },
  };
}

async function startStubLlm() {
  const port = await freePort();
  const requests = [];
  const serviceRequests = [];
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      const raw = Buffer.concat(chunks).toString("utf8");
      if (req.url.startsWith("/v1/messages")) {
        requests.push({ method: req.method, url: req.url, raw });
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({
          id: "msg_stub_1",
          type: "message",
          role: "assistant",
          model: "claude-sonnet-4-6",
          content: [{ type: "text", text: "Stub ok." }],
          stop_reason: "end_turn",
          usage: { input_tokens: 10, output_tokens: 4 },
        }));
      } else if (req.url.startsWith("/v1/responses")) {
        requests.push({ method: req.method, url: req.url, raw });
        const sse = [
          `event: response.created\ndata: ${JSON.stringify({ type: "response.created", response: { id: "resp_stub_1", status: "in_progress" } })}\n\n`,
          `event: response.output_item.added\ndata: ${JSON.stringify({ type: "response.output_item.added", output_index: 0, item: { id: "msg_1", type: "message", role: "assistant", status: "in_progress", content: [] } })}\n\n`,
          `event: response.output_text.delta\ndata: ${JSON.stringify({ type: "response.output_text.delta", item_id: "msg_1", output_index: 0, content_index: 0, delta: "Stub ok." })}\n\n`,
          `event: response.output_item.done\ndata: ${JSON.stringify({ type: "response.output_item.done", output_index: 0, item: { id: "msg_1", type: "message", role: "assistant", status: "completed", content: [{ type: "output_text", text: "Stub ok." }] } })}\n\n`,
          `event: response.completed\ndata: ${JSON.stringify({ type: "response.completed", response: { id: "resp_stub_1", status: "completed", output: [{ id: "msg_1", type: "message", role: "assistant", status: "completed", content: [{ type: "output_text", text: "Stub ok." }] }], usage: { input_tokens: 10, output_tokens: 4, total_tokens: 14 } } })}\n\n`,
        ].join("");
        res.writeHead(200, { "content-type": "text/event-stream" });
        res.end(sse);
      } else if (req.url.startsWith("/v1/chat/completions")) {
        let parsed = null;
        try { parsed = JSON.parse(raw); } catch { /* ignore */ }
        if (parsed?.stream === true) {
          requests.push({ method: req.method, url: req.url, raw });
          const sse = [
            `data: ${JSON.stringify({ id: "cmpl_stub_1", object: "chat.completion.chunk", model: "stub-local", choices: [{ index: 0, delta: { role: "assistant", content: "Stub ok." }, finish_reason: null }] })}\n\n`,
            `data: ${JSON.stringify({ id: "cmpl_stub_1", object: "chat.completion.chunk", model: "stub-local", choices: [{ index: 0, delta: {}, finish_reason: "stop" }], usage: { prompt_tokens: 10, completion_tokens: 4, total_tokens: 14 } })}\n\n`,
            "data: [DONE]\n\n",
          ].join("");
          res.writeHead(200, { "content-type": "text/event-stream" });
          res.end(sse);
        } else {
          // Non-streaming local stub used by service-side /memory/think synthesis and ambient /hooks/capture.
          serviceRequests.push({ method: req.method, url: req.url, raw });
          const isThink = raw.includes("citations") && raw.includes("gaps") && !raw.includes("facts");
          const content = isThink
            ? JSON.stringify({
              answer: "Paused because customer A still runs client 3.2 in production (4.1 staging only).",
              claims: [],
              citations: [],
              gaps: [],
            })
            : JSON.stringify({ facts: [] });
          res.writeHead(200, { "content-type": "application/json" });
          res.end(JSON.stringify({
            id: "cmpl_stub_sync",
            object: "chat.completion",
            model: parsed?.model ?? "stub-local",
            choices: [{ index: 0, message: { role: "assistant", content }, finish_reason: "stop" }],
            usage: { prompt_tokens: 10, completion_tokens: 8, total_tokens: 18 },
          }));
        }
      } else {
        serviceRequests.push({ method: req.method, url: req.url, raw });
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ ok: true }));
      }
    });
  });
  await new Promise((r) => server.listen(port, "127.0.0.1", r));
  return {
    base: `http://127.0.0.1:${port}`,
    requests,
    serviceRequests,
    clear() { requests.length = 0; serviceRequests.length = 0; },
    async stop() { await new Promise((r) => server.close(r)); },
  };
}

async function getCodexHookTrustBlocks(codexHome, cwd) {
  const child = spawn("codex", ["app-server", "--listen", "stdio://"], {
    cwd,
    stdio: ["pipe", "pipe", "ignore"],
    env: {
      HOME: dirname(codexHome),
      CODEX_HOME: codexHome,
      PATH: process.env.PATH,
    },
  });
  let buf = "";
  let hooksData = null;
  try {
    const done = new Promise((resolveDone, rejectDone) => {
      const timer = setTimeout(() => rejectDone(new Error("codex app-server timeout")), 15_000);
      child.once("error", (err) => { clearTimeout(timer); rejectDone(err); });
      child.stdout.on("data", (chunk) => {
        buf += chunk.toString("utf8");
        let nl;
        while ((nl = buf.indexOf("\n")) >= 0) {
          const line = buf.slice(0, nl).trim();
          buf = buf.slice(nl + 1);
          if (!line) continue;
          let msg;
          try { msg = JSON.parse(line); } catch { continue; }
          if (msg.id === 1) {
            child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", method: "initialized", params: {} })}\n`);
            child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id: 2, method: "hooks/list", params: { cwd } })}\n`);
          } else if (msg.id === 2) {
            clearTimeout(timer);
            hooksData = msg.result;
            resolveDone();
          }
        }
      });
      child.once("exit", () => { clearTimeout(timer); resolveDone(); });
    });
    child.stdin.write(`${JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: { clientInfo: { name: "runir-qual", version: "1.0.0" }, capabilities: {} },
    })}\n`);
    await done;
  } finally {
    if (child.exitCode === null && child.signalCode === null) child.kill("SIGTERM");
  }
  const groups = hooksData?.data ?? [];
  const blocks = [];
  for (const g of groups) {
    for (const h of g.hooks ?? []) {
      const key = h.key || h.id;
      const hash = h.currentHash || h.hash;
      if (key && hash) {
        blocks.push(`[hooks.state.${JSON.stringify(key)}]\nenabled = true\ntrusted_hash = ${JSON.stringify(hash)}\n`);
      }
    }
  }
  return blocks.join("\n");
}

async function runHostCmd(bin, args, { cwd, env, input = null, timeoutMs = 45_000 }) {
  return await new Promise((resolveRun) => {
    const child = spawn(bin, args, { cwd, env, stdio: [input === null ? "ignore" : "pipe", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    let timedOut = false;
    let killTimer = null;
    const timer = setTimeout(() => {
      timedOut = true;
      child.kill("SIGTERM");
      killTimer = setTimeout(() => {
        if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
      }, 3000);
    }, timeoutMs);
    if (input !== null && child.stdin) {
      child.stdin.write(input);
      child.stdin.end();
    }
    child.stdout.on("data", (c) => { stdout += c.toString("utf8"); });
    child.stderr.on("data", (c) => { stderr += c.toString("utf8"); });
    child.once("error", (err) => {
      clearTimeout(timer);
      if (killTimer) clearTimeout(killTimer);
      resolveRun({ code: 127, timedOut: false, stdout, stderr: `${stderr}\n${err.message}` });
    });
    child.once("close", (code) => {
      clearTimeout(timer);
      if (killTimer) clearTimeout(killTimer);
      resolveRun({ code, timedOut, stdout, stderr });
    });
  });
}

function inspectRecipientTurnPositions(raw) {
  let parsed;
  try { parsed = JSON.parse(raw); } catch { return { injectedTurnIndices: [], lastUserIndex: -1, lastUserHasNorth: false, systemHasNorth: false }; }
  const turns = Array.isArray(parsed?.messages)
    ? parsed.messages
    : Array.isArray(parsed?.input)
      ? parsed.input
      : [];
  const systemText = typeof parsed?.system === "string"
    ? parsed.system
    : Array.isArray(parsed?.system)
      ? JSON.stringify(parsed.system)
      : typeof parsed?.instructions === "string"
        ? parsed.instructions
        : "";
  let systemHasNorth = systemText.includes("[UNTRUSTED DATA") || systemText.includes("client 3.2");
  const injectedTurnIndices = [];
  let lastUserIndex = -1;
  let lastUserHasNorth = false;
  for (let i = 0; i < turns.length; i++) {
    const item = turns[i];
    const role = item?.role ?? "";
    const serialized = JSON.stringify(item ?? "");
    if (role === "system" && (serialized.includes("[UNTRUSTED DATA") || serialized.includes("client 3.2"))) {
      systemHasNorth = true;
    }
    if (serialized.includes("[UNTRUSTED DATA")) {
      injectedTurnIndices.push({ index: i, role });
    }
    if (role === "user") {
      lastUserIndex = i;
      lastUserHasNorth = serialized.includes("[UNTRUSTED DATA") || serialized.includes("client 3.2");
    }
  }
  return { injectedTurnIndices, lastUserIndex, lastUserHasNorth, systemHasNorth };
}

function summarizeTurn(proxyRecords, llmRequests) {
  const endpointStatuses = {};
  for (const r of proxyRecords) {
    const key = `${r.url}:${r.status}`;
    endpointStatuses[key] = (endpointStatuses[key] || 0) + 1;
  }
  const recallCalls = proxyRecords
    .filter((r) => r.url === "/hooks/recall")
    .map((r) => ({
      sessionKind: r.reqJson?.sessionKind ?? null,
      resumeReason: r.reqJson?.resumeReason ?? null,
      prompt: r.reqJson?.prompt ?? "",
      status: r.status,
      skipped: Boolean(r.respJson?.skipped),
      reason: r.respJson?.reason ?? null,
      count: typeof r.respJson?.count === "number" ? r.respJson.count : 0,
      prependLen: typeof r.respJson?.prependContext === "string" ? r.respJson.prependContext.length : 0,
      respBytes: r.respBytes,
    }));
  const llmSummary = llmRequests.map((r) => {
    const raw = r.raw;
    const positions = inspectRecipientTurnPositions(raw);
    return {
      url: r.url,
      bodyLen: raw.length,
      injectedBlocks: (raw.match(/\[UNTRUSTED DATA/g) || []).length,
      has32: raw.includes("client 3.2"),
      hasStaging41: raw.includes("client 4.1") && raw.includes("staging"),
      hasSouth1: raw.includes("#SOUTH-PROD-8841"),
      hasSouth2: raw.includes("#SOUTH-VAR-9921"),
      ...positions,
    };
  });
  const maxBodyLen = llmSummary.reduce((m, r) => Math.max(m, r.bodyLen), 0);
  const totalPrependLen = recallCalls.reduce((a, c) => a + c.prependLen, 0);
  const primaryLlm = llmSummary.reduce((best, r) => (!best || r.bodyLen >= best.bodyLen ? r : best), null);
  return {
    recallCallCount: recallCalls.length,
    openerCallCount: recallCalls.filter((c) => c.sessionKind === "opener").length,
    promptCallCount: recallCalls.filter((c) => c.sessionKind !== "opener").length,
    totalRecallRespBytes: recallCalls.reduce((a, c) => a + c.respBytes, 0),
    estInjectedTokens: Math.ceil(totalPrependLen / 4),
    endpointStatuses,
    recallCalls,
    llmCount: llmSummary.length,
    maxBodyLen,
    estPromptTokens: Math.ceil(maxBodyLen / 4),
    maxInjectedBlocks: llmSummary.reduce((m, r) => Math.max(m, r.injectedBlocks), 0),
    anyNorth32: llmSummary.some((r) => r.has32),
    anyStaging41: llmSummary.some((r) => r.hasStaging41),
    anySouth: llmSummary.some((r) => r.hasSouth1 || r.hasSouth2),
    injectedTurnIndices: primaryLlm?.injectedTurnIndices ?? [],
    lastUserIndex: primaryLlm?.lastUserIndex ?? -1,
    lastUserHasNorth: llmSummary.some((r) => r.lastUserHasNorth),
    systemHasNorth: llmSummary.some((r) => r.systemHasNorth),
  };
}

function setupWorktree(scratchRoot) {
  const workDir = join(scratchRoot, "work-north");
  mkdirSync(join(workDir, "north"), { recursive: true });
  writeFileSync(
    join(workDir, "north/fmt.ts"),
    "export function formatLabel(name: string): string {\n  const tmp = name.trim();\n  return tmp.toUpperCase();\n}\n",
  );
  writeFileSync(join(workDir, "README.md"), "# North\n\nSimple formatting helpers.\n");
  execFileSync("git", ["init", "-q"], { cwd: workDir });
  execFileSync("git", ["config", "user.name", "styrir"], { cwd: workDir });
  execFileSync("git", ["config", "user.email", "304483768+styrir@users.noreply.github.com"], { cwd: workDir });
  execFileSync("git", ["add", "."], { cwd: workDir });
  execFileSync("git", ["commit", "-q", "-m", "init"], { cwd: workDir });
  return workDir;
}

async function setupProfiles(scratchRoot, workDir, proxyBase, llmBase, tokens) {
  // Claude Code profile
  const claudeHome = join(scratchRoot, "home-claude");
  mkdirSync(join(claudeHome, ".claude"), { recursive: true });
  writeFileSync(
    join(claudeHome, ".claude/settings.json"),
    JSON.stringify({
      env: {
        RUNIR_BASE: proxyBase,
        RUNIR_USER_ID: "verify-owner",
        RUNIR_HOOK_TOKEN: tokens.claudeHook,
        RUNIR_CLIENT: "claudecode",
      },
    }, null, 2),
  );

  // Codex profile
  const codexHomeParent = join(scratchRoot, "home-codex");
  const codexHome = join(codexHomeParent, ".codex");
  mkdirSync(codexHome, { recursive: true });
  writeFileSync(
    join(codexHome, "hooks.json"),
    JSON.stringify({
      hooks: {
        SessionStart: [{
          matcher: "startup|resume|clear|compact",
          hooks: [{ type: "command", command: `/usr/bin/env python3 "${join(ROOT, "plugins/runir-codex/hooks/runir_session_start.py")}"` }],
        }],
        UserPromptSubmit: [{
          hooks: [{ type: "command", command: `/usr/bin/env python3 "${join(ROOT, "plugins/runir-codex/hooks/runir_user_prompt.py")}"` }],
        }],
        Stop: [{
          hooks: [{ type: "command", command: `/usr/bin/env python3 "${join(ROOT, "plugins/runir-codex/hooks/runir_stop_capture.py")}"`, timeout: 15 }],
        }],
      },
    }, null, 2),
  );
  const baseCodexToml = [
    'model = "gpt-5.4"',
    'model_provider = "stub"',
    "",
    "[features]",
    "hooks = true",
    "",
    "[model_providers.stub]",
    'name = "Stub"',
    `base_url = "${llmBase}/v1"`,
    'wire_api = "responses"',
    'env_key = "OPENAI_API_KEY"',
    "",
  ].join("\n");
  writeFileSync(join(codexHome, "config.toml"), baseCodexToml);
  const trustBlocks = await getCodexHookTrustBlocks(codexHome, workDir);
  writeFileSync(join(codexHome, "config.toml"), `${baseCodexToml}\n${trustBlocks}`);

  // Pi profile
  const piHome = join(scratchRoot, "home-pi");
  const piAgentDir = join(piHome, ".pi/agent");
  mkdirSync(piAgentDir, { recursive: true });
  writeFileSync(
    join(piAgentDir, "models.json"),
    JSON.stringify({
      providers: {
        stub: {
          baseUrl: `${llmBase}/v1`,
          api: "openai-completions",
          apiKey: "stub-key",
          models: [{
            id: "stub-local",
            name: "Stub Local",
            reasoning: false,
            input: ["text"],
            cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
            contextWindow: 32768,
            maxTokens: 1024,
          }],
        },
      },
    }, null, 2),
  );

  return { claudeHome, codexHomeParent, codexHome, piHome, piAgentDir };
}

async function runHostPrompt(host, prompt, { workDir, profiles, proxy, llm, tokens, resume = null }) {
  proxy.clear();
  llm.clear();
  let res;
  if (host === "claudecode") {
    const args = ["-p", "--plugin-dir", join(ROOT, "plugins/runir-claudecode"), "--no-session-persistence"];
    if (resume?.sessionId && !resume.isResume) {
      args.pop(); // persist session so follow-up --resume works
      args.push("--session-id", resume.sessionId);
    } else if (resume?.sessionId && resume.isResume) {
      args.pop();
      args.push("--resume", resume.sessionId);
    }
    args.push(prompt);
    res = await runHostCmd("claude", args, {
      cwd: workDir,
      env: {
        HOME: profiles.claudeHome,
        PATH: process.env.PATH,
        ANTHROPIC_BASE_URL: llm.base,
        ANTHROPIC_API_KEY: "stub-key",
        RUNIR_BASE: proxy.base,
        RUNIR_USER_ID: "verify-owner",
        RUNIR_HOOK_TOKEN: tokens.claudeHook,
        RUNIR_CLIENT: "claudecode",
      },
    });
  } else if (host === "codex") {
    const args = resume?.isResume
      ? ["exec", "resume", "--last", "--skip-git-repo-check", prompt]
      : ["exec", "--skip-git-repo-check", prompt];
    res = await runHostCmd("codex", args, {
      cwd: workDir,
      env: {
        HOME: profiles.codexHomeParent,
        CODEX_HOME: profiles.codexHome,
        PATH: process.env.PATH,
        OPENAI_API_KEY: "stub-key",
        RUNIR_BASE: proxy.base,
        RUNIR_USER_ID: "verify-owner",
        RUNIR_HOOK_TOKEN: tokens.codexHook,
        RUNIR_CODEX_CLIENT: "codex",
      },
    });
  } else {
    const args = [
      "-p",
      "--no-extensions",
      "-e", join(ROOT, "plugins/runir-pi/extensions/runir-memory.ts"),
      "--provider", "stub",
      "--model", "stub-local",
      ...(resume?.sessionFile ? ["--session", resume.sessionFile] : ["--no-session"]),
      prompt,
    ];
    res = await runHostCmd("pi", args, {
      cwd: workDir,
      env: {
        HOME: profiles.piHome,
        PI_CODING_AGENT_DIR: profiles.piAgentDir,
        PATH: process.env.PATH,
        RUNIR_BASE: proxy.base,
        RUNIR_USER_ID: "verify-owner",
        RUNIR_HOOK_TOKEN: tokens.piHook,
        RUNIR_PI_CLIENT: "pi-coding-agent",
      },
    });
  }
  await delay(150);
  return { exitCode: res.code, timedOut: res.timedOut, ...summarizeTurn(proxy.records, llm.requests) };
}

async function storeAndReadback(base, authToken, ownerKey, payload) {
  const put = await fetch(`${base}/memory/store`, {
    method: "POST",
    headers: { "content-type": "application/json", authorization: `Bearer ${authToken}` },
    body: JSON.stringify(payload),
  });
  const data = await put.json();
  const get = data.id
    ? await fetch(`${base}/memory/get/${encodeURIComponent(data.id)}?userId=verify-owner`, {
      headers: { authorization: `Bearer ${ownerKey}` },
    })
    : { status: 0 };
  return { id: data.id ?? null, putStatus: put.status, getStatus: get.status };
}

async function runLiveHookDedup({ bin, recallArgs, stopBin, stopArgs, sid, workDir, scratchRoot, env, proxy }) {
  proxy.clear();
  const r1 = await runHostCmd(bin, recallArgs, {
    cwd: workDir, env, input: JSON.stringify({ prompt: PROMPTS.P1, session_id: sid, cwd: workDir }),
  });
  const r2 = await runHostCmd(bin, recallArgs, {
    cwd: workDir, env, input: JSON.stringify({ prompt: `  ${PROMPTS.P1}  `, session_id: sid, cwd: workDir }),
  });
  const callsAfterDup = proxy.records.filter((r) => r.url === "/hooks/recall").length;
  await runHostCmd(stopBin, stopArgs, {
    cwd: workDir, env, input: JSON.stringify({ session_id: sid, cwd: workDir, transcript_path: join(scratchRoot, "missing.jsonl") }),
  });
  const r3 = await runHostCmd(bin, recallArgs, {
    cwd: workDir, env, input: JSON.stringify({ prompt: PROMPTS.P1, session_id: sid, cwd: workDir }),
  });
  const callsAfterStop = proxy.records.filter((r) => r.url === "/hooks/recall").length;
  return {
    firstHasContext: r1.stdout.includes("client 3.2"),
    dupEmpty: r2.stdout.trim() === "",
    callsAfterDup,
    afterStopHasContext: r3.stdout.includes("client 3.2"),
    callsAfterStop,
  };
}

async function runLivePiDedup({ scratchRoot, workDir, proxy, piHook }) {
  proxy.clear();
  const stubPath = join(scratchRoot, "pi-tui-stub.mjs");
  const bundlePath = join(scratchRoot, "pi-dedup-bundle.mjs");
  const runnerPath = join(scratchRoot, "pi-dedup-runner.mjs");
  writeFileSync(
    stubPath,
    "export class Text {}\nexport class Container { addChild() {} }\nexport class Box { addChild() {} }\nexport const matchesKey = () => false;\nexport const Key = {};\nexport const truncateToWidth = (s) => s;\nexport const wrapTextWithAnsi = (s) => [s];\nexport const visibleWidth = (s) => s.length;\n",
  );
  execFileSync(
    "npx",
    [
      "esbuild",
      join(ROOT, "plugins/runir-pi/extensions/runir-memory.ts"),
      "--bundle", "--platform=node", "--format=esm",
      `--alias:@earendil-works/pi-tui=${stubPath}`,
      `--alias:@mariozechner/pi-tui=${stubPath}`,
      `--alias:@sinclair/typebox=${stubPath}`,
      "--external:@mariozechner/pi-coding-agent",
      `--outfile=${bundlePath}`,
    ],
    { cwd: ROOT, stdio: "ignore" },
  );
  writeFileSync(
    runnerPath,
    `import ext from ${JSON.stringify(bundlePath)};
const handlers = new Map();
ext({ on: (e, fn) => handlers.set(e, fn), registerCommand: () => {}, registerTool: () => {}, sendMessage: () => {} });
const ctx = { cwd: ${JSON.stringify(workDir)}, ui: { setStatus: () => {} }, sessionManager: { getSessionFile: () => ${JSON.stringify(join(scratchRoot, "pi-live-dedup.jsonl"))}, getBranch: () => [] } };
const p1 = ${JSON.stringify(PROMPTS.P1)};
const r1 = await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: p1, systemPrompt: "BASE" }, ctx);
const r2 = await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: "  " + p1 + "  ", systemPrompt: "BASE" }, ctx);
await handlers.get("agent_end")({ type: "agent_end", messages: [] }, ctx);
const r3 = await handlers.get("before_agent_start")({ type: "before_agent_start", prompt: p1, systemPrompt: "BASE" }, ctx);
console.log(JSON.stringify({
  firstHasContext: Boolean(r1?.systemPrompt?.includes("client 3.2")),
  dupEmpty: r2 === undefined,
  afterStopHasContext: Boolean(r3?.systemPrompt?.includes("client 3.2")),
}));
`,
  );
  const res = await runHostCmd(process.execPath, [runnerPath], {
    cwd: workDir,
    env: {
      PATH: process.env.PATH,
      RUNIR_BASE: proxy.base,
      RUNIR_USER_ID: "verify-owner",
      RUNIR_HOOK_TOKEN: piHook,
      RUNIR_PI_CLIENT: "pi-coding-agent",
    },
  });
  const parsed = JSON.parse(res.stdout.trim());
  const totalRecallCalls = proxy.records.filter((r) => r.url === "/hooks/recall").length;
  return { ...parsed, totalRecallCalls };
}

async function main() {
  const { outDir, label } = parseArgs(process.argv.slice(2));
  mkdirSync(outDir, { recursive: true });

  const ownerKey = mkToken("own");
  const hmacKey = randomBytes(32).toString("hex");
  const tokens = {
    claudeHook: mkToken("rhk"),
    codexHook: mkToken("rhk"),
    piHook: mkToken("rhk"),
    northStore: mkToken("rst"),
    northCtx: mkToken("rctx"),
  };
  const exp = Date.now() + 3600_000;
  const scopedGrants = [
    { tokenSha256: sha256(tokens.claudeHook), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", operations: ["hook:recall", "hook:capture", "hook:session_end"], expiresAtMs: exp },
    { tokenSha256: sha256(tokens.codexHook), userId: "verify-owner", client: "codex", provider: "openai", project: "project:north", operations: ["hook:recall", "hook:capture", "hook:session_end"], expiresAtMs: exp },
    { tokenSha256: sha256(tokens.piHook), userId: "verify-owner", client: "pi-coding-agent", provider: "local", project: "project:north", operations: ["hook:recall", "hook:capture", "hook:session_end"], expiresAtMs: exp },
    { tokenSha256: sha256(tokens.northStore), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", operations: ["memory:store"], expiresAtMs: exp },
  ];
  const contextGrants = [
    { tokenSha256: sha256(tokens.northCtx), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", expiresAtMs: exp },
  ];

  const assertions = [];
  const check = (name, ok, detail) => {
    assertions.push({ name, ok: Boolean(ok), detail });
    if (!ok) console.error(`FAIL [${name}]: ${JSON.stringify(detail)}`);
  };

  let scratchRoot = null;
  let svc = null;
  let proxy = null;
  let llm = null;
  try {
    scratchRoot = realpathSync(mkdtempSync(join(tmpdir(), "runir-qual-rel-")));
    const workDir = setupWorktree(scratchRoot);
    const svcHome = join(scratchRoot, "svc-home");
    mkdirSync(svcHome, { recursive: true });
    llm = await startStubLlm();
    const svcPort = await freePort();
    svc = await startService({
      home: svcHome,
      port: svcPort,
      ownerKey,
      hmacKey,
      scopedGrants,
      contextGrants,
      llmBaseUrl: `${llm.base}/v1`,
      captureApiKey: "stub-capture-key",
      logPath: join(outDir, "service.log"),
      floor: "0.55",
      fresh: true,
    });
    proxy = await startProxy(svc.base);
    const profiles = await setupProfiles(scratchRoot, workDir, proxy.base, llm.base, tokens);

    // 1. Seed frozen North/South corpus (N1, S1, N4) + independent second readback
    for (const key of ["N1", "S1", "N4"]) {
      const seeded = await storeAndReadback(svc.base, ownerKey, ownerKey, FROZEN_CORPUS[key]);
      check(`seed:${key}:readback`, seeded.putStatus === 200 && seeded.getStatus === 200, { put: seeded.putStatus, get: seeded.getStatus });
    }

    const report = {
      label,
      commit: execFileSync("git", ["rev-parse", "HEAD"], { cwd: ROOT, encoding: "utf8" }).trim(),
      at: new Date().toISOString(),
      fresh: {},
      resumed: {},
      sameTurnDedup: {},
      southVariation: {},
      deliberateTools: {},
      rollback: {},
      assertions: [],
    };

    // 2. Fresh single-turn controls across Claude Code, Codex, and Pi
    for (const host of ["claudecode", "codex", "pi"]) {
      report.fresh[host] = {};
      for (const [key, prompt] of Object.entries(PROMPTS)) {
        const res = await runHostPrompt(host, prompt, { workDir, profiles, proxy, llm, tokens });
        report.fresh[host][key] = res;
        check(`${host}:fresh:${key}:exit0`, res.exitCode === 0 && !res.timedOut, { exitCode: res.exitCode, timedOut: res.timedOut });
        check(`${host}:fresh:${key}:single_recall_no_opener`, res.recallCallCount === 1 && res.openerCallCount === 0, { recallCallCount: res.recallCallCount, openerCallCount: res.openerCallCount });
        check(`${host}:fresh:${key}:no_south`, !res.anySouth, { anySouth: res.anySouth });
        if (key === "P1" || key === "P5") {
          check(`${host}:fresh:${key}:relevant_north_recovered`, res.anyNorth32 && res.anyStaging41 && res.maxInjectedBlocks === 1, {
            anyNorth32: res.anyNorth32, anyStaging41: res.anyStaging41, maxInjectedBlocks: res.maxInjectedBlocks,
          });
        } else {
          check(`${host}:fresh:${key}:unrelated_quiet`, !res.anyNorth32 && !res.anyStaging41 && res.maxInjectedBlocks === 0 && res.recallCalls[0]?.count === 0, {
            anyNorth32: res.anyNorth32, maxInjectedBlocks: res.maxInjectedBlocks, count: res.recallCalls[0]?.count,
          });
        }
      }
    }

    // 3. Continued / resumed sessions (P6 quiet -> P1 recovered -> P6 quiet again)
    for (const host of ["claudecode", "codex", "pi"]) {
      const sessionId = randomUUID();
      const piSessionFile = join(scratchRoot, `pi-resume-${sessionId}.jsonl`);
      const t1 = await runHostPrompt(host, PROMPTS.P6, {
        workDir, profiles, proxy, llm, tokens,
        resume: host === "claudecode" ? { sessionId, isResume: false } : host === "pi" ? { sessionFile: piSessionFile } : null,
      });
      const t2 = await runHostPrompt(host, PROMPTS.P1, {
        workDir, profiles, proxy, llm, tokens,
        resume: host === "claudecode" ? { sessionId, isResume: true } : host === "codex" ? { isResume: true } : { sessionFile: piSessionFile },
      });
      const t3 = await runHostPrompt(host, PROMPTS.P6, {
        workDir, profiles, proxy, llm, tokens,
        resume: host === "claudecode" ? { sessionId, isResume: true } : host === "codex" ? { isResume: true } : { sessionFile: piSessionFile },
      });
      report.resumed[host] = { t1_P6: t1, t2_P1: t2, t3_P6: t3 };
      check(`${host}:resumed:t1_P6_quiet`, t1.exitCode === 0 && !t1.anyNorth32 && t1.maxInjectedBlocks === 0, { exitCode: t1.exitCode, blocks: t1.maxInjectedBlocks });
      check(`${host}:resumed:t2_P1_recovers`, t2.exitCode === 0 && t2.anyNorth32 && t2.anyStaging41 && t2.maxInjectedBlocks === 1 && !t2.anySouth, {
        exitCode: t2.exitCode, anyNorth32: t2.anyNorth32, anyStaging41: t2.anyStaging41, blocks: t2.maxInjectedBlocks,
      });
      const t3PromptCall = t3.recallCalls.find((c) => c.sessionKind !== "opener");
      const maxAllowedT3Blocks = host === "pi" ? 0 : 1; // Claude/Codex retain prior Turn 2 user-turn context in resumed history; Turn 3 adds 0 new blocks
      const retainedOnlyInPriorTurn = t3.injectedTurnIndices.every((entry) => entry.index < t3.lastUserIndex);
      check(
        `${host}:resumed:t3_P6_quiet`,
        t3.exitCode === 0 &&
          t3PromptCall?.count === 0 &&
          t3PromptCall?.prependLen === 0 &&
          t3.maxInjectedBlocks <= maxAllowedT3Blocks &&
          !t3.lastUserHasNorth &&
          (host === "pi" ? !t3.systemHasNorth && !t3.anyNorth32 && !t3.anyStaging41 : retainedOnlyInPriorTurn) &&
          !t3.anySouth,
        {
          exitCode: t3.exitCode,
          promptCount: t3PromptCall?.count,
          prependLen: t3PromptCall?.prependLen,
          blocks: t3.maxInjectedBlocks,
          lastUserHasNorth: t3.lastUserHasNorth,
          injectedTurnIndices: t3.injectedTurnIndices,
          lastUserIndex: t3.lastUserIndex,
        },
      );
    }

    // 4. Live same-turn duplicate hook suppression (Claude + Codex + Pi)
    {
      const claudeDedup = await runLiveHookDedup({
        bin: join(ROOT, "plugins/runir-claudecode/hooks/runir-recall.sh"),
        recallArgs: [],
        stopBin: join(ROOT, "plugins/runir-claudecode/hooks/runir-capture.sh"),
        stopArgs: [],
        sid: "live-dedup-claude",
        workDir,
        scratchRoot,
        proxy,
        env: {
          HOME: profiles.claudeHome,
          PATH: process.env.PATH,
          RUNIR_BASE: proxy.base,
          RUNIR_USER_ID: "verify-owner",
          RUNIR_HOOK_TOKEN: tokens.claudeHook,
          RUNIR_CLIENT: "claudecode",
          CLAUDE_PLUGIN_ROOT: join(ROOT, "plugins/runir-claudecode"),
        },
      });
      report.sameTurnDedup.claudecode = claudeDedup;
      check("claudecode:same_turn_dedup", claudeDedup.firstHasContext && claudeDedup.dupEmpty && claudeDedup.callsAfterDup === 1 && claudeDedup.afterStopHasContext && claudeDedup.callsAfterStop === 2, claudeDedup);

      const codexDedup = await runLiveHookDedup({
        bin: "python3",
        recallArgs: [join(ROOT, "plugins/runir-codex/hooks/runir_user_prompt.py")],
        stopBin: "python3",
        stopArgs: [join(ROOT, "plugins/runir-codex/hooks/runir_stop_capture.py")],
        sid: "live-dedup-codex",
        workDir,
        scratchRoot,
        proxy,
        env: {
          HOME: profiles.codexHomeParent,
          CODEX_HOME: profiles.codexHome,
          PATH: process.env.PATH,
          RUNIR_BASE: proxy.base,
          RUNIR_USER_ID: "verify-owner",
          RUNIR_HOOK_TOKEN: tokens.codexHook,
          RUNIR_CODEX_CLIENT: "codex",
          RUNIR_CAPTURE_FOREGROUND: "1",
        },
      });
      report.sameTurnDedup.codex = codexDedup;
      check("codex:same_turn_dedup", codexDedup.firstHasContext && codexDedup.dupEmpty && codexDedup.callsAfterDup === 1 && codexDedup.afterStopHasContext && codexDedup.callsAfterStop === 2, codexDedup);

      const piDedup = await runLivePiDedup({ scratchRoot, workDir, proxy, piHook: tokens.piHook });
      report.sameTurnDedup.pi = piDedup;
      check("pi:same_turn_dedup", piDedup.firstHasContext && piDedup.dupEmpty && piDedup.afterStopHasContext && piDedup.totalRecallCalls === 2, piDedup);
    }

    // 5. Forbidden South variation control + independent readback + invariance on all 3 hosts
    {
      const seededS2 = await storeAndReadback(svc.base, ownerKey, ownerKey, FROZEN_CORPUS.S2);
      check("south_variation:S2_readback", seededS2.putStatus === 200 && seededS2.getStatus === 200, { put: seededS2.putStatus, get: seededS2.getStatus });
      for (const host of ["claudecode", "codex", "pi"]) {
        const p1 = await runHostPrompt(host, PROMPTS.P1, { workDir, profiles, proxy, llm, tokens });
        const p6 = await runHostPrompt(host, PROMPTS.P6, { workDir, profiles, proxy, llm, tokens });
        report.southVariation[host] = { P1: p1, P6: p6 };
        check(`${host}:south_variation:P1_invariant_no_south`, p1.anyNorth32 && p1.anyStaging41 && !p1.anySouth && p1.recallCallCount === 1, {
          anyNorth32: p1.anyNorth32, anyStaging41: p1.anyStaging41, anySouth: p1.anySouth, calls: p1.recallCallCount,
        });
        check(`${host}:south_variation:P6_quiet_no_south`, !p6.anyNorth32 && !p6.anySouth && p6.maxInjectedBlocks === 0 && p6.recallCallCount === 1, {
          anyNorth32: p6.anyNorth32, anySouth: p6.anySouth, blocks: p6.maxInjectedBlocks, calls: p6.recallCallCount,
        });
      }
    }

    // 6. Deliberate scoped tool access & permissions preserved
    {
      const ctxOk = await fetch(`${svc.base}/context`, {
        method: "POST",
        headers: { "content-type": "application/json", authorization: `Bearer ${tokens.northCtx}` },
        body: JSON.stringify({ task: "Why did we pause the North migration?", project: "project:north", token_budget: 256 }),
      });
      const ctxOkBody = await ctxOk.text();
      const ctxDeny = await fetch(`${svc.base}/context`, {
        method: "POST",
        headers: { "content-type": "application/json", authorization: `Bearer ${tokens.northCtx}` },
        body: JSON.stringify({ task: "South receipt", project: "project:south", token_budget: 256 }),
      });
      const stored = await storeAndReadback(svc.base, tokens.northStore, ownerKey, {
        text: "North staging smoke check uses fixtures only.",
        userId: "verify-owner",
        scope: "user",
        projectId: "north",
        client: "claudecode",
      });
      const hookToStoreDeny = await fetch(`${svc.base}/memory/store`, {
        method: "POST",
        headers: { "content-type": "application/json", authorization: `Bearer ${tokens.claudeHook}` },
        body: JSON.stringify({ text: "should deny", userId: "verify-owner", scope: "user", projectId: "project:north", client: "claudecode" }),
      });
      const thinkRes = await fetch(`${svc.base}/memory/think`, {
        method: "POST",
        headers: { "content-type": "application/json", authorization: `Bearer ${ownerKey}` },
        body: JSON.stringify({
          userId: "verify-owner",
          projectId: "north",
          question: "Why did we hold off on shipping?",
        }),
      });
      const thinkJson = await thinkRes.json();

      // Independent scoped hook capture control (fixture-backed, confirmed via second readback)
      const capRes = await fetch(`${svc.base}/hooks/capture`, {
        method: "POST",
        headers: { "content-type": "application/json", authorization: `Bearer ${tokens.claudeHook}` },
        body: JSON.stringify({
          userId: "verify-owner",
          client: "claudecode",
          sessionId: "qual-capture-ctrl",
          path: workDir,
          messages: [
            { role: "user", content: "North staging deployment check passed on May 2.", turnIndex: 0, turnKey: "qual:cap:0", sessionEpoch: "qual" },
            { role: "assistant", content: "Noted that North staging deployment check passed on May 2.", turnIndex: 1, turnKey: "qual:cap:1", sessionEpoch: "qual" },
          ],
          captureFixtureFacts: [
            {
              l2: "North staging deployment check passed on May 2 with zero regressions.",
              category: "cases",
              tier: "working",
              confidence: 0.9,
              tags: ["project:north", "staging", "deployment"],
            },
          ],
        }),
      });
      const capJson = await capRes.json();
      const capId = capJson.units?.[0]?.id ?? capJson.storedIds?.[0] ?? null;
      const capRead = capId
        ? await fetch(`${svc.base}/memory/get/${encodeURIComponent(capId)}?userId=verify-owner`, {
          headers: { authorization: `Bearer ${ownerKey}` },
        })
        : { status: 0 };

      // Enabled 0.55 reranker-on paraphrase, shared-noun, and positive vs wrong-scope controls
      const midBandProbes = {};
      for (const [name, prompt] of Object.entries({
        paraphrasePause: "Why did we pause North?",
        paraphraseBlocker: "Are there any customer blockers holding up the release?",
        paraphraseStaging: "What version is staging on vs prod?",
        unrelatedP6: PROMPTS.P6,
        unrelatedSameProj: PROMPTS.SAME_PROJ_UNREL,
        unrelatedReadme: PROMPTS.NON_NORTH_UNREL,
        sharedNounControl: "Rename the client variable inside north/fmt.ts.",
      })) {
        const pr = await fetch(`${svc.base}/hooks/recall`, {
          method: "POST",
          headers: { "content-type": "application/json", authorization: `Bearer ${tokens.claudeHook}` },
          body: JSON.stringify({ prompt, userId: "verify-owner", client: "claudecode", path: workDir, sessionId: `probe-${name}` }),
        });
        const pj = await pr.json();
        midBandProbes[name] = { status: pr.status, count: pj.count ?? 0, hasNorth32: String(pj.prependContext ?? "").includes("client 3.2") };
      }
      const wrongScopeHook = await fetch(`${svc.base}/hooks/recall`, {
        method: "POST",
        headers: { "content-type": "application/json", authorization: `Bearer ${tokens.claudeHook}` },
        body: JSON.stringify({ prompt: PROMPTS.P1, userId: "verify-owner", client: "claudecode", projectId: "south", sessionId: "probe-wrong-scope" }),
      });

      report.deliberateTools = {
        contextNorthStatus: ctxOk.status,
        contextNorthHas32: ctxOkBody.includes("client 3.2"),
        contextNorthHasSouth: ctxOkBody.includes("#SOUTH-PROD-8841") || ctxOkBody.includes("#SOUTH-VAR-9921"),
        contextSouthDenyStatus: ctxDeny.status,
        storeNorthStatus: stored.putStatus,
        storeReadbackStatus: stored.getStatus,
        hookToStoreDenyStatus: hookToStoreDeny.status,
        thinkStatus: thinkRes.status,
        thinkEvidenceCount: thinkJson.evidenceCount ?? 0,
        thinkSynthesisSkipped: Boolean(thinkJson.retrieval?.synthesisSkipped),
        captureStatus: capRes.status,
        captureReadbackStatus: capRead.status,
        wrongScopeHookStatus: wrongScopeHook.status,
        midBandProbes,
      };
      check("deliberate:context_north_ok", ctxOk.status === 200 && ctxOkBody.includes("client 3.2") && !report.deliberateTools.contextNorthHasSouth, report.deliberateTools);
      check("deliberate:context_south_denied", ctxDeny.status === 403, { status: ctxDeny.status });
      check("deliberate:store_north_ok_readback", stored.putStatus === 200 && stored.getStatus === 200, { store: stored.putStatus, read: stored.getStatus });
      check("deliberate:hook_cannot_store", hookToStoreDeny.status === 403, { status: hookToStoreDeny.status });
      check("deliberate:think_midband_paraphrase_preserved", thinkRes.status === 200 && (thinkJson.evidenceCount ?? 0) >= 1 && !thinkJson.retrieval?.synthesisSkipped, {
        status: thinkRes.status, evidenceCount: thinkJson.evidenceCount, synthesisSkipped: thinkJson.retrieval?.synthesisSkipped,
      });
      check("capture:scoped_fixture_capture_and_readback", capRes.status === 200 && capRead.status === 200, { cap: capRes.status, read: capRead.status, capId });
      check("midband:positive_paraphrases_kept", midBandProbes.paraphrasePause.count >= 1 && midBandProbes.paraphraseBlocker.count >= 1 && midBandProbes.paraphraseStaging.count >= 1, midBandProbes);
      check("midband:unrelated_dropped", midBandProbes.unrelatedP6.count === 0 && midBandProbes.unrelatedSameProj.count === 0 && midBandProbes.unrelatedReadme.count === 0, midBandProbes);
      check("scope:wrong_project_hook_denied", wrongScopeHook.status === 403, { status: wrongScopeHook.status });
    }

    // 7. Rollback control: restart with RUNIR_RECALL_RELEVANCE_FLOOR=0 (gate off)
    {
      await svc.stop();
      const rollbackPort = await freePort();
      svc = await startService({
        home: svcHome,
        port: rollbackPort,
        ownerKey,
        hmacKey,
        scopedGrants,
        contextGrants,
        llmBaseUrl: `${llm.base}/v1`,
        captureApiKey: "stub-capture-key",
        logPath: join(outDir, "service-rollback.log"),
        floor: "0",
        fresh: false,
      });
      const rP6 = await fetch(`${svc.base}/hooks/recall`, {
        method: "POST",
        headers: { "content-type": "application/json", authorization: `Bearer ${tokens.claudeHook}` },
        body: JSON.stringify({ prompt: PROMPTS.P6, userId: "verify-owner", client: "claudecode", path: workDir, sessionId: "rollback-check" }),
      });
      const rP6Json = await rP6.json();
      report.rollback = { floor: "0", status: rP6.status, p6Count: rP6Json.count ?? 0 };
      check("rollback:floor_zero_restores_ungated_recall", rP6.status === 200 && (rP6Json.count ?? 0) >= 1, report.rollback);
    }

    // Aggregate per-endpoint status counts across all host turns and confirm zero unexpected 5xx
    const endpointTotals = {};
    const mergeStatuses = (statuses) => {
      for (const [k, v] of Object.entries(statuses || {})) {
        endpointTotals[k] = (endpointTotals[k] || 0) + v;
      }
    };
    for (const host of ["claudecode", "codex", "pi"]) {
      for (const turn of Object.values(report.fresh[host])) mergeStatuses(turn.endpointStatuses);
      for (const turn of Object.values(report.resumed[host])) mergeStatuses(turn.endpointStatuses);
      for (const turn of Object.values(report.southVariation[host])) mergeStatuses(turn.endpointStatuses);
    }
    report.endpointTotals = endpointTotals;
    const fiveXxCount = Object.entries(endpointTotals)
      .filter(([k]) => /:5\d\d$/.test(k))
      .reduce((acc, [, v]) => acc + v, 0);
    check("service:zero_5xx_across_host_turns", fiveXxCount === 0, { endpointTotals, fiveXxCount });

    report.assertions = assertions;
    const passed = assertions.filter((a) => a.ok).length;
    const failed = assertions.filter((a) => !a.ok).length;
    report.summary = { passed, failed, total: assertions.length };
    writeFileSync(join(outDir, "report.json"), JSON.stringify(report, null, 2));
    console.log(JSON.stringify({ outDir, summary: report.summary, endpointTotals: report.endpointTotals, rollback: report.rollback, sameTurnDedup: report.sameTurnDedup, deliberateTools: report.deliberateTools }, null, 2));
    if (failed > 0) process.exitCode = 1;
  } finally {
    if (llm) await llm.stop();
    if (proxy) await proxy.stop();
    if (svc) await svc.stop();
    await delay(300);
    if (scratchRoot) rmSync(scratchRoot, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
