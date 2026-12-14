// Opt-in only. Node 26.13.1 on Darwin arm64. Downloads BSL 1.1 native code
// for this private rehearsal; the product manifest and lock stay external-only.
import assert from "node:assert/strict";
import { execFileSync, fork } from "node:child_process";
import { once } from "node:events";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";

async function exercise(action) {
  const { startStorage, runtime } = await import("./src/app/runtime.ts");
  if (action === "contend") {
    await assert.rejects(startStorage(), /storage_owner_unavailable/);
    return;
  }
  if (action === "missing" || action === "mismatch") {
    await assert.rejects(startStorage(), /bound_store_missing/);
    return;
  }
  await startStorage();
  const { db } = runtime;
  const { runDeploymentPreflight } = await import("./src/app/readiness.ts");
  const { upsertMemory } = await import("./src/storage/surreal/memory-crud-store.ts");
  const { bm25Search } = await import("./src/recall/query/memory-query.ts");
  assert.ok((await runDeploymentPreflight({ db })).ready);
  if (action === "write") {
    await upsertMemory(db, "committed", "cobalt compass", "tenant", Array(768).fill(0.1));
    await db.queryTransaction("CREATE owner_probe:a SET n = 1; CREATE owner_probe:b SET n = 1;");
    // Use the very same SDK session to stop between acknowledged writes and COMMIT.
    const tx = await db.surreal.beginTransaction();
    const [changed] = await tx.query("UPDATE owner_probe:a SET n = 2 RETURN AFTER;");
    assert.equal(changed[0].n, 2);
    process.send("in-flight");
    await once(process, "message");
    throw Error("writer should have been killed");
  }
  try {
    const [rows] = await db.query("SELECT VALUE n FROM owner_probe;");
    assert.deepEqual(rows, [1, 1]);
    const hits = await bm25Search(db, "tenant", "cobalt", 5, new Map());
    assert.deepEqual(hits.map(hit => hit.id), ["committed"]);
    await db.query("UPDATE runir_binding:owner SET witness = 'other';");
  } finally { await db.close(); }
}

async function rehearse() {
  assert.equal(`${process.platform}-${process.arch}-${process.version}`, "darwin-arm64-v26.13.1");
  mkdirSync(".styrir/tmp", { recursive: true });
  const cwd = mkdtempSync(resolve(".styrir/tmp/embedded-"));
  const env = { HOME: cwd, PATH: process.env.PATH, RUNIR_PRIVATE_EMBEDDED: "1", RUNIR_API_KEY: "synthetic" };
  const run = (action, extra) => fork(resolve(cwd, "probe.mjs"), [action], {
    cwd, env: { ...env, ...extra }, execArgv: ["--import", "tsx/esm"], timeout: 45_000, killSignal: "SIGKILL",
  });
  try {
    cpSync("src", resolve(cwd, "src"), { recursive: true });
    cpSync(new URL(import.meta.url), resolve(cwd, "probe.mjs"));
    writeFileSync(resolve(cwd, "package.json"), '{"type":"module","private":true}');
    execFileSync("npm", ["install", "--ignore-scripts", "--no-audit", "--no-fund", "--save-exact",
      "surrealdb@2.2.2", "@surrealdb/node@3.2.0", "@surrealdb/node-native@3.3.5", "typescript@5.9.3", "tslib@2.8.1"], { cwd, env });
    const writer = run("write", { RUNIR_STORAGE_MODE: "embedded", RUNIR_CONFIRM_FRESH: "1" });
    const exited = once(writer, "exit");
    try {
      assert.deepEqual(await Promise.race([once(writer, "message"), exited]), ["in-flight", undefined]);
      assert.deepEqual(await once(run("contend"), "exit"), [0, null]);
      assert.equal(Number(readFileSync(resolve(cwd, ".runir-storage/owner.lock"), "utf8")), writer.pid);
      assert.ok(writer.kill("SIGKILL"));
      assert.deepEqual(await exited, [null, "SIGKILL"]);
    } finally {
      if (!writer.killed) writer.kill("SIGKILL");
      await exited;
    }
    for (const action of ["recover", "mismatch"]) assert.deepEqual(await once(run(action), "exit"), [0, null]);
    rmSync(resolve(cwd, ".runir-storage/rocks/CURRENT"));
    assert.deepEqual(await once(run("missing"), "exit"), [0, null]);
    console.log("PASS: exclusive owner, SIGKILL rollback, shared migrations, BM25 and witness refusal");
  } finally { rmSync(cwd, { force: true, recursive: true }); }
}

if (process.send) await exercise(process.argv[2]);
else await rehearse();
