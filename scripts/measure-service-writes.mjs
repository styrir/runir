// Run from the repository root with node scripts/measure-service-writes.mjs
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawnSync } from "node:child_process";

const mutations = process.argv.includes("--mutations");
const matrix = process.argv.includes("--matrix");
const large = process.argv.includes("--over-budget");
if (!process.argv[2] || process.argv[2].startsWith("--")) {
  const home = mkdtempSync(join(tmpdir(), "runir-verify-"));
  try {
    const run = spawnSync(process.execPath, ["--import", "tsx", import.meta.filename, home, ...process.argv.slice(2)], {
      env: { HOME: home, TMPDIR: home, PATH: process.env.PATH, RUNIR_TEST_MODE: "1", RUNIR_CONFIRM_FRESH: "1" },
      stdio: "inherit", timeout: 600_000,
    });
    if (run.error) throw run.error;
    assert.equal(run.status, 0);
  } finally { rmSync(home, { recursive: true, force: true }); }
} else {
  assert.match(process.env.HOME, /\/runir-verify-\w+$/);
  assert.equal(process.env.HOME, process.argv[2]);
  const { openServiceStorage } = await import("../src/storage/service-storage.ts");
  const { ensurePhase2Schema } = await import("../src/storage/surreal/phase2-store.ts");
  const { findSimilarMemories } = await import("../src/storage/surreal/memory-crud-store.ts");
  const db = await openServiceStorage({ namespace: "main", database: "main", username: "", password: "", url: "" });
  try {
    await ensurePhase2Schema(db);
    const now = Date.now(), age = days => new Date(now - days * 86400000);
    let seed = 54236;
    const vector = () => Array.from({ length: 768 }, () =>
      ((seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0) / 2147483648 - 1));
    const { queryVectorLeg } = await import("../src/recall/query/memory-query.ts");
    const { ACTIVE_MEMORY_FILTER } = await import("../src/storage/surreal/surreal-client.ts");
    let inserted = 0;
    for (const size of matrix ? [1000, 7000, 50000] : [large ? 11000 : 7000]) {
      for (; inserted < size; inserted += 50) {
        const rows = Array.from({ length: 50 }, (_, j) => {
          const n = inserted + j, id = "s" + n, v = vector();
          const created = age((matrix ? n % 100 >= 8 : n < 6500) ? 30 : 1);
          return { id, user_id: "synthetic", scope: "user", created_at: created,
            updated_at: n % 100 ? created : age(0), payload: { userId: "synthetic", l2: id, scope: "user" },
            embedding: db.writeIndex ? Float64Array.from(v).buffer : v };
        });
        await db.query("INSERT INTO semiote $rows RETURN NONE", { rows });
      }
      const queries = Array.from({ length: matrix ? 3 : large ? 2 : 11 }, vector);
      for (const hours of large ? [7200] : [72, 7200]) {
        db.writeIndex?.clear();
        const scores = createHash("sha256");
        if (mutations) {
          const filter = { whereClause: "AND scope = 'user' AND (updated_at > <datetime>$cutoff OR created_at > <datetime>$cutoff)",
            vars: { cutoff: age(hours / 24).toISOString() } };
          const read = async q => {
            const hits = await findSimilarMemories(db, "synthetic", q, hours, 5, "user", undefined, "semiote", now);
            const { rows } = await queryVectorLeg(db, "synthetic", q, 5, filter, ACTIVE_MEMORY_FILTER, "semiote");
            assert.deepEqual(rows.map(row => String(row.id.id)), hits.map(hit => hit.id));
            return hits[0].id;
          };
          const rssBefore = process.memoryUsage.rss();
          await read(queries[0]);
          for (let i = 1; i < queries.length; i++) {
            const id = "s" + i, q = queries[i];
            const start = performance.now(), cpu = process.cpuUsage();
            await db.query("UPDATE type::record('semiote', $id) SET embedding = $v, updated_at = $now RETURN NONE",
              { id, v: Float64Array.from(q).buffer, now: age(0) }, { semiote: id });
            assert.equal(await read(q), id);
            const used = process.cpuUsage(cpu);
            console.log(JSON.stringify({ hours, i, ms: performance.now() - start, cpu: (used.user + used.system) / 1000,
              rssBefore, rss: process.memoryUsage.rss(), peakKiB: process.resourceUsage().maxRSS }));
          }
          continue;
        }
        const expected = [];
        for (const [i, q] of queries.entries()) {
          const start = performance.now(), cpu = process.cpuUsage();
          const results = await findSimilarMemories(db, "synthetic", q, hours, 5, "user", undefined, "semiote", now);
          const elapsed = performance.now() - start, used = process.cpuUsage(cpu);
          expected.push(results.map(r => r.id));
          assert.equal(results.length, 5);
          for (const row of results) {
            assert.ok(row.id && Number.isFinite(row.similarity));
            scores.update(JSON.stringify([row.id, row.similarity]));
          }
          console.log(JSON.stringify({ size, hours, i, ms: elapsed, cpu: (used.user + used.system) / 1000 }));
        }
        console.log(size, hours, scores.digest("hex"));
        if (!matrix) continue;
        db.writeIndex?.clear();
        const filter = { whereClause: "AND scope = 'user' AND (updated_at > <datetime>$cutoff OR created_at > <datetime>$cutoff)",
          vars: { cutoff: age(hours / 24).toISOString() } };
        for (const [i, q] of queries.entries()) {
          const start = performance.now(), cpu = process.cpuUsage();
          // The baseline keeps queryVectorLeg private. Use its exact SELECT here.
          const rows = queryVectorLeg
            ? (await queryVectorLeg(db, "synthetic", q, 5, filter, ACTIVE_MEMORY_FILTER, "semiote")).rows
            : (await db.query(`SELECT id FROM semiote WHERE payload.userId = $userId AND embedding != NONE
                ${ACTIVE_MEMORY_FILTER} ${filter.whereClause} AND embedding <|5,300|> $qvec;`,
              { userId: "synthetic", qvec: q, ...filter.vars }))[0];
          const elapsed = performance.now() - start, used = process.cpuUsage(cpu);
          const ids = rows.map(r => String(r.id.id));
          if (db.writeIndex) assert.deepEqual(ids, expected[i]);
          console.log(JSON.stringify({ size, hours, i, recall: true, ms: elapsed, cpu: (used.user + used.system) / 1000,
            matched: ids.filter(id => expected[i].includes(id)).length }));
        }
      }
    }
  } finally { await db.close(); }
}
