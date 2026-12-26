// Run from the repository root with node scripts/measure-service-writes.mjs
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawnSync } from "node:child_process";

const large = process.argv.includes("--over-budget");
if (!process.argv[2] || process.argv[2] === "--over-budget") {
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
    for (let i = 0; i < (large ? 11000 : 7000); i += 50) {
      const rows = Array.from({ length: 50 }, (_, j) => {
        const n = i + j, id = "s" + n, created = age(n < 6500 ? 30 : 1), v = vector();
        return { id, user_id: "synthetic", scope: "user", created_at: created,
          updated_at: n % 100 ? created : age(0), payload: { userId: "synthetic", l2: id, scope: "user" },
          embedding: db.writeIndex ? Float64Array.from(v).buffer : v };
      });
      await db.query("INSERT INTO semiote $rows RETURN NONE", { rows });
    }
    const queries = Array.from({ length: large ? 2 : 11 }, vector);
    for (const hours of large ? [7200] : [72, 7200]) {
      db.writeIndex?.clear();
      const scores = createHash("sha256");
      for (const [i, q] of queries.entries()) {
        const start = performance.now(), cpu = process.cpuUsage();
        const results = await findSimilarMemories(db, "synthetic", q, hours, 5, "user", undefined, "semiote", now);
        const elapsed = performance.now() - start, used = process.cpuUsage(cpu);
        assert.equal(results.length, 5);
        for (const row of results) {
          assert.ok(row.id && Number.isFinite(row.similarity));
          scores.update(JSON.stringify([row.id, row.similarity]));
        }
        console.log(JSON.stringify({ hours, i, ms: elapsed, cpu: (used.user + used.system) / 1000 }));
      }
      console.log(hours, scores.digest("hex"));
    }
  } finally { await db.close(); }
}
