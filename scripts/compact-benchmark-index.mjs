import assert from "node:assert/strict";

// This process owns the entire database. One partition, synthetic creates only.
// A service would need atomic invalidation across writers, Forget and restore.
export async function build(db, n, { user, dim, limit, writes = 0 }) {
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
