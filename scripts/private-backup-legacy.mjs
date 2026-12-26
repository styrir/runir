// Opt-in only. Keep the fixture, SDK diagnostics and replay records inside the rehearsal.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { createReadStream, createWriteStream, lstatSync, readFileSync, readdirSync, unlinkSync } from "node:fs";
import { resolve } from "node:path";
import { pipeline } from "node:stream/promises";
import { isDeepStrictEqual } from "node:util";
import { createGunzip } from "node:zlib";
import { digest, runCli } from "../src/storage/private-backup-cli.ts";
import { checkRestore, requireSpace } from "./private-backup-scale.mjs";

const fingerprint = "fcca7c20bd9031bce5df56dc509b647f3d0243628724c92ebc57085d9d766ca6";
const identity = { equivalent: true, tables: 44, indexes: 86, rows: 272357 };

export async function importLegacy(cwd, archive, initialize) {
  assert.ok(lstatSync(archive).isFile() && !process.stdin.isTTY);
  const signal = AbortSignal.timeout(900_000);
  const file = resolve(cwd, "fixture.sql");
  // This fingerprinted 3.x export has two implicit parent fields. Insert only
  // those definitions at the exact DDL boundaries and verify both byte streams.
  const source = createHash("sha256");
  const parents = [
    [67566944, "DEFINE FIELD OVERWRITE payload ON memories TYPE option<object> PERMISSIONS FULL;\n"],
    [936788013, "DEFINE FIELD OVERWRITE facts.* ON staleness_backlog TYPE object PERMISSIONS FULL;\n"],
  ];
  let bytes = 0;
  await pipeline(createReadStream(archive), createGunzip(), async function* (chunks) {
    for await (const chunk of chunks) {
      source.update(chunk);
      const [offset, statement] = parents[0] ?? [];
      if (offset <= bytes + chunk.length) {
        yield chunk.subarray(0, offset - bytes);
        yield Buffer.from(statement);
        yield chunk.subarray(offset - bytes);
        parents.shift();
      } else yield chunk;
      bytes += chunk.length;
      assert.ok(bytes <= 978939623);
    }
  }, createWriteStream(file, { flags: "wx", mode: 0o600 }), { signal });
  assert.equal(source.digest("hex"), fingerprint);
  assert.equal(await digest(file, signal), "cf6b3e852b58c71e8744e805ea056092312601088ee099917f0c9814c2e2f0ba");
  await initialize();
  requireSpace(cwd);
  const start = performance.now();
  await runCli({ cwd, cli: resolve(cwd, "surreal"), signal }, ["import",
    "--endpoint", "surrealkv://" + resolve(cwd, ".runir-storage/kv"), "--ns", "main", "--db", "main", "--log", "none", file]);
  unlinkSync(file);
  console.log(JSON.stringify({ importMs: performance.now() - start }));
}

async function replay(db, userId, vectors, key) {
  const { bm25Search, nativeRrfSearch } = await import("../src/recall/query/memory-query.ts");
  const { annotateSelectedFacts, sourceRecallMetricsSnapshot } = await import("../src/recall/source-excerpts.ts");
  const results = [];
  const start = performance.now();
  for (const query of ["runir", "database", "memory", "project"]) {
    const hits = await bm25Search(db, userId, query, 15, new Map());
    const selected = await nativeRrfSearch(db, userId, vectors[results.length], query, 15, undefined, undefined, 0);
    assert.ok(hits.every(hit => hit.id && Number.isFinite(hit.score)) && selected.every(hit => hit.id));
    const annotate = async userId => {
      const result = await annotateSelectedFacts({ db, selected, renderedText: selected.map(hit => hit.text),
        boundary: { userId }, mode: "on" });
      assert.equal(sourceRecallMetricsSnapshot().at(-1).failures, 0);
      return result;
    };
    process.env.RUNIR_SOURCE_HMAC_KEY = key;
    try {
      const { excerpts } = await annotate(userId);
      const denied = await annotate("synthetic-negative-boundary");
      assert.ok(!denied.excerpts.length && !denied.block);
      results.push({ lexical: hits.map(hit => [hit.id, hit.score]), hybrid: selected.map(hit => hit.id), excerpts });
    } finally { delete process.env.RUNIR_SOURCE_HMAC_KEY; }
  }
  const counts = results.map(row => [row.lexical.length, row.hybrid.length, row.excerpts.length]);
  assert.deepEqual(counts, [[14, 15, 3], [13, 15, 2], [15, 15, 2], [12, 15, 2]]);
  process.send({ counts, deniedExcerpts: 0, replayMs: performance.now() - start });
  return results;
}

