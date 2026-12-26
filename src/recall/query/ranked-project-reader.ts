import { cosineForQuery } from "../../storage/surreal/compact-write-index.js";
import { RecordId } from "surrealdb";
import type { RankedProjectReader } from "../../app/project-context.js";
import { scoreExactQaCandidate } from "../../domain/memory/exact-qa.js";
import { BM25_B, BM25_K1, PRIMARY_MEMORY_TABLE as table } from "../../domain/memory/types.js";
import type { SurrealClient } from "../../storage/surreal/surreal-client.js";
import {
  entityMentionCandidates, RECENCY_WINDOW_HOURS, rrfFuse, significantQueryTokens, tokenizeText,
} from "./memory-query.js";

// One storage predicate for the shared vector/lexical/time scan, graph targets
// and final content read. The writer client isn't the grant recipient. No path
// aliases, legacy table, protected (even malformed lineage) or session rows.
const eligible = `user_id == $userId AND payload.userId == $userId AND project_key == $project
  AND (provenance.derivation.projectKey IS NONE OR provenance.derivation.projectKey == $project)
  AND (payload.provenance.derivation.projectKey IS NONE OR payload.provenance.derivation.projectKey == $project)
  AND active == true AND payload.active == true
  AND (archived IS NONE OR archived == false) AND (payload.archived IS NONE OR payload.archived == false)
  AND invalid_at IS NONE AND payload.invalidAt IS NONE
  AND superseded_by IS NONE AND payload.supersededById IS NONE
  AND (payload.isStale IS NONE OR payload.isStale == false)
  AND (source_turn_link_state IS NONE OR source_turn_link_state != 'revoked')
  AND scope == 'user' AND payload.scope == 'user'
  AND processing_lineage IS NONE AND payload.processing_lineage IS NONE AND payload.source == 'memory-hybrid'`;

type DerivedEdgeRow = { id: string; outId: string; supported: boolean };

/**
 * Finds candidate IDs in `ids` whose `derived_from` chains have zero surviving
 * eligible supporters (transitively up to 8 hops, cycle-safe). Returns only
 * authorized candidate IDs; never exposes foreign or ineligible target IDs.
 */
async function findUnsupportedDerivedIds(
  db: Pick<SurrealClient, "query">,
  vars: { userId: string; project: string },
  ids: readonly string[],
): Promise<Set<string>> {
  if (!ids.length) return new Set();
  const excluded = new Set<string>();
  const edgesByIn = new Map<string, Array<{ outId: string; supported: boolean }>>();
  let frontier = [...new Set(ids)];
  const queried = new Set<string>();
  for (let hop = 0; hop < 8 && frontier.length > 0; hop++) {
    const batch = frontier.filter(id => !queried.has(id));
    if (!batch.length) break;
    for (const id of batch) queried.add(id);
    let rows: DerivedEdgeRow[] = [];
    try {
      [rows] = await db.query<DerivedEdgeRow>(`SELECT record::id(in) AS id,
        IF out IN (SELECT VALUE id FROM ${table} WHERE ${eligible}) THEN record::id(out) ELSE NONE END AS outId,
        (out IN (SELECT VALUE id FROM ${table} WHERE ${eligible})) AS supported
        FROM semiote_relations WHERE kind == 'derived_from' AND user_id == $userId AND in IN $batchIds`,
        { ...vars, batchIds: batch.map(id => new RecordId(table, id)) });
    } catch (err: unknown) {
      if (String(err).includes("does not exist")) return excluded;
      throw err;
    }
    const nextFrontier: string[] = [];
    for (const row of rows ?? []) {
      if (typeof row?.id !== "string") continue;
      const list = edgesByIn.get(row.id) ?? [];
      const outId = typeof row.outId === "string" ? row.outId : "";
      list.push({ outId, supported: row.supported === true && outId.length > 0 });
      edgesByIn.set(row.id, list);
      if (row.supported === true && outId && !queried.has(outId)) {
        nextFrontier.push(outId);
      }
    }
    frontier = nextFrontier;
  }
  const hasLiveSupport = (id: string, visiting = new Set<string>()): boolean => {
    const edges = edgesByIn.get(id);
    if (!edges || !edges.length) return true;
    if (visiting.has(id)) return false;
    visiting.add(id);
    return edges.some(edge => edge.supported && hasLiveSupport(edge.outId, new Set(visiting)));
  };
  for (const id of ids) {
    if (!hasLiveSupport(id)) excluded.add(id);
  }
  return excluded;
}

