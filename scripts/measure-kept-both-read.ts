/**
 * Times the recall-path kept-both read on a throwaway embedded store.
 * Synthetic data only; the store lives in a temporary directory and is removed.
 * Run: npx tsx scripts/measure-kept-both-read.ts [relationsPerUser]
 */
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { privateEngine } from "../src/storage/private-engine.mjs";
import { SurrealClient } from "../src/storage/surreal/surreal-client.js";
import { listKeptBothLinksFrom, listSemioteRelationsForIds } from "../src/storage/surreal/phase2-store.js";

const perUser = Number(process.argv[2] ?? 5000);
const dir = await mkdtemp(join(tmpdir(), "kept-both-read-"));
const engine = await privateEngine();
await engine.connect(`surrealkv://${join(dir, "store")}`, { reconnect: false });
await engine.use({ namespace: "main", database: "main" });
const db = new SurrealClient({ url: "", username: "", password: "", namespace: "main", database: "main" }, { engine });
try {
  // The relation table and indexes exactly as ensurePhase2Schema defines them; facts stay schemaless.
  await db.query(`DEFINE TABLE semiote SCHEMALESS;
    DEFINE TABLE semiote_relations TYPE RELATION FROM semiote TO semiote SCHEMAFULL;
    DEFINE FIELD kind ON TABLE semiote_relations TYPE string;
    DEFINE FIELD user_id ON TABLE semiote_relations TYPE string;
    DEFINE FIELD scope ON TABLE semiote_relations TYPE string;
    DEFINE FIELD created_at ON TABLE semiote_relations TYPE datetime;
    DEFINE FIELD updated_at ON TABLE semiote_relations TYPE datetime;
    DEFINE INDEX idx_semiote_rel_kind ON TABLE semiote_relations COLUMNS kind;
    DEFINE INDEX idx_semiote_rel_user_scope ON TABLE semiote_relations COLUMNS user_id, scope;
    DEFINE INDEX idx_semiote_rel_unique ON TABLE semiote_relations COLUMNS in, out, kind UNIQUE;`);
  for (const user of ["reader", "other"]) {
    for (let start = 0; start < perUser; start += 500) {
      const batch = Array.from({ length: 500 }, (_, k) => start + k);
      await db.query(`FOR $n IN $batch {
        CREATE type::record('semiote', string::concat($user, '-', <string>$n)) SET user_id = $user, project_key = 'project:north', active = true, payload = { userId: $user, active: true, tags: ['update'] };
        CREATE type::record('semiote', string::concat($user, '-src-', <string>$n)) SET user_id = $user, active = true, payload = { userId: $user, active: true };
        RELATE (type::record('semiote', string::concat($user, '-', <string>$n)))->semiote_relations->(type::record('semiote', string::concat($user, '-src-', <string>$n)))
          SET kind = IF $n % 100 == 0 THEN 'kept_both' ELSE 'derived_from' END, user_id = $user, scope = 'user',
              created_at = time::now(), updated_at = time::now();
      };`, { batch, user });
    }
  }
  const linked = ["reader-100", "reader-6", "reader-7", "reader-8", "reader-9", "reader-10", "reader-11", "reader-12"];
  const time = async (read: () => Promise<unknown>) => {
    const ms: number[] = [];
    let rows: unknown;
    for (let i = 0; i < 60; i++) {
      const t = performance.now();
      rows = await read();
      if (i >= 10) ms.push(performance.now() - t);
    }
    ms.sort((a, b) => a - b);
    return { rows, p50: +ms[25].toFixed(2), p95: +ms[47].toFixed(2) };
  };
  const filter = {
    whereClause: "AND (scope = NONE OR scope = 'user') AND (payload.isStale = NONE OR payload.isStale = false)",
    vars: {},
  };
  const scoped = { whereClause: filter.whereClause + " AND project_key = $grantedProject", vars: { grantedProject: "project:north" } };
  const refs = `[${linked.map((id) => `type::record('semiote', '${id}')`).join(", ")}]`;
  const plan = async (sql: string) => JSON.stringify((await db.query<any>(`${sql} EXPLAIN;`, { userId: "reader" }))[0]);
  const scanned = /TableScan|idx_semiote_rel_user_scope/;
  console.log(JSON.stringify({
    relationsPerUser: perUser,
    users: 2,
    selected: linked.length,
    before: {
      query: "listSemioteRelationsForIds: user_id = $userId AND (in IN [...] OR out IN [...])",
      scansUserRelations: scanned.test(await plan(`SELECT * FROM semiote_relations WHERE user_id = $userId AND (in IN ${refs} OR out IN ${refs})`)),
      ...await time(async () => (await listSemioteRelationsForIds(db, "reader", linked)).filter((r) => r.kind === "kept_both").length),
    },
    edgesOnly: {
      ...await time(async () => (await db.query(
        `RETURN array::distinct(array::flatten((
          SELECT VALUE <->semiote_relations[WHERE kind = 'kept_both' AND user_id = $userId].{ in, out }
          FROM ${refs}
        )));`, { userId: "reader" },
      ))[0].length),
    },
    lone: await time(() => listKeptBothLinksFrom(db, "reader", ["reader-100"], filter)),
    hidden: await time(() => listKeptBothLinksFrom(db, "reader", ["reader-100"], scoped)),
    unlinked: await time(() => listKeptBothLinksFrom(db, "reader", ["reader-101"], scoped)),
    after: {
      query: "listKeptBothLinksFrom: incident edges and active endpoint metadata",
      scansUserRelations: scanned.test(await plan(`SELECT VALUE <->semiote_relations[WHERE kind = 'kept_both' AND user_id = $userId].{ in, out } FROM ${refs}`)),
      ...await time(async () => listKeptBothLinksFrom(db, "reader", linked, filter)),
    },
  }, null, 2));
} finally {
  await db.close().catch(() => {});
  await rm(dir, { recursive: true, force: true });
}
