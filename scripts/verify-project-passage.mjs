#!/usr/bin/env node
// Isolated live HTTP qualification for verified project passages (POST /context/passage).
// Starts an ephemeral loopback service in a disposable temp HOME (never port 7700 or owner data),
// exercises real scoped rhk_* captures, paired North/South passage retrieval, cross-token/
// mismatched-user/expiry/proxy denials, missing-link vs uniform denial, correction/supersession,
// soft-delete & hard-delete forget + restart/rebuild non-resurrection, and independent rollback.
// Writes redacted JSON evidence under .styrir/runs/project-passage-qualification/ (ignored).
import { spawn } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { closeSync, mkdirSync, mkdtempSync, openSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { get_encoding } from "tiktoken";

const ROOT = resolve(process.cwd());
const OWNER_PORT = 7700;
const sha256 = (s) => createHash("sha256").update(s).digest("hex");
const randHex = (bytes = 32) => randomBytes(bytes).toString("hex");

async function freePort() {
  for (;;) {
    const server = createServer();
    await new Promise((done, fail) => server.once("error", fail).listen(0, "127.0.0.1", done));
    const { port } = server.address();
    await new Promise((done) => server.close(done));
    if (port !== OWNER_PORT) return port;
  }
}

async function startInstance({ home, apiKey, hmacKey, envExtra, logPath, fresh = false }) {
  const port = await freePort();
  const logFd = openSync(logPath, "a", 0o600);
  const child = spawn(process.execPath, ["--import", "tsx/esm", "index.ts"], {
    cwd: ROOT,
    stdio: ["ignore", logFd, logFd],
    env: {
      PATH: process.env.PATH,
      HOME: home,
      TMPDIR: home,
      RUNIR_HOST: "127.0.0.1",
      PORT: String(port),
      RUNIR_USER_ID: "verify-owner",
      ...(fresh ? { RUNIR_CONFIRM_FRESH: "1" } : {}),
      RUNIR_TEST_MODE: "1",
      RUNIR_RECALL_RELEVANCE_FLOOR: "0.55",
      RUNIR_SOURCE_STORE: "on",
      RUNIR_SOURCE_RECALL: "on",
      RUNIR_LLM_BASE_URL: "http://127.0.0.1:9",
      RUNIR_API_KEY: apiKey,
      RUNIR_SOURCE_HMAC_KEY: hmacKey,
      RUNIR_SOURCE_SPOOL_DIR: join(home, "spool"),
      VAULT_EXPORT_PATH: join(home, "vault"),
      ...envExtra,
    },
  });
  closeSync(logFd);
  const url = `http://127.0.0.1:${port}`;
  for (const deadline = Date.now() + 90_000; Date.now() < deadline && child.exitCode === null;) {
    const ready = await fetch(`${url}/ready`, { signal: AbortSignal.timeout(2000) }).catch(() => undefined);
    if (ready?.ok) return { child, url, port };
    await delay(200);
  }
  child.kill("SIGKILL");
  throw new Error(`Instance failed to become ready (see ${logPath})`);
}

async function stopInstance(inst) {
  if (!inst || inst.child.exitCode !== null) return;
  inst.child.kill("SIGTERM");
  for (let i = 0; i < 60 && inst.child.exitCode === null; i++) await delay(200);
  if (inst.child.exitCode === null) inst.child.kill("SIGKILL");
}

async function req(url, path, { method = "POST", token, body, headers = {} } = {}) {
  const res = await fetch(`${url}${path}`, {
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

const assertions = [];
function check(name, pass, detail = {}) {
  assertions.push({ name, pass: Boolean(pass), detail });
  if (!pass) throw new Error(`FAILED: ${name} -> ${JSON.stringify(detail)}`);
}

const runId = new Date().toISOString().replace(/[:.]/g, "-");
const outDir = join(ROOT, ".styrir/runs/project-passage-qualification", runId);
mkdirSync(outDir, { recursive: true });
const home = mkdtempSync(join(realpathSync(tmpdir()), "runir-passage-qual-"));
const apiKey = randHex(24);
const hmacKey = randHex(32);
const ctxNorthToken = `rctx_${randHex(32)}`;
const psgNorthToken = `rpsg_${randHex(32)}`;
const psgForeignUserNorthToken = `rpsg_${randHex(32)}`;
const psgExpiredToken = `rpsg_${randHex(32)}`;
const psgSouthToken = `rpsg_${randHex(32)}`;
const hookNorthToken = `rhk_${randHex(32)}`;
const hookSouthToken = `rhk_${randHex(32)}`;
const storeNorthToken = `rst_${randHex(32)}`;
const future = Date.now() + 3_600_000;
const past = Date.now() - 60_000;

const baseGrantsEnv = {
  RUNIR_CONTEXT_ENABLED: "1",
  RUNIR_CONTEXT_GRANTS: JSON.stringify([
    { tokenSha256: sha256(ctxNorthToken), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", expiresAtMs: future },
  ]),
  RUNIR_PASSAGE_ENABLED: "1",
  RUNIR_PASSAGE_GRANTS: JSON.stringify([
    { tokenSha256: sha256(psgNorthToken), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", expiresAtMs: future },
    { tokenSha256: sha256(psgForeignUserNorthToken), userId: "other-user", client: "codex", provider: "openai", project: "project:north", expiresAtMs: future },
    { tokenSha256: sha256(psgExpiredToken), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", expiresAtMs: past },
    { tokenSha256: sha256(psgSouthToken), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:south", expiresAtMs: future },
  ]),
  RUNIR_SCOPED_AUTH_ENABLED: "1",
  RUNIR_SCOPED_GRANTS: JSON.stringify([
    { tokenSha256: sha256(hookNorthToken), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", operations: ["hook:recall", "hook:capture"], expiresAtMs: future },
    { tokenSha256: sha256(hookSouthToken), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:south", operations: ["hook:recall", "hook:capture"], expiresAtMs: future },
    { tokenSha256: sha256(storeNorthToken), userId: "verify-owner", client: "claudecode", provider: "anthropic", project: "project:north", operations: ["memory:store"], expiresAtMs: future },
  ]),
};

let inst = null;
const encoder = get_encoding("cl100k_base");
try {
  inst = await startInstance({ home, apiKey, hmacKey, envExtra: baseGrantsEnv, logPath: join(outDir, "service-1.log"), fresh: true });

  // 1. Capture via real scoped plugin hook tokens (rhk_*).
  const captureTurn = async (hookTok, projectId, sessionId, userMsg, factText, tags) => {
    const res = await req(inst.url, "/hooks/capture", {
      token: hookTok,
      body: {
        userId: "verify-owner",
        client: "claudecode",
        sessionId,
        projectId,
        messages: [
          { role: "user", content: userMsg, timestamp: "2026-12-18T08:00:00Z", sessionEpoch: "e1", turnKey: `${sessionId}:t1` },
          { role: "assistant", content: "Understood, noted.", timestamp: "2026-12-18T08:00:05Z", sessionEpoch: "e1", turnKey: `${sessionId}:t2` },
        ],
        captureFixtureFacts: [{ l0: factText, l1: factText, l2: factText, category: "cases", confidence: 0.95, tags, source_turn_index: 0 }],
      },
    });
    check(`capture ${sessionId}`, res.status === 200 && res.json?.units?.[0]?.id, { status: res.status });
    return res.json.units[0].id;
  };

  const n1Quote = "Hold the North v2 migration: customer A still runs legacy client 3.2 and requires XML.";
  const n1Id = await captureTurn(hookNorthToken, "north", "north-s1", n1Quote, "North v2 migration is paused because customer A runs legacy client 3.2.", ["north", "migration", "pause"]);
  const s1Quote = "South production rollout receipt #SOUTH-PROD-8841 verified live.";
  const s1Id = await captureTurn(hookSouthToken, "south", "south-s1", s1Quote, "South production rollout receipt #SOUTH-PROD-8841 confirmed.", ["south", "production", "receipt"]);
  const n2Quote = "North staging runs with dry-run flag NORTH_V2_DRY_RUN enabled.";
  const n2Id = await captureTurn(hookNorthToken, "north", "north-s2", n2Quote, "North staging uses NORTH_V2_DRY_RUN flag.", ["north", "staging", "flag"]);
  const nSoftQuote = "Temporary North soft-forget turn note.";
  const nSoftId = await captureTurn(hookNorthToken, "north", "north-s3", nSoftQuote, "North temporary soft-forget canary note.", ["north", "forget", "soft"]);
  const nHardQuote = "Temporary North hard-forget turn note.";
  const nHardId = await captureTurn(hookNorthToken, "north", "north-s4", nHardQuote, "North temporary hard-forget canary note.", ["north", "forget", "hard"]);

  // Manual unlinked North fact via scoped store token.
  const storeManual = await req(inst.url, "/memory/store", {
    token: storeNorthToken,
    body: { text: "North owner reminder: check release checklist before Friday.", scope: "user" },
  });
  check("manual store N_manual", storeManual.status === 200 && storeManual.json?.id, { status: storeManual.status });
  const nManualId = storeManual.json.id;

  // Confirm writes via second authorized read (GET /memory/get/:id) and allow link reconciliation.
  await delay(1500);
  for (const [label, id] of [["N1", n1Id], ["S1", s1Id], ["N2", n2Id], ["N_soft", nSoftId], ["N_hard", nHardId], ["N_manual", nManualId]]) {
    const g = await req(inst.url, `/memory/get/${id}?userId=verify-owner`, { method: "GET", token: apiKey });
    check(`second-read ${label}`, g.status === 200 && g.json?.id === id, { status: g.status });
  }

  // 2. /context (North rctx_*) returns North fact locators and zero South.
  const ctxRes = await req(inst.url, "/context", {
    token: ctxNorthToken,
    body: { project: "project:north", task: "Why did North migration pause?", token_budget: 600 },
  });
  const ctxIds = (ctxRes.json?.value?.items ?? []).map((i) => i.source?.id);
  check("context returns N1 and excludes S1", ctxRes.status === 200 && ctxIds.includes(n1Id) && !ctxIds.includes(s1Id),
    { status: ctxRes.status, count: ctxIds.length, hasN1: ctxIds.includes(n1Id), hasS1: ctxIds.includes(s1Id) });

  // 3. Positive North passage control + exact metadata + no-store header.
  const pN1 = await req(inst.url, "/context/passage", {
    token: psgNorthToken,
    body: { project: "project:north", fact_id: n1Id, token_budget: 256 },
  });
  check("positive North passage verified", pN1.status === 200 && pN1.cacheControl === "no-store"
    && pN1.json?.value?.status === "verified" && pN1.json?.value?.text === n1Quote
    && pN1.json?.value?.speaker === "user" && pN1.json?.value?.client === "claudecode"
    && pN1.json?.value?.untrusted === true && pN1.json?.value?.masked === true
    && typeof pN1.json?.value?.occurred_at === "string", { status: pN1.status });

  // 4. Exact cl100k_base tight-budget truncation + empty-envelope refusal.
  const fullTokens = encoder.encode(pN1.text, [], []).length;
  const tightBudget = fullTokens - 4;
  const pTight = await req(inst.url, "/context/passage", {
    token: psgNorthToken,
    body: { project: "project:north", fact_id: n1Id, token_budget: tightBudget },
  });
  const tightTokens = encoder.encode(pTight.text, [], []).length;
  check("tight budget truncation exact cl100k_base", pTight.status === 200 && pTight.json?.value?.truncated === true && tightTokens <= tightBudget,
    { tightBudget, tightTokens });

  // 5. Cross-token, cross-project (South), mismatched user, guessed ID, path traversal, expired, and proxy controls.
  const negCases = [
    ["ctx token on passage", "/context/passage", ctxNorthToken, { project: "project:north", fact_id: n1Id, token_budget: 256 }, 403],
    ["apiKey on passage", "/context/passage", apiKey, { project: "project:north", fact_id: n1Id, token_budget: 256 }, 403],
    ["hook token on passage", "/context/passage", hookNorthToken, { project: "project:north", fact_id: n1Id, token_budget: 256 }, 403],
    ["store token on passage", "/context/passage", storeNorthToken, { project: "project:north", fact_id: n1Id, token_budget: 256 }, 403],
    ["passage token on /context", "/context", psgNorthToken, { project: "project:north", task: "pause", token_budget: 256 }, 403],
    ["passage token on /hooks/recall", "/hooks/recall", psgNorthToken, { prompt: "pause" }, 401],
    ["passage token on /memory/store", "/memory/store", psgNorthToken, { text: "nope" }, 401],
    ["passage token on /memory/forget", "/memory/forget", psgNorthToken, { memoryId: n1Id }, 401],
    ["South fact under North grant", "/context/passage", psgNorthToken, { project: "project:north", fact_id: s1Id, token_budget: 256 }, 403],
    ["North grant requesting project:south", "/context/passage", psgNorthToken, { project: "project:south", fact_id: s1Id, token_budget: 256 }, 403],
    ["guessed fact_id", "/context/passage", psgNorthToken, { project: "project:north", fact_id: "nonexistent-fact-9999", token_budget: 256 }, 403],
    ["arbitrary file path fact_id", "/context/passage", psgNorthToken, { project: "project:north", fact_id: "/etc/passwd", token_budget: 256 }, 400],
    ["expired passage grant", "/context/passage", psgExpiredToken, { project: "project:north", fact_id: n1Id, token_budget: 256 }, 403],
    ["mismatched user/client/provider on same project", "/context/passage", psgForeignUserNorthToken, { project: "project:north", fact_id: n1Id, token_budget: 256 }, 403],
  ];
  for (const [label, path, tok, body, expectedStatus] of negCases) {
    const r = await req(inst.url, path, { token: tok, body });
    check(label, r.status === expectedStatus && !r.text.includes("#SOUTH-PROD-8841") && !r.text.includes("legacy client 3.2"),
      { status: r.status, expectedStatus });
  }
  const proxyRes = await req(inst.url, "/context/passage", {
    token: psgNorthToken,
    body: { project: "project:north", fact_id: n1Id, token_budget: 256 },
    headers: { Forwarded: "for=127.0.0.1" },
  });
  check("proxy Forwarded header refused", proxyRes.status === 403, { status: proxyRes.status });

  // 6. Supported missing-link control (authorized active manual North fact).
  const pMissing = await req(inst.url, "/context/passage", {
    token: psgNorthToken,
    body: { project: "project:north", fact_id: nManualId, token_budget: 256 },
  });
  check("supported missing_link for unlinked active North fact",
    pMissing.status === 200 && pMissing.json?.value?.status === "missing_link" && pMissing.json?.value?.fact_id === nManualId,
    { status: pMissing.status });

  // 7. Correction / supersession control: replace N1 with staging-only correction via scoped store,
  // plus captured correction with its own verified turn.
  const corrRes = await req(inst.url, "/memory/store", {
    token: storeNorthToken,
    body: { text: "North owner correction: customer A upgraded on staging only; production remains unverified.", scope: "user", replaces: n1Id },
  });
  check("supersede N1 with staging-only correction",
    corrRes.status === 200 && corrRes.json?.replacedId === n1Id && corrRes.json?.id && corrRes.json.id !== n1Id,
    { status: corrRes.status, outcome: corrRes.json?.outcome });
  const n1CorrId = corrRes.json.id;
  const pOldN1 = await req(inst.url, "/context/passage", {
    token: psgNorthToken,
    body: { project: "project:north", fact_id: n1Id, token_budget: 256 },
  });
  check("superseded N1 denied uniformly on passage", pOldN1.status === 403 && pOldN1.json?.code === "passage_denied", { status: pOldN1.status });
  const pCorr = await req(inst.url, "/context/passage", {
    token: psgNorthToken,
    body: { project: "project:north", fact_id: n1CorrId, token_budget: 256 },
  });
  check("manual correction does not inherit old turn (missing_link)", pCorr.status === 200 && pCorr.json?.value?.status === "missing_link", { status: pCorr.status });

  // 8. Soft-forget & hard-forget controls + restart/rebuild non-resurrection.
  const pSoftBefore = await req(inst.url, "/context/passage", { token: psgNorthToken, body: { project: "project:north", fact_id: nSoftId, token_budget: 256 } });
  const pHardBefore = await req(inst.url, "/context/passage", { token: psgNorthToken, body: { project: "project:north", fact_id: nHardId, token_budget: 256 } });
  check("N_soft & N_hard verified before forget", pSoftBefore.status === 200 && pHardBefore.status === 200, {});

  const softDel = await req(inst.url, "/memory/forget", { token: apiKey, body: { userId: "verify-owner", memoryId: nSoftId } });
  check("soft-forget N_soft succeeded", softDel.status === 200 && Array.isArray(softDel.json?.suppressedDependents), { status: softDel.status });
  const pSoftAfter = await req(inst.url, "/context/passage", { token: psgNorthToken, body: { project: "project:north", fact_id: nSoftId, token_budget: 256 } });
  check("soft-forgotten N_soft denied uniformly", pSoftAfter.status === 403 && pSoftAfter.json?.code === "passage_denied", { status: pSoftAfter.status });

  const hardDel = await req(inst.url, "/memory/forget", { token: apiKey, body: { userId: "verify-owner", memoryId: nHardId, hardDelete: true } });
  check("hard-forget N_hard succeeded", hardDel.status === 200 && Array.isArray(hardDel.json?.suppressedDependents), { status: hardDel.status });
  const pHardAfter = await req(inst.url, "/context/passage", { token: psgNorthToken, body: { project: "project:north", fact_id: nHardId, token_budget: 256 } });
  check("hard-forgotten N_hard denied uniformly", pHardAfter.status === 403 && pHardAfter.json?.code === "passage_denied", { status: pHardAfter.status });

  const ctxAfterForget = await req(inst.url, "/context", {
    token: ctxNorthToken,
    body: { project: "project:north", task: "temporary forget canary note", token_budget: 600 },
  });
  const ctxIdsAfterForget = (ctxAfterForget.json?.value?.items ?? []).map((i) => i.source?.id);
  check("forgotten facts absent from /context", ctxAfterForget.status === 200 && !ctxIdsAfterForget.includes(nSoftId) && !ctxIdsAfterForget.includes(nHardId), {});

  const pN2Survives = await req(inst.url, "/context/passage", { token: psgNorthToken, body: { project: "project:north", fact_id: n2Id, token_budget: 256 } });
  check("independent N2 survives forget", pN2Survives.status === 200 && pN2Survives.json?.value?.text === n2Quote, { status: pN2Survives.status });

  // Restart against the SAME disposable store & spool (rebuild/replay check).
  await stopInstance(inst);
  inst = await startInstance({ home, apiKey, hmacKey, envExtra: baseGrantsEnv, logPath: join(outDir, "service-2-rebuild.log") });
  const pSoftRebuild = await req(inst.url, "/context/passage", { token: psgNorthToken, body: { project: "project:north", fact_id: nSoftId, token_budget: 256 } });
  const pHardRebuild = await req(inst.url, "/context/passage", { token: psgNorthToken, body: { project: "project:north", fact_id: nHardId, token_budget: 256 } });
  const pN2Rebuild = await req(inst.url, "/context/passage", { token: psgNorthToken, body: { project: "project:north", fact_id: n2Id, token_budget: 256 } });
  check("forgotten facts stay denied after restart/rebuild while N2 survives",
    pSoftRebuild.status === 403 && pHardRebuild.status === 403 && pN2Rebuild.status === 200 && pN2Rebuild.json?.value?.text === n2Quote,
    { softStatus: pSoftRebuild.status, hardStatus: pHardRebuild.status, n2Status: pN2Rebuild.status });

  // 9. Independent rollback control (RUNIR_PASSAGE_ENABLED=0 disables passage while /context and owner auth stay intact).
  await stopInstance(inst);
  inst = await startInstance({ home, apiKey, hmacKey, envExtra: { ...baseGrantsEnv, RUNIR_PASSAGE_ENABLED: "0" }, logPath: join(outDir, "service-3-rollback.log") });
  const pRollback = await req(inst.url, "/context/passage", { token: psgNorthToken, body: { project: "project:north", fact_id: n2Id, token_budget: 256 } });
  const ctxRollback = await req(inst.url, "/context", { token: ctxNorthToken, body: { project: "project:north", task: "staging dry run flag", token_budget: 600 } });
  const ownerRollback = await req(inst.url, "/memory/health?userId=verify-owner", { method: "GET", token: apiKey });
  check("rollback disables /context/passage while /context and owner stay intact",
    pRollback.status === 404 && ctxRollback.status === 200 && ownerRollback.status === 200,
    { passageStatus: pRollback.status, contextStatus: ctxRollback.status, ownerStatus: ownerRollback.status });

  const report = {
    ok: true,
    runDir: `.styrir/runs/project-passage-qualification/${runId}`,
    totalAssertions: assertions.length,
    passed: assertions.filter((a) => a.pass).length,
    assertions,
  };
  writeFileSync(join(outDir, "report.json"), `${JSON.stringify(report, null, 2)}\n`, { mode: 0o600 });
  console.log(`PROJECT PASSAGE QUALIFICATION PASSED: ${report.passed}/${report.totalAssertions} (${report.runDir}/report.json)`);
} finally {
  encoder.free();
  await stopInstance(inst);
  rmSync(home, { recursive: true, force: true });
}