type Doc = { id: string; similarity?: number; created_at: unknown; recent: boolean; terms: string[]; norm?: string };
type Edge = { id: string; entity: string; name: string; aliases?: string[]; confidence: number };
type Fact = Parameters<typeof scoreExactQaCandidate>[1] & { id: string; text: string };
type Scored = { id: string; score: number };
const byId = (a: string, b: string) => a < b ? -1 : a > b ? 1 : 0;
const best = (a: Scored, b: Scored) => b.score - a.score || byId(a.id, b.id);
function rank(rows: Scored[], limit: number) {
  return rows.sort(best).slice(0, limit).map((row, i) => ({ ...row, rank: i + 1 }));
}

// search::score uses whole-index statistics, so even filtered matches can
// reorder when another tenant writes. Use mem_analyzer and SurrealDB 3.1.4's
// idx/ft/fulltext.rs compute_bm25_score on only the authorized corpus.
function lexical(docs: Doc[], terms: string[], tokens: string[], limit: number) {
  const avg = docs.reduce((sum, d) => sum + d.terms.length, 0) / docs.length;
  const scores = new Map<string, number>();
  for (const term of new Set(terms)) {
    const matches = docs.filter(d => d.terms.includes(term));
    const df = matches.length;
    const idf = Math.max(0, Math.log((docs.length - df + 0.5) / (df + 0.5)));
    for (const doc of matches) {
      const tf = 1 + Math.log(doc.terms.filter(t => t === term).length);
      const norm = 1 - BM25_B + BM25_B / avg * doc.terms.length;
      const score = idf * (BM25_K1 + 1) * tf / (tf + BM25_K1 * norm);
      scores.set(doc.id, (scores.get(doc.id) ?? 0) + score);
    }
  }
  const source = scores.size ? "native" as const : "fallback" as const;
  if (!scores.size && tokens.length) {
    for (const doc of docs) {
      const words = tokenizeText(doc.norm ?? "");
      const count = tokens.filter(t => words.includes(t)).length;
      if (count) scores.set(doc.id, count / tokens.length);
    }
  }
  return rank(Array.from(scores, ([id, score]) => ({ id, score })), limit).map(row => ({ ...row, source }));
}

// Use the hybrid leg's per-mention and per-entity bounds only after
// excluding foreign edges and targets, in stable entity and target order.
function graph(edges: Edge[], mentions: string[], limit: number) {
  const scores = new Map<string, number>();
  for (const mention of mentions) {
    const matches = edges.filter(e => e.name === mention || e.aliases?.includes(mention))
      .sort((a, b) => Number(b.name === mention) - Number(a.name === mention)
        || byId(a.entity, b.entity) || byId(a.id, b.id));
    const seen = new Map<string, Set<string>>();
    for (const edge of matches) {
      const linked = seen.get(edge.entity) ?? new Set<string>();
      seen.set(edge.entity, linked);
      if (seen.size > 6) break;
      if (linked.size >= 25 || linked.has(edge.id)) continue;
      linked.add(edge.id);
      const boost = Math.max(0.1, edge.confidence ?? 0.5);
      scores.set(edge.id, (scores.get(edge.id) ?? 0) + boost);
    }
  }
  return rank(Array.from(scores, ([id, score]) => ({ id, score })), Math.min(limit, 50))
    .map(row => ({ ...row, matchedEntities: [], linkedMemoryIds: [] }));
}

