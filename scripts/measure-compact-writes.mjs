// Synthetic, single-writer benchmark only. Run with node --expose-gc --import tsx scripts/measure-compact-writes.mjs
import { RecordId } from "../src/storage/surreal/__tests__/sdk-values.ts";
import assert from "node:assert/strict";
import { privateEngine } from "../src/storage/private-engine.mjs";
import { SurrealClient } from "../src/storage/surreal/surreal-client.ts";
import { ensurePhase2Schema } from "../src/storage/surreal/phase2-store.ts";
import { findSimilarMemories } from "../src/storage/surreal/memory-crud-store.ts";
import { arbitrateWrite, resolveDecision } from "../src/storage/writes/write-arbitrator.ts";
import { DEFAULT_ARBITRATION_CONFIG } from "../src/domain/memory/lifecycle.ts";

const writes = 10, dim = 768, limit = 5, now = Date.now(), user = "synthetic";
let seed = 54236;
const vector = () => Array.from({ length: dim }, () =>
  ((seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0) / 2147483648 - 1));
const tie = vector();
const engine = await privateEngine();
await engine.connect("mem://");
await engine.use({ namespace: "scratch", database: "bench" });
const db = new SurrealClient({ url: "", username: "", password: "", namespace: "scratch", database: "bench" }, { engine });
const report = data => console.log(JSON.stringify(data));
const median = xs => xs.toSorted((a, b) => a - b)[Math.floor(xs.length / 2)];

async function timed(fn) {
  const start = performance.now(), cpu = process.cpuUsage();
  const result = await fn();
  const elapsed = process.cpuUsage(cpu);
  return { result, wall: performance.now() - start, cpu: (elapsed.user + elapsed.system) / 1000 };
}

// This process owns the entire database. One partition, synthetic creates only.
// A service would need atomic invalidation across writers, Forget and restore.
async function build(n) {
  const [rows] = await db.query(`SELECT id FROM semiote
    WHERE payload.userId = $user AND (scope = NONE OR scope = 'user')
    AND processing_lineage = NONE AND embedding != NONE AND (active = NONE OR active = true);`, { user });
  assert.equal(rows.length, n);
  const capacity = n + writes;
  const vectors = new Float64Array(capacity * dim), norms = new Float64Array(capacity);
  const times = new Float64Array(capacity), ids = [];
  async function load(records) {
    const [batch] = await db.query("SELECT id, embedding, created_at, updated_at FROM $records;", { records });
    assert.equal(batch.length, records.length);
    for (const { id, embedding, created_at, updated_at } of batch) {
      const row = ids.length;
      assert.equal(embedding.length, dim);
      vectors.set(embedding, row * dim);
      let squared = 0;
      for (const v of embedding) squared += v * v;
      norms[row] = Math.sqrt(squared);
      times[row] = Math.max(Date.parse(created_at), Date.parse(updated_at));
      assert.ok(Number.isFinite(times[row]) && norms[row] > 0);
      ids.push(id);
    }
  }
  for (let i = 0; i < n; i += 256) await load(rows.slice(i, i + 256).map(r => r.id));
  function scan(q, cutoff) {
    const top = [];
    for (let i = 0; i < ids.length; i++) {
      if (times[i] <= cutoff) continue;
      let dot = 0;
      const start = i * dim;
      for (let j = 0; j < dim; j++) dot += vectors[start + j] * q[j];
      // The query norm is constant. Keep one extra for ambiguous cutoffs.
      const score = dot / norms[i];
      if (top.length > limit && score <= top[limit].score) continue;
      let pos = top.length;
      while (pos && top[pos - 1].score < score) pos--;
      top.splice(pos, 0, { id: ids[i], score });
      if (top.length > limit + 1) top.pop();
    }
    if (top.length > limit && top[limit - 1].score - top[limit].score < 1e-9) return null;
    return top.slice(0, limit).map(r => r.id);
  }
  return {
    scan, load, reset: () => { ids.length = n; },
    bufferBytes: vectors.byteLength + norms.byteLength + times.byteLength,
  };
}

// Keep the real mapper, predicates and authoritative cosine scores. Restrict
// only the input record set. Let the database resolve near ties over all rows.
function compactClient(index, q) {
  return {
    embedded: false,
    query(sql, vars) {
      if (sql.includes("vector::similarity::cosine")) {
        assert.ok(sql.includes("FROM semiote"));
        const ids = index.scan(q, Date.parse(vars.cutoff));
        if (ids) return db.query(sql.replace("FROM semiote", "FROM $ids"), { ...vars, ids });
      }
      return db.query(sql, vars);
    },
  };
}

const stats = runs => ({ wall: median(runs.map(r => r.wall)), cpu: median(runs.map(r => r.cpu)) });

