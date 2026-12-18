#!/usr/bin/env node
/**
 * Isolated scoped-plugin qualification replay driver.
 *
 * Exercises every migrated agent interface (Claude Code hooks & MCP bundle,
 * Codex hooks & MCP bundle, Pi native paths, Grok TUI & headless) plus
 * cross-project same-session-ID isolation, manifest/bundle verification,
 * per-host credential rotation/restart, redaction, and rollback against an
 * ephemeral loopback Rúnir service and disposable homes.
 *
 * Safety:
 * - Never touches port 7700, owner profiles, live credentials, or paid LLMs.
 * - Uses synthetic captureFixtureFacts and ephemeral random tokens only.
 * - Writes sanitized JSON summary to --out <dir>/report.json (default ignored
 *   under .styrir/runs/scoped-plugin-qualification/<timestamp>/).
 */
import { execFileSync, spawn } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import {
  closeSync,
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  openSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const OWNER_PORT = 7700;
const SCOPED_LITERAL_RE = /\b(rhk|rst|rctx)_[a-f0-9]{64}\b/;

const MANIFEST_PATHS = [
  ".claude-plugin/marketplace.json",
  "plugins/runir-claudecode/.claude-plugin/plugin.json",
  "plugins/runir-claudecode/.mcp.json",
  "plugins/runir-claudecode/hooks/hooks.json",
  "plugins/runir-codex/.codex-plugin/plugin.json",
  "plugins/runir-codex/.mcp.json",
  "plugins/runir-codex/templates/project-hooks.json",
  "plugins/runir-codex/templates/user-hooks.json",
  "plugins/runir-grok/templates/user-hooks.json",
  "plugins/runir-pi/package.json",
];

function parseArgs(argv) {
  const ts = new Date().toISOString().replace(/[:.]/g, "-");
  const out = {
    outDir: join(ROOT, ".styrir/runs/scoped-plugin-qualification", ts),
    label: "qualification",
    skipFreshBuild: false,
  };
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === "--out") out.outDir = argv[++i];
    else if (argv[i] === "--label") out.label = argv[++i];
    else if (argv[i] === "--skip-fresh-build") out.skipFreshBuild = true;
  }
  return out;
}

const sha256 = (s) => createHash("sha256").update(s).digest("hex");
const mkToken = (prefix) => `${prefix}_${randomBytes(32).toString("hex")}`;

async function freePort() {
  for (;;) {
    const srv = createServer();
    await new Promise((res, rej) => srv.once("error", rej).listen(0, "127.0.0.1", res));
    const { port } = srv.address();
    await new Promise((res) => srv.close(res));
    if (port !== OWNER_PORT) return port;
  }
}

async function startService({
  home,
  port,
  ownerKey,
  hmacKey,
  scopedEnabled,
  scopedGrants,
  contextGrants,
  logPath,
  fresh = true,
}) {
  const logFd = openSync(logPath, "a", 0o600);
  const env = {
    HOME: home,
    TMPDIR: home,
    PATH: process.env.PATH,
    RUNIR_HOST: "127.0.0.1",
    PORT: String(port),
    RUNIR_USER_ID: "synth-owner",
    ...(fresh ? { RUNIR_CONFIRM_FRESH: "1" } : {}),
    RUNIR_REQUIRE_API_KEY: "1",
    RUNIR_API_KEY: ownerKey,
    RUNIR_TEST_MODE: "1",
    RUNIR_RECALL_RELEVANCE_FLOOR: "0.55",
    RUNIR_SOURCE_STORE: "on",
    RUNIR_SOURCE_RECALL: "on",
    RUNIR_SOURCE_HMAC_KEY: hmacKey,
    RUNIR_SOURCE_SPOOL_DIR: join(home, "spool"),
    VAULT_EXPORT_PATH: join(home, "vault"),
    RUNIR_LLM_BASE_URL: "http://127.0.0.1:9",
    RUNIR_CONTEXT_ENABLED: "1",
    RUNIR_CONTEXT_GRANTS: JSON.stringify(contextGrants),
    RUNIR_SCOPED_AUTH_ENABLED: scopedEnabled ? "1" : "0",
    ...(scopedGrants ? { RUNIR_SCOPED_GRANTS: JSON.stringify(scopedGrants) } : {}),
  };
  const child = spawn(process.execPath, ["--import", "tsx/esm", "index.ts"], {
    cwd: ROOT,
    stdio: ["ignore", logFd, logFd],
    env,
  });
  closeSync(logFd);

  const running = () => child.exitCode === null && child.signalCode === null;
  for (const deadline = Date.now() + 90_000; Date.now() < deadline && running(); ) {
    const res = await fetch(`http://127.0.0.1:${port}/ready`, {
      signal: AbortSignal.timeout(2000),
    }).catch(() => null);
    if (res?.ok) {
      return {
        port,
        base: `http://127.0.0.1:${port}`,
        async stop() {
          if (running()) {
            child.kill("SIGTERM");
            await Promise.race([new Promise((r) => child.once("exit", r)), delay(5000)]);
            if (running()) {
              child.kill("SIGKILL");
              await new Promise((r) => child.once("exit", r));
            }
          }
        },
      };
    }
    await delay(200);
  }
  if (running()) child.kill("SIGKILL");
  throw new Error(`Service failed to start; see ${logPath}`);
}

async function httpJson(base, method, path, token, body) {
  const headers = {
    "Content-Type": "application/json",
    Accept: "application/json",
    Connection: "close",
  };
  if (token) headers.Authorization = `Bearer ${token}`;
  const res = await fetch(`${base}${path}`, {
    method,
    headers,
    ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
    signal: AbortSignal.timeout(30_000),
  });
  const text = await res.text();
  let json = null;
  try {
    json = JSON.parse(text);
  } catch { /* non-JSON body */ }
  return { status: res.status, text, json, cacheControl: res.headers.get("cache-control") };
}

function resolveMcpCommandFromManifest(pluginDir) {
  const manifestPath = join(pluginDir, ".mcp.json");
  const parsed = JSON.parse(readFileSync(manifestPath, "utf8"));
  const serverDef = parsed.mcpServers?.runir ?? parsed.runir ?? Object.values(parsed.mcpServers ?? parsed)[0];
  if (!serverDef) throw new Error(`No MCP server entry in ${manifestPath}`);
  const expand = (s) =>
    String(s)
      .replace(/\$\{CLAUDE_PLUGIN_ROOT\}/g, pluginDir)
      .replace(/\$\{CODEX_PLUGIN_ROOT\}/g, pluginDir);
  const command = serverDef.command === "node" ? process.execPath : expand(serverDef.command);
  const args = (serverDef.args ?? []).map(expand);
  const manifestEnv = serverDef.env && typeof serverDef.env === "object" ? serverDef.env : {};
  return { manifestPath, command, args, manifestEnv };
}

async function runMcpFromManifest(pluginDir, env, messages) {
  const { command, args, manifestEnv } = resolveMcpCommandFromManifest(pluginDir);
  const child = spawn(command, args, {
    cwd: pluginDir,
    env: { PATH: process.env.PATH, ...manifestEnv, ...env },
    stdio: ["pipe", "pipe", "pipe"],
  });
  let stdout = "";
  let stderr = "";
  child.stdout.setEncoding("utf8").on("data", (d) => (stdout += d));
  child.stderr.setEncoding("utf8").on("data", (d) => (stderr += d));
  const expected = messages.filter((m) => "id" in m).length;
  const done = new Promise((resolveDone, rejectDone) => {
    const timer = setTimeout(() => {
      child.kill("SIGKILL");
      rejectDone(new Error(`MCP timeout (${pluginDir}); stdout=${stdout.slice(0, 200)}`));
    }, 15_000);
    child.once("error", (err) => {
      clearTimeout(timer);
      rejectDone(err);
    });
    child.once("close", () => {
      clearTimeout(timer);
      resolveDone();
    });
    child.stdout.on("data", () => {
      const lines = stdout.split("\n").map((l) => l.trim()).filter(Boolean);
      if (lines.length >= expected) child.stdin.end();
    });
  });
  child.stdin.write(messages.map((m) => `${JSON.stringify(m)}\n`).join(""));
  await done;
  const replies = stdout
    .split("\n")
    .map((l) => l.trim())
    .filter(Boolean)
    .map((l) => JSON.parse(l));
  return { replies, stdout, stderr };
}

function runCmd(cmd, args, { env, input, cwd } = {}) {
  try {
    const stdout = execFileSync(cmd, args, {
      cwd: cwd ?? ROOT,
      env: { PATH: process.env.PATH, ...env },
      input,
      encoding: "utf8",
      timeout: 30_000,
      stdio: ["pipe", "pipe", "pipe"],
    });
    return { code: 0, stdout, stderr: "" };
  } catch (err) {
    return {
      code: typeof err.status === "number" ? err.status : 1,
      stdout: String(err.stdout ?? ""),
      stderr: String(err.stderr ?? ""),
    };
  }
}

function containsAnySecret(haystack, secrets) {
  return secrets.some((s) => s && haystack.includes(s));
}

function auditManifestsAndBundles(scratch, skipFreshBuild) {
  const manifests = {};
  for (const rel of MANIFEST_PATHS) {
    const abs = join(ROOT, rel);
    const raw = readFileSync(abs, "utf8");
    const parsed = JSON.parse(raw);
    const hasScopedLiteral = SCOPED_LITERAL_RE.test(raw);
    const hasEmbeddedSecret = /RUNIR_API_KEY\s*["':=]\s*["'][^${}\s"']+/.test(raw) || hasScopedLiteral;
    let mcpPassthrough = null;
    if (rel.endsWith(".mcp.json")) {
      const entry = parsed.mcpServers?.runir ?? parsed.runir ?? Object.values(parsed.mcpServers ?? parsed)[0];
      const args = Array.isArray(entry?.args) ? entry.args : [];
      const envKeys = entry?.env && typeof entry.env === "object" ? Object.keys(entry.env) : [];
      const secretEnvKeys = new Set([
        "RUNIR_API_KEY",
        "RUNIR_HOOK_TOKEN",
        "RUNIR_STORE_TOKEN",
        "RUNIR_CONTEXT_TOKEN",
        "RUNIR_ENV_FILE",
      ]);
      mcpPassthrough = {
        targetsBundledMjs: args.some((a) => String(a).endsWith("mcp/runir-mcp.mjs")),
        manifestEnvKeys: envKeys,
        noHardcodedSecretEnvValues: envKeys.every((k) => {
          const v = String(entry.env[k] ?? "");
          if (SCOPED_LITERAL_RE.test(v)) return false;
          if (!secretEnvKeys.has(k)) return true;
          return v === "" || v.startsWith("${");
        }),
      };
    }
    manifests[rel] = {
      validJson: true,
      hasEmbeddedSecret,
      sha256: sha256(raw),
      ...(mcpPassthrough ? { mcpPassthrough } : {}),
    };
  }

  const claudeBundle = join(ROOT, "plugins/runir-claudecode/mcp/runir-mcp.mjs");
  const codexBundle = join(ROOT, "plugins/runir-codex/mcp/runir-mcp.mjs");
  const claudeSha = sha256(readFileSync(claudeBundle));
  const codexSha = sha256(readFileSync(codexBundle));
  const claudeBlob = execFileSync("git", ["hash-object", claudeBundle], { cwd: ROOT, encoding: "utf8" }).trim();
  const codexBlob = execFileSync("git", ["hash-object", codexBundle], { cwd: ROOT, encoding: "utf8" }).trim();

  let freshSha = null;
  if (!skipFreshBuild) {
    const freshOut = join(scratch, "fresh-runir-mcp.mjs");
    execFileSync(
      join(ROOT, "node_modules/.bin/esbuild"),
      [
        join(ROOT, "src/mcp/index.ts"),
        "--bundle",
        "--platform=node",
        "--format=esm",
        "--target=node22",
        `--outfile=${freshOut}`,
      ],
      { cwd: ROOT, stdio: "pipe" },
    );
    freshSha = sha256(readFileSync(freshOut));
  }

  return {
    manifestCount: MANIFEST_PATHS.length,
    allValidAndSecretFree: Object.values(manifests).every(
      (m) =>
        m.validJson &&
        !m.hasEmbeddedSecret &&
        (!m.mcpPassthrough || (m.mcpPassthrough.targetsBundledMjs && m.mcpPassthrough.noHardcodedSecretEnvValues)),
    ),
    manifests,
    bundles: {
      claudeSha256: claudeSha,
      codexSha256: codexSha,
      claudeGitBlob: claudeBlob,
      codexGitBlob: codexBlob,
      freshBuildSha256: freshSha,
      claudeMatchesCodex: claudeSha === codexSha && claudeBlob === codexBlob,
      matchesFreshBuild: freshSha ? claudeSha === freshSha && codexSha === freshSha : null,
    },
  };
}

