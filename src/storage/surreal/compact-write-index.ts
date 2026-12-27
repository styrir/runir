import { type DateTime, RecordId } from "surrealdb";
import { vectorView } from "./binary-embedding.js";
import type { SurrealClient } from "./surreal-client.js";

// Only fixed statements with a known write set opt in. Unknown effects
// (including arbitrary transactions) still invalidate before dispatch.
export type IndexEffect = "unrelated" | { semiote: string | readonly string[] }
  | { removed: string; userId: string };

type Entry = { id: RecordId; vector: Float64Array; norm: number; refs: number; latestNs?: bigint };
// Count vector storage once across partitions. Charge each membership for
// map/ID overhead and reserve space for incoming rows.
const batchSize = 256;
// Far above the rounding gap between a local and an SQL Float64 cosine.
const tieMargin = 1e-8;
// Local screening needs both norms below this. SQL's dot product multiplies
// integer components as 64-bit integers, which wrap for large ones.
const screenBound = 2 ** 26;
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

// A search retries the index this often after writes invalidate its read,
// waiting this long at most for the active ones. Then it reads the database.
const indexRetries = 3;
const settleMs = 100;

// A running refresh. `retry` tells its waiters whether it is worth loading again.
type Flight = { key: string; done: Promise<boolean>; resolve: (retry: boolean) => void };

// Why a lookup returned nothing, when that changes what the search does next.
type Miss = { invalidated?: boolean; tie?: boolean };

type Vector = number[] | Float64Array;
type Row = [RecordId, ArrayBuffer, DateTime | undefined, DateTime | undefined];

function magnitude(values: Vector) {
  let squared = 0;
  for (let i = 0; i < values.length; i++) squared += values[i] * values[i];
  return Math.sqrt(squared);
}

function dotProduct(vector: Vector, q: number[]) {
  let dot = 0;
  // Preserve addition order, including the tail of non-multiple dimensions.
  let j = 0;
  for (; j + 3 < q.length; j += 4) {
    dot += vector[j] * q[j];
    dot += vector[j + 1] * q[j + 1];
    dot += vector[j + 2] * q[j + 2];
    dot += vector[j + 3] * q[j + 3];
  }
  for (; j < q.length; j++) dot += vector[j] * q[j];
  return dot;
}

export function cosineForQuery(q: number[]) {
  const norm = magnitude(q);
  return (bytes: ArrayBuffer) => {
    const v = vectorView(bytes);
    if (v.length !== q.length) throw Error("embedding_dimension_mismatch");
    let dot = 0, squared = 0;
    for (let i = 0; i < v.length; i++) {
      squared += v[i] * v[i];
      dot += v[i] * q[i];
    }
    return dot / (Math.sqrt(squared) * norm);
  };
}

type Best = { id: RecordId; score: number }[];
function consider(best: Best, limit: number, id: RecordId, score: number) {
  if (best.length > limit && score <= best[limit].score) return;
  let pos = best.length;
  while (pos && best[pos - 1].score < score) pos--;
  best.splice(pos, 0, { id, score });
  if (best.length > limit + 1) best.pop();
}

// Scores of the rows an active write left alone, and the IDs it will refresh.
// Belongs to one request and holds no vectors.
type Early = { p: Partition; added: string[]; best: Best };

/** Owner-local LRU. Reserve room for pending vectors before loading them. */
export class CompactWriteIndex {
  #partitions = new Map<string, Partition>();
  // Membership is private to the SQL predicate. Only the immutable vector
  // for an authorized semiote ID is shared across recall and write windows.
  #vectors = new Map<string, Entry>();
  #vectorBytes = 0;
  #revision = 0;
  // Scopes that overflowed the budget at this revision, with the window start of
  // the latest load that did. Lookups reaching at least that far back skip the
  // index; SQL still answers.
  #oversized = new Map<string, number>();
  #reader?: Promise<void>;
  #idle?: () => void;
  // Set by a fenced reader that can use the time until its writers settle.
  #queued?: () => void;
  private writing = 0;
  #writes = new Set<Promise<unknown>>();
  // One refresh at a time keeps the byte reservation exact.
  #flight?: Flight;
  // The latest warm lookup, and the wait shared by those arriving behind it.
  #running?: Promise<unknown>;
  #after?: Promise<void>;

  constructor(private readonly budget = 64 * 1024 * 1024) {}

  private advance() {
    this.#revision++;
    this.#oversized.clear();
  }