/** Inject only at the server's withContext boundary, with its query embedder. */
export function createRankedProjectReader(
  db: Pick<SurrealClient, "query" | "writeIndex" | "vectorRows" | "work"> | Pick<SurrealClient, "query"> & { writeIndex?: never },
  embed: (task: string) => Promise<number[]>,
): RankedProjectReader {
  return async ({ scope: { userId, project }, task, limit }) => {
    const sourceType = table;
    if (sourceType !== "semiote") throw Error("Unsupported context table");
    if (!Number.isSafeInteger(limit) || limit < 1 || limit > 50) throw Error("Invalid project limit");
    const vars = { userId, project };
    const vector = await embed(task);
    if (!vector.length || !vector.every(Number.isFinite) || !vector.some(Boolean)) throw Error("Invalid query vector");
    const tokens = significantQueryTokens(task);
    const mentions = entityMentionCandidates(task).map(c => c.normalized);
    // Exact cosine avoids the global ANN candidate cut. Don't cap any leg
    // before applying eligibility and the same lexical ID tie-break as fit().
    const sql = `SELECT record::id(id) AS id,
      ${db.writeIndex ? "embedding" : "IF embedding IS NOT NONE THEN vector::similarity::cosine(embedding, $vector) END AS similarity"},
      created_at, (created_at > <datetime>$cutoff) AS recent, text_norm AS norm,
      search::analyze('mem_analyzer', text_norm ?? '') AS terms
      FROM ${table} WHERE ${eligible} ORDER BY created_at DESC, id ASC`;
    const params = {
      ...vars, vector, cutoff: new Date(Date.now() - RECENCY_WINDOW_HOURS * 3600000).toISOString(),
    };
    // Retain the complete ranking metadata, but release each vector after scoring.
    const stream = async (client: Pick<SurrealClient, "vectorRows">) => {
      const cosine = cosineForQuery(vector);
      const docs: Doc[] = [];
      for await (const doc of client.vectorRows<Doc & { embedding?: ArrayBuffer }>(sql, params)) {
        if (doc.embedding != null) doc.similarity = cosine(doc.embedding);
        doc.embedding = undefined;
        docs.push(doc);
      }
      return docs;
    };
    const documents = db.writeIndex
      ? await (db.work ? db.work.statement(() => stream(db)) : stream(db))
      : (await db.query<Doc>(sql, params))[0];
    const [terms] = await db.query<string>("RETURN search::analyze('mem_analyzer', $text)", { text: tokens.join(" ") });
    const [links] = await db.query<Edge>(`SELECT record::id(out) AS id, record::id(in) AS entity,
      in.nameNorm AS name, in.aliasesNorm AS aliases, in.confidence AS confidence FROM entity_edges
      WHERE kind == 'mentioned_in' AND scope == 'user' AND sourceProject == $project
      AND in IN (SELECT VALUE id FROM entities WHERE userId == $userId AND scope == 'user'
        AND sourceProject == $project AND (nameNorm IN $mentions OR aliasesNorm CONTAINSANY $mentions))
      AND out IN (SELECT VALUE id FROM ${table} WHERE ${eligible})`, { ...vars, mentions });
    if (!Array.isArray(terms) || !Array.isArray(links)) throw Error("Missing project ranks");
    for (const doc of documents) {
      if (typeof doc.id !== "string" || !/^[A-Za-z0-9_-]{1,256}$/.test(doc.id) ||
          (doc.similarity !== undefined && !Number.isFinite(doc.similarity))) throw Error("Invalid project candidate");
    }
    const window = limit * 3;
    const pool = new Map(documents.map(doc => [doc.id, doc]));
    for (const excludedId of await findUnsupportedDerivedIds(db, vars, [...pool.keys()])) {
      pool.delete(excludedId);
    }
    if (!pool.size) return { hits: [], hasMore: false };
    // Refill/recompute ranks if a candidate changed classification. Bound
    // retries under continuous churn; never serve a stale hydration.
    for (let attempt = 0; attempt < 3; attempt++) {
      const docs = [...pool.values()];
      const fused = rrfFuse(
        rank(docs.flatMap(d => d.similarity === undefined ? [] : [{ id: d.id, score: d.similarity }]), window),
        lexical(docs, terms, tokens, window),
        docs.filter(d => d.recent).slice(0, window)
          .map((d, i) => ({ id: d.id, rank: i + 1, createdAt: String(d.created_at) })),
        graph(links.filter(edge => pool.has(edge.id)), mentions, window),
      ).map(row => ({ id: String(row.id), score: row.score })).sort(best).slice(0, window);
      if (!fused.length) return { hits: [], hasMore: false };
      const ids = fused.map(row => new RecordId(table, row.id));
      const [facts] = await db.query<Fact>(`SELECT record::id(id) AS id, (payload.l2 ?? payload.data) AS text,
        payload.l0 AS l0, payload.l1 AS l1, payload.raw_source_text AS raw_source_text,
        payload.rawSpan AS rawSpan, payload.rawSpans AS rawSpans, payload.atomicFact AS atomicFact,
        payload.atomicClaims AS atomicClaims FROM $ids WHERE ${eligible}`, { ...vars, ids });
      const revokedInFlight = await findUnsupportedDerivedIds(db, vars, facts.map(fact => fact.id));
      const current = new Map(facts.filter(fact => !revokedInFlight.has(fact.id)).map(fact => [fact.id, fact]));
      if (fused.some(row => !current.has(row.id))) {
        // A single revocation may cover many pages. Recheck the whole
        // remaining pool, not just this window, without adding new IDs.
        const [live] = await db.query<string>(`SELECT VALUE record::id(id) FROM ${table} WHERE ${eligible}`, vars);
        const survivors = new Set(live);
        for (const id of pool.keys()) if (!survivors.has(id)) pool.delete(id);
        for (const row of fused) if (!current.has(row.id)) pool.delete(row.id);
        continue;
      }
      const hits = fused.map(({ id, score }) => {
        const fact = current.get(id)!;
        if (typeof fact.text !== "string" || !fact.text.trim()) throw Error("Invalid project fact");
        return { ...vars, id, text: fact.text, scope: "user", active: true, sourceType,
          score: score + scoreExactQaCandidate(task, fact) * 0.05 } as const;
      }).sort(best);
      return { hits: hits.slice(0, limit), hasMore: hits.length > limit };
    }
    throw Error("Unstable project candidates");
  };
}