export async function qualifyLegacy({ db, provider, cli, scope }) {
  assert.ok(db.embedded && process.send && process.cwd() === process.env.HOME && process.cwd() === resolve(import.meta.dirname, ".."));
  assert.match(process.cwd(), /\/\.styrir\/tmp\/backup-[\w-]+$/);
  const { runDeploymentPreflight, getBootstrapReadinessReport } = await import("../src/app/readiness.ts");
  const { runPrivateBackup } = await import("../src/app/maintenance.ts");
  const key = readFileSync(0, "utf8").replace(/\r?\n$/, "");
  assert.ok(/^[!-~]{20,}$/.test(key));
  const binding = JSON.parse(readFileSync(".runir-storage/binding.json", "utf8"));
  const [[info]] = await db.query("INFO FOR DB;");
  const tables = Object.keys(info.tables);
  let rows = 0;
  for (const table of tables) {
    const [[{ n }]] = await db.query("SELECT count() AS n FROM type::table($table) GROUP ALL;", { table });
    rows += n;
  }
  assert.equal(tables.length, 44);
  assert.equal(rows, 272370);
  const repair = await db.query(readFileSync("scripts/repair-schema-integrity.surql", "utf8"));
  assert.deepEqual(repair.flat(), [{ unavailable: 49, evidence: 121, orphanEdges: 2, selfReferences: 1 }]);
  const { convertVectors } = await import("../src/storage/surreal/vector-format.ts");
  const { readEmbedding } = await import("../src/storage/surreal/binary-embedding.ts");
  await convertVectors(db, "binary");
  const ready = await runDeploymentPreflight({ db, provider, strict: true });
  assert.ok(ready.ready && ready.checks.length === 35);
  process.send({ tables: tables.length, rows, checks: ready.checks.length });

  const [[{ user_id: userId }]] = await db.query("SELECT user_id FROM semiote WHERE active = true LIMIT 1;");
  const [packed] = await db.query("SELECT VALUE embedding FROM semiote WHERE active = true AND user_id = $userId AND embedding != NONE LIMIT 4;", { userId });
  const vectors = packed.map(readEmbedding);
  assert.ok(userId && vectors.length === 4 && vectors.every(v => v.length === provider.dimensions));
  const before = await replay(db, userId, vectors, key);
  const signal = AbortSignal.timeout(1_800_000);
  let path, maxDowntime = 0;
  for (let generation = 1; generation <= 2; generation++) {
    const result = await runPrivateBackup({ cli, retain: 1, signal }, 5000);
    assert.ok(getBootstrapReadinessReport().ready && result.path !== path);
    assert.deepEqual(result.report, identity);
    path = result.path;
    const root = ".runir-storage/backups";
    assert.deepEqual(readdirSync(root).map(name => resolve(root, name)), [path]);
    maxDowntime = Math.max(maxDowntime, result.downtimeMs);
    const { bytes, drainCloseMs, offlineMs, reopenReadyMs, downtimeMs, totalMs, exportMs, verificationMs,
      trialImportMs, identityMs, publicationMs, cleanupMs } = result;
    process.send({ generation, bytes, drainCloseMs, offlineMs, reopenReadyMs, downtimeMs, totalMs, exportMs,
      verificationMs, trialImportMs, identityMs, publicationMs, cleanupMs });
  }
  await db.close();
  const metrics = await checkRestore({ cli, scope, binding, provider }, path, identity, signal, async restored => {
    assert.ok(isDeepStrictEqual(before, await replay(restored, userId, vectors, key)));
  });
  assert.equal(metrics.checks, ready.checks.length);
  process.send({ ...metrics, tables: identity.tables, indexes: identity.indexes, rows: identity.rows, matchedQueries: before.length });
  assert.ok(maxDowntime <= 60_000);
}