  private overflowed(p: Partition, version: number) {
    // The hint takes the place of the partition about to be discarded.
    if (version !== this.#revision || this.#partitions.get(p.key) !== p) return;
    if (this.#oversized.size >= 64) this.#oversized.delete(this.#oversized.keys().next().value!);
    this.#oversized.set(p.key, p.cutoff);
  }

  private partition(where: string, vars: Record<string, unknown>, dimension: number) {
    const { cutoff, ...filters } = vars;
    return {
      key: JSON.stringify([where, filters, dimension]),
      since: cutoff === undefined ? -Infinity : Date.parse(String(cutoff)),
    };
  }

  // Never hold writers for a cold load (including an earlier cutoff) or for
  // more than one refresh page.
  private warm(key: string, since: number) {
    const p = this.#partitions.get(key);
    return !!p?.seeded && p.pending.size <= batchSize && since >= p.cutoff;
  }

  // A write makes a running database reduction repeat. Once writes have
  // settled, the warm index can answer that repeat instead.
  superseded(where: string, vars: Record<string, unknown>, dimension: number) {
    const version = this.#revision;
    const { key, since } = this.partition(where, vars, dimension);
    return () => version !== this.#revision && !this.writing && this.warm(key, since);
  }

  // Delays only this reader, and only while the index can still answer. The
  // timer keeps a writer that depends on this reader from deadlocking it.
  async settle(where: string, vars: Record<string, unknown>, dimension: number) {
    const { key, since } = this.partition(where, vars, dimension);
    if (!this.writing || !this.warm(key, since)) return;
    let timer: NodeJS.Timeout | undefined;
    await Promise.race([Promise.allSettled(this.#writes),
      new Promise(resolve => { timer = setTimeout(resolve, settleMs); })]);
    clearTimeout(timer);
  }

  private async lead<T>(result: Promise<T>) {
    this.#running = result;
    try { return await result; }
    finally { if (this.#running === result) this.#running = undefined; }
  }

  // Wait for a running lookup, then once for the writes active at that moment.
  // A newer write is not waited on: it may itself finish after these reads.
  private async follow(ahead: Promise<unknown>) {
    try {
      await Promise.allSettled([ahead]);
      await Promise.allSettled(this.#writes);
    } finally { this.#after = undefined; }
  }

  // Nothing left to load, so a lookup can score without waiting.
  private current(key: string, since: number) {
    const p = this.#partitions.get(key);
    return this.#flight?.key !== key && !!p?.seeded && !p.pending.size && since >= p.cutoff;
  }

  private open(key: string) {
    let resolve!: Flight["resolve"];
    const done = new Promise<boolean>(settle => { resolve = settle; });
    return this.#flight = { key, done, resolve };
  }

  private land(flight: Flight | undefined, retry: boolean) {
    if (!flight || this.#flight !== flight) return;
    this.#flight = undefined;
    flight.resolve(retry);
  }

  private touch(p: Partition) {
    this.#partitions.delete(p.key);
    this.#partitions.set(p.key, p);
  }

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
    // A late reader must not drop the partition that replaced its own.
    if (this.#partitions.get(p.key) === p) this.#partitions.delete(p.key);
    for (const id of p.entries.keys()) this.release(p, id);
    p.pending.clear();
  }

  clear() {
    this.advance();
    for (const p of this.#partitions.values()) this.discard(p);
  }

  private trim(reserve = 0) {
    let bytes = 0, count = 0;
    for (const p of this.#partitions.values()) {
      const size = p.entries.size + p.pending.size;
      count += size;
      bytes += cost(p);
    }
    if (this.#oversized.size) {
      let hints = 0;
      for (const key of this.#oversized.keys()) hints += 1024 + key.length * 2;
      if (bytes + this.#vectorBytes + reserve + hints > this.budget) this.#oversized.clear();
    }
    for (const p of this.#partitions.values()) {
      if (bytes + this.#vectorBytes + reserve <= this.budget && count <= 65536 && this.#partitions.size <= 64) break;
      const size = p.entries.size + p.pending.size;
      bytes -= cost(p);
      count -= size;
      this.discard(p);
    }
  }

  async statement<T>(effect: IndexEffect | undefined, run: () => Promise<T>): Promise<T> {
    if (effect === "unrelated") return run();
    while (this.#reader) {
      this.#queued?.();
      await this.#reader;
    }
    // Never infer commit order between overlapping writers. During a write,
    // lookups use the database. A read already in flight must retry there.
    if (!effect) this.clear();
    else {
      this.advance();
      const remove = "removed" in effect;
      const changed = remove ? effect.removed : effect.semiote;
      const ids = typeof changed === "string" ? [changed] : changed;
      for (const p of this.#partitions.values()) {
        if (!p.seeded) { this.discard(p); continue; }
        if (remove && p.userId !== effect.userId) continue;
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
    const write = (async () => run())();
    this.#writes.add(write);
    try { return await write; }
    catch (error) { this.clear(); throw error; }
    finally {
      this.#writes.delete(write);
      this.advance();
      if (--this.writing === 0) this.#idle?.();
    }
  }

  async consistent<T>(read: () => Promise<T>): Promise<T> {
    for (let attempt = 0; attempt < 2; attempt++) {
      const version = this.#revision;
      const result = await read();
      if (version === this.#revision) return result;
    }
    return this.fenced(read);
  }

  // Let active writers settle and hold new ones back for one read. `overlap`
  // runs at most once, only if a writer queues while others are still active.
  private async fenced<T>(read: () => Promise<T>, overlap?: () => void): Promise<T> {
    // A continuous capture burst must not starve a multi-batch read.
    // ponytail: fence mutations on this owner for one reduction only.
    // A database snapshot could remove this wait for very large scopes.
    while (this.#reader) await this.#reader;
    let release!: () => void;
    this.#reader = new Promise(resolve => { release = resolve; });
    let immediate: NodeJS.Immediate | undefined;
    // Yield first, so the active write's own work is not delayed.
    if (overlap) this.#queued = () => {
      this.#queued = undefined;
      immediate = setImmediate(() => { if (this.writing) overlap(); });
    };
    try {
      if (this.writing) await new Promise<void>(resolve => { this.#idle = resolve; });
      return await read();
    } finally {
      clearImmediate(immediate);
      this.#queued = undefined;
      this.#idle = undefined;
      this.#reader = undefined;
      release();
    }
  }

  // Publish only after the stream ends successfully. A failed or interrupted
  // stream can yield valid-looking rows before its terminal error.
  private async load(db: SurrealClient, p: Partition, where: string, vars: Record<string, unknown>,
    q: number[], norm: number, limit: number, version: number) {
    const capacity = Math.min(65536, Math.floor((this.budget - cost(p)) / (p.vectorBytes + memberBytes)));
    const best: Best = [];
    const rows = db.vectorRows<Row>(`SELECT VALUE [id, embedding, created_at, updated_at]
      FROM semiote ${where} LIMIT ${capacity + 1};`, vars);
    for await (const [id, bytes, created, updated] of rows) {
      if (p.entries.size >= capacity) { this.overflowed(p, version); return; }
      if (version !== this.#revision || db.work?.accepting === false ||
          typeof id.id !== "string" || id.id.length > 128 || p.entries.has(id.id)) return;
      if (p.entries.size % batchSize === 0) {
        this.trim(Math.min(batchSize, capacity - p.entries.size) * (memberBytes + p.vectorBytes));
        if (!this.#partitions.has(p.key)) return;
      }
      const vector = vectorView(bytes);
      if (vector.length !== q.length) return;
      let squared = 0, dot = 0;
      for (let j = 0; j < q.length; j++) {
        const value = vector[j];
        squared += value * value;
        dot += value * q[j];
      }
      const length = Math.sqrt(squared);
      if (!(length >= 1e-12 && length <= 1e12)) return;
      if (!this.add(p, id, vector, length, created, updated)) return;
      consider(best, limit, id, dot / (norm * length));
    }
    if (version !== this.#revision || db.work?.accepting === false) return;
    p.seeded = true;
    return best;
  }

  private add(p: Partition, id: RecordId, vector: Float64Array, norm: number, created?: DateTime, updated?: DateTime) {
    const a = created?.nanoseconds, b = updated?.nanoseconds;
    const latestNs = a === undefined || (b !== undefined && b > a) ? b : a;
    if (p.cutoff !== -Infinity && typeof latestNs !== "bigint") return false;
    let entry = this.#vectors.get(String(id.id));
    if (!entry) {
      entry = { id, vector, norm, latestNs, refs: 0 };
      this.#vectorBytes += vector.byteLength;
      this.#vectors.set(String(id.id), entry);
    }
    entry.refs++;
    p.entries.set(String(id.id), entry);
    return true;
  }

  // Write windows can reuse resident history, but only SQL grants membership.
  private async refresh(db: SurrealClient, p: Partition, where: string, vars: Record<string, unknown>,
    dimension: number, version: number) {
    if (!p.seeded) {
      const capacity = Math.min(65536, Math.floor((this.budget - cost(p)) / (p.vectorBytes + memberBytes)));
      const [rows] = await db.query<{ id: RecordId }>(
        `SELECT id FROM semiote ${where} LIMIT ${capacity + 1};`, vars, "unrelated");
      if (rows.length > capacity) this.overflowed(p, version);
      if (version !== this.#revision || rows.length > capacity) return false;
      for (const { id } of rows) {
        if (typeof id.id !== "string" || id.id.length > 128) return false;
        const entry = this.#vectors.get(id.id);
        if (!entry) p.pending.add(id.id);
        else {
          if (entry.vector.length !== dimension || (vars.cutoff !== undefined && entry.latestNs === undefined)) return false;
          entry.refs++;
          p.entries.set(id.id, entry);
        }
      }
      p.seeded = true;
      this.trim();
    }
    while (p.pending.size) {
      const ids: RecordId[] = [];
      for (const id of p.pending) {
        ids.push(new RecordId("semiote", id));
        if (ids.length === batchSize) break;
      }
      const [rows] = await db.query<{id: RecordId; embedding: ArrayBuffer; created_at?: DateTime; updated_at?: DateTime}>(
        `SELECT id, embedding, created_at, updated_at FROM $ids ${where};`, { ...vars, ids }, "unrelated");
      if (version !== this.#revision || db.work?.accepting === false) return false;
      for (const { id, embedding, created_at, updated_at } of rows) {
        const vector = vectorView(embedding);
        const length = magnitude(vector);
        if (typeof id.id !== "string" || !p.pending.has(id.id) || vector.length !== dimension ||
            !(length >= 1e-12 && length <= 1e12) || !this.add(p, id, vector, length, created_at, updated_at)) return false;
      }
      for (const id of ids) p.pending.delete(String(id.id));
      this.trim();
    }
    return this.#partitions.has(p.key);
  }

  async lookup<T>(db: SurrealClient, where: string, vars: Record<string, unknown>, q: number[],
    limit: number, hydrate: (ids: RecordId[], vectors: Float64Array[]) => Promise<T[]>,
    mayFence = true, miss: Miss = {}): Promise<T[] | undefined> {
    if (!q.length || q.length > 4096 || !Number.isSafeInteger(limit) || limit < 1 || limit > 200) return;
    const norm = magnitude(q);
    if (!(norm >= 1e-12 && norm <= 1e12)) return;
    const { key, since } = this.partition(where, vars, q.length);
    if (Number.isNaN(since)) return;
    const oversized = this.#oversized.get(key);
    if (oversized !== undefined && since <= oversized) return;
    const run = (early?: Early) =>
      this.shortlist(db, where, vars, q, norm, key, since, limit, hydrate, miss, early);
    // While a write is active or held back, a warm lookup behind a running one
    // waits for it instead of scanning. All such waiters resume together and
    // none holds a writer back. A newer write sends them to the database
    // reduction. Without writes, warm lookups run side by side.
    if ((this.writing || this.#reader) && (this.#after || this.#running) && this.warm(key, since)) {
      await (this.#after ??= this.follow(this.#running!));
      if (!this.warm(key, since)) return;
      if (!this.writing) return run();
      miss.invalidated = true;
      return;
    }
    // Background writes must not push a warm session novelty or write-similarity
    // lookup onto the full reduction.
    const fence = mayFence && this.writing > 0 && !this.#flight && !this.#reader &&
      (vars.sessionKey !== undefined || vars.cutoff !== undefined) && this.warm(key, since);
    // Decide before running: a refresh marks itself in flight at once.
    const leads = (fence || !this.writing) && this.warm(key, since);
    // Writers stay held, so never wait here on another scope's refresh.
    let early: Early | undefined;
    const result = fence ? this.fenced(async () =>
      this.warm(key, since) && (!this.#flight || this.current(key, since)) ? run(early) : undefined,
    // The active write already released the rows it changes and queued their
    // IDs, so the rows still resident can be scored while it runs.
    () => {
      if (!this.warm(key, since)) return;
      const p = this.#partitions.get(key)!;
      try {
        early = { p, added: [...p.pending],
          best: this.score(p, q, norm, since, vars.cutoff !== undefined, limit) };
      } catch { this.clear(); }
    }) : run();
    return leads ? this.lead(result) : result;
  }

  private rate(p: Partition, row: Entry, q: number[], norm: number, cutoffNs: bigint | undefined,
    limit: number, best: Best) {
    if (cutoffNs !== undefined && row.latestNs !== undefined && row.latestNs <= cutoffNs) {
      this.release(p, String(row.id.id));
    } else consider(best, limit, row.id, dotProduct(row.vector, q) / (norm * row.norm));
  }

  // Synchronous, so it sees one state of the partition. Early scores still hold
  // if every winner is still a member; then only the refreshed rows are added.
  private score(p: Partition, q: number[], norm: number, since: number, expires: boolean, limit: number,
    early?: Early) {
    p.cutoff = since;
    const cutoffNs = expires ? BigInt(since) * 1_000_000n : undefined;
    if (early?.p === p && early.best.every(x => p.entries.has(String(x.id.id)))) {
      const best = [...early.best];
      for (const id of early.added) {
        const row = p.entries.get(id);
        if (row) this.rate(p, row, q, norm, cutoffNs, limit, best);
      }
      return best;
    }
    const best: Best = [];
    for (const row of p.entries.values()) this.rate(p, row, q, norm, cutoffNs, limit, best);
    return best;
  }

  // A write that lands mid-load leaves a seeded partition correct: statement()
  // already queued the changed rows. Dropping it would force a full scan.
  private abandon(p: Partition, version: number) {
    if (version === this.#revision || !p.seeded) this.discard(p);
  }

  // Inputs are already validated by lookup, the single public entry.
  private async shortlist<T>(db: SurrealClient, where: string, vars: Record<string, unknown>, q: number[],
    norm: number, key: string, since: number, limit: number,
    hydrate: (ids: RecordId[], vectors: Float64Array[]) => Promise<T[]>,
    miss: Miss, early?: Early): Promise<T[] | undefined> {
    const entered = this.#revision;
    let flight: Flight | undefined, version = -1, built = false, failed = false, waited = false;
    try {
      // Lookups needing the same rows share one refresh. Others wait their turn.
      while (this.#flight && !this.current(key, since)) {
        const other = this.#flight;
        waited = true;
        // The index could not hold those rows, so do not load them again.
        if (!await other.done && other.key === key) return;
      }
      // A writer already active at entry is an ordinary miss, not an invalidation.
      if (this.writing) {
        miss.invalidated = waited && entered !== this.#revision;
        return;
      }
      version = this.#revision;
      let p = this.#partitions.get(key);
      let best: Best | undefined;
      if (this.current(key, since)) {
        // Reordering during another load could evict the partition loading.
        if (!this.#flight) this.touch(p!);
      } else {
        flight = this.open(key);
        if (p && since < p.cutoff) { this.discard(p); p = undefined; }
        p ??= { key, cutoff: since, userId: String(vars.userId),
          pending: new Set(), entries: new Map(), vectorBytes: q.length * 8, seeded: false };
        this.touch(p);
        this.trim();
        if (!this.#partitions.has(key)) return;
        p.cutoff = since;
        if (!p.seeded && !this.#vectors.size) {
          best = await this.load(db, p, where, vars, q, norm, limit, version);
          if (!best) { this.discard(p); return; }
        } else if (!await this.refresh(db, p, where, vars, q.length, version)) {
          this.abandon(p, version);
          return;
        }
        if (version !== this.#revision) return;
        built = true;
      }
      best ??= this.score(p!, q, norm, since, vars.cutoff !== undefined, limit, early);
      if (!best.length) return [];
      // Defer all close calls, including interior ties, to the database.
      if (best.some((x, i) => i > 0 && best![i - 1].score - x.score < tieMargin)) {
        miss.tie = true;
        return;
      }
      const ids = best.slice(0, limit).map(x => x.id);
      const hydrated = hydrate(ids, ids.map(id => p!.entries.get(String(id.id))!.vector));
      // Hydration has copied any vectors it needs, so waiters may now expire rows.
      this.land(flight, true);
      const rows = await hydrated;
      if (version !== this.#revision) return;
      if (rows.length === ids.length) return rows;
      this.discard(p!);
    } catch {
      failed = true;
      this.clear();
    } finally {
      const invalidated = !failed && version >= 0 && version !== this.#revision;
      if (invalidated) miss.invalidated = true;
      this.land(flight, built || invalidated);
    }
  }
}

type Match = { id: RecordId; sim: number };

// Stops a database reduction whose result a settled write already discarded.
const superseded = Symbol("superseded");

// Only fixed projections and predicates from the storage readers are used
// here. Each request owns its candidate vectors, including during fallback.
export async function binarySearch<T extends Match = Match>(
  db: SurrealClient, where: string, vars: Record<string, unknown>, q: number[], limit: number,
  fields = "", cache = true,
): Promise<T[]> {
  const recall = !fields;
  const rank = async (ids: RecordId[], vectors: Float64Array[], fallback: boolean) => {
    if (recall && !fallback) {
      const [valid] = await db.query<{ id: RecordId }>(`SELECT id FROM $compactIds ${where};`,
        { ...vars, compactIds: ids }, "unrelated");
      const allowed = new Set(valid.map(row => String(row.id)));
      return ids.filter(id => allowed.has(String(id))).map(id => ({ id })) as T[];
    }
    const pairs = ids.map((id, i) => [String(id.id), Array.from(vectors[i])] as const);
    const [rows] = await db.query<T>(
      `SELECT id, ${recall ? '(payload.l2 ?? payload.data ?? "") AS stable,' : fields + ","}
       vector::similarity::cosine($vectors[<string>record::id(id)], $qvec) AS sim
       FROM $compactIds ${where}
       ORDER BY sim DESC, ${recall ? "stable ASC," : ""} id ASC LIMIT $limit;`,
      { ...vars, compactIds: ids, vectors: Object.fromEntries(pairs), qvec: q, limit }, "unrelated");
    return rows;
  };
  const reduceAll = async (abandon?: () => boolean) => {

    // SQL cosine accepts numeric arrays only, and ranks every answer under the
    // original scope and ordering. Local Float64 scores only drop rows that at
    // least `limit` others beat by more than the tie margin.
    const candidates = new Map<string, { id: RecordId; vector: Float64Array; score: number }>();
    const norm = magnitude(q);
    const screen = q.length <= 4096 && norm >= 1e-12 && norm < screenBound &&
      Number.isSafeInteger(limit) && limit > 0;
    const leaders: Best = [];
    let floor = -Infinity;
    let winners: T[] = [];
    let seen = 0, unranked = false;
    const prune = () => {
      for (const [key, row] of candidates) if (row.score < floor) candidates.delete(key);
    };
    async function reduce() {
      const batch = [...candidates.values()];
      winners = await rank(batch.map(x => x.id), batch.map(x => x.vector), true);
      const keep = new Set(winners.map(x => String(x.id)));
      for (const id of candidates.keys()) if (!keep.has(id)) candidates.delete(id);
      unranked = false;
      if (abandon?.()) throw superseded;
    }
    for await (const [id, bytes] of db.vectorRows<[RecordId, ArrayBuffer]>(
      `SELECT VALUE [id, embedding] FROM semiote ${where};`, vars)) {
      if (++seen % batchSize === 0 && abandon?.()) throw superseded;
      const vector = vectorView(bytes);
      // A row that cannot be scored safely always goes to SQL.
      let score = Infinity;
      if (screen && vector.length === q.length) {
        const length = magnitude(vector);
        const local = dotProduct(vector, q) / (norm * length);
        if (length >= 1e-12 && length < screenBound && Number.isFinite(local)) {
          if (local < floor) continue;
          score = local;
          consider(leaders, limit - 1, id, score);
          if (leaders.length === limit) floor = leaders[limit - 1].score - tieMargin;
        }
      }
      candidates.set(String(id), { id, vector, score });
      unranked = true;
      if (candidates.size < limit + 64) continue;
      prune();
      // Still crowded by ties or unscored rows: compact them in SQL.
      if (candidates.size >= limit + 32) await reduce();
    }
    if (unranked) { prune(); await reduce(); }
    return winners;
  };
  const search = async () => {
    const index = db.writeIndex!;
    if (!cache) return index.consistent(() => reduceAll());
    // Only the first attempt may hold writers. A reduction whose result a
    // settled write discards is abandoned for another index attempt.
    for (let attempt = 0; ; attempt++) {
      const stale = index.superseded(where, vars, q.length);
      const miss: Miss = {};
      const result = await index.lookup(db, where, vars, q, limit,
        (ids, vectors) => rank(ids, vectors, false), attempt === 0, miss);
      if (result) return result;
      // No further index answer is wanted, so abandoning would only waste work.
      if (miss.tie || attempt === indexRetries) return index.consistent(() => reduceAll());
      if (miss.invalidated) {
        await index.settle(where, vars, q.length);
        if (stale()) continue;
      }
      try {
        return await index.consistent(() => reduceAll(index.superseded(where, vars, q.length)));
      } catch (error) {
        if (error !== superseded) throw error;
      }
    }
  };
  return db.work ? db.work.statement(search) : search();
}
