import { RecordId } from "surrealdb";
import type { SurrealClient } from "./surreal-client.js";

// Only fixed statements with a known effect opt in. Everything else, including
// transactions and Forget, discards the entire projection before dispatch.
export type IndexEffect = "unrelated" | { semiote: string };

type Entry = { id: RecordId; vector: Float64Array; norm: number };
type Partition = {
  key: string;
  cutoff: number;
  pending: Set<string>;
  entries: Map<string, Entry>;
  capacity: number;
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

/** One owner, one hot partition. No payloads, disk files or shared generations. */
export class CompactWriteIndex {
  #partition?: Partition;
  private busy = false;
  private writing = 0;
  #expiry?: NodeJS.Timeout;

  clear() {
    clearTimeout(this.#expiry);
    const old = this.#partition;
    this.#partition = undefined;
    if (!old) return;
    for (const row of old.entries.values()) row.vector.fill(0);
    old.entries.clear();
    old.pending.clear();
  }

  async statement<T>(effect: IndexEffect | undefined, run: () => Promise<T>): Promise<T> {
    if (effect === "unrelated") return run();
    this.writing++;
    const p = this.#partition;
    if (!effect || this.busy || !p || p.entries.has(effect.semiote)
        || p.pending.size + p.entries.size >= p.capacity) this.clear();
    else p.pending.add(effect.semiote);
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
    this.busy = true;
    try {
      const p = this.#partition;
      if (!p || p.key !== key || since < p.cutoff) {
        this.clear();
        // Bound both ID count and vector storage, including subsequent inserts.
        const capacity = Math.min(65536, Math.floor(320 * 1024 * 1024 / (q.length * 8)));
        this.#partition = { key, cutoff: since, pending: new Set(), entries: new Map(), capacity };
        this.#expiry = setTimeout(() => this.clear(), 5 * 60_000);
        this.#expiry.unref();
        return;
      }
      if (!p.entries.size) {
        const [rows] = await db.query<{ id: RecordId }>(
          `SELECT id FROM semiote ${where} LIMIT ${p.capacity + 1};`, vars, "unrelated");
        if (p !== this.#partition) return;
        if (rows.length > p.capacity) { this.clear(); return; }
        p.cutoff = since;
        p.pending.clear();
        for (const { id } of rows) {
          if (typeof id.id !== "string") { this.clear(); return; }
          p.pending.add(id.id);
        }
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
        if (p !== this.#partition) return;
        const block = new Float64Array(rows.length * q.length);
        for (const [i, { id, embedding }] of rows.entries()) {
          const length = magnitude(embedding);
          if (!length || embedding.length !== q.length || typeof id.id !== "string") {
            this.clear();
            return;
          }
          const vector = block.subarray(i * q.length, (i + 1) * q.length);
          vector.set(embedding);
          p.entries.set(id.id, { id, vector, norm: length });
        }
        for (const id of ids) p.pending.delete(String(id.id));
      }
      if (p.pending.size || !p.entries.size) return;
      const winners = nearest(p.entries, q, norm, limit);
      if (!winners) return;
      const rows = await hydrate(winners);
      if (p !== this.#partition) return;
      // The window moves forward. Expired winners fail the same SQL filter.
      if (rows.length !== winners.length) { this.clear(); return; }
      return rows;
    } catch {
      this.clear();
      return;
    } finally { this.busy = false; }
  }
}
