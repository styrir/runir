import { type DateTime, RecordId } from "surrealdb";
import type { SurrealClient } from "./surreal-client.js";

// Only fixed statements with a known write set opt in. Unknown effects
// (including arbitrary transactions) still invalidate before dispatch.
export type IndexEffect = "unrelated" | { semiote: string | readonly string[] }
  | { removed: string; userId: string };

type Entry = { id: RecordId; vector: Float64Array; norm: number; refs: number; latestNs?: bigint };
// Count vector storage once across partitions. Charge each membership for
// map/ID overhead and reserve enough for both in-flight pages before dispatch.
const pageSize = 128;
const batchSize = pageSize * 2;
const memberBytes = 416;
function cost(p: Partition) {
  return 1024 + p.key.length * 2 + (p.entries.size + p.pending.size) * memberBytes
    + Math.min(batchSize, p.pending.size) * p.vectorBytes;
}

type Partition = {
  key: string;
  cutoff: number;
  pending: Set<string>;
  entries: Map<string, Entry>;
  userId: string;
  vectorBytes: number;
  seeded: boolean;
};

function magnitude(values: number[], copy?: Float64Array) {
  let squared = 0;
  for (let i = 0; i < values.length; i++) {
    const value = values[i];
    squared += value * value;
    if (copy) copy[i] = value;
  }
  const norm = Math.sqrt(squared);
  return norm >= 1e-12 && norm <= 1e12 ? norm : 0;
}