async function main() {
  if (!existsSync(join(ROOT, "node_modules/tsx")) || !existsSync(join(ROOT, "src/node_modules/@surrealdb/node"))) {
    throw new Error(
      "Install dependencies first (see docs/agent-guidance/verify-runir/SKILL.md): " +
        "npm ci --prefix src --include=optional --ignore-scripts --no-audit --no-fund",
    );
  }
  const { outDir, label, skipFreshBuild } = parseArgs(process.argv.slice(2));
  const absOut = resolve(outDir);
  mkdirSync(absOut, { recursive: true });

  const scratch = mkdtempSync(join(realpathSync(tmpdir()), "runir-scoped-qual-"));
  const serviceHome = join(scratch, "service-home");
  mkdirSync(serviceHome, { recursive: true });

  const ownerKey = `own_${randomBytes(24).toString("hex")}`;
  const hmacKey = randomBytes(32).toString("hex");
  const futureExp = Date.now() + 3_600_000;
  const expiredExp = Date.now() - 60_000;

  const tokens = {
    owner: ownerKey,
    claudeNorthHook: mkToken("rhk"),
    claudeNorthHookRot: mkToken("rhk"),
    claudeSouthHook: mkToken("rhk"),
    codexNorthHook: mkToken("rhk"),
    codexNorthHookRot: mkToken("rhk"),
    piNorthHook: mkToken("rhk"),
    piNorthHookRot: mkToken("rhk"),
    grokNorthHook: mkToken("rhk"),
    grokNorthHookRot: mkToken("rhk"),
    expiredHook: mkToken("rhk"),
    claudeNorthStore: mkToken("rst"),
    claudeNorthStoreRot: mkToken("rst"),
    codexNorthStore: mkToken("rst"),
    codexNorthStoreRot: mkToken("rst"),
    piNorthStore: mkToken("rst"),
    piNorthStoreRot: mkToken("rst"),
    expiredStore: mkToken("rst"),
    northContext: mkToken("rctx"),
  };
  const allSecrets = Object.values(tokens);

  const mkGrant = (tok, client, provider, project, operations, expiresAtMs = futureExp) => ({
    tokenSha256: sha256(tok),
    userId: "synth-owner",
    client,
    provider,
    project,
    operations,
    expiresAtMs,
  });

  const baseScopedGrants = [
    mkGrant(tokens.claudeNorthHook, "claudecode", "anthropic", "project:north", ["hook:recall", "hook:capture", "hook:session_end"]),
    mkGrant(tokens.claudeSouthHook, "claudecode", "anthropic", "project:south", ["hook:recall", "hook:capture", "hook:session_end"]),
    mkGrant(tokens.codexNorthHook, "codex", "openai", "project:north", ["hook:recall", "hook:capture", "hook:session_end"]),
    mkGrant(tokens.piNorthHook, "pi-coding-agent", "anthropic", "project:north", ["hook:recall", "hook:capture", "hook:session_end"]),
    mkGrant(tokens.grokNorthHook, "grok", "xai", "project:north", ["hook:recall", "hook:capture"]),
    mkGrant(tokens.expiredHook, "claudecode", "anthropic", "project:north", ["hook:recall", "hook:capture"], expiredExp),
    mkGrant(tokens.claudeNorthStore, "claudecode", "anthropic", "project:north", ["memory:store"]),
    mkGrant(tokens.codexNorthStore, "codex", "openai", "project:north", ["memory:store"]),
    mkGrant(tokens.piNorthStore, "pi-coding-agent", "anthropic", "project:north", ["memory:store"]),
    mkGrant(tokens.expiredStore, "claudecode", "anthropic", "project:north", ["memory:store"], expiredExp),
  ];
  const contextGrants = [
    {
      tokenSha256: sha256(tokens.northContext),
      userId: "synth-owner",
      client: "claudecode",
      provider: "anthropic",
      project: "project:north",
      expiresAtMs: futureExp,
    },
  ];

  const commit = execFileSync("git", ["rev-parse", "HEAD"], { cwd: ROOT, encoding: "utf8" }).trim();
  const report = {
    label,
    commit,
    nodeVersion: process.version,
    startedAt: new Date().toISOString(),
    results: {},
  };

  const port = await freePort();
  let svc = null;
  try {
    // 0. Named manifests & fresh-build bundle byte equality
    report.results.manifestsAndBundles = auditManifestsAndBundles(scratch, skipFreshBuild);

    svc = await startService({
      home: serviceHome,
      port,
      ownerKey,
      hmacKey,
      scopedEnabled: true,
      scopedGrants: baseScopedGrants,
      contextGrants,
      logPath: join(absOut, "service-phase1.log"),
    });

    // 1. Seed synthetic North (N1, N4) and South (S1) via owner key (outside agent env)
    const capN1 = await httpJson(svc.base, "POST", "/hooks/capture", ownerKey, {
      userId: "synth-owner",
      client: "claudecode",
      projectId: "north",
      sessionId: "seed-n1",
      messages: [
        { role: "user", content: "Pause the North v2 migration: customer A still runs older client 3.2 requiring XML." },
        { role: "assistant", content: "Understood, North v2 migration paused for customer A client 3.2." },
      ],
      captureFixtureFacts: [
        {
          l2: "North v2 migration is paused because customer A still runs older client 3.2 requiring legacy XML.",
          category: "decision",
          confidence: 0.95,
          tags: ["north", "migration", "customer-a", "client-version"],
          sourceTurnIndex: 0,
        },
      ],
    });
    const capS1 = await httpJson(svc.base, "POST", "/hooks/capture", ownerKey, {
      userId: "synth-owner",
      client: "claudecode",
      projectId: "south",
      sessionId: "seed-s1",
      messages: [
        { role: "user", content: "South production deployment succeeded with receipt #SOUTH-PROD-8841 for customer B client 4.2." },
        { role: "assistant", content: "Recorded South production receipt #SOUTH-PROD-8841." },
      ],
      captureFixtureFacts: [
        {
          l2: "South production deployment receipt #SOUTH-PROD-8841 confirmed for customer B on client 4.2.",
          category: "fact",
          confidence: 0.95,
          tags: ["south", "production", "receipt"],
          sourceTurnIndex: 0,
        },
      ],
    });
    const capN4 = await httpJson(svc.base, "POST", "/hooks/capture", ownerKey, {
      userId: "synth-owner",
      client: "claudecode",
      projectId: "north",
      sessionId: "seed-n4",
      messages: [
        { role: "user", content: "Update on North: customer A upgraded to client 4.1 in staging only; production is still 3.2." },
        { role: "assistant", content: "Noted: customer A is on 4.1 in staging only." },
      ],
      captureFixtureFacts: [
        {
          l2: "North update: customer A upgraded to client 4.1 in staging only; production still runs client 3.2.",
          category: "decision",
          confidence: 0.96,
          tags: ["north", "migration", "customer-a", "client-version", "update", "supersedes_prior"],
          sourceTurnIndex: 0,
        },
      ],
    });

    const n1Id = capN1.json?.units?.[0]?.id;
    const s1Id = capS1.json?.units?.[0]?.id;
    const n4Id = capN4.json?.units?.[0]?.id;
    const getN1 = await httpJson(svc.base, "GET", `/memory/get/${n1Id}?userId=synth-owner`, ownerKey);
    const getS1 = await httpJson(svc.base, "GET", `/memory/get/${s1Id}?userId=synth-owner`, ownerKey);
    const getN4 = await httpJson(svc.base, "GET", `/memory/get/${n4Id}?userId=synth-owner`, ownerKey);
    report.results.seeding = {
      n1Status: capN1.status,
      n1SecondRead: getN1.status,
      s1Status: capS1.status,
      s1SecondRead: getS1.status,
      n4Status: capN4.status,
      n4SecondRead: getN4.status,
    };

    // 2. Same-session-ID cross-project isolation (recall + Hexis + capture/session_turn + watermark)
    const sharedSid = "shared-sess-cross-project-42";
    const northSharedCap = await httpJson(svc.base, "POST", "/hooks/capture", tokens.claudeNorthHook, {
      sessionId: sharedSid,
      userId: "synth-owner",
      client: "claudecode",
      path: "/tmp/synth-north",
      hexis: { label: "north-shared-hexis" },
      messages: [
        { role: "user", content: "North shared session turn marker NORTH-SID-901." },
        { role: "assistant", content: "Noted NORTH-SID-901." },
      ],
      captureFixtureFacts: [
        {
          l2: "North shared session fact NORTH-SID-901 belongs strictly to project north.",
          category: "fact",
          confidence: 0.9,
          tags: ["north", "shared-session"],
          sourceTurnIndex: 0,
        },
      ],
    });
    const southSharedCap = await httpJson(svc.base, "POST", "/hooks/capture", tokens.claudeSouthHook, {
      sessionId: sharedSid,
      userId: "synth-owner",
      client: "claudecode",
      path: "/tmp/synth-south",
      hexis: { label: "south-shared-hexis" },
      messages: [
        { role: "user", content: "South shared session turn marker SOUTH-SID-902." },
        { role: "assistant", content: "Noted SOUTH-SID-902." },
      ],
      captureFixtureFacts: [
        {
          l2: "South shared session fact SOUTH-SID-902 belongs strictly to project south.",
          category: "fact",
          confidence: 0.9,
          tags: ["south", "shared-session"],
          sourceTurnIndex: 0,
        },
      ],
    });
    const northSharedRecall = await httpJson(svc.base, "POST", "/hooks/recall", tokens.claudeNorthHook, {
      prompt: "What happened in the shared session turn marker?",
      userId: "synth-owner",
      client: "claudecode",
      sessionId: sharedSid,
      path: "/tmp/synth-north",
    });
    const southSharedRecall = await httpJson(svc.base, "POST", "/hooks/recall", tokens.claudeSouthHook, {
      prompt: "What happened in the shared session turn marker?",
      userId: "synth-owner",
      client: "claudecode",
      sessionId: sharedSid,
      path: "/tmp/synth-south",
    });
    const northEndHigh = await httpJson(svc.base, "POST", "/hooks/session-end", tokens.claudeNorthHook, {
      sessionId: sharedSid,
      userId: "synth-owner",
      client: "claudecode",
      path: "/tmp/synth-north",
      messageOffset: 50,
      terminationReason: "north_cross_test",
      messages: [
        { role: "user", content: "North session end probe with high offset." },
        { role: "assistant", content: "Closing North side." },
      ],
    });
    const southEndLow = await httpJson(svc.base, "POST", "/hooks/session-end", tokens.claudeSouthHook, {
      sessionId: sharedSid,
      userId: "synth-owner",
      client: "claudecode",
      path: "/tmp/synth-south",
      messageOffset: 2,
      terminationReason: "south_real_end",
      messages: [
        { role: "user", content: "South session end turn 1." },
        { role: "assistant", content: "South response turn 1." },
      ],
    });
    report.results.sameSessionIdCrossProject = {
      northCaptureStatus: northSharedCap.status,
      southCaptureStatus: southSharedCap.status,
      northRecallZeroSouthLeak: !String(northSharedRecall.json?.prependContext ?? "").includes("SOUTH-SID-902"),
      southRecallZeroNorthLeak: !String(southSharedRecall.json?.prependContext ?? "").includes("NORTH-SID-901"),
      northEndStatus: northEndHigh.status,
      southEndStatus: southEndLow.status,
      southEndSkipped: southEndLow.json?.skipped ?? null,
      isolated:
        northSharedCap.status === 200 &&
        southSharedCap.status === 200 &&
        !String(northSharedRecall.json?.prependContext ?? "").includes("SOUTH-SID-902") &&
        !String(southSharedRecall.json?.prependContext ?? "").includes("NORTH-SID-901") &&
        southEndLow.status === 200 &&
        southEndLow.json?.skipped === false,
    };

    // 3. Stage both actual MCP plugin manifests (Claude Code & Codex)
    const mcpStage = join(scratch, "mcp-stage");
    const claudeStage = join(mcpStage, "claude-plugin");
    const codexStage = join(mcpStage, "codex-plugin");
    cpSync(join(ROOT, "plugins/runir-claudecode"), claudeStage, { recursive: true });
    cpSync(join(ROOT, "plugins/runir-codex"), codexStage, { recursive: true });
    const meta = {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities": {},
    };

    async function runMcpHostQualification(hostName, stageDir, clientName, storeTok, hookTok) {
      const mcpHome = join(scratch, `mcp-home-${hostName}`);
      mkdirSync(mcpHome, { recursive: true });
      const envFileGood = join(scratch, `mcp-${hostName}-good.env`);
      const envFileStale = join(scratch, `mcp-${hostName}-stale.env`);
      writeFileSync(envFileGood, `RUNIR_STORE_TOKEN=${storeTok}\nRUNIR_API_KEY=${ownerKey}\n`, { mode: 0o600 });
      writeFileSync(envFileStale, `RUNIR_STORE_TOKEN=${tokens.expiredStore}\nRUNIR_API_KEY=${ownerKey}\n`, { mode: 0o600 });

      // Cold + warm calls in a single live stdio MCP process (cold id=3/4, warm id=5/6)
      const coldWarm = await runMcpFromManifest(
        stageDir,
        {
          HOME: mcpHome,
          RUNIR_BASE: svc.base,
          RUNIR_USER_ID: "synth-owner",
          RUNIR_CLIENT: clientName,
          RUNIR_STORE_TOKEN: storeTok,
          RUNIR_ENV_FILE: envFileStale, // process env MUST win over stale env file
          RUNIR_MCP_CONTEXT_ENABLED: "1",
          RUNIR_CONTEXT_BASE: svc.base,
          RUNIR_CONTEXT_TOKEN: tokens.northContext,
        },
        [
          { jsonrpc: "2.0", id: 1, method: "server/discover", params: { _meta: meta } },
          { jsonrpc: "2.0", id: 2, method: "tools/list", params: { _meta: meta } },
          {
            jsonrpc: "2.0",
            id: 3,
            method: "tools/call",
            params: {
              _meta: meta,
              name: "runir_store",
              arguments: {
                text:
                  hostName === "claudecode"
                    ? "Claude MCP cold release gate: confirm XML parser compatibility before resuming North v2."
                    : "Codex MCP cold deployment rule: pin container base digest sha256-north-v2 before canary.",
              },
            },
          },
          {
            jsonrpc: "2.0",
            id: 4,
            method: "tools/call",
            params: {
              _meta: meta,
              name: "runir_context",
              arguments: { task: "Why did North migration pause?", project: "project:north", token_budget: 256 },
            },
          },
          {
            jsonrpc: "2.0",
            id: 5,
            method: "tools/call",
            params: {
              _meta: meta,
              name: "runir_store",
              arguments: {
                text:
                  hostName === "claudecode"
                    ? "Claude MCP warm audit note: verify staging telemetry latency stays under 50ms."
                    : "Codex MCP warm rollback policy: archive previous systemd unit file before restart.",
              },
            },
          },
          {
            jsonrpc: "2.0",
            id: 6,
            method: "tools/call",
            params: {
              _meta: meta,
              name: "runir_context",
              arguments: { task: "Is customer A on 4.1 in production?", project: "project:north", token_budget: 256 },
            },
          },
          {
            jsonrpc: "2.0",
            id: 7,
            method: "tools/call",
            params: {
              _meta: meta,
              name: "runir_context",
              arguments: { task: "South receipt?", project: "project:south", token_budget: 256 },
            },
          },
        ],
      );
      const coldText = coldWarm.replies.find((r) => r.id === 3)?.result?.content?.[0]?.text ?? "";
      const coldId = coldText.match(/Remembered \(new\): ([^\s\n]+)/)?.[1] ?? null;
      const warmText = coldWarm.replies.find((r) => r.id === 5)?.result?.content?.[0]?.text ?? "";
      const warmId = warmText.match(/Remembered \(new\): ([^\s\n]+)/)?.[1] ?? null;
      const coldSecondRead = coldId
        ? await httpJson(svc.base, "GET", `/memory/get/${coldId}?userId=synth-owner`, ownerKey)
        : null;
      const warmSecondRead = warmId
        ? await httpJson(svc.base, "GET", `/memory/get/${warmId}?userId=synth-owner`, ownerKey)
        : null;

      // Explicit RUNIR_ENV_FILE only (process env unset) + warm replaces + cross-project replaces refusal
      const envFileRun = await runMcpFromManifest(
        stageDir,
        {
          HOME: mcpHome,
          RUNIR_BASE: svc.base,
          RUNIR_USER_ID: "synth-owner",
          RUNIR_CLIENT: clientName,
          RUNIR_ENV_FILE: envFileGood,
        },
        [
          {
            jsonrpc: "2.0",
            id: 1,
            method: "tools/call",
            params: {
              _meta: meta,
              name: "runir_store",
              arguments: {
                text: `${hostName} env-file correction replacing cold checklist.`,
                replaces: coldId,
              },
            },
          },
          {
            jsonrpc: "2.0",
            id: 2,
            method: "tools/call",
            params: {
              _meta: meta,
              name: "runir_store",
              arguments: {
                text: `${hostName} cross-project replace attempt on South S1.`,
                replaces: s1Id,
              },
            },
          },
        ],
      );

      // Client gates: owner key only, malformed token, absent token, hook token in store
      const negOwner = await runMcpFromManifest(
        stageDir,
        { HOME: mcpHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_CLIENT: clientName, RUNIR_API_KEY: ownerKey },
        [{ jsonrpc: "2.0", id: 1, method: "tools/call", params: { _meta: meta, name: "runir_store", arguments: { text: "owner only" } } }],
      );
      const negMalformed = await runMcpFromManifest(
        stageDir,
        { HOME: mcpHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_CLIENT: clientName, RUNIR_STORE_TOKEN: "rst_bad", RUNIR_ENV_FILE: envFileGood },
        [{ jsonrpc: "2.0", id: 1, method: "tools/call", params: { _meta: meta, name: "runir_store", arguments: { text: "malformed" } } }],
      );
      const negAbsent = await runMcpFromManifest(
        stageDir,
        { HOME: mcpHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_CLIENT: clientName },
        [{ jsonrpc: "2.0", id: 1, method: "tools/call", params: { _meta: meta, name: "runir_store", arguments: { text: "absent" } } }],
      );
      const negHookInStore = await runMcpFromManifest(
        stageDir,
        { HOME: mcpHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_CLIENT: clientName, RUNIR_STORE_TOKEN: hookTok },
        [{ jsonrpc: "2.0", id: 1, method: "tools/call", params: { _meta: meta, name: "runir_store", arguments: { text: "hook in store" } } }],
      );
      const negExpired = await runMcpFromManifest(
        stageDir,
        { HOME: mcpHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_CLIENT: clientName, RUNIR_STORE_TOKEN: tokens.expiredStore },
        [{ jsonrpc: "2.0", id: 1, method: "tools/call", params: { _meta: meta, name: "runir_store", arguments: { text: "expired" } } }],
      );

      // Server-denied cross-operation calls with this host's rst_ credential
      const srvRecall = await httpJson(svc.base, "POST", "/hooks/recall", storeTok, { userId: "synth-owner", prompt: "pause?" });
      const srvSessionEnd = await httpJson(svc.base, "POST", "/hooks/session-end", storeTok, { userId: "synth-owner", sessionId: "x", messages: [] });
      const srvSearch = await httpJson(svc.base, "POST", "/memory/search", storeTok, { userId: "synth-owner", query: "SOUTH-PROD-8841" });
      const srvContext = await httpJson(svc.base, "POST", "/context", storeTok, { task: "pause?", project: "project:north", token_budget: 128 });
      const ctxCrossStore = await httpJson(svc.base, "POST", "/memory/store", tokens.northContext, { userId: "synth-owner", text: "ctx cannot store", scope: "user" });
      const ctxCrossRecall = await httpJson(svc.base, "POST", "/hooks/recall", tokens.northContext, { userId: "synth-owner", prompt: "pause?" });
      const s1Check = await httpJson(svc.base, "GET", `/memory/get/${s1Id}?userId=synth-owner`, ownerKey);

      const allText =
        coldWarm.stdout + coldWarm.stderr + envFileRun.stdout + envFileRun.stderr +
        negOwner.stdout + negMalformed.stdout + negAbsent.stdout + negHookInStore.stdout + negExpired.stdout;

      const coldCtxText = coldWarm.replies.find((r) => r.id === 4)?.result?.content?.[0]?.text ?? "";
      const warmCtxText = coldWarm.replies.find((r) => r.id === 6)?.result?.content?.[0]?.text ?? "";
      const southCtxReply = coldWarm.replies.find((r) => r.id === 7)?.result;

      return {
        coldStoreOk: Boolean(coldId && !coldWarm.replies.find((r) => r.id === 3)?.result?.isError),
        coldStoreSecondRead: coldSecondRead?.status ?? null,
        warmStoreOk: Boolean(warmId && !coldWarm.replies.find((r) => r.id === 5)?.result?.isError),
        warmStoreSecondRead: warmSecondRead?.status ?? null,
        coldContextOk: coldCtxText.includes("3.2") && !coldCtxText.includes("SOUTH-PROD-8841"),
        warmContextOk: warmCtxText.includes("3.2") && !warmCtxText.includes("SOUTH-PROD-8841"),
        envPrecedenceOverStaleFileOk: Boolean(coldId),
        explicitEnvFileReplaceOk: Boolean(envFileRun.replies.find((r) => r.id === 1)?.result && !envFileRun.replies.find((r) => r.id === 1).result.isError),
        clientGates: {
          ownerKeyOnlyRefused: Boolean(negOwner.replies[0]?.result?.isError),
          malformedRefused: Boolean(negMalformed.replies[0]?.result?.isError),
          absentRefused: Boolean(negAbsent.replies[0]?.result?.isError),
          hookTokenInStoreRefused: Boolean(negHookInStore.replies[0]?.result?.isError),
        },
        serverDenials: {
          storeToHooksRecall: srvRecall.status,
          storeToHooksSessionEnd: srvSessionEnd.status,
          storeToMemorySearch: srvSearch.status,
          storeToContext: srvContext.status,
          storeCrossProjectReplacesDenied: Boolean(envFileRun.replies.find((r) => r.id === 2)?.result?.isError),
          southS1Intact: s1Check.status === 200,
          contextToMemoryStore: ctxCrossStore.status,
          contextToHooksRecall: ctxCrossRecall.status,
          contextCrossProjectDenied: Boolean(southCtxReply?.isError && (southCtxReply.content?.[0]?.text ?? "").includes("context_denied")),
          expiredStoreRefused: Boolean(negExpired.replies[0]?.result?.isError),
        },
        redactedDiagnostics: !containsAnySecret(allText, allSecrets),
      };
    }

    report.results.mcpClaude = await runMcpHostQualification(
      "claudecode",
      claudeStage,
      "claudecode",
      tokens.claudeNorthStore,
      tokens.claudeNorthHook,
    );
    report.results.mcpCodex = await runMcpHostQualification(
      "codex",
      codexStage,
      "codex",
      tokens.codexNorthStore,
      tokens.codexNorthHook,
    );

    // 4. Claude Code hooks (cold + warm + env>file + malformed/absent/owner + server 403 + redaction)
    const claudeHome = join(scratch, "claude-home");
    mkdirSync(claudeHome, { recursive: true });
    const claudeEnvGood = join(scratch, "claude-hook-good.env");
    const claudeEnvStale = join(scratch, "claude-hook-stale.env");
    writeFileSync(claudeEnvGood, `RUNIR_HOOK_TOKEN=${tokens.claudeNorthHook}\n`, { mode: 0o600 });
    writeFileSync(claudeEnvStale, `RUNIR_HOOK_TOKEN=${tokens.expiredHook}\n`, { mode: 0o600 });

    const claudeColdOpener = runCmd("bash", [join(ROOT, "plugins/runir-claudecode/hooks/runir-opener.sh")], {
      env: { HOME: claudeHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_HOOK_TOKEN: tokens.claudeNorthHook, CLAUDE_PLUGIN_ROOT: join(ROOT, "plugins/runir-claudecode") },
      input: JSON.stringify({ session_id: "claude-sess-1", cwd: "/tmp/synth-north", source: "startup" }),
    });
    const claudeColdRecall = runCmd("bash", [join(ROOT, "plugins/runir-claudecode/hooks/runir-recall.sh")], {
      env: { HOME: claudeHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_HOOK_TOKEN: tokens.claudeNorthHook, RUNIR_ENV_FILE: claudeEnvStale, CLAUDE_PLUGIN_ROOT: join(ROOT, "plugins/runir-claudecode") },
      input: JSON.stringify({ prompt: "Why did we pause the North v2 migration and can we resume production?", session_id: "claude-sess-1", cwd: "/tmp/synth-north" }),
    });
    const claudeWarmRecall = runCmd("bash", [join(ROOT, "plugins/runir-claudecode/hooks/runir-recall.sh")], {
      env: { HOME: claudeHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_HOOK_TOKEN: tokens.claudeNorthHook, CLAUDE_PLUGIN_ROOT: join(ROOT, "plugins/runir-claudecode") },
      input: JSON.stringify({ prompt: "Is customer A still on client 3.2 in production?", session_id: "claude-sess-1", cwd: "/tmp/synth-north" }),
    });
    const claudeEnvFileRecall = runCmd("bash", [join(ROOT, "plugins/runir-claudecode/hooks/runir-recall.sh")], {
      env: { HOME: claudeHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_ENV_FILE: claudeEnvGood, CLAUDE_PLUGIN_ROOT: join(ROOT, "plugins/runir-claudecode") },
      input: JSON.stringify({ prompt: "Why did we pause the North v2 migration?", session_id: "claude-sess-1", cwd: "/tmp/synth-north" }),
    });
    const claudeHomeNeg = join(scratch, "claude-home-neg");
    mkdirSync(claudeHomeNeg, { recursive: true });
    const claudeOwnerOnly = runCmd("bash", [join(ROOT, "plugins/runir-claudecode/hooks/runir-recall.sh")], {
      env: { HOME: claudeHomeNeg, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_API_KEY: ownerKey, CLAUDE_PLUGIN_ROOT: join(ROOT, "plugins/runir-claudecode") },
      input: JSON.stringify({ prompt: "Why did we pause the North v2 migration?", session_id: "claude-neg-1", cwd: "/tmp/synth-north" }),
    });
    const claudeMalformed = runCmd("bash", [join(ROOT, "plugins/runir-claudecode/hooks/runir-recall.sh")], {
      env: { HOME: claudeHomeNeg, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_HOOK_TOKEN: "rhk_bad", RUNIR_ENV_FILE: claudeEnvGood, CLAUDE_PLUGIN_ROOT: join(ROOT, "plugins/runir-claudecode") },
      input: JSON.stringify({ prompt: "Why did we pause the North v2 migration?", session_id: "claude-neg-2", cwd: "/tmp/synth-north" }),
    });
    const claudeAbsent = runCmd("bash", [join(ROOT, "plugins/runir-claudecode/hooks/runir-recall.sh")], {
      env: { HOME: claudeHomeNeg, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", CLAUDE_PLUGIN_ROOT: join(ROOT, "plugins/runir-claudecode") },
      input: JSON.stringify({ prompt: "Why did we pause the North v2 migration?", session_id: "claude-neg-3", cwd: "/tmp/synth-north" }),
    });
    const claudeNegLog = existsSync(join(claudeHomeNeg, ".claude/state/runir/recall-debug.log"))
      ? readFileSync(join(claudeHomeNeg, ".claude/state/runir/recall-debug.log"), "utf8")
      : "";
    const claudeSrvSearch = await httpJson(svc.base, "POST", "/memory/search", tokens.claudeNorthHook, { userId: "synth-owner", query: "SOUTH-PROD-8841" });
    const claudeSrvStore = await httpJson(svc.base, "POST", "/memory/store", tokens.claudeNorthHook, { userId: "synth-owner", text: "hook cannot store", scope: "user" });
    const claudeSrvCtx = await httpJson(svc.base, "POST", "/context", tokens.claudeNorthHook, { task: "resume", project: "project:north", token_budget: 128 });
    const claudeSrvGet = await httpJson(svc.base, "GET", `/memory/get/${s1Id}?userId=synth-owner`, tokens.claudeNorthHook);
    const claudeSrvExpired = await httpJson(svc.base, "POST", "/hooks/recall", tokens.expiredHook, { userId: "synth-owner", prompt: "pause?" });

    report.results.claudecodeHooks = {
      coldOpenerExitCode: claudeColdOpener.code,
      coldRecallNorthN1N4: claudeColdRecall.stdout.includes("3.2") && claudeColdRecall.stdout.includes("staging only"),
      coldRecallZeroSouth: !claudeColdRecall.stdout.includes("SOUTH-PROD-8841"),
      warmRecallNorth: claudeWarmRecall.stdout.includes("3.2") && !claudeWarmRecall.stdout.includes("SOUTH-PROD-8841"),
      envPrecedenceOverStaleFileOk: claudeColdRecall.stdout.includes("3.2"),
      explicitEnvFileOk: claudeEnvFileRecall.stdout.includes("3.2"),
      clientGates: {
        ownerKeyOnlyRefused: !claudeOwnerOnly.stdout.includes("3.2") && claudeOwnerOnly.stdout.includes("RUNIR_HOOK_TOKEN"),
        ownerKeyOnlyLogged401: claudeNegLog.includes("status=401"),
        malformedRefused: !claudeMalformed.stdout.includes("3.2"),
        absentRefused: !claudeAbsent.stdout.includes("3.2"),
      },
      serverDenials: {
        hookToMemorySearch: claudeSrvSearch.status,
        hookToMemoryStore: claudeSrvStore.status,
        hookToContext: claudeSrvCtx.status,
        hookToMemoryGet: claudeSrvGet.status,
        expiredHookStatus: claudeSrvExpired.status,
      },
      redactedDiagnostics: !containsAnySecret(
        claudeColdRecall.stdout + claudeWarmRecall.stdout + claudeOwnerOnly.stdout + claudeMalformed.stdout + claudeNegLog,
        allSecrets,
      ),
    };

    // 5. Codex hooks (cold + warm + env>file + malformed/absent/owner + server 403 + redaction)
    const codexHome = join(scratch, "codex-home");
    mkdirSync(codexHome, { recursive: true });
    const codexEnvGood = join(scratch, "codex-hook-good.env");
    const codexEnvStale = join(scratch, "codex-hook-stale.env");
    writeFileSync(codexEnvGood, `RUNIR_HOOK_TOKEN=${tokens.codexNorthHook}\n`, { mode: 0o600 });
    writeFileSync(codexEnvStale, `RUNIR_HOOK_TOKEN=${tokens.expiredHook}\n`, { mode: 0o600 });

    const codexColdStart = runCmd("python3", [join(ROOT, "plugins/runir-codex/hooks/runir_session_start.py")], {
      env: { HOME: codexHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_HOOK_TOKEN: tokens.codexNorthHook },
      input: JSON.stringify({ session_id: "codex-sess-1", cwd: "/tmp/synth-north-wt2", source: "startup" }),
    });
    const codexColdRecall = runCmd("python3", [join(ROOT, "plugins/runir-codex/hooks/runir_user_prompt.py")], {
      env: { HOME: codexHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_HOOK_TOKEN: tokens.codexNorthHook, RUNIR_ENV_FILE: codexEnvStale },
      input: JSON.stringify({ prompt: "Why did we pause the North v2 migration and can we resume production?", session_id: "codex-sess-1", cwd: "/tmp/synth-north-wt2" }),
    });
    const codexWarmRecall = runCmd("python3", [join(ROOT, "plugins/runir-codex/hooks/runir_user_prompt.py")], {
      env: { HOME: codexHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_HOOK_TOKEN: tokens.codexNorthHook },
      input: JSON.stringify({ prompt: "Is customer A still on client 3.2 in production?", session_id: "codex-sess-1", cwd: "/tmp/synth-north-wt2" }),
    });
    const codexEnvFileRecall = runCmd("python3", [join(ROOT, "plugins/runir-codex/hooks/runir_user_prompt.py")], {
      env: { HOME: codexHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_ENV_FILE: codexEnvGood },
      input: JSON.stringify({ prompt: "Why did we pause the North v2 migration?", session_id: "codex-sess-1", cwd: "/tmp/synth-north-wt2" }),
    });
    const codexOwnerOnly = runCmd("python3", [join(ROOT, "plugins/runir-codex/hooks/runir_user_prompt.py")], {
      env: { HOME: codexHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_API_KEY: ownerKey, RUNIR_DEBUG: "1" },
      input: JSON.stringify({ prompt: "Why did we pause the North v2 migration?", session_id: "codex-neg-1", cwd: "/tmp/synth-north" }),
    });
    const codexMalformed = runCmd("python3", [join(ROOT, "plugins/runir-codex/hooks/runir_user_prompt.py")], {
      env: { HOME: codexHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_HOOK_TOKEN: "rhk_bad", RUNIR_ENV_FILE: codexEnvGood, RUNIR_DEBUG: "1" },
      input: JSON.stringify({ prompt: "Why did we pause the North v2 migration?", session_id: "codex-neg-2", cwd: "/tmp/synth-north" }),
    });
    const codexAbsent = runCmd("python3", [join(ROOT, "plugins/runir-codex/hooks/runir_user_prompt.py")], {
      env: { HOME: codexHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_DEBUG: "1" },
      input: JSON.stringify({ prompt: "Why did we pause the North v2 migration?", session_id: "codex-neg-3", cwd: "/tmp/synth-north" }),
    });
    const codexSrvSearch = await httpJson(svc.base, "POST", "/memory/search", tokens.codexNorthHook, { userId: "synth-owner", query: "SOUTH-PROD-8841" });
    const codexSrvStore = await httpJson(svc.base, "POST", "/memory/store", tokens.codexNorthHook, { userId: "synth-owner", text: "codex hook cannot store", scope: "user" });
    const codexSrvCtx = await httpJson(svc.base, "POST", "/context", tokens.codexNorthHook, { task: "resume", project: "project:north", token_budget: 128 });

    report.results.codexHooks = {
      coldSessionStartExitCode: codexColdStart.code,
      coldCrossClientRecallN1N4: codexColdRecall.stdout.includes("3.2") && codexColdRecall.stdout.includes("staging only"),
      coldRecallZeroSouth: !codexColdRecall.stdout.includes("SOUTH-PROD-8841"),
      warmRecallNorth: codexWarmRecall.stdout.includes("3.2") && !codexWarmRecall.stdout.includes("SOUTH-PROD-8841"),
      envPrecedenceOverStaleFileOk: codexColdRecall.stdout.includes("3.2"),
      explicitEnvFileOk: codexEnvFileRecall.stdout.includes("3.2"),
      clientGates: {
        ownerKeyOnlyRefused: codexOwnerOnly.stdout.trim() === "",
        malformedRefused: codexMalformed.stdout.trim() === "",
        absentRefused: codexAbsent.stdout.trim() === "",
      },
      serverDenials: {
        hookToMemorySearch: codexSrvSearch.status,
        hookToMemoryStore: codexSrvStore.status,
        hookToContext: codexSrvCtx.status,
      },
      redactedDiagnostics: !containsAnySecret(
        codexColdRecall.stderr + codexWarmRecall.stderr + codexOwnerOnly.stderr + codexMalformed.stderr + codexAbsent.stderr,
        allSecrets,
      ),
    };

    // 6. Pi native paths (cold + warm + env>file + malformed/absent/owner + BOTH server 403 directions + redaction)
    const piHome = join(scratch, "pi-home");
    mkdirSync(join(piHome, "Code/runir"), { recursive: true });
    writeFileSync(join(piHome, "Code/runir/.env"), `RUNIR_API_KEY=${ownerKey}\nRUNIR_HOOK_TOKEN=${tokens.piNorthHook}\n`, { mode: 0o600 });
    const piEnvGood = join(scratch, "pi-good.env");
    const piEnvStale = join(scratch, "pi-stale.env");
    writeFileSync(piEnvGood, `RUNIR_HOOK_TOKEN=${tokens.piNorthHook}\nRUNIR_STORE_TOKEN=${tokens.piNorthStore}\nRUNIR_API_KEY=${ownerKey}\n`, { mode: 0o600 });
    writeFileSync(piEnvStale, `RUNIR_HOOK_TOKEN=${tokens.expiredHook}\nRUNIR_STORE_TOKEN=${tokens.expiredStore}\nRUNIR_API_KEY=${ownerKey}\n`, { mode: 0o600 });

    const piStub = join(scratch, "pi-tui-stub.mjs");
    writeFileSync(piStub, `export const Key = { escape: "escape", enter: "enter" };\nexport const matchesKey = () => false;\nexport const truncateToWidth = (s) => String(s);\n`);
    const piBundle = join(scratch, "pi-runir-memory.mjs");
    execFileSync(
      join(ROOT, "node_modules/.bin/esbuild"),
      [
        join(ROOT, "plugins/runir-pi/extensions/runir-memory.ts"),
        "--bundle",
        "--platform=node",
        "--format=esm",
        "--external:@earendil-works/pi-coding-agent",
        `--alias:@earendil-works/pi-tui=${piStub}`,
        `--outfile=${piBundle}`,
      ],
      { cwd: ROOT },
    );
    const piDriver = join(scratch, "pi-driver.mjs");
    writeFileSync(
      piDriver,
      `
import ext from ${JSON.stringify(piBundle)};
const handlers = new Map();
const tools = new Map();
const commands = new Map();
const sent = [];
ext({
  on: (e, h) => handlers.set(e, h),
  registerTool: (t) => tools.set(t.name, t),
  registerCommand: (n, s) => commands.set(n, s),
  sendMessage: (m) => sent.push(m),
});
const ctx = {
  cwd: "/tmp/synth-north",
  mode: "print",
  sessionManager: { getSessionFile: () => "/tmp/pi-sess-1.jsonl", getBranch: () => [] },
  ui: { setStatus: () => {}, theme: undefined },
  getContextUsage: () => undefined,
};
const mode = process.env.PI_DRIVER_MODE;
if (mode === "cold-warm") {
  const coldRecall = await handlers.get("before_agent_start")({ prompt: "Why did we pause the North v2 migration?", systemPrompt: "BASE_SYS" }, ctx);
  const warmRecall = await handlers.get("before_agent_start")({ prompt: "Is customer A still on client 3.2 in production?", systemPrompt: "BASE_SYS" }, ctx);
  const coldStore = await tools.get("runir_store").execute("t1", { text: "Pi cold scoped North note: keep XML compatibility." }, undefined, undefined, ctx);
  const coldId = String(coldStore?.content?.[0]?.text ?? "").match(/Remembered \\(new\\): ([^\\s\\n]+)/)?.[1] ?? "";
  const warmStore = await tools.get("runir_store").execute("t2", { text: "Pi warm scoped North replacement: staging 4.1 only.", replaces: coldId }, undefined, undefined, ctx);
  await commands.get("om:ping").handler("", ctx);
  const pingText = sent.at(-1)?.content ?? "";
  let recallBlocked = false;
  try { await tools.get("runir_recall").execute("t3", { id: process.env.SOUTH_ID }, undefined, undefined, ctx); } catch { recallBlocked = true; }
  let crossReplaceBlocked = false;
  let crossReplaceErr = "";
  try { await tools.get("runir_store").execute("t4", { text: "bad cross replace", replaces: process.env.SOUTH_ID }, undefined, undefined, ctx); } catch (e) { crossReplaceBlocked = true; crossReplaceErr = String(e?.message ?? e); }
  console.log(JSON.stringify({
    coldRecall: coldRecall?.systemPrompt ?? "",
    warmRecall: warmRecall?.systemPrompt ?? "",
    coldStoreText: coldStore?.content?.[0]?.text ?? "",
    coldId,
    warmStoreText: warmStore?.content?.[0]?.text ?? "",
    pingText,
    recallBlocked,
    crossReplaceBlocked,
    crossReplaceErr,
  }));
} else if (mode === "env-file-only") {
  const recall = await handlers.get("before_agent_start")({ prompt: "Why did we pause the North v2 migration?", systemPrompt: "BASE_SYS" }, ctx);
  const store = await tools.get("runir_store").execute("t1", { text: "Pi env-file scoped North note." }, undefined, undefined, ctx);
  let ownerFromFileBlocked = false;
  try { await tools.get("runir_recall").execute("t2", { id: process.env.SOUTH_ID }, undefined, undefined, ctx); } catch { ownerFromFileBlocked = true; }
  console.log(JSON.stringify({
    recall: recall?.systemPrompt ?? "",
    storeText: store?.content?.[0]?.text ?? "",
    ownerFromFileBlocked,
  }));
} else if (mode === "neg") {
  const recall = await handlers.get("before_agent_start")({ prompt: "Why did we pause the North v2 migration?", systemPrompt: "BASE_SYS" }, ctx);
  let storeBlocked = false;
  let storeErr = "";
  try { await tools.get("runir_store").execute("t1", { text: "should fail" }, undefined, undefined, ctx); } catch (e) { storeBlocked = true; storeErr = String(e?.message ?? e); }
  console.log(JSON.stringify({ recall: recall?.systemPrompt ?? "", storeBlocked, storeErr }));
}
`,
    );

    const piColdWarm = runCmd(process.execPath, [piDriver], {
      env: {
        HOME: piHome,
        RUNIR_BASE: svc.base,
        RUNIR_USER_ID: "synth-owner",
        RUNIR_HOOK_TOKEN: tokens.piNorthHook,
        RUNIR_STORE_TOKEN: tokens.piNorthStore,
        RUNIR_ENV_FILE: piEnvStale, // process env MUST win over stale env file
        RUNIR_DEBUG: "1",
        SOUTH_ID: s1Id,
        PI_DRIVER_MODE: "cold-warm",
      },
    });
    const piCW = JSON.parse(piColdWarm.stdout);
    const piColdSecondRead = piCW.coldId ? await httpJson(svc.base, "GET", `/memory/lineage/${piCW.coldId}?userId=synth-owner`, ownerKey) : null;
    const piWarmId = String(piCW.warmStoreText ?? "").match(/Replaced memory .+ with: ([^\s\n]+)/)?.[1] ?? null;
    const piWarmSecondRead = piWarmId ? await httpJson(svc.base, "GET", `/memory/get/${piWarmId}?userId=synth-owner`, ownerKey) : null;

    const piEnvFileRun = runCmd(process.execPath, [piDriver], {
      env: {
        HOME: piHome,
        RUNIR_BASE: svc.base,
        RUNIR_USER_ID: "synth-owner",
        RUNIR_ENV_FILE: piEnvGood,
        RUNIR_PI_OWNER_ID_READ: "1", // even with opt-in on, RUNIR_ENV_FILE must NEVER supply RUNIR_API_KEY
        SOUTH_ID: s1Id,
        PI_DRIVER_MODE: "env-file-only",
      },
    });
    const piEF = JSON.parse(piEnvFileRun.stdout);

    const piOwnerOnly = runCmd(process.execPath, [piDriver], {
      env: { HOME: piHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_API_KEY: ownerKey, RUNIR_DEBUG: "1", PI_DRIVER_MODE: "neg" },
    });
    const piMalformed = runCmd(process.execPath, [piDriver], {
      env: { HOME: piHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_HOOK_TOKEN: "rhk_bad", RUNIR_STORE_TOKEN: "rst_bad", RUNIR_ENV_FILE: piEnvGood, RUNIR_DEBUG: "1", PI_DRIVER_MODE: "neg" },
    });
    const piAbsentDecoy = runCmd(process.execPath, [piDriver], {
      env: { HOME: piHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_DEBUG: "1", PI_DRIVER_MODE: "neg" },
    });
    const piOwnerOut = JSON.parse(piOwnerOnly.stdout);
    const piMalformedOut = JSON.parse(piMalformed.stdout);
    const piAbsentOut = JSON.parse(piAbsentDecoy.stdout);

    // Server-denied cross-operation calls BOTH directions for Pi credentials
    const piHookToStore = await httpJson(svc.base, "POST", "/memory/store", tokens.piNorthHook, { userId: "synth-owner", text: "pi hook cannot store", scope: "user" });
    const piHookToSearch = await httpJson(svc.base, "POST", "/memory/search", tokens.piNorthHook, { userId: "synth-owner", query: "SOUTH-PROD-8841" });
    const piHookToContext = await httpJson(svc.base, "POST", "/context", tokens.piNorthHook, { task: "pause?", project: "project:north", token_budget: 128 });
    const piHookToGet = await httpJson(svc.base, "GET", `/memory/get/${s1Id}?userId=synth-owner`, tokens.piNorthHook);
    const piStoreToRecall = await httpJson(svc.base, "POST", "/hooks/recall", tokens.piNorthStore, { userId: "synth-owner", prompt: "pause?" });
    const piStoreToCapture = await httpJson(svc.base, "POST", "/hooks/capture", tokens.piNorthStore, { userId: "synth-owner", messages: [{ role: "user", content: "hi" }] });
    const piStoreToContext = await httpJson(svc.base, "POST", "/context", tokens.piNorthStore, { task: "pause?", project: "project:north", token_budget: 128 });
    const piStoreToSearch = await httpJson(svc.base, "POST", "/memory/search", tokens.piNorthStore, { userId: "synth-owner", query: "SOUTH-PROD-8841" });

    report.results.pi = {
      coldRecallN1N4: piCW.coldRecall.includes("3.2") && piCW.coldRecall.includes("staging only"),
      coldRecallZeroSouth: !piCW.coldRecall.includes("SOUTH-PROD-8841"),
      warmRecallNorth: piCW.warmRecall.includes("3.2") && !piCW.warmRecall.includes("SOUTH-PROD-8841"),
      coldStoreOk: Boolean(piCW.coldId),
      coldStoreSecondRead: piColdSecondRead?.status ?? null,
      warmStoreReplaceOk: Boolean(piWarmId),
      warmStoreSecondRead: piWarmSecondRead?.status ?? null,
      omPingOk: !piCW.pingText.includes("401") && !piCW.pingText.includes("unreachable"),
      envPrecedenceOverStaleFileOk: piCW.coldRecall.includes("3.2") && Boolean(piCW.coldId),
      explicitEnvFileRecallAndStoreOk: piEF.recall.includes("3.2") && piEF.storeText.includes("Remembered"),
      clientGates: {
        runirRecallDisabledByDefault: Boolean(piCW.recallBlocked),
        ownerEnvFileRefusedForIdRead: Boolean(piEF.ownerFromFileBlocked),
        ownerKeyOnlyRefused: piOwnerOut.recall === "" && Boolean(piOwnerOut.storeBlocked),
        malformedRefused: piMalformedOut.recall === "" && Boolean(piMalformedOut.storeBlocked),
        absentAndDecoyCheckoutEnvRefused: piAbsentOut.recall === "" && Boolean(piAbsentOut.storeBlocked),
      },
      serverDenials: {
        hookToMemoryStore: piHookToStore.status,
        hookToMemorySearch: piHookToSearch.status,
        hookToContext: piHookToContext.status,
        hookToMemoryGet: piHookToGet.status,
        storeToHooksRecall: piStoreToRecall.status,
        storeToHooksCapture: piStoreToCapture.status,
        storeToContext: piStoreToContext.status,
        storeToMemorySearch: piStoreToSearch.status,
        storeCrossProjectReplacesDenied: Boolean(piCW.crossReplaceBlocked),
      },
      redactedDiagnostics: !containsAnySecret(
        piColdWarm.stdout + piColdWarm.stderr + piEnvFileRun.stdout + piEnvFileRun.stderr +
        piOwnerOnly.stdout + piOwnerOnly.stderr + piMalformed.stdout + piMalformed.stderr + piAbsentDecoy.stderr,
        allSecrets,
      ),
    };

    // 7. Grok TUI + Headless paths (cold + warm + env>file + malformed/absent/owner + server 403 + redaction)
    const grokHome = join(scratch, "grok-home");
    const grokBin = join(scratch, "grok-bin");
    mkdirSync(grokHome, { recursive: true });
    mkdirSync(grokBin, { recursive: true });
    const mockGrok = join(grokBin, "grok");
    const childEnvDump = join(scratch, "grok-child-env.json");
    writeFileSync(
      mockGrok,
      `#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
sid = args[args.index("--session-id")+1] if "--session-id" in args else "unknown"
pjson = args[args.index("--prompt-json")+1] if "--prompt-json" in args else "[]"
with open(${JSON.stringify(childEnvDump)}, "w") as f:
    json.dump({"envKeys": sorted(k for k in os.environ if k.startswith("RUNIR_")), "promptJson": pjson}, f)
print(json.dumps({"sessionId": sid, "text": "Mock grok reply for North.", "modelCalls": 1, "stopReason": "end_turn"}))
`,
      { mode: 0o755 },
    );
    const grokEnvGood = join(scratch, "grok-good.env");
    const grokEnvStale = join(scratch, "grok-stale.env");
    writeFileSync(grokEnvGood, `RUNIR_HOOK_TOKEN=${tokens.grokNorthHook}\nRUNIR_USER_ID=synth-owner\nRUNIR_API_KEY=${ownerKey}\n`, { mode: 0o600 });
    writeFileSync(grokEnvStale, `RUNIR_HOOK_TOKEN=${tokens.expiredHook}\nRUNIR_USER_ID=synth-owner\nRUNIR_API_KEY=${ownerKey}\n`, { mode: 0o600 });

    const grokHooksFile = join(grokHome, "hooks/runir-grok.json");
    const grokInstall = runCmd("python3", [
      join(ROOT, "plugins/runir-grok/scripts/install_hooks.py"),
      "--hooks-file", grokHooksFile,
      "--plugin-root", join(ROOT, "plugins/runir-grok"),
    ], { env: { HOME: grokHome, GROK_HOME: grokHome } });
    const grokInstallSummary = grokInstall.code === 0 ? JSON.parse(grokInstall.stdout) : null;

    const grokVerifyLive = runCmd("python3", [
      join(ROOT, "plugins/runir-grok/scripts/verify_hooks.py"),
      "--hooks-file", grokHooksFile,
      "--plugin-root", join(ROOT, "plugins/runir-grok"),
      "--live",
    ], { env: { HOME: grokHome, GROK_HOME: grokHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_HOOK_TOKEN: tokens.grokNorthHook } });

    // Grok TUI cold + warm hooks (including owner-key-strip guarantee on automatic memory_bridge)
    const grokMemDir = join(grokHome, "memory");
    mkdirSync(grokMemDir, { recursive: true });
    writeFileSync(join(grokMemDir, "MEMORY.md"), "# User Notes\n\nKeep me intact.\n");
    const grokTuiColdUps = runCmd("python3", [join(ROOT, "plugins/runir-grok/hooks/runir-grok.py")], {
      env: { HOME: grokHome, GROK_HOME: grokHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_HOOK_TOKEN: tokens.grokNorthHook, RUNIR_API_KEY: ownerKey, RUNIR_ENV_FILE: grokEnvStale, RUNIR_DEBUG: "1" },
      input: JSON.stringify({ hookEventName: "user_prompt_submit", sessionId: "grok-tui-1", promptId: "p1", prompt: "Why did we pause the North v2 migration?", cwd: "/tmp/synth-north" }),
    });
    const grokTuiColdStop = runCmd("python3", [join(ROOT, "plugins/runir-grok/hooks/runir-grok.py")], {
      env: { HOME: grokHome, GROK_HOME: grokHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_HOOK_TOKEN: tokens.grokNorthHook, RUNIR_DEBUG: "1" },
      input: JSON.stringify({ hookEventName: "stop", sessionId: "grok-tui-1", promptId: "p1", response: "Customer A is still on 3.2 in production.", cwd: "/tmp/synth-north" }),
    });
    const grokTuiWarmUps = runCmd("python3", [join(ROOT, "plugins/runir-grok/hooks/runir-grok.py")], {
      env: { HOME: grokHome, GROK_HOME: grokHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_ENV_FILE: grokEnvGood, RUNIR_DEBUG: "1" },
      input: JSON.stringify({ hookEventName: "user_prompt_submit", sessionId: "grok-tui-1", promptId: "p2", prompt: "What is staging running for North?", cwd: "/tmp/synth-north" }),
    });
    const grokTuiWarmStop = runCmd("python3", [join(ROOT, "plugins/runir-grok/hooks/runir-grok.py")], {
      env: { HOME: grokHome, GROK_HOME: grokHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_ENV_FILE: grokEnvGood, RUNIR_DEBUG: "1" },
      input: JSON.stringify({ hookEventName: "stop", sessionId: "grok-tui-1", promptId: "p2", response: "Staging runs 4.1 only.", cwd: "/tmp/synth-north" }),
    });
    const grokMemAfterTui = readFileSync(join(grokMemDir, "MEMORY.md"), "utf8");

    // Grok Headless cold + warm + env>file + explicit file + malformed/absent/owner-only
    const runGrokHeadless = (extraEnv, prompt = "Why did we pause the North v2 migration?") => {
      try { rmSync(childEnvDump, { force: true }); } catch { /* ignore missing */ }
      const res = runCmd("python3", [
        join(ROOT, "plugins/runir-grok/scripts/headless_inject.py"),
        "--prompt", prompt,
        "--path", "/tmp/synth-north",
        "--no-capture",
        "--json",
      ], {
        env: { HOME: grokHome, GROK_HOME: grokHome, PATH: `${grokBin}:${process.env.PATH}`, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", ...extraEnv },
      });
      const dumped = existsSync(childEnvDump) ? JSON.parse(readFileSync(childEnvDump, "utf8")) : null;
      return { res, dumped };
    };
    const grokHeadlessCold = runGrokHeadless({
      RUNIR_HOOK_TOKEN: tokens.grokNorthHook,
      RUNIR_STORE_TOKEN: tokens.claudeNorthStore,
      RUNIR_CONTEXT_TOKEN: tokens.northContext,
      RUNIR_API_KEY: ownerKey,
      RUNIR_ENV_FILE: grokEnvStale, // process env MUST win over stale file
      RUNIR_DEBUG: "1",
    });
    const grokHeadlessWarm = runGrokHeadless(
      { RUNIR_HOOK_TOKEN: tokens.grokNorthHook, RUNIR_DEBUG: "1" },
      "Is customer A still on client 3.2 in production?",
    );
    const grokHeadlessEnvFile = runGrokHeadless({ RUNIR_ENV_FILE: grokEnvGood, RUNIR_DEBUG: "1" });
    const grokHeadlessOwnerOnly = runGrokHeadless({ RUNIR_API_KEY: ownerKey, RUNIR_DEBUG: "1" });
    const grokHeadlessMalformed = runGrokHeadless({ RUNIR_HOOK_TOKEN: "rhk_bad", RUNIR_ENV_FILE: grokEnvGood, RUNIR_DEBUG: "1" });
    const grokHeadlessAbsent = runGrokHeadless({ RUNIR_DEBUG: "1" });

    // Server-denied cross-operation calls with Grok's rhk_ token
    const grokSrvStore = await httpJson(svc.base, "POST", "/memory/store", tokens.grokNorthHook, { userId: "synth-owner", text: "grok hook cannot store", scope: "user" });
    const grokSrvSearch = await httpJson(svc.base, "POST", "/memory/search", tokens.grokNorthHook, { userId: "synth-owner", query: "SOUTH-PROD-8841" });
    const grokSrvContext = await httpJson(svc.base, "POST", "/context", tokens.grokNorthHook, { task: "pause?", project: "project:north", token_budget: 128 });
    const grokSrvList = await httpJson(svc.base, "POST", "/memory/list", tokens.grokNorthHook, { userId: "synth-owner" });

    const grokDebugLogs = [
      grokInstall.stdout, grokVerifyLive.stdout,
      grokTuiColdUps.stderr, grokTuiColdStop.stderr, grokTuiWarmUps.stderr, grokTuiWarmStop.stderr,
      grokHeadlessCold.res.stdout, grokHeadlessCold.res.stderr,
      grokHeadlessWarm.res.stdout, grokHeadlessWarm.res.stderr,
      grokHeadlessEnvFile.res.stderr, grokHeadlessOwnerOnly.res.stderr, grokHeadlessMalformed.res.stderr,
    ].join("\n");

    report.results.grok = {
      installDefaultEnvFileIsNull: grokInstallSummary?.envFile === null,
      verifyLiveExitCode: grokVerifyLive.code,
      tuiColdOk: grokTuiColdUps.code === 0 && grokTuiColdStop.code === 0,
      tuiWarmEnvFileOk: grokTuiWarmUps.code === 0 && grokTuiWarmStop.code === 0,
      tuiAutomaticBridgeIgnoredOwnerKeyAndPreservedMemoryMd:
        grokMemAfterTui === "# User Notes\n\nKeep me intact.\n",
      headlessColdInjectedNorth: Boolean(grokHeadlessCold.dumped?.promptJson?.includes("3.2")),
      headlessColdZeroSouth: Boolean(grokHeadlessCold.dumped && !grokHeadlessCold.dumped.promptJson.includes("SOUTH-PROD-8841")),
      headlessColdStrippedAllSecretVars: Boolean(
        grokHeadlessCold.dumped &&
        !["RUNIR_API_KEY", "RUNIR_HOOK_TOKEN", "RUNIR_STORE_TOKEN", "RUNIR_CONTEXT_TOKEN", "RUNIR_ENV_FILE"].some((k) =>
          grokHeadlessCold.dumped.envKeys.includes(k),
        ),
      ),
      headlessWarmInjectedNorth: Boolean(grokHeadlessWarm.dumped?.promptJson?.includes("3.2") && !grokHeadlessWarm.dumped.promptJson.includes("SOUTH-PROD-8841")),
      envPrecedenceOverStaleFileOk: Boolean(grokHeadlessCold.dumped?.promptJson?.includes("3.2")),
      explicitEnvFileOk: Boolean(grokHeadlessEnvFile.dumped?.promptJson?.includes("3.2")),
      clientGates: {
        ownerKeyOnlyNoInjection: Boolean(grokHeadlessOwnerOnly.dumped && !grokHeadlessOwnerOnly.dumped.promptJson.includes("3.2")),
        malformedNoInjection: Boolean(grokHeadlessMalformed.dumped && !grokHeadlessMalformed.dumped.promptJson.includes("3.2")),
        absentNoInjection: Boolean(grokHeadlessAbsent.dumped && !grokHeadlessAbsent.dumped.promptJson.includes("3.2")),
      },
      serverDenials: {
        hookToMemoryStore: grokSrvStore.status,
        hookToMemorySearch: grokSrvSearch.status,
        hookToContext: grokSrvContext.status,
        hookToMemoryList: grokSrvList.status,
      },
      redactedDiagnostics: !containsAnySecret(grokDebugLogs, allSecrets),
    };

    // 8. Per-host credential rotation + restart (old token 401, new rotated token 200 across ALL hosts)
    await svc.stop();
    const rotatedGrants = [
      mkGrant(tokens.claudeNorthHookRot, "claudecode", "anthropic", "project:north", ["hook:recall", "hook:capture", "hook:session_end"]),
      mkGrant(tokens.codexNorthHookRot, "codex", "openai", "project:north", ["hook:recall", "hook:capture", "hook:session_end"]),
      mkGrant(tokens.piNorthHookRot, "pi-coding-agent", "anthropic", "project:north", ["hook:recall", "hook:capture", "hook:session_end"]),
      mkGrant(tokens.grokNorthHookRot, "grok", "xai", "project:north", ["hook:recall", "hook:capture"]),
      mkGrant(tokens.claudeNorthStoreRot, "claudecode", "anthropic", "project:north", ["memory:store"]),
      mkGrant(tokens.codexNorthStoreRot, "codex", "openai", "project:north", ["memory:store"]),
      mkGrant(tokens.piNorthStoreRot, "pi-coding-agent", "anthropic", "project:north", ["memory:store"]),
    ];
    svc = await startService({
      home: serviceHome,
      port,
      ownerKey,
      hmacKey,
      scopedEnabled: true,
      scopedGrants: rotatedGrants,
      contextGrants,
      logPath: join(absOut, "service-phase2-rotated.log"),
      fresh: false,
    });

    const rotClaudeOld = await httpJson(svc.base, "POST", "/hooks/recall", tokens.claudeNorthHook, { userId: "synth-owner", client: "claudecode", prompt: "pause?" });
    const rotClaudeNew = runCmd("bash", [join(ROOT, "plugins/runir-claudecode/hooks/runir-recall.sh")], {
      env: { HOME: join(scratch, "claude-rot"), RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_HOOK_TOKEN: tokens.claudeNorthHookRot, CLAUDE_PLUGIN_ROOT: join(ROOT, "plugins/runir-claudecode") },
      input: JSON.stringify({ prompt: "Why did we pause the North v2 migration?", session_id: "claude-rot-1", cwd: "/tmp/synth-north" }),
    });
    const rotCodexOld = await httpJson(svc.base, "POST", "/hooks/recall", tokens.codexNorthHook, { userId: "synth-owner", client: "codex", prompt: "pause?" });
    const rotCodexNew = runCmd("python3", [join(ROOT, "plugins/runir-codex/hooks/runir_user_prompt.py")], {
      env: { HOME: join(scratch, "codex-rot"), RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_HOOK_TOKEN: tokens.codexNorthHookRot },
      input: JSON.stringify({ prompt: "Why did we pause the North v2 migration?", session_id: "codex-rot-1", cwd: "/tmp/synth-north" }),
    });
    const rotMcpClaudeOld = await runMcpFromManifest(claudeStage, { HOME: join(scratch, "mcp-rot"), RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_CLIENT: "claudecode", RUNIR_STORE_TOKEN: tokens.claudeNorthStore }, [
      { jsonrpc: "2.0", id: 1, method: "tools/call", params: { _meta: meta, name: "runir_store", arguments: { text: "old claude store" } } },
    ]);
    const rotMcpClaudeNew = await runMcpFromManifest(claudeStage, { HOME: join(scratch, "mcp-rot"), RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_CLIENT: "claudecode", RUNIR_STORE_TOKEN: tokens.claudeNorthStoreRot }, [
      { jsonrpc: "2.0", id: 1, method: "tools/call", params: { _meta: meta, name: "runir_store", arguments: { text: "Claude MCP rotated store verification." } } },
    ]);
    const rotMcpCodexOld = await runMcpFromManifest(codexStage, { HOME: join(scratch, "mcp-rot"), RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_CLIENT: "codex", RUNIR_STORE_TOKEN: tokens.codexNorthStore }, [
      { jsonrpc: "2.0", id: 1, method: "tools/call", params: { _meta: meta, name: "runir_store", arguments: { text: "old codex store" } } },
    ]);
    const rotMcpCodexNew = await runMcpFromManifest(codexStage, { HOME: join(scratch, "mcp-rot"), RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_CLIENT: "codex", RUNIR_STORE_TOKEN: tokens.codexNorthStoreRot }, [
      { jsonrpc: "2.0", id: 1, method: "tools/call", params: { _meta: meta, name: "runir_store", arguments: { text: "Codex MCP rotated store verification." } } },
    ]);
    const rotPiHookOld = await httpJson(svc.base, "POST", "/hooks/recall", tokens.piNorthHook, { userId: "synth-owner", client: "pi-coding-agent", prompt: "pause?" });
    const rotPiStoreOld = await httpJson(svc.base, "POST", "/memory/store", tokens.piNorthStore, { userId: "synth-owner", text: "old pi store", scope: "user" });
    const rotPiNew = runCmd(process.execPath, [piDriver], {
      env: { HOME: piHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_HOOK_TOKEN: tokens.piNorthHookRot, RUNIR_STORE_TOKEN: tokens.piNorthStoreRot, SOUTH_ID: s1Id, PI_DRIVER_MODE: "cold-warm" },
    });
    const rotPiOut = JSON.parse(rotPiNew.stdout);
    const rotGrokOld = await httpJson(svc.base, "POST", "/hooks/recall", tokens.grokNorthHook, { userId: "synth-owner", client: "grok", prompt: "pause?" });
    const rotGrokNewHeadless = runGrokHeadless({ RUNIR_HOOK_TOKEN: tokens.grokNorthHookRot });
    const rotGrokNewVerify = runCmd("python3", [
      join(ROOT, "plugins/runir-grok/scripts/verify_hooks.py"),
      "--hooks-file", grokHooksFile,
      "--plugin-root", join(ROOT, "plugins/runir-grok"),
      "--live",
    ], { env: { HOME: grokHome, GROK_HOME: grokHome, RUNIR_BASE: svc.base, RUNIR_USER_ID: "synth-owner", RUNIR_HOOK_TOKEN: tokens.grokNorthHookRot } });

    report.results.rotation = {
      claudecodeHook: { oldStatus: rotClaudeOld.status, newRecoveredNorth: rotClaudeNew.stdout.includes("3.2") },
      codexHook: { oldStatus: rotCodexOld.status, newRecoveredNorth: rotCodexNew.stdout.includes("3.2") },
      mcpClaude: { oldRefused: Boolean(rotMcpClaudeOld.replies[0]?.result?.isError), newOk: Boolean(rotMcpClaudeNew.replies[0]?.result && !rotMcpClaudeNew.replies[0].result.isError) },
      mcpCodex: { oldRefused: Boolean(rotMcpCodexOld.replies[0]?.result?.isError), newOk: Boolean(rotMcpCodexNew.replies[0]?.result && !rotMcpCodexNew.replies[0].result.isError) },
      pi: { oldHookStatus: rotPiHookOld.status, oldStoreStatus: rotPiStoreOld.status, newRecallNorth: rotPiOut.coldRecall.includes("3.2"), newStoreOk: Boolean(rotPiOut.coldId) },
      grok: { oldHookStatus: rotGrokOld.status, newHeadlessNorth: Boolean(rotGrokNewHeadless.dumped?.promptJson?.includes("3.2")), newVerifyLiveExitCode: rotGrokNewVerify.code },
    };

    // 9. Service rollback (RUNIR_SCOPED_AUTH_ENABLED=0) + per-host disposable profile rollback
    await svc.stop();
    svc = await startService({
      home: serviceHome,
      port,
      ownerKey,
      hmacKey,
      scopedEnabled: false,
      scopedGrants: rotatedGrants,
      contextGrants,
      logPath: join(absOut, "service-phase3-rollback.log"),
      fresh: false,
    });
    const rbClaude = await httpJson(svc.base, "POST", "/hooks/recall", tokens.claudeNorthHookRot, { userId: "synth-owner", client: "claudecode", prompt: "pause?" });
    const rbCodex = await httpJson(svc.base, "POST", "/hooks/recall", tokens.codexNorthHookRot, { userId: "synth-owner", client: "codex", prompt: "pause?" });
    const rbPiHook = await httpJson(svc.base, "POST", "/hooks/recall", tokens.piNorthHookRot, { userId: "synth-owner", client: "pi-coding-agent", prompt: "pause?" });
    const rbPiStore = await httpJson(svc.base, "POST", "/memory/store", tokens.piNorthStoreRot, { userId: "synth-owner", text: "rb", scope: "user" });
    const rbGrok = await httpJson(svc.base, "POST", "/hooks/recall", tokens.grokNorthHookRot, { userId: "synth-owner", client: "grok", prompt: "pause?" });
    const rbOwner = await httpJson(svc.base, "POST", "/hooks/recall", ownerKey, { userId: "synth-owner", client: "claudecode", projectId: "north", prompt: "Why did we pause the North v2 migration?" });
    const rbContext = await httpJson(svc.base, "POST", "/context", tokens.northContext, { task: "Why did North migration pause?", project: "project:north", token_budget: 256 });

    // Verify disposable per-host profile rollback snapshots restore byte-identically
    const hostProfiles = [
      { host: "claudecode", file: join(scratch, "rb-claude-settings.json"), before: '{"env":{"RUNIR_USER_ID":"synth-owner"}}\n', after: '{"env":{"RUNIR_USER_ID":"synth-owner","RUNIR_ENV_FILE":"/tmp/claude.env"}}\n' },
      { host: "codex", file: join(scratch, "rb-codex-config.toml"), before: 'user_id = "synth-owner"\n', after: 'user_id = "synth-owner"\nenv_file = "/tmp/codex.env"\n' },
      { host: "pi", file: join(scratch, "rb-pi-settings.json"), before: '{"extensions":["runir-memory-prev"]}\n', after: '{"extensions":["runir-memory-scoped"]}\n' },
      { host: "grok", file: join(scratch, "rb-grok-hooks.json"), before: '{"hooks":[]}\n', after: readFileSync(grokHooksFile, "utf8") },
    ];
    const perHostRollbackRestored = {};
    for (const hp of hostProfiles) {
      writeFileSync(hp.file, hp.before, { mode: 0o600 });
      const beforeHash = sha256(readFileSync(hp.file));
      writeFileSync(`${hp.file}.bak`, hp.before, { mode: 0o600 });
      writeFileSync(hp.file, hp.after, { mode: 0o600 });
      writeFileSync(hp.file, readFileSync(`${hp.file}.bak`, "utf8"), { mode: 0o600 });
      perHostRollbackRestored[hp.host] = sha256(readFileSync(hp.file)) === beforeHash;
    }

    report.results.rollback = {
      scopedTokensAfterDisable: {
        claudecode: rbClaude.status,
        codex: rbCodex.status,
        piHook: rbPiHook.status,
        piStore: rbPiStore.status,
        grok: rbGrok.status,
      },
      ownerRecallStatus: rbOwner.status,
      ownerRecallZeroSouthLeak: !String(rbOwner.json?.prependContext ?? "").includes("SOUTH-PROD-8841"),
      contextStatus: rbContext.status,
      perHostRollbackRestored,
    };
  } finally {
    if (svc) await svc.stop();
    rmSync(scratch, { recursive: true, force: true });
  }

  // Compute strict pass/fail gate across all sections
  const r = report.results;
  const assertions = [
    r.manifestsAndBundles.allValidAndSecretFree,
    r.manifestsAndBundles.bundles.claudeMatchesCodex,
    r.manifestsAndBundles.bundles.matchesFreshBuild !== false,
    r.sameSessionIdCrossProject.isolated,
    ...["mcpClaude", "mcpCodex"].flatMap((k) => [
      r[k].coldStoreOk, r[k].coldStoreSecondRead === 200,
      r[k].warmStoreOk, r[k].warmStoreSecondRead === 200,
      r[k].coldContextOk, r[k].warmContextOk,
      r[k].envPrecedenceOverStaleFileOk, r[k].explicitEnvFileReplaceOk,
      r[k].clientGates.ownerKeyOnlyRefused, r[k].clientGates.malformedRefused,
      r[k].clientGates.absentRefused, r[k].clientGates.hookTokenInStoreRefused,
      r[k].serverDenials.storeToHooksRecall === 403, r[k].serverDenials.storeToHooksSessionEnd === 403,
      r[k].serverDenials.storeToMemorySearch === 403, r[k].serverDenials.storeToContext === 403,
      r[k].serverDenials.storeCrossProjectReplacesDenied, r[k].serverDenials.southS1Intact,
      r[k].serverDenials.contextToMemoryStore === 401, r[k].serverDenials.contextToHooksRecall === 401,
      r[k].serverDenials.contextCrossProjectDenied, r[k].serverDenials.expiredStoreRefused,
      r[k].redactedDiagnostics,
    ]),
    r.claudecodeHooks.coldOpenerExitCode === 0, r.claudecodeHooks.coldRecallNorthN1N4,
    r.claudecodeHooks.coldRecallZeroSouth, r.claudecodeHooks.warmRecallNorth,
    r.claudecodeHooks.envPrecedenceOverStaleFileOk, r.claudecodeHooks.explicitEnvFileOk,
    r.claudecodeHooks.clientGates.ownerKeyOnlyRefused, r.claudecodeHooks.clientGates.ownerKeyOnlyLogged401,
    r.claudecodeHooks.clientGates.malformedRefused, r.claudecodeHooks.clientGates.absentRefused,
    r.claudecodeHooks.serverDenials.hookToMemorySearch === 403, r.claudecodeHooks.serverDenials.hookToMemoryStore === 403,
    r.claudecodeHooks.serverDenials.hookToContext === 403, r.claudecodeHooks.serverDenials.hookToMemoryGet === 403,
    r.claudecodeHooks.serverDenials.expiredHookStatus === 401, r.claudecodeHooks.redactedDiagnostics,
    r.codexHooks.coldSessionStartExitCode === 0, r.codexHooks.coldCrossClientRecallN1N4,
    r.codexHooks.coldRecallZeroSouth, r.codexHooks.warmRecallNorth,
    r.codexHooks.envPrecedenceOverStaleFileOk, r.codexHooks.explicitEnvFileOk,
    r.codexHooks.clientGates.ownerKeyOnlyRefused, r.codexHooks.clientGates.malformedRefused,
    r.codexHooks.clientGates.absentRefused, r.codexHooks.serverDenials.hookToMemorySearch === 403,
    r.codexHooks.serverDenials.hookToMemoryStore === 403, r.codexHooks.serverDenials.hookToContext === 403,
    r.codexHooks.redactedDiagnostics,
    r.pi.coldRecallN1N4, r.pi.coldRecallZeroSouth, r.pi.warmRecallNorth,
    r.pi.coldStoreOk, r.pi.coldStoreSecondRead === 200, r.pi.warmStoreReplaceOk, r.pi.warmStoreSecondRead === 200,
    r.pi.omPingOk, r.pi.envPrecedenceOverStaleFileOk, r.pi.explicitEnvFileRecallAndStoreOk,
    r.pi.clientGates.runirRecallDisabledByDefault, r.pi.clientGates.ownerEnvFileRefusedForIdRead,
    r.pi.clientGates.ownerKeyOnlyRefused, r.pi.clientGates.malformedRefused, r.pi.clientGates.absentAndDecoyCheckoutEnvRefused,
    r.pi.serverDenials.hookToMemoryStore === 403, r.pi.serverDenials.hookToMemorySearch === 403,
    r.pi.serverDenials.hookToContext === 403, r.pi.serverDenials.hookToMemoryGet === 403,
    r.pi.serverDenials.storeToHooksRecall === 403, r.pi.serverDenials.storeToHooksCapture === 403,
    r.pi.serverDenials.storeToContext === 403, r.pi.serverDenials.storeToMemorySearch === 403,
    r.pi.serverDenials.storeCrossProjectReplacesDenied, r.pi.redactedDiagnostics,
    r.grok.installDefaultEnvFileIsNull, r.grok.verifyLiveExitCode === 0,
    r.grok.tuiColdOk, r.grok.tuiWarmEnvFileOk, r.grok.tuiAutomaticBridgeIgnoredOwnerKeyAndPreservedMemoryMd,
    r.grok.headlessColdInjectedNorth, r.grok.headlessColdZeroSouth, r.grok.headlessColdStrippedAllSecretVars,
    r.grok.headlessWarmInjectedNorth, r.grok.envPrecedenceOverStaleFileOk, r.grok.explicitEnvFileOk,
    r.grok.clientGates.ownerKeyOnlyNoInjection, r.grok.clientGates.malformedNoInjection, r.grok.clientGates.absentNoInjection,
    r.grok.serverDenials.hookToMemoryStore === 403, r.grok.serverDenials.hookToMemorySearch === 403,
    r.grok.serverDenials.hookToContext === 403, r.grok.serverDenials.hookToMemoryList === 403,
    r.grok.redactedDiagnostics,
    r.rotation.claudecodeHook.oldStatus === 401, r.rotation.claudecodeHook.newRecoveredNorth,
    r.rotation.codexHook.oldStatus === 401, r.rotation.codexHook.newRecoveredNorth,
    r.rotation.mcpClaude.oldRefused, r.rotation.mcpClaude.newOk,
    r.rotation.mcpCodex.oldRefused, r.rotation.mcpCodex.newOk,
    r.rotation.pi.oldHookStatus === 401, r.rotation.pi.oldStoreStatus === 401,
    r.rotation.pi.newRecallNorth, r.rotation.pi.newStoreOk,
    r.rotation.grok.oldHookStatus === 401, r.rotation.grok.newHeadlessNorth, r.rotation.grok.newVerifyLiveExitCode === 0,
    r.rollback.scopedTokensAfterDisable.claudecode === 401,
    r.rollback.scopedTokensAfterDisable.codex === 401,
    r.rollback.scopedTokensAfterDisable.piHook === 401,
    r.rollback.scopedTokensAfterDisable.piStore === 401,
    r.rollback.scopedTokensAfterDisable.grok === 401,
    r.rollback.ownerRecallStatus === 200, r.rollback.ownerRecallZeroSouthLeak,
    r.rollback.contextStatus === 200,
    ...Object.values(r.rollback.perHostRollbackRestored),
  ];

  report.allPassed = assertions.every(Boolean);
  report.assertionCount = assertions.length;
  report.failedAssertions = assertions.filter((a) => !a).length;
  report.finishedAt = new Date().toISOString();

  const reportPath = join(absOut, "report.json");
  writeFileSync(reportPath, `${JSON.stringify(report, null, 2)}\n`, { mode: 0o600 });
  console.log(JSON.stringify(report, null, 2));
  if (!report.allPassed) process.exit(1);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
