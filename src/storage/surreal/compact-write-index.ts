import { RecordId } from "surrealdb";
import type { SurrealClient } from "./surreal-client.js";

// Only fixed statements with a known write set opt in. Unknown effects
// (including arbitrary transactions) still invalidate before dispatch.
export type IndexEffect = "unrelated" | { semiote: string | readonly string[] }
  | { removed: string; userId: string };

type Entry = { id: RecordId; vector: Float64Array; norm: number };
// Include map/ID overhead in the estimate. The hard limits also bound
// the number of short vectors and empty partitions.
function cost(p: Partition) {
  return 1024 + p.key.length * 2 + (p.entries.size + p.pending.size) * p.rowBytes;
}

type Partition = {
  key: string;
  cutoff: number;
  pending: Set<string>;
  entries: Map<string, Entry>;
  userId: string;
  rowBytes: number;
  seeded: boolean;
};

function magnitude(values: number[]) {
  let squared = 0;
  for (const value of values) squared += value * value;
  const norm = Math.sqrt(squared);
  return norm >= 1e-12 && norm <= 1e12 ? norm : 0;
}

function nearest(entries: Map<string, Entry>, q: number[], norm: number, limit: number) {
  const best: { id: RecordId; score: number }[] = [];
  for (const { id, vector, norm: length } of entries.values()) {
    let dot = 0;
    for (let j = 0; j < q.length; j++) dot += vector[j] * q[j];
    const score = dot / (norm * length);
    if (best.length > limit && score <= best[limit].score) continue;
    let pos = best.length;
    while (pos && best[pos - 1].score < score) pos--;
    best.splice(pos, 0, { id, score });
    if (best.length > limit + 1) best.pop();
  }
  // The DB computes the returned scores and breaks ties by record ID. Do
  // not decide membership here when rounding could change the last slot.
  if (best.length > limit && best[limit - 1].score - best[limit].score < 1e-8) return;
  return best.slice(0, limit).map(item => item.id);
}

/** Owner-local LRU. Reserve room for pending vectors before loading them. */
export class CompactWriteIndex {
  #partitions = new Map<string, Partition>();
  #revision = 0;
  private busy = false;
  private writing = 0;

  constructor(private readonly budget = 320 * 1024 * 1024) {}

  private discard(p: Partition) {
    this.#partitions.delete(p.key);
    for (const row of p.entries.values()) row.vector.fill(0);
    p.entries.clear();
    p.pending.clear();
  }

  clear() {
    this.#revision++;
    for (const p of this.#partitions.values()) this.discard(p);
  }

  private trim() {
    let bytes = 0, count = 0;
    for (const p of this.#partitions.values()) {
      const size = p.entries.size + p.pending.size;
      count += size;
      bytes += cost(p);
    }
    for (const p of this.#partitions.values()) {
      if (bytes <= this.budget && count <= 65536 && this.#partitions.size <= 64) break;
      const size = p.entries.size + p.pending.size;
      bytes -= cost(p);
      count -= size;
      this.discard(p);
    }
  }

  async statement<T>(effect: IndexEffect | undefined, run: () => Promise<T>): Promise<T> {
    if (effect === "unrelated") return run();
    // Never infer commit order between overlapping writers. During a write,
    // lookups use the database. A read already in flight must retry there.
    if (!effect) this.clear();
    else {
      this.#revision++;
      const remove = "removed" in effect;
      const changed = remove ? effect.removed : effect.semiote;
      const ids = typeof changed === "string" ? [changed] : changed;
      for (const p of this.#partitions.values()) {
        if (!p.seeded || (remove && p.userId !== effect.userId)) continue;
        for (const id of ids) {
          if (id.length > 128) { this.discard(p); break; }
          p.entries.get(id)?.vector.fill(0);
          p.entries.delete(id);
          if (remove && !this.writing) p.pending.delete(id);
          else p.pending.add(id);
        }
      }
      this.trim();
    }
    this.writing++;
    try { return await run(); }
    catch (error) { this.clear(); throw error; }
    finally { this.writing--; }
  }

  async lookup<T>(db: SurrealClient, where: string, vars: Record<string, unknown>, q: number[],
    limit: number, hydrate: (ids: RecordId[]) => Promise<T[]>): Promise<T[] | undefined> {
    if (this.busy || this.writing || !q.length || q.length > 4096 || limit > 100) return;
    const norm = magnitude(q);
    if (!norm) return;
    const { cutoff, ...filters } = vars;
    const since = Date.parse(String(cutoff));
    const key = JSON.stringify([where, filters, q.length]);
    const version = this.#revision;
    this.busy = true;
    try {
      const p = this.#partitions.get(key);
      if (!p || since < p.cutoff) {
        if (p) this.discard(p);
        this.#partitions.set(key, { key, cutoff: since, userId: String(vars.userId),
          pending: new Set(), entries: new Map(), rowBytes: q.length * 8 + 384, seeded: false });
        this.trim();
        return;
      }
      this.#partitions.delete(key);
      this.#partitions.set(key, p);
      if (!p.seeded) {
        const capacity = Math.min(65536, Math.floor((this.budget - cost(p)) / p.rowBytes));
        const [rows] = await db.query<{ id: RecordId }>(
          `SELECT id FROM semiote ${where} LIMIT ${capacity + 1};`, vars, "unrelated");
        if (version !== this.#revision) return;
        if (rows.length > capacity) { this.discard(p); return; }
        p.cutoff = since;
        for (const { id } of rows) {
          if (typeof id.id !== "string" || id.id.length > 128) { this.discard(p); return; }
          p.pending.add(id.id);
        }
        p.seeded = true;
        this.trim();
        if (!this.#partitions.has(key)) return;
      }
      // Warm in bounded batches. Never search an incomplete partition.
      const ids: RecordId[] = [];
      for (const id of p.pending) {
        ids.push(new RecordId("semiote", id));
        if (ids.length === 256) break;
      }
      if (ids.length) {
        p.cutoff = since;
        const [rows] = await db.query<{ id: RecordId; embedding: number[] }>(
          `SELECT id, embedding FROM $ids ${where};`, { ...vars, ids }, "unrelated");
        if (version !== this.#revision) return;
        for (const { id, embedding } of rows) {
          const length = magnitude(embedding);
          if (!length || embedding.length !== q.length || typeof id.id !== "string" || !p.pending.has(id.id)) {
            this.discard(p);
            return;
          }
          // Independent buffers let one removed row release its allocation.
          p.entries.set(id.id, { id, vector: Float64Array.from(embedding), norm: length });
        }
        for (const id of ids) p.pending.delete(String(id.id));
      }
      if (p.pending.size || !p.entries.size) return;
      const winners = nearest(p.entries, q, norm, limit);
      if (!winners) return;
      const rows = await hydrate(winners);
      if (version !== this.#revision) return;
      // Expired winners fail the SQL filter. Recheck just these IDs next time.
      if (rows.length !== winners.length) {
        for (const { id } of winners) {
          const name = String(id);
          p.entries.get(name)?.vector.fill(0);
          p.entries.delete(name);
          p.pending.add(name);
        }
        return;
      }
      return rows;
    } catch {
      this.clear();
      return;
    } finally { this.busy = false; }
  }
}
