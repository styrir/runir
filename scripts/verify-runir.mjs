#!/usr/bin/env node
// Runs one isolated Rúnir service for docs/agent-guidance/verify-runir/SKILL.md.
//   scripts/verify-runir.mjs compact
//   scripts/verify-runir.mjs up
//   scripts/verify-runir.mjs doctor <run-dir>
//   scripts/verify-runir.mjs call <run-dir> <label> <METHOD> <path> [body.json|-]
//   scripts/verify-runir.mjs down <run-dir>
//   scripts/verify-runir.mjs latest
//   scripts/verify-runir.mjs cleanup
import { execFileSync, spawn } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { closeSync, existsSync, lstatSync, mkdirSync, mkdtempSync, openSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const OWNER_PORT = 7700;
const HOME_PREFIX = "runir-verify-";

const quiet = (command, args) => {
  try { return execFileSync(command, args, { encoding: "utf8", cwd: ROOT, stdio: ["ignore", "pipe", "ignore"] }); }
  catch (error) { return error.stdout ?? ""; }
};
const writeJson = (file, value) => writeFileSync(file, `${JSON.stringify(value, null, 2)}\n`, { mode: 0o600, flag: "wx" });

/** Evidence files are numbered and never overwritten. */
function record(run, label, value) {
  const evidence = join(run.dir, "evidence");
  const order = String(readdirSync(evidence).length + 1).padStart(2, "0");
  const file = join(evidence, `${order}-${label}.json`);
  writeJson(file, { at: new Date().toISOString(), ...value });
  return file;
}

/** Commit plus a digest of uncommitted product code, so an edit after launch is visible. */
function revision() {
  const product = ["--", "src", "index.ts", "package.json", "package-lock.json"];
  const diff = quiet("git", ["diff", "HEAD", ...product]) + quiet("git", ["ls-files", "--others", "--exclude-standard", ...product]);
  return { commit: quiet("git", ["rev-parse", "HEAD"]).trim(),
    uncommitted: diff ? createHash("sha256").update(diff).digest("hex").slice(0, 12) : null };
}

async function freePort() {
  for (;;) {
    const server = createServer();
    await new Promise((done, fail) => server.once("error", fail).listen(0, "127.0.0.1", done));
    const { port } = server.address();
    await new Promise((done) => server.close(done));
    if (port !== OWNER_PORT) return port;
  }
}

function load(runDir) {
  if (!runDir || !existsSync(join(runDir, "manifest.json"))) throw Error("Pass the run directory printed by `up`.");
  const run = JSON.parse(readFileSync(join(runDir, "manifest.json"), "utf8"));
  if (run.port === OWNER_PORT || !basename(run.home).startsWith(HOME_PREFIX) || dirname(run.home) !== realpathSync(tmpdir())) {
    throw Error("Refused: the manifest does not describe an instance started by `up`.");
  }
  return { ...run, dir: resolve(runDir), url: `http://127.0.0.1:${run.port}` };
}

const listeners = (port) => quiet("lsof", ["-nP", `-iTCP:${port}`, "-sTCP:LISTEN", "-t"]).split("\n").filter(Boolean);
const openFiles = (pid) => quiet("lsof", ["-nP", "-p", String(pid), "-Fn"]).split("\n").map((line) => line.slice(1));

/** The process is ours only if it alone listens on our port and holds our store open. */
function identity(run) {
  const store = join(run.home, ".runir-storage");
  const owners = listeners(run.port);
  return {
    port: owners.length === 1 && owners[0] === String(run.pid),
    dataDir: openFiles(run.pid).some((file) => file.startsWith(`${store}/`)),
  };
}

function requireOurs(run) {
  const { port, dataDir } = identity(run);
  if (!port || !dataDir) throw Error(`Refused: port ${run.port} and data directory ${run.home} are not both held by pid ${run.pid}.`);
}

const apiKey = (run) => readFileSync(join(run.home, "api-key"), "utf8");

async function up() {
  if (!existsSync(join(ROOT, "node_modules/tsx")) || !existsSync(join(ROOT, "src/node_modules/@surrealdb/node"))) {
    throw Error("Install dependencies first. See Launch in docs/agent-guidance/verify-runir/SKILL.md.");
  }
  const home = mkdtempSync(join(realpathSync(tmpdir()), HOME_PREFIX));
  const port = await freePort();
  const id = `verify-runir-${new Date().toISOString().replace(/[:.]/g, "-")}`;
  const dir = join(ROOT, ".styrir/runs", id);
  mkdirSync(join(dir, "evidence"), { recursive: true });
  const key = randomBytes(24).toString("hex");
  writeFileSync(join(home, "api-key"), key, { mode: 0o600 });
  const settings = {
    RUNIR_HOST: "127.0.0.1", PORT: String(port), RUNIR_USER_ID: "verify-owner",
    RUNIR_TEST_MODE: "1", RUNIR_RECALL_RELEVANCE_FLOOR: "0.55",
    RUNIR_SOURCE_STORE: "on", RUNIR_SOURCE_RECALL: "on",
    // The service gets no model key. A closed port makes any gateway call that is not gated on the key fail locally.
    RUNIR_LLM_BASE_URL: "http://127.0.0.1:9",
  };
  const log = openSync(join(dir, "service.log"), "a", 0o600);
  // The environment is built from nothing: no caller key, SURREAL_* setting or .env reaches the service.
  const probe = command === "compact" ? ["--import", "./scripts/compact-write-probe.mjs"] : [];
  const child = spawn(process.execPath, ["--import", "tsx/esm", ...probe, "index.ts"], {
    cwd: ROOT, detached: true, stdio: ["ignore", log, log],
    env: { ...settings, HOME: home, TMPDIR: home, PATH: process.env.PATH, RUNIR_CONFIRM_FRESH: "1",
      RUNIR_API_KEY: key, RUNIR_SOURCE_HMAC_KEY: randomBytes(32).toString("hex"),
      RUNIR_SOURCE_SPOOL_DIR: join(home, "spool"), VAULT_EXPORT_PATH: join(home, "vault") },
  });
  closeSync(log);
  child.unref();
  writeJson(join(dir, "manifest.json"), { id, pid: child.pid, port, home, node: process.version, ...revision(), settings, startedAt: new Date().toISOString() });
  console.log(`run directory: ${dir}`);
  const running = () => child.exitCode === null && child.signalCode === null;
  for (const deadline = Date.now() + 180_000; Date.now() < deadline && running();) {
    const ready = await fetch(`http://127.0.0.1:${port}/ready`, { signal: AbortSignal.timeout(2000) }).catch(() => undefined);
    if (ready?.ok) {
      const run = load(dir);
      if (command !== "compact") return doctor(run);
      try {
        await doctor(run);
        return await compactReplay(run);
      } finally { await down(run); }
    }
    await delay(200);
  }
  if (running()) {
    child.kill("SIGKILL");
    await new Promise((done) => child.once("exit", done));
  }
  rmSync(home, { recursive: true, force: true });
  throw Error(`Service did not become ready and was removed. Read ${dir}/service.log.`);
}

async function doctor(run) {
  const { port, dataDir } = identity(run);
  const now = revision();
  const checks = { port, dataDir, revision: now.commit === run.commit && now.uncommitted === run.uncommitted };
  if (port && dataDir) {
    const status = async (path, headers) => (await fetch(run.url + path, { headers, signal: AbortSignal.timeout(5000) }).catch(() => undefined))?.status;
    checks.ready = await status("/ready") === 200;
    checks.authRequired = await status("/memory/health") === 401;
    checks.authAccepted = await status("/memory/health", { Authorization: `Bearer ${apiKey(run)}` }) === 200;
  }
  const ok = Object.values(checks).every(Boolean);
  const report = { ok, pid: run.pid, port: run.port, dataDir: run.home, commit: run.commit, uncommitted: run.uncommitted, checks };
  record(run, "doctor", report);
  console.log(JSON.stringify(report, null, 2));
  if (!ok) throw Error("Doctor failed. Do not drive this instance.");
}

async function call(run, label, method, path, bodyFile) {
  if (!/^[a-z0-9-]+$/.test(label ?? "") || !method || !path?.startsWith("/")) throw Error("Usage: call <run-dir> <label> <METHOD> </path> [body.json|-]");
  requireOurs(run);
  const body = typeof bodyFile === "string" ? JSON.parse(readFileSync(bodyFile === "-" ? 0 : bodyFile, "utf8")) : bodyFile;
  const response = await fetch(run.url + path, {
    method, signal: AbortSignal.timeout(60_000),
    headers: { Authorization: `Bearer ${apiKey(run)}`, "Content-Type": "application/json" },
    ...(body ? { body: JSON.stringify(body) } : {}),
  });
  const text = await response.text();
  let result = text;
  try { result = JSON.parse(text); } catch { /* keep the raw text */ }
  const file = record(run, label, { request: { method, path, body }, status: response.status, response: result });
  console.log(`${method} ${path} -> ${response.status}   saved ${file}`);
  console.log(JSON.stringify(result, null, 2));
  if (!response.ok) process.exitCode = 1;
  return result;
}

async function compactReplay(run) {
  const context = { userId: "verify-owner", client: "claudecode", path: "/workspace/orders-api", sessionId: "same" };
  const facts = [
    "The public gateway listens on port 3127", "The archive is managed in Vienna",
    "Invoices are processed in Euros", "One shipping carton contains eight blue mugs",
    "The build hosts use compiler version nine", "Bristol is the warehouse for winter coats",
    "The authentication module uses short-lived access tokens", "The library reading room closes at noon on Friday",
    "Documentation is translated into Italian", "The database backup runs each Tuesday",
    "The owner chose to delay the payroll migration until June", "A blue jay is the company mascot",
  ];
  let outcomes = [];
  for (const [i, text] of facts.entries()) {
    const prompt = `Please remember this decision. ${text}.`;
    await call(run, `recall-${i}`, "POST", "/hooks/recall", { ...context, prompt });
    const result = await call(run, `capture-${i}`, "POST", "/hooks/capture", {
      ...context,
      messages: [{ role: "user", content: prompt }, { role: "assistant", content: `Recorded. ${text}.` }],
      captureFixtureFacts: [{ l2: text + ".", l0: text, confidence: 0.95, source_turn_index: 0,
        category: "cases", tier: "working", tags: ["speaker:user", "project:orders-api"] }],
    });
    if (result.outcomes?.create !== 1) throw Error(`Expected one create on turn ${i + 1}`);
    outcomes = readFileSync(join(run.dir, "service.log"), "utf8").match(/^compact-replay (hit|miss)$/gm) ?? [];
    if (outcomes.length !== i + 1) throw Error(`Expected one lookup on turn ${i + 1}`);
  }
  const hits = outcomes.filter(line => line.endsWith(" hit")).length;
  const warmHits = outcomes.slice(1).filter(line => line.endsWith(" hit")).length;
  const report = { turns: facts.length, hits, warmHits, warmLookups: facts.length - 1, outcomes };
  record(run, "compact", report);
  console.log(JSON.stringify(report));
  if (process.exitCode || warmHits / report.warmLookups < 0.9) {
    throw Error("Expected one lookup per turn and at least 90% hits after the first turn.");
  }
}

async function down(run) {
  const { port, dataDir } = identity(run);
  if (port && !dataDir) throw Error(`Refused to stop pid ${run.pid}: it does not hold our data directory.`);
  // Holding our randomly named store open is the proof of ownership. Without it the service already exited.
  if (dataDir) {
    process.kill(run.pid, "SIGTERM");
    for (let i = 0; i < 100 && identity(run).dataDir; i++) await delay(200);
    if (identity(run).dataDir) throw Error(`pid ${run.pid} did not stop. Its data directory was kept: ${run.home}`);
  }
  rmSync(run.home, { recursive: true, force: true });
  console.log(`${dataDir ? "stopped" : "already stopped:"} pid ${run.pid}; removed ${run.home}`);
  console.log(`evidence kept: ${readdirSync(join(run.dir, "evidence")).length} files in ${run.dir}/evidence`);
}

/** Run directories in this checkout, oldest first. Their names start with the launch time. */
function runs() {
  const base = join(ROOT, ".styrir/runs");
  if (!existsSync(base)) return [];
  return readdirSync(base).filter((name) => name.startsWith("verify-runir-") && existsSync(join(base, name, "manifest.json"))).sort().map((name) => join(base, name));
}

function latest() {
  const dir = runs().at(-1);
  if (!dir) throw Error("No run directory yet. Start one with `up`.");
  console.log(dir);
}

/** Removes the embedded database install that Launch adds under src/, and nothing else. */
function cleanup() {
  const install = join(ROOT, "src/node_modules");
  for (const dir of runs()) {
    const run = load(dir);
    if (existsSync(run.home) || identity(run).dataDir) throw Error(`Refused: ${dir} is still up. Run \`down\` on it first.`);
  }
  // The owner's service loads the same install from its own checkout. Never remove it from there.
  for (const pid of listeners(OWNER_PORT)) {
    if (quiet("lsof", ["-a", "-p", pid, "-d", "cwd", "-Fn"]).split("\n").includes(`n${ROOT}`)) throw Error(`Refused: the service on port ${OWNER_PORT} runs from this checkout.`);
  }
  if (!lstatSync(install, { throwIfNoEntry: false })) return console.log(`nothing to remove: ${install} does not exist`);
  // npm writes this file into every folder it installs. A link, or a folder Git tracks, is not ours.
  const ours = lstatSync(install).isDirectory() && existsSync(join(install, ".package-lock.json")) && !quiet("git", ["ls-files", "--", "src/node_modules"]);
  if (!ours) throw Error(`Refused: ${install} was not created by \`npm ci --prefix src\`.`);
  rmSync(install, { recursive: true });
  console.log(`removed ${install}`);
  console.log(`kept: ${runs().length} run directories in ${join(ROOT, ".styrir/runs")}`);
}

const [command, runDir, ...rest] = process.argv.slice(2);
try {
  if (command === "up" || command === "compact") await up();
  else if (command === "doctor") await doctor(load(runDir));
  else if (command === "call") await call(load(runDir), ...rest);
  else if (command === "down") await down(load(runDir));
  else if (command === "latest") latest();
  else if (command === "cleanup") cleanup();
  else throw Error("Usage: verify-runir.mjs up | compact | doctor <run-dir> | call <run-dir> <label> <METHOD> <path> [body.json|-] | down <run-dir> | latest | cleanup");
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
