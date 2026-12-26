// node --expose-gc --import tsx scripts/measure-unified-index.mjs [3000|7000]
// One synthetic user and project, immutable after seeding. No live index migration.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readdirSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { openServiceStorage } from "../src/storage/service-storage.ts";
import { ensurePhase2Schema } from "../src/storage/surreal/phase2-store.ts";
import { findSimilarMemories } from "../src/storage/surreal/memory-crud-store.ts";
import { build } from "./compact-benchmark-index.mjs";

const n = Number(process.argv[2] ?? 3000);
assert.ok([3000, 7000].includes(n));
const user = "synthetic", dim = 768, limit = 5, now = Date.UTC(2026, 0, 31);
const where = "WHERE payload.userId = $user AND embedding != NONE AND scope = 'user' AND project_key = 'test' AND (active IS NONE OR active = true)";

async function measure(fn) {
  const start = performance.now(), cpu = process.cpuUsage();
  const result = await fn();
  const used = process.cpuUsage(cpu);
  return { result, wallMs: performance.now() - start, cpuMs: (used.user + used.system) / 1000 };
}

async function worker(shared) {
  let seed = 54321;
  const vector = () => Array.from({ length: dim }, () =>
    (seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0) / 2147483648 - 1);
  const db = await openServiceStorage({ namespace: "main", database: "main", url: "", username: "", password: "" });
  try {
    await ensurePhase2Schema(db);
    if (shared) await db.query("REMOVE INDEX idx_semiote_embedding ON TABLE semiote;");
    const { cpuMs: seedCpuMs } = await measure(async () => {
      for (let i = 0; i < n; i += 50) {
        const rows = Array.from({ length: 50 }, (_, j) => {
          const time = new Date(now - (i + j < n * 0.8 ? 30 : 1) * 86400000);
          return { id: "row" + (i + j), user_id: user, scope: "user", project_key: "test",
            embedding: vector(), payload: { userId: user, scope: "user", l2: "synthetic" },
            created_at: time, updated_at: time };
        });
        await db.query("INSERT INTO semiote $rows RETURN NONE", { rows });
      }
    });
    const queries = Array.from({ length: 20 }, vector);
    // Keep the write mapper, eligibility filters, SQL hydration and tie fallback.
    let index;
    const client = shared ? { embedded: true, query: db.query.bind(db), writeIndex: {
      lookup: async (_db, _where, vars, q, _limit, hydrate) => {
        const ids = index.scan(q, Date.parse(vars.cutoff));
        if (ids) return hydrate(ids);
      },
    } } : db;
    const writes = (q, conn = client) => findSimilarMemories(conn, user, q, 72, limit, "user", undefined, "semiote", now, "test");
    async function recall(q, exact = false) {
      const ids = exact ? null : index?.scan(q, -Infinity);
      const sql = !shared && !exact
        ? `SELECT id FROM semiote ${where} AND embedding <|5,300|> $q;`
        : `SELECT id, vector::similarity::cosine(embedding,$q) AS score FROM ${ids ? "$ids" : "semiote"}
           ${where} ORDER BY score DESC, id ASC LIMIT 5;`;
      const [rows] = await db.query(sql, { q, user, ids }, "unrelated");
      assert.equal(rows.length, limit);
      return rows.map(row => String(row.id.id));
    }
    const { cpuMs: coldCpuMs, wallMs: coldWallMs } = await measure(async () => {
      if (shared) index = await build(db, n, { user, dim, limit });
      for (const q of queries) { await recall(q); await writes(q); }
    });
    const { result: recalled, ...read } = await measure(async () => {
      const rows = [];
      for (const q of queries) rows.push(await recall(q));
      return rows;
    });
    const { result: candidates, ...write } = await measure(async () => {
      const rows = [];
      for (const q of queries) rows.push(await writes(q));
      return rows;
    });
    assert.ok(global.gc);
    global.gc();
    const footprintMiB = process.memoryUsage.rss() / 1048576;
    const peakResidentMiB = process.resourceUsage().maxRSS / 1024;
    // Run exhaustive controls after sampling to avoid charging them to either path.
    let matched = 0;
    const control = { embedded: true, query: db.query.bind(db) };
    for (const [i, q] of queries.entries()) {
      const expected = await recall(q, true);
      matched += recalled[i].filter(id => expected.includes(id)).length;
      if (shared) assert.deepEqual(recalled[i], expected);
      assert.deepEqual(candidates[i], await writes(q, control));
    }
    console.log(JSON.stringify({ n, shared, seedCpuMs, coldCpuMs, coldWallMs, read, write,
      footprintMiB, peakResidentMiB, matched, total: queries.length * limit }));
  } finally { await db.close(); }
}

const root = realpathSync(tmpdir());
if (process.argv[3]) {
  const home = process.argv[4];
  assert.equal(process.env.HOME, home);
  assert.equal(process.env.TMPDIR, home);
  assert.equal(root, home);
  assert.deepEqual(readdirSync(home).filter(name => !name.startsWith("tsx-")), []);
  assert.match(home, /\/runir-unified-[A-Za-z0-9]{6}$/);
  await worker(process.argv[3] === "shared");
} else {
  for (const mode of ["current", "shared"]) {
    const home = mkdtempSync(join(root, "runir-unified-"));
    try {
      execFileSync(process.execPath, ["--expose-gc", "--import", "tsx", import.meta.filename, String(n), mode, home], {
        env: { HOME: home, TMPDIR: home, PATH: process.env.PATH, RUNIR_CONFIRM_FRESH: "1" },
        stdio: "inherit",
      });
    } finally { rmSync(home, { recursive: true, force: true }); }
  }
}