async function measureWrites(index, queries, hours, compact) {
  const recentWrites = new Map(), runs = [], inserted = [];
  for (const [k, q] of queries.entries()) {
    const run = await timed(async () => {
      const result = await arbitrateWrite({
        db: compact ? compactClient(index, q) : db, text: "Synthetic insertion " + k,
        userId: user, scope: "user", source: "memory_store", embedding: q, recentWrites,
        config: { mergeWindowHours: hours }, nowMs: now, embedText: async () => q,
      });
      assert.equal(result.outcome, "create");
      if (compact) await index.load([new RecordId("semiote", result.memoryId)]);
      return result.memoryId;
    });
    runs.push(run);
    inserted.push(new RecordId("semiote", run.result));
  }
  if (compact) {
    const q = queries.at(-1);
    const lookup = client => findSimilarMemories(client, user, q, hours, limit, "user", undefined, "semiote", now);
    const hits = await lookup(compactClient(index, q));
    assert.deepEqual(hits, await lookup(db));
    assert.equal(hits[0].id, runs.at(-1).result);
    assert.equal(resolveDecision("Synthetic insertion " + (queries.length - 1), [], hits, q, DEFAULT_ARBITRATION_CONFIG).outcome, "skip");
  }
  const [deleted] = await db.query("DELETE $inserted RETURN BEFORE;", { inserted });
  assert.equal(deleted.length, queries.length);
  index.reset();
  return stats(runs.slice(1));
}

async function compare(n) {
  global.gc();
  const before = process.memoryUsage();
  const { result: index, wall, cpu } = await timed(() => build(n));
  global.gc();
  const after = process.memoryUsage();
  report({ n, buildMs: wall, buildCpu: cpu, bufferBytes: index.bufferBytes, heapDelta: after.heapUsed - before.heapUsed, rssDelta: after.rss - before.rss });
  // Six identical, eligible vectors straddle the five-result boundary.
  // Check fallback and record-ID ordering outside the timing sample.
  assert.equal(index.scan(tie, now - 72 * 3600000), null);
  const tieLookup = client => findSimilarMemories(client, user, tie, 72, limit, "user", undefined, "semiote", now);
  const tied = await tieLookup(compactClient(index, tie));
  assert.deepEqual(tied, await tieLookup(db));
  assert.deepEqual(tied.map(hit => hit.id), ["s0", "s1", "s2", "s3", "s4"]);
  for (const hours of [72, 7200]) {
    const base = [], compact = [];
    for (let k = 0; k < 10; k++) {
      const q = vector();
      const lookup = client => findSimilarMemories(client, user, q, hours, limit, "user", undefined, "semiote", now);
      const baseline = () => timed(() => lookup(db));
      const candidate = () => timed(() => lookup(compactClient(index, q)));
      const [a, b] = k % 2
        ? [await baseline(), await candidate()]
        : [await candidate(), await baseline()].reverse();
      assert.equal(a.result.length, limit);
      assert.deepEqual(b.result, a.result);
      const decide = hits => resolveDecision("New synthetic fact " + k, [], hits, q, DEFAULT_ARBITRATION_CONFIG);
      assert.deepEqual(decide(b.result), decide(a.result));
      if (k) { base.push(a); compact.push(b); }
    }
    report({ n, hours, baseline: stats(base), compact: stats(compact), matched: 10 });
    const queries = Array.from({ length: writes }, vector);
    // Reverse the order for the all-eligible window. Each arm starts from
    // the same rows and pays for its own writes, including index updates.
    const timings = {};
    for (const useIndex of (hours === 72 ? [false, true] : [true, false])) {
      timings[useIndex ? "incremental" : "standard"] = await measureWrites(index, queries, hours, useIndex);
    }
    report({ n, hours, ...timings, writes });
  }
}

try {
  await ensurePhase2Schema(db);
  let i = 0;
  for (const n of [1000, 7000, 50000]) {
    for (; i < n; i += 100) {
      const rows = Array.from({ length: 100 }, (_, j) => {
        const index = i + j;
        const created = new Date(now - (index < 6 || index % 14 === 0 ? 1 : 30) * 86400000);
        return { id: "s" + index, user_id: user, scope: "user", embedding: index < 6 ? tie : vector(),
          payload: { userId: user, scope: "user", l2: "synthetic " + index, createdAt: created.toISOString() },
          created_at: created, updated_at: index % 100 ? created : new Date(now) };
      });
      await db.query("INSERT INTO semiote $rows RETURN NONE", { rows });
      if ((i + 100) % 5000 === 0) report({ seeded: i + 100 });
    }
    await compare(n);
  }
} finally {
  await db.close();
}
