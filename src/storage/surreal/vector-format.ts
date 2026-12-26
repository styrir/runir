import { packEmbedding, vectorView } from "./binary-embedding.js";
import type { SurrealClient } from "./surreal-client.js";
import type { RecordId } from "surrealdb";

const formats = {
  arrays: "array<float>",
  binary: "bytes",
  converting: "array<float> | bytes",
};
export type VectorFormat = "arrays" | "binary";

export async function vectorFormat(db: SurrealClient) {
  const [[info]] = await db.query<{ fields: Record<string, string> }>("INFO FOR TABLE semiote;");
  const field = info?.fields.embedding;
  if (!field) return;
  for (const [name, type] of Object.entries(formats)) {
    if (field === `DEFINE FIELD embedding ON semiote TYPE none | ${type} PERMISSIONS FULL`) return name;
  }
  throw Error("unknown_embedding_schema");
}

// Offline, under the embedded owner's exclusive lock. The union is an
// interrupted-migration marker. Neither service version can serve it.
export async function convertVectors(db: SurrealClient, target: VectorFormat) {
  const prior = await vectorFormat(db);
  if (!prior) throw Error("missing_embedding_schema");
  const binary = target === "binary";
  const define = (type: string) => `DEFINE FIELD OVERWRITE embedding ON TABLE semiote TYPE option<${type}>;`;
  if (prior !== target) {
    await db.queryTransaction(`REMOVE INDEX IF EXISTS idx_semiote_embedding ON TABLE semiote;
      ${define(formats.converting)}`);
  }
  const pending = `embedding != NONE AND !type::is_${binary ? "bytes" : "array"}(embedding)`;
  let changed = 0;
  const rows: { id: RecordId; value: ArrayBuffer | number[] }[] = [];
  async function flush() {
    await db.queryTransaction(`FOR $row IN $rows {
      UPDATE ONLY $row.id SET embedding = $row.value;
      IF (SELECT VALUE embedding FROM ONLY $row.id) != $row.value { THROW "embedding_conversion_failed"; };
    };`, { rows });
    changed += rows.length;
    rows.length = 0;
  }
  // One snapshot avoids rescanning every converted prefix on large stores.
  // Never publish the binding until a fresh read confirms the entire table.
  if (prior !== target) {
    for await (const { id, embedding } of db.vectorRows<{ id: RecordId; embedding: unknown }>(
      `SELECT id, embedding FROM semiote WHERE ${pending};`, {})) {
      if (binary) {
        if (!Array.isArray(embedding)) throw Error("invalid_embedding");
        rows.push({ id, value: packEmbedding(embedding) });
      } else {
        const value = Array.from(vectorView(embedding));
        if (!value.every(Number.isFinite)) throw Error("invalid_embedding");
        rows.push({ id, value });
      }
      if (rows.length === 64) await flush();
    }
    if (rows.length) await flush();
  }
  const [remaining] = await db.query(`SELECT id FROM semiote WHERE ${pending} LIMIT 1;`);
  if (remaining.length) throw Error("embedding_schema_mismatch");
  if (prior !== target) await db.queryTransaction(define(formats[target]));
  if (await vectorFormat(db) !== target) throw Error("embedding_schema_mismatch");
  return changed;
}
