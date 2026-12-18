// Clean offline install and HTTP restart probe. Requires both npm locks cached.
import assert from "node:assert/strict";
import { execFileSync, spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { basename, dirname, join, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";

assert.equal(process.platform + "-" + process.arch + "-" + process.version, "darwin-arm64-v26.15.1");
const cache = execFileSync("npm", ["config", "get", "cache"], { encoding: "utf8" }).trim();
mkdirSync(".styrir/tmp", { recursive: true });
const cwd = mkdtempSync(resolve(".styrir/tmp/install-"));
const env = { HOME: cwd, TMPDIR: cwd, PATH: dirname(process.execPath) + ":/opt/homebrew/bin:/usr/bin:/bin", npm_config_cache: cache, npm_config_offline: "true",
  RUNIR_API_KEY: "synthetic", RUNIR_TEST_MODE: "1", RUNIR_TEST_FAKE_EMBEDDINGS: "1", RERANKER_PROVIDER: "off" };
const binding = join(cwd, ".runir-storage/binding.json");
const native = join(cwd, "src/node_modules/@surrealdb/node-native-darwin-arm64");
const entry = ["--env-file-if-exists=.env", "--import", "tsx/esm"];
const setup = (...args) => execFileSync("npm", ["run", "setup", "--", ...args], { cwd, env, timeout: 180000 });
function refuse(args, code, extra = {}) {
  const result = spawnSync(process.execPath, [...entry, ...args], { cwd, env: { ...env, ...extra, PORT: "0" },
    timeout: 15000, encoding: "utf8" });
  assert.equal(result.status, 1);
  assert.match(result.stderr, code);
  if (args[0] === "scripts/setup-storage.mjs") assert.doesNotMatch(result.stderr, /\n\s+at /);
}

async function serve(action) {
  const socket = createServer().listen(0, "127.0.0.1");
  await once(socket, "listening");
  const port = String(socket.address().port);
  socket.close();
  await once(socket, "close");
  const child = spawn(process.execPath, [...entry, "index.ts"], {
    cwd, env: { ...env, PORT: port }, stdio: ["ignore", "pipe", "inherit"], timeout: 60000, killSignal: "SIGKILL",
  });
  const exit = once(child, "exit");
  const request = (path, options) => fetch("http://127.0.0.1:" + port + path, { signal: AbortSignal.timeout(5000), ...options });
  try {
    let output = "";
    child.stdout.on("data", chunk => { output += chunk; });
    for (let i = 0; i < 300 && child.exitCode === null; i++) {
      if (output.includes("runir-service starting on")) {
        const ready = await request("/ready").catch(() => undefined);
        if (ready?.ok) return await action(request);
      }
      await delay(100);
    }
    assert.fail("service did not become ready");
  } finally {
    child.kill("SIGTERM");
    assert.deepEqual(await exit, [0, null]);
  }
}

try {
  for (const file of ["package.json", "package-lock.json", "index.ts", "tsconfig.json", "src", "scripts", "cli", "test/trace-types.ts", "tools/review-studio"]) {
    cpSync(file, join(cwd, file), { recursive: true, filter: path => basename(path) !== "node_modules" });
  }
  writeFileSync(join(cwd, ".env"), "SURREAL_URL=http://127.0.0.1:1\n");
  assert.match(setup("--fresh").toString(), /External storage selected/);
  assert(!existsSync(binding));
  assert.equal(JSON.parse(readFileSync(join(cwd, "src/node_modules/surrealdb/package.json"), "utf8")).version, "2.2.2");
  for (const dir of ["src/node_modules", "node_modules"]) {
    for (const pkg of ["node", "node-native", "node-native-darwin-arm64"]) assert(!existsSync(join(cwd, dir, "@surrealdb", pkg)));
  }
  cpSync(".env.example", join(cwd, ".env"));
  refuse(["scripts/setup-storage.mjs"], /ambiguous_install/);
  refuse(["scripts/setup-storage.mjs", "--fresh"], /Use npm run setup/);
  refuse(["scripts/setup-storage.mjs", "--fresh"], /Set RUNIR_API_KEY/, { RUNIR_API_KEY: "" });
  refuse(["scripts/setup-storage.mjs", "--fresh"], /Set SURREAL_URL/, { RUNIR_STORAGE_MODE: "external" });
  refuse(["scripts/setup-storage.mjs"], /Remove RUNIR_CONFIRM_FRESH/, { RUNIR_CONFIRM_FRESH: "1" });
  refuse(["scripts/setup-storage.mjs", "--fresh"], /Storage download or installation failed/, { npm_execpath: join(cwd, "absent") });
  assert(!existsSync(binding));
  setup("--fresh");
  execFileSync("npm", ["run", "typecheck"], { cwd, env, timeout: 120000, stdio: "inherit" });
  const original = readFileSync(binding, "utf8");
  assert.equal(JSON.parse(original).mode, "embedded");
  const preflight = execFileSync("npm", ["run", "deploy:preflight"], { cwd, env, timeout: 60000, encoding: "utf8" });
  assert.match(preflight, /"ready": true/);
  refuse(["index.ts"], /Remove SURREAL_EXPERIMENTAL_UPGRADE_FROM_3X/, { SURREAL_EXPERIMENTAL_UPGRADE_FROM_3X: "true" });
  const headers = { Authorization: "Bearer synthetic", "Content-Type": "application/json" };
  const text = "The archive index uses a blue binder in the north office.";
  const id = await serve(async request => {
    assert.equal((await request("/memory/health")).status, 401);
    const saved = await request("/memory/store", { method: "POST", headers, body: JSON.stringify({ userId: "probe", text }) });
    assert.equal(saved.status, 200);
    return (await saved.json()).id;
  });
  assert(id);
  refuse(["index.ts"], /storage_conflict/, { SURREAL_URL: "http://127.0.0.1:1" });
  refuse(["scripts/setup-storage.mjs", "--fresh"], /storage_conflict.*without --fresh/);
  for (const file of ["surrealdb-node.darwin-arm64.node", "LICENSE"]) {
    const path = join(native, file);
    renameSync(path, path + ".missing");
    refuse(["index.ts"], /embedded_pin_mismatch.*npm run setup/);
    renameSync(path + ".missing", path);
  }
  renameSync(native, join(cwd, "withheld-addon"));
  setup();
  await serve(async request => {
    const read = await request("/memory/get/" + id + "?userId=probe", { headers });
    assert.equal((await read.json()).memory, text);
  });
  assert.equal(readFileSync(binding, "utf8"), original);
  mkdirSync(join(cwd, ".runir-storage/rocks"));
  refuse(["index.ts"], /legacy_store/);
  console.log("External isolation, embedded install, refusals and authenticated restart passed.");
} finally {
  rmSync(cwd, { recursive: true, force: true });
}
