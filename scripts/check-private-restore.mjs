// Opt-in private qualification only. No CLI inputs or service configuration.
import assert from "node:assert/strict";
import { execFileSync, fork } from "node:child_process";
import { once } from "node:events";
import { cpSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { verifyRestoreIdentity } from "./private-restore-identity.mjs";

async function exercise() {
  const { privateEngine } = await import("./src/storage/private-engine.mjs");
  const root = mkdtempSync(resolve("fixtures-"));
  const original = await privateEngine();
  const restored = await privateEngine();
  async function open(db, name) {
    await db.connect(`surrealkv://${root}/${name}`, { reconnect: false });
    await db.use({ namespace: "synthetic", database: "fixture" });
  }
  try {
    await open(original, "source");
    await original.query(`
      DEFINE TABLE vacant SCHEMAFULL;
      DEFINE FIELD label ON vacant TYPE string;
      DEFINE TABLE sample SCHEMALESS;
      DEFINE ANALYZER words TOKENIZERS blank FILTERS lowercase;
      DEFINE INDEX search ON sample FIELDS label FULLTEXT ANALYZER words BM25;
      DEFINE INDEX vectors ON sample FIELDS v HNSW DIMENSION 3 DIST COSINE TYPE F32;
      CREATE sample:1 SET label = 'first';
      CREATE sample:⟨1⟩ SET label = 'second';
      CREATE sample:[1, 'last'] SET label = 'third', v = [1f, 0.25f, -0.5f],
        nested = { z: [{ link: sample:1, n: 1 }], a: d'2025-01-01T00:00:00.123456789Z' };
      CREATE sample:2 SET label = 'fourth';
    `);
    await open(restored, "restore");
    // Small synthetic fixture only: never use this string export for a corpus.
    await restored.import(await original.export());
    await restored.close();
    await open(restored, "restore");
    const compare = (target = restored) => verifyRestoreIdentity(original, target, 2);
    const expected = { equivalent: true, tables: 2, indexes: 2, rows: 4 };
    assert.deepEqual(await compare(), expected);
    assert.deepEqual(await verifyRestoreIdentity(original, restored, 1), expected);

    // Simulate failed and incomplete SDK reads without manufacturing a second
    // schema, query engine or row encoder for the tests.
    const fault = (intercept) => ({
      isConnected: restored.isConnected, version: () => restored.version(),
      query: async (sql, vars) => intercept(sql, vars, await restored.query(sql, vars)),
    });
    await assert.rejects(compare(fault((sql, vars, result) => {
      if (vars?.after && result[0].length) result[0].pop();
      return result;
    })), /restore_identity:incomplete_read/);
    await assert.rejects(compare(fault((sql, vars, result) => {
      if (sql.startsWith("INFO FOR INDEX")) result[0].building.pending = 1;
      return result;
    })), /restore_identity:index_not_ready/);
    await assert.rejects(compare(fault(() => { throw Error("sensitive fixture diagnostic"); })),
      e => e.message === "restore_identity:incomplete_read" && !e.cause && !e.stack.includes("sensitive"));

    // Fail either side while its peer is outstanding. Sequential reads
    // cannot start the second page; fail-fast joins return before setImmediate.
    for (const failLeft of [true, false]) {
      let started = 0, settled = false;
      const side = (db, fail) => ({
        isConnected: db.isConnected, version: () => db.version(),
        async query(sql, vars) {
          if (!sql.startsWith("SELECT VALUE")) return db.query(sql, vars);
          started++;
          if (fail) throw Error("page failure");
          await new Promise(resolve => setImmediate(resolve));
          const result = await db.query(sql, vars);
          settled = true;
          return result;
        },
      });
      await assert.rejects(verifyRestoreIdentity(side(original, failLeft), side(restored, !failLeft), 2),
        /restore_identity:incomplete_read/);
      assert.equal(started, 2);
      assert.equal(settled, true);
    }

    const change = async (sql, refusal, undo) => {
      await restored.query(sql);
      await assert.rejects(compare(), { message: `restore_identity:${refusal}` });
      await restored.query(undo);
      assert.deepEqual(await compare(), expected);
    };
    const update = "UPDATE sample:[1, 'last'] SET ";
    for (const [field, altered, prior] of [
      ["nested.z[0].link", "'sample:1'", "sample:1"],
      // A direct 1 -> 1f UPDATE is treated as unchanged. Force a write both ways.
      ["nested.z[0].n", `0; ${update}nested.z[0].n = 1f`, `0; ${update}nested.z[0].n = 1`],
      ["nested.a", "d'2025-01-01T00:00:00.123456788Z'", "d'2025-01-01T00:00:00.123456789Z'"],
      ["v[1]", "0.125f", "0.25f"],
    ]) await change(`${update}${field} = ${altered}`, "row_mismatch", `${update}${field} = ${prior}`);
    await change("DELETE sample:2", "count_mismatch", "CREATE sample:2 SET label = 'fourth'");
    await change("DELETE sample:2; CREATE sample:⟨2⟩ SET label = 'fourth'", "id_mismatch",
      "DELETE sample:⟨2⟩; CREATE sample:2 SET label = 'fourth'");
    await change("REMOVE INDEX search ON sample", "schema_mismatch",
      "DEFINE INDEX search ON sample FIELDS label FULLTEXT ANALYZER words BM25");
    await change("REMOVE FIELD label ON vacant", "schema_mismatch", "DEFINE FIELD label ON vacant TYPE string");
    await change("REMOVE TABLE vacant", "schema_mismatch",
      "DEFINE TABLE vacant SCHEMAFULL; DEFINE FIELD label ON vacant TYPE string");
    console.log("PASS: private restore identity, typed rows, catalog, readiness and incomplete-read refusals");
  } finally {
    await Promise.all([original.close(), restored.close()]);
  }
}

async function rehearse() {
  assert.equal(`${process.platform}-${process.arch}-${process.version}`, "darwin-arm64-v26.13.1");
  mkdirSync(".styrir/tmp", { recursive: true });
  const cwd = mkdtempSync(resolve(".styrir/tmp/restore-"));
  const env = { HOME: cwd, PATH: process.env.PATH };
  try {
    writeFileSync(resolve(cwd, "package.json"), '{"type":"module","private":true}');
    cpSync("src/storage/private-engine.mjs", resolve(cwd, "src/storage/private-engine.mjs"));
    cpSync("scripts/private-restore-identity.mjs", resolve(cwd, "private-restore-identity.mjs"));
    cpSync(new URL(import.meta.url), resolve(cwd, "check.mjs"));
    const cache = execFileSync("npm", ["config", "get", "cache"], { encoding: "utf8" }).trim();
    execFileSync("npm", ["install", "--offline", "--cache", cache, "--ignore-scripts", "--no-audit", "--no-fund", "--save-exact",
      "surrealdb@2.2.2", "@surrealdb/node@3.2.0", "@surrealdb/node-native@4.1.0", "typescript@5.9.3", "tslib@2.8.1"], { cwd, env });
    const child = fork(resolve(cwd, "check.mjs"), [], { cwd, env, execArgv: [], timeout: 60_000, killSignal: "SIGKILL" });
    assert.deepEqual(await once(child, "exit"), [0, null]);
  } finally { rmSync(cwd, { force: true, recursive: true }); }
}

if (process.send) await exercise();
else await rehearse();