function nearest(entries: Map<string, Entry>, q: number[], norm: number, limit: number, cutoffNs: bigint | undefined, release: (id: string) => void) {
  const best: { id: RecordId; score: number }[] = [];
  for (const { id, vector, norm: length, latestNs } of entries.values()) {
    if (cutoffNs !== undefined && latestNs !== undefined && latestNs <= cutoffNs) {
      release(String(id.id));
      continue;
    }
    let dot = 0;
    // Reduce loop overhead without regrouping floating-point additions.
    let j = 0;
    for (; j + 3 < q.length; j += 4) {
      dot += vector[j] * q[j];
      dot += vector[j + 1] * q[j + 1];
      dot += vector[j + 2] * q[j + 2];
      dot += vector[j + 3] * q[j + 3];
    }
    for (; j < q.length; j++) dot += vector[j] * q[j];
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
  // Membership is private to the SQL predicate. Only the immutable vector
  // for an authorized semiote ID is shared across recall and write windows.
  #vectors = new Map<string, Entry>();
  #vectorBytes = 0;
  #revision = 0;
  private busy = false;
  private writing = 0;

  constructor(private readonly budget = 64 * 1024 * 1024) {}

  private release(p: Partition, id: string) {
    const row = p.entries.get(id);
    if (!row) return;
    p.entries.delete(id);
    if (--row.refs === 0) {
      this.#vectorBytes -= row.vector.byteLength;
      row.vector.fill(0);
      this.#vectors.delete(id);
    }
  }

  private discard(p: Partition) {
    this.#partitions.delete(p.key);
    for (const id of p.entries.keys()) this.release(p, id);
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
      if (bytes + this.#vectorBytes <= this.budget && count <= 65536 && this.#partitions.size <= 64) break;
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
          this.release(p, id);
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

  // Only an embedded owner can admit background work across request lifetimes.
  async warmRecall(db: SurrealClient, where: string, vars: Record<string, unknown>, dimension: number) {
    if (!db.work?.accepting || this.busy || this.writing) return;
    const p = this.#partitions.get(JSON.stringify([where, vars, dimension]));
    if (!p || p.seeded) return;
    const version = this.#revision;
    this.busy = true;
    try {
      await db.work.run(() => this.populate(db, p, where, vars, dimension, -Infinity, version));
      // A mutation invalidates the in-flight page. Earlier committed pages
      // already received the normal per-ID invalidation. Retain them so a
      // burst of captures cannot starve this partition by restarting it.
      if (!db.work.accepting) this.discard(p);
    } catch {
      this.discard(p);
    } finally { this.busy = false; }
  }

  private async populate(db: SurrealClient, p: Partition, where: string, vars: Record<string, unknown>,
    dimension: number, since: number, version: number) {
    if (!p.seeded) {
      const capacity = Math.min(65536, Math.floor((this.budget - cost(p)) / (p.vectorBytes + memberBytes)));
      const [rows] = await db.query<{ id: RecordId }>(
        `SELECT id FROM semiote ${where} LIMIT ${capacity + 1};`, vars, "unrelated");
      if (version !== this.#revision || db.work?.accepting === false) return;
      if (rows.length > capacity) { this.discard(p); return; }
      p.cutoff = since;
      for (const { id } of rows) {
        if (typeof id.id !== "string" || id.id.length > 128) { this.discard(p); return; }
        const cached = this.#vectors.get(id.id);
        if (cached) {
          if (cached.vector.length !== dimension || (vars.cutoff !== undefined && cached.latestNs === undefined)) {
            this.discard(p);
            return;
          }
          cached.refs++;
          p.entries.set(id.id, cached);
        } else p.pending.add(id.id);
      }
      p.seeded = true;
      this.trim();
      if (!this.#partitions.has(p.key)) return;
    }
    // Finish a hot partition in bounded pages rather than paying for a
    // full database scan on every page. Never serve a partial snapshot.
    while (p.pending.size) {
      const ids: RecordId[] = [];
      for (const id of p.pending) {
        ids.push(new RecordId("semiote", id));
        if (ids.length === batchSize) break;
      }
      p.cutoff = since;
      const read = async (page: RecordId[]) => {
        const [rows] = await db.query<{ id: RecordId; embedding: number[]; created_at?: DateTime; updated_at?: DateTime }>(
          `SELECT id, embedding, created_at, updated_at FROM $ids ${where};`, { ...vars, ids: page }, "unrelated");
        return rows;
      };
      // A rejected page must not leave a sibling running past drain or retry.
      const pages = [read(ids.slice(0, pageSize))];
      if (ids.length > pageSize) pages.push(read(ids.slice(pageSize)));
      const results = await Promise.allSettled(pages);
      if (version !== this.#revision || db.work?.accepting === false) return;
      const rows = results.flatMap(result => {
        if (result.status === "rejected") throw result.reason;
        return result.value;
      });
      for (const { id, embedding, created_at, updated_at } of rows) {
        // SQL accepts either timestamp strictly after the cutoff, even by one nanosecond.
        const created = created_at?.nanoseconds;
        const updated = updated_at?.nanoseconds;
        const latestNs = created === undefined || (updated !== undefined && updated > created) ? updated : created;
        if (vars.cutoff !== undefined && typeof latestNs !== "bigint") { this.discard(p); return; }
        if (!Array.isArray(embedding) || embedding.length !== dimension || typeof id.id !== "string" || !p.pending.has(id.id)) {
          this.discard(p);
          return;
        }
        let entry = this.#vectors.get(id.id);
        // Copy once while computing the exact norm. Shared entries already own their buffer.
        const vector = entry?.vector ?? new Float64Array(dimension);
        const norm = magnitude(embedding, entry ? undefined : vector);
        if (!norm) {
          if (!entry) vector.fill(0);
          this.discard(p);
          return;
        }
        if (!entry) {
          entry = { id, vector, norm, latestNs, refs: 0 };
          this.#vectorBytes += entry.vector.byteLength;
          this.#vectors.set(id.id, entry);
        }
        entry.refs++;
        p.entries.set(id.id, entry);
      }
      for (const id of ids) p.pending.delete(String(id.id));
      this.trim();
    }
  }

  async lookup<T>(db: SurrealClient, where: string, vars: Record<string, unknown>, q: number[],
    limit: number, hydrate: (ids: RecordId[]) => Promise<T[]>): Promise<T[] | undefined> {
    if (this.busy || this.writing || !q.length || q.length > 4096 || !Number.isSafeInteger(limit) || limit < 1 || limit > 200) return;
    const norm = magnitude(q);
    if (!norm) return;
    const { cutoff, ...filters } = vars;
    const since = cutoff === undefined ? -Infinity : Date.parse(String(cutoff));
    if (Number.isNaN(since)) return;
    const key = JSON.stringify([where, filters, q.length]);
    const version = this.#revision;
    this.busy = true;
    try {
      const p = this.#partitions.get(key);
      if (!p || since < p.cutoff) {
        if (p) this.discard(p);
        this.#partitions.set(key, { key, cutoff: since, userId: String(vars.userId),
          pending: new Set(), entries: new Map(), vectorBytes: q.length * 8, seeded: false });
        this.trim();
        return;
      }
      this.#partitions.delete(key);
      this.#partitions.set(key, p);
      if (!p.seeded || p.pending.size) {
        await this.populate(db, p, where, vars, q.length, since, version);
        if (version !== this.#revision || !p.seeded || p.pending.size) return;
      }
      if (!p.entries.size) return;
      // A wider window must reseed any rows pruned during this lookup.
      p.cutoff = since;
      const cutoffNs = cutoff === undefined ? undefined : BigInt(since) * 1_000_000n;
      const winners = nearest(p.entries, q, norm, limit, cutoffNs, id => this.release(p, id));
      if (!winners?.length) return;
      const rows = await hydrate(winners);
      if (version !== this.#revision) return;
      // The database still verifies membership. Recheck just these IDs next time.
      if (rows.length !== winners.length) {
        for (const { id } of winners) {
          const name = String(id);
          this.release(p, name);
          p.pending.add(name);
        }
        this.trim();
        return;
      }
      return rows;
    } catch {
      this.clear();
      return;
    } finally { this.busy = false; }
  }
}
