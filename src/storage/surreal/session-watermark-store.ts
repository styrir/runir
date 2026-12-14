import type { SessionWatermark } from "../../domain/memory/types";
import type { SurrealClient } from "./surreal-client.js";

const initialized = new WeakSet<SurrealClient>();

export async function ensureSessionWatermarksTable(db: SurrealClient): Promise<void> {
  await db.query(
    "DEFINE FIELD IF NOT EXISTS session_key ON TABLE session_watermarks TYPE string;",
  );
  await db.query(
    "DEFINE FIELD IF NOT EXISTS user_id ON TABLE session_watermarks TYPE string;",
  );
  await db.query(
    "DEFINE FIELD IF NOT EXISTS captured_at ON TABLE session_watermarks TYPE datetime;",
  );
  await db.query(
    "DEFINE FIELD IF NOT EXISTS message_count ON TABLE session_watermarks TYPE int;",
  );
  const [info] = await db.query<{ indexes: Record<string, string> }>("INFO FOR TABLE session_watermarks;");
  if (!/\b(?:FIELDS|COLUMNS) session_key, user_id UNIQUE$/i.test(info?.[0]?.indexes.idx_sw_key_user ?? "")) {
    // Preserve the furthest processed offset, breaking ties by most recent capture.
    // SurrealDB 3.1 builds the index from committed rows, so commit deduplication first.
    await db.queryTransaction(`
      LET $pairs = SELECT session_key, user_id, count() AS n FROM session_watermarks GROUP BY session_key, user_id;
      FOR $pair IN $pairs {
        IF $pair.n > 1 {
          LET $keep = (SELECT id, message_count, captured_at FROM session_watermarks
            WHERE session_key = $pair.session_key AND user_id = $pair.user_id
            ORDER BY message_count DESC, captured_at DESC, id ASC LIMIT 1)[0].id;
          IF $keep = NONE { THROW 'Missing watermark survivor'; };
          DELETE session_watermarks WHERE session_key = $pair.session_key AND user_id = $pair.user_id AND id != $keep;
        };
      };`);
    await db.query("DEFINE INDEX OVERWRITE idx_sw_key_user ON TABLE session_watermarks COLUMNS session_key, user_id UNIQUE;");
  }
  initialized.add(db);
}

/** Retrieves the most recent watermark for a session+user pair. */
export async function getLastWatermark(
  db: SurrealClient,
  sessionKey: string,
  userId: string,
): Promise<SessionWatermark | null> {
  const results = await db.query<any>(
    `SELECT * FROM session_watermarks WHERE session_key = $sk AND user_id = $uid ORDER BY captured_at DESC LIMIT 1;`,
    { sk: sessionKey, uid: userId },
  );
  const rows = results[0] ?? [];
  if (rows.length === 0) return null;
  const r = rows[0];
  return {
    id: r.id,
    session_key: r.session_key,
    user_id: r.user_id,
    captured_at: typeof r.captured_at === "string" ? r.captured_at : new Date(r.captured_at).toISOString(),
    message_count: Number(r.message_count ?? 0),
  };
}

/** Late or repeated session-end events must not rewind the offset or refresh its timestamp. */
export async function createWatermark(
  db: SurrealClient,
  sessionKey: string,
  userId: string,
  messageCount: number,
): Promise<void> {
  // Bootstrap permits degraded startup. Never insert without the uniqueness constraint.
  if (!initialized.has(db)) await ensureSessionWatermarksTable(db);
  const sql = `INSERT INTO session_watermarks {
    session_key: $sk, user_id: $uid, captured_at: time::now(), message_count: $mc
  } ON DUPLICATE KEY UPDATE
    captured_at = IF message_count < $mc THEN time::now() ELSE captured_at END,
    message_count = math::max([message_count ?? 0, $mc]);`;
  // Simultaneous first inserts can conflict on the unique index in RocksDB.
  for (let attempt = 0; ; attempt++) {
    try {
      await db.query(sql, { sk: sessionKey, uid: userId, mc: messageCount });
      return;
    } catch (error) {
      if (attempt >= 3 || !(error instanceof Error) || !error.message.startsWith("Transaction conflict:")) throw error;
    }
  }
}
