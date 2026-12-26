// Run with the private embedded dependencies and Node 26.15.1:
// node --import tsx scripts/check-compact-index.mjs
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, renameSync, mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { openServiceStorage, maintainEmbeddedStore } from "../src/storage/service-storage.ts";
import { ensurePhase2Schema, patchSemioteProvenance, initializeSemioteSemiosis } from "../src/storage/surreal/phase2-store.ts";
import { CompactWriteIndex } from "../src/storage/surreal/compact-write-index.ts";
import { supersedeMemory, findSimilarMemories, upsertMemory, deleteMemoryById, restoreMemoryById } from "../src/storage/surreal/memory-crud-store.ts";

const config = { namespace: "main", database: "main", url: "", username: "", password: "" };
const q = [1, 0, 0];
const lookup = (db, user = "alpha", project, scope = "user", session, now) =>
  findSimilarMemories(db, user, q, 72, 5, scope, session, "semiote", now, project);
const store = (db, id, v = q, user = "alpha", scope = "user", session) =>
  upsertMemory(db, id, "synthetic " + id, user, v, {}, scope, session);

async function verify() {
  const db = await openServiceStorage(config);
  const original = db.query.bind(db);
  const control = { embedded: true, query: original };
  let hits = 0;
  db.query = async (sql, ...rest) => {
    const result = await original(sql, ...rest);
    if (sql.includes("FROM $compactIds") && result[0].length === rest[0].compactIds.length) hits++;
    return result;
  };
  const warm = async (...args) => {
    const before = hits;
    const expected = await lookup(control, ...args);
    for (let i = 0; i < 3; i++) assert.deepEqual(await lookup(db, ...args), expected);
    assert.ok(hits > before, "compact path never served a lookup");
    return expected.map(row => row.id);
  };
  try {
    if (process.argv[3] === "recover") {
      assert.deepEqual(await warm(), ["after-restore"]);
      console.log("crash recovery passed");
      return;
    }
    await ensurePhase2Schema(db, 3);
    await store(db, "visible");
    await store(db, "foreign", q, "beta");
    await store(db, "private", q, "alpha", "session", "one");
    // Keep two active partitions, touch the first again and force an
    // eviction. The second must miss, with no cross-user candidates.
    const limited = { embedded: true, query: db.query, writeIndex: new CompactWriteIndex(5500) };
    async function checkPartition(expectedHit, ...args) {
      const prior = hits;
      assert.deepEqual(await lookup(limited, ...args), await lookup(control, ...args));
      assert.equal(hits - prior, Number(expectedHit));
    }
    await checkPartition(false, "alpha");
    await checkPartition(true, "alpha");
    await checkPartition(false, "beta");
    await checkPartition(true, "beta");
    await checkPartition(true, "alpha");
    await checkPartition(false, "alpha", undefined, "session", "one");
    await checkPartition(true, "alpha", undefined, "session", "one");
    await checkPartition(true, "alpha");
    await checkPartition(false, "beta");
    limited.writeIndex.clear();
    assert.deepEqual(await warm(), ["visible"]);
    assert.deepEqual(await warm("beta"), ["foreign"]);
    assert.deepEqual(await warm("alpha", undefined, "session", "one"), ["private"]);
    assert.deepEqual(await lookup(db, "alpha", undefined, "session", "two"), []);
    await store(db, "project", [1, 0.1, 0]);
    await patchSemioteProvenance(db, "project", { derivation: { projectKey: "orders" } });
    await initializeSemioteSemiosis(db, "project", {});
    assert.deepEqual(await warm("alpha", "orders"), ["project"]);
    assert.deepEqual(await warm("alpha", null), ["visible"]);
    assert.deepEqual(await lookup(db, "alpha", "other"), []);
    assert.deepEqual(await warm(), ["visible", "project"]);
    assert.ok(!JSON.stringify(db.writeIndex).includes("alpha"));

    // The moving eligibility window can shrink and can also move backwards
    // under replay. Compare against the uncached query in both directions.
    const boundary = Date.now() - 3600000;
    await store(db, "aging");
    await db.query("UPDATE semiote:aging SET created_at = <datetime>$date, updated_at = <datetime>$date;",
      { date: new Date(boundary) }, { semiote: "aging" });
    await warm();
    const atCutoff = () => lookup(db, "alpha", undefined, "user", undefined, boundary + 72 * 3600000);
    const priorExpiry = hits;
    assert.deepEqual((await atCutoff()).map(row => row.id), ["visible", "project"]);
    assert.equal(hits, priorExpiry + 1, "expiry must not force a full lookup");
    assert.ok((await warm()).includes("aging"));
    await atCutoff();
    await db.query("UPDATE semiote:aging SET updated_at = <datetime>$date + 1ns;",
      { date: new Date(boundary) }, { semiote: "aging" });
    assert.ok((await atCutoff()).some(row => row.id === "aging"));
    await deleteMemoryById(db, "aging", "alpha", "hard-delete");
    const later = Date.now() + 73 * 3600000;
    assert.deepEqual(await lookup(db, "alpha", undefined, "user", undefined, later), []);
    assert.deepEqual(await warm(), ["visible", "project"]);

    // No answer from a stale or partially loaded shortlist on read failure.
    const countedQuery = db.query;
    let failed = false;
    db.query = (sql, ...rest) => {
      if (sql.includes("FROM $compactIds")) {
        failed = true;
        throw Error("injected hydration error");
      }
      return countedQuery(sql, ...rest);
    };
    assert.deepEqual(await lookup(db), await lookup(control));
    assert.ok(failed);
    db.query = countedQuery;
    await warm();

    const before = hits;
    await store(db, "second", [1, 0.2, 0]);
    assert.deepEqual((await lookup(db)).map(r => r.id), ["visible", "project", "second"]);
    assert.equal(hits, before + 1);
    await store(db, "second", [0, 1, 0]);
    assert.equal((await lookup(db)).at(-1).similarity, 0);
    await warm();
    await deleteMemoryById(db, "second", "alpha");
    assert.deepEqual(await warm(), ["visible", "project"]);
    assert.ok(await restoreMemoryById(db, "second", "alpha", "semiote"));
    assert.deepEqual(await warm(), ["visible", "project", "second"]);
    await deleteMemoryById(db, "second", "alpha", "hard-delete");
    assert.deepEqual(await warm(), ["visible", "project"]);
    assert.equal(await restoreMemoryById(db, "second", "alpha", "semiote"), false);

    // A real supersede transaction changes both endpoints. Refresh only
    // those IDs and keep the other user's warm partition usable.
    await store(db, "retiring", [1, 0.3, 0]);
    const old = (await lookup(db)).find(row => row.id === "retiring");
    assert.ok(old);
    await warm("beta");
    const priorCorrection = hits;
    await supersedeMemory(db, old, {
      id: "replacement", l2: "changed value", userId: "alpha",
      embedding: [1, 0.5, 0], scope: "user", writeSource: "session_summary",
    }, "llm-generated", true);
    assert.deepEqual(await lookup(db), await lookup(control));
    assert.deepEqual(await lookup(db, "beta"), await lookup(control, "beta"));
    assert.equal(hits, priorCorrection + 2);
    assert.deepEqual((await lookup(db)).map(row => row.id), ["visible", "project", "replacement"]);
    const priorForget = hits;
    await deleteMemoryById(db, "replacement", "alpha", "hard-delete");
    assert.deepEqual((await lookup(db)).map(row => row.id), ["visible", "project"]);
    assert.equal(hits, priorForget + 1);

    // Pause after the DB read, then commit a deletion before publishing it.
    await warm();
    for (const stage of ["SELECT id, embedding, created_at, updated_at FROM $ids", "FROM $compactIds"]) {
      await store(db, "racing");
      const entered = Promise.withResolvers(), resume = Promise.withResolvers();
      const counted = db.query;
      db.query = async (sql, ...rest) => {
        const rows = await counted(sql, ...rest);
        if (sql.includes(stage)) { entered.resolve(); await resume.promise; }
        return rows;
      };
      const pending = lookup(db);
      await Promise.race([entered.promise, pending.then(() => assert.fail("missed race point"))]);
      await deleteMemoryById(db, "racing", "alpha", "hard-delete");
      resume.resolve();
      assert.deepEqual((await pending).map(r => r.id), ["visible", "project"]);
      db.query = counted;
      await warm();
    }
    await assert.rejects(db.queryTransaction("DELETE semiote:visible; THROW 'rollback';"));
    assert.deepEqual(await warm(), ["visible", "project"]);
    await db.queryTransaction("UPDATE semiote:visible SET active = false; DELETE semiote:project;");
    assert.deepEqual(await lookup(db), []);
    // Leave the best match until the final batch. The first page alone
    // must never become authoritative. Six equal leaders force a DB tie.
    const timestamp = new Date();
    const rows = Array.from({ length: 270 }, (_, i) => ({
      id: "batch" + String(i).padStart(3, "0"), user_id: "batch", scope: "user",
      payload: { userId: "batch", l2: "batch " + i },
      embedding: [1, (269 - i) / 270, 0], created_at: timestamp, updated_at: timestamp,
    }));
    await db.query("INSERT INTO semiote $rows RETURN NONE;", { rows });
    assert.equal((await warm("batch"))[0], "batch269");
    await db.query("UPDATE semiote SET embedding = [1, 0, 0] WHERE user_id = 'batch';");
    const tied = await lookup(control, "batch");
    const priorHits = hits;
    for (let i = 0; i < 4; i++) assert.deepEqual(await lookup(db, "batch"), tied);
    assert.equal(hits, priorHits);
    await db.query("DELETE semiote WHERE user_id = 'batch';");
    assert.deepEqual(await lookup(db, "batch"), []);

    await store(db, "persistent");
    assert.deepEqual(await warm(), ["persistent"]);

    const copy = join(process.env.HOME, "snapshot");
    await maintainEmbeddedStore(db, async path => cpSync(path, copy, { recursive: true }), 5000, async () => {});
    await store(db, "post-snapshot");
    assert.equal((await warm()).length, 2);
    await maintainEmbeddedStore(db, async path => {
      renameSync(path, path + "-previous");
      renameSync(copy, path);
    }, 5000, async () => {});
    assert.deepEqual(await warm(), ["persistent"]);
    await store(db, "after-restore", [0, 1, 0]);
    assert.deepEqual(await warm(), ["persistent", "after-restore"]);
    await deleteMemoryById(db, "persistent", "alpha", "hard-delete");
    assert.deepEqual(await warm(), ["after-restore"]);
    console.log("scope, updates, erasure, races, rollback and restore passed");
    process.kill(process.pid, "SIGKILL");
  } finally { await db.close(); }
}

const root = realpathSync(tmpdir());
if (!process.argv[2]) {
  const home = mkdtempSync(join(root, "runir-compact-"));
  try {
    for (const mode of ["create", "recover"]) {
      const result = spawnSync(process.execPath, ["--import", "tsx", import.meta.filename, home, mode], {
        env: { HOME: home, TMPDIR: home, PATH: process.env.PATH, RUNIR_CONFIRM_FRESH: mode === "create" ? "1" : "0" },
        stdio: "inherit", timeout: 90000,
      });
      if (result.error) throw result.error;
      if (mode === "create") assert.equal(result.signal, "SIGKILL");
      else assert.equal(result.status, 0);
    }
  } finally { rmSync(home, { recursive: true, force: true }); }
} else {
  assert.equal(process.env.HOME, process.argv[2]);
  assert.match(process.argv[2], /\/runir-compact-[A-Za-z0-9]{6}$/);
  await verify();
}
