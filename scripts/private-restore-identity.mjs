// Internal only. The caller owns two distinct, quiescent, unrestricted private
// SDK handles, including their pin checks, namespace selection and lifetime.
// This module cannot open a store or discover a target from the environment.
class Refusal extends Error {}

function requireRead(ok, reason = "incomplete_read") {
  if (!ok) throw new Refusal(`restore_identity:${reason}`);
}

async function read(db, sql, bindings) {
  const results = await db.query(sql, bindings);
  requireRead(Array.isArray(results) && results.length === 1);
  return results[0];
}

// INFO requires literal identifiers. Never interpolate unchecked catalog text.
function identifier(name) {
  requireRead(typeof name === "string" && name.length > 0 && !/[`\\]/u.test(name));
  return `\`${name}\``;
}

// Hash inside 4.1.0: its sorted object keys give a stable encoding and typed
// CBOR preserves links, float vs integer and sub-millisecond dates that JS
// JSON or SDK conversion can collapse. crypto::sha256 takes a string.
function digestOf(expression) {
  return `crypto::sha256(encoding::base64::encode(encoding::cbor::encode(${expression})))`;
}

function isDigest(value) {
  return typeof value === "string" && /^[a-f0-9]{64}$/.test(value);
}

async function catalog(db, table) {
  // DDL replay increments this local counter. Compare the migration definitions
  // and guarantees as well as every field and index, excluding only the counter.
  const schema = table === undefined ? "INFO FOR DB" :
    `SELECT * OMIT migrations.generation FROM ONLY (INFO FOR TABLE ${identifier(table)})`;
  const inventory = table === undefined ? "tables" : "indexes";
  // Take names before the JS bridge: even a table named __proto__ must count.
  const info = await read(db, `RETURN {
    LET $schema = (${schema});
    LET $names = object::keys($schema.${inventory});
    RETURN { names: $names, size: array::len($names), digest: ${digestOf("$schema")} };
  };`);
  requireRead(isDigest(info?.digest) && Array.isArray(info.names) &&
    info.names.length === info.size && new Set(info.names).size === info.size);
  return info;
}

async function compareCatalog(original, restored, table) {
  const a = await catalog(original, table);
  const b = await catalog(restored, table);
  requireRead(a.digest === b.digest && a.size === b.size &&
    a.names.every((name, i) => name === b.names[i]), "schema_mismatch");
  return a.names;
}

async function count(db, table) {
  const rows = await read(db, "SELECT count() AS n FROM type::table($table) GROUP ALL;", { table });
  requireRead(Array.isArray(rows) && rows.length === 1 && Number.isSafeInteger(rows[0]?.n) && rows[0].n >= 0);
  return rows[0].n;
}

async function page(db, table, after, limit, expected) {
  // A forward, exclusive record-key range, not OFFSET or a full-table sort.
  // Keep the cursor opaque through JS, including composite and numeric IDs.
  const range = after ? "record::id(encoding::cbor::decode($after))>.." : "..";
  const rows = await read(db, `SELECT VALUE [type::is_record(id, $table),
    encoding::cbor::encode(id), ${digestOf("$this")}]
    FROM type::record($table, ${range}) LIMIT $limit;`, { table, after, limit });
  requireRead(Array.isArray(rows) && rows.length === expected);
  const keys = new Set(after ? [Buffer.from(after).toString("base64")] : []);
  for (const row of rows) {
    requireRead(Array.isArray(row) && row.length === 3 && row[0] === true &&
      row[1] instanceof ArrayBuffer && row[1].byteLength > 0 && isDigest(row[2]));
    const key = Buffer.from(row[1]).toString("base64");
    requireRead(!keys.has(key));
    keys.add(key);
  }
  return rows;
}

async function compareRows(original, restored, table, limit, signal) {
  const total = await count(original, table);
  requireRead(total === await count(restored, table), "count_mismatch");
  let after;
  for (let seen = 0; ; ) {
    // Expect exactly the counted rows and an empty final probe, even for
    // empty tables and exact page multiples. A short page isn't EOF proof.
    const expected = Math.min(total - seen, limit);
    signal?.throwIfAborted();
    // Only one page per handle. A fail-fast rejection would let the owner
    // close the peer while its native query is still in flight.
    const [left, right] = await Promise.allSettled([
      page(original, table, after, limit, expected),
      page(restored, table, after, limit, expected),
    ]);
    signal?.throwIfAborted();
    if (left.status === "rejected") throw left.reason;
    if (right.status === "rejected") throw right.reason;
    const a = left.value, b = right.value;
    if (expected === 0) return total;
    for (let i = 0; i < expected; i++) {
      requireRead(Buffer.from(a[i][1]).equals(Buffer.from(b[i][1])), "id_mismatch");
      requireRead(a[i][2] === b[i][2], "row_mismatch");
    }
    after = a.at(-1)[1];
    seen += expected;
  }
}

export async function verifyRestoreIdentity(original, restored, pageSize = 128, signal) {
  signal?.throwIfAborted();
  try {
    requireRead(Number.isInteger(pageSize) && pageSize >= 1 && pageSize <= 512, "invalid_limit");
    requireRead(original !== restored, "same_handle");
    for (const db of [original, restored]) {
      requireRead(db.isConnected && (await db.version()).version === "surrealdb-4.1.0", "wrong_engine");
    }
    const tables = await compareCatalog(original, restored);
    requireRead(tables.length > 0, "empty_database");
    const report = { equivalent: true, tables: tables.length, indexes: 0, rows: 0 };
    for (const table of tables) {
      signal?.throwIfAborted();
      const indexes = await compareCatalog(original, restored, table);
      for (const index of indexes) {
        signal?.throwIfAborted();
        const sql = `INFO FOR INDEX ${identifier(index)} ON ${identifier(table)};`;
        for (const db of [original, restored]) {
          const state = (await read(db, sql))?.building;
          requireRead(state?.status === "ready" && state.pending === 0, "index_not_ready");
        }
      }
      report.indexes += indexes.length;
      report.rows += await compareRows(original, restored, table, pageSize, signal);
      requireRead(Number.isSafeInteger(report.rows));
    }
    signal?.throwIfAborted();
    return report;
  } catch (error) {
    // Never race a pending SDK read with abort: owners close both engines
    // only after the in-flight call settles. Forward only caller cancellation.
    signal?.throwIfAborted();
    // SDK diagnostics can contain SQL, identifiers and whole values. Never
    // propagate them (even as a cause) across the reporting boundary.
    if (error instanceof Refusal) throw error;
    throw new Refusal("restore_identity:incomplete_read");
  }
}
