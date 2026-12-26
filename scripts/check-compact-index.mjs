// Run with the private embedded dependencies and Node 26.15.1:
// node --import tsx scripts/check-compact-index.mjs
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, renameSync, mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { openServiceStorage, maintainEmbeddedStore } from "../src/storage/service-storage.ts";
import { ensurePhase2Schema, patchSemioteProvenance, initializeSemioteSemiosis } from "../src/storage/surreal/phase2-store.ts";
import { nativeRrfSearch, queryVectorLeg } from "../src/recall/query/memory-query.ts";
import { resolveScopeFilter, resolveProjectBoundaryFilter } from "../src/recall/query/scope-predicate.ts";
import { ACTIVE_MEMORY_FILTER } from "../src/storage/surreal/surreal-client.ts";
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
  const jobs = new Set();
  const warmRecall = db.writeIndex.warmRecall.bind(db.writeIndex);
  db.writeIndex.warmRecall = (...args) => {
    const job = warmRecall(...args);
    jobs.add(job);
    return job.finally(() => jobs.delete(job));
  };
  const request = async (user = "alpha", filter = resolveScopeFilter("user"), active = ACTIVE_MEMORY_FILTER) => {
    const { rows } = await queryVectorLeg(db, user, q, 5, filter, active, "semiote");
    return rows.map(row => String(row.id.id));
  };
  const recall = async (...args) => {
    const ids = await request(...args);
    await Promise.all(jobs);
    return ids;
  };
  let hits = 0, loads = 0;
  db.query = async (sql, ...rest) => {
    const result = await original(sql, ...rest);
    if (sql.includes("FROM $ids") && sql.includes("embedding")) loads++;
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
      assert.deepEqual(await recall(), ["after-restore"]);
      db.writeIndex.clear();
      const entered = Promise.withResolvers(), resume = Promise.withResolvers();
      db.query = async (sql, ...rest) => {
        if (sql.includes("embedding, created_at, updated_at FROM $ids")) {
          entered.resolve();
          await resume.promise;
        }
        return original(sql, ...rest);
      };
      try {
        assert.deepEqual(await request(), ["after-restore"]);
        await Promise.race([entered.promise, Promise.all(jobs).then(() => assert.fail("missing warmup"))]);
        let closed = false;
        const closing = db.close().then(() => { closed = true; });
        await new Promise(resolve => setImmediate(resolve));
        assert.equal(db.work.accepting, false);
        assert.equal(closed, false);
        resume.resolve();
        await closing;
      } finally { resume.resolve(); }
      console.log("crash recovery and shutdown during warmup passed");
      return;
    }
    // Upgrade an existing store, then exercise the old setup path for rollback.
    const hasGraph = async () => !!(await db.query("INFO FOR TABLE semiote;"))[0][0].indexes.idx_semiote_embedding;
    await ensurePhase2Schema(control, 3);
    await store(db, "visible");
    assert.ok(await hasGraph());
    await ensurePhase2Schema(db, 3);
    assert.ok(!await hasGraph());
    assert.deepEqual(await recall(), ["visible"]);
    await ensurePhase2Schema(control, 3);
    assert.ok(await hasGraph());
    await ensurePhase2Schema(db, 3);
    assert.ok(!await hasGraph());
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
    const priorLoads = loads, priorRecall = hits;
    for (let i = 0; i < 2; i++) assert.deepEqual(await recall(), ["visible", "project"]);
    assert.equal(hits, priorRecall + 1);
    assert.equal(loads, priorLoads, "recall should reuse vectors already loaded for writes");
    assert.deepEqual(await recall("beta"), ["foreign"]);
    assert.deepEqual(await recall("alpha", resolveScopeFilter("team", undefined, "missing")), []);
    assert.deepEqual(await recall("alpha", resolveScopeFilter("session")), []);
    assert.deepEqual(await recall("alpha", resolveScopeFilter("session", "one")), ["private"]);
    assert.deepEqual(await recall("alpha", resolveScopeFilter("session", "two")), []);
    assert.deepEqual(await recall("alpha", resolveProjectBoundaryFilter("orders", "strict")), ["project"]);
    assert.deepEqual(await recall("alpha", resolveProjectBoundaryFilter("other", "strict")), []);
    assert.ok(!JSON.stringify(db.writeIndex).includes("alpha"));

    // The moving eligibility window can shrink and can also move backwards
    // under replay. Compare against the uncached query in both directions.
    const boundary = Date.now() - 3600000;
    await store(db, "aging");
    await db.query("UPDATE semiote:aging SET created_at = <datetime>$date, updated_at = <datetime>$date;",
      { date: new Date(boundary) }, { semiote: "aging" });
    await warm();
    const atCutoff = () => lookup(db, "alpha", undefined, "user", undefined, boundary + 72 * 3600000);
    assert.ok((await recall()).includes("aging"));
    const priorExpiry = hits;
    assert.deepEqual((await atCutoff()).map(row => row.id), ["visible", "project"]);
    assert.equal(hits, priorExpiry + 1, "expiry must not force a full lookup");
    assert.ok((await recall()).includes("aging"));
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
      if (sql.includes("FROM $ids") && sql.includes("embedding")) loads++;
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
    assert.ok((await recall()).includes("second"));
    await deleteMemoryById(db, "second", "alpha");
    assert.ok(!(await recall()).includes("second"));
    assert.ok((await recall("alpha", resolveScopeFilter("user"), "")).includes("second"));
    assert.deepEqual(await warm(), ["visible", "project"]);
    assert.ok(await restoreMemoryById(db, "second", "alpha", "semiote"));
    assert.deepEqual(await warm(), ["visible", "project", "second"]);
    assert.ok((await recall()).includes("second"));
    await deleteMemoryById(db, "second", "alpha", "hard-delete");
    assert.ok(!(await recall("alpha", resolveScopeFilter("user"), "")).includes("second"));
    assert.deepEqual(await warm(), ["visible", "project"]);
    assert.equal(await restoreMemoryById(db, "second", "alpha", "semiote"), false);

    // A real supersede transaction changes both endpoints. Refresh only
    // those IDs and keep the other user's warm partition usable.
    await store(db, "retiring", [1, 0.3, 0]);
    const old = (await lookup(db)).find(row => row.id === "retiring");
    assert.ok(old);
    await warm("beta");
    assert.ok((await recall()).includes("retiring"));
    const priorCorrection = hits;
    await supersedeMemory(db, old, {
      id: "replacement", l2: "changed value", userId: "alpha",
      embedding: [1, 0.5, 0], scope: "user", writeSource: "session_summary",
    }, "llm-generated", true);
    assert.deepEqual(await lookup(db), await lookup(control));
    assert.deepEqual(await lookup(db, "beta"), await lookup(control, "beta"));
    assert.equal(hits, priorCorrection + 2);
    assert.deepEqual(await recall(), ["visible", "project", "replacement"]);
    assert.deepEqual((await lookup(db)).map(row => row.id), ["visible", "project", "replacement"]);
    const priorForget = hits;
    await deleteMemoryById(db, "replacement", "alpha", "hard-delete");
    assert.deepEqual((await lookup(db)).map(row => row.id), ["visible", "project"]);
    assert.equal(hits, priorForget + 1);
    assert.deepEqual(await recall(), ["visible", "project"]);

    // Pause after the DB read, then commit a deletion before publishing it.
    await warm();
    for (const read of [recall, async () => (await lookup(db)).map(r => r.id)]) {
      await read();
      await read();
      for (const stage of ["SELECT id, embedding, created_at, updated_at FROM $ids", "FROM $compactIds"]) {
        await store(db, "racing");
        const entered = Promise.withResolvers(), resume = Promise.withResolvers();
        const counted = db.query;
        db.query = async (sql, ...rest) => {
          const rows = await counted(sql, ...rest);
          if (sql.includes(stage)) { entered.resolve(); await resume.promise; }
          return rows;
        };
        const pending = read();
        await Promise.race([entered.promise, pending.then(() => assert.fail("missed race point"))]);
        await deleteMemoryById(db, "racing", "alpha", "hard-delete");
        resume.resolve();
        assert.deepEqual(await pending, ["visible", "project"]);
        db.query = counted;
        await warm();
      }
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
    const expectedBatch = (await lookup(control, "batch")).map(row => row.id);
    assert.equal(expectedBatch[0], "batch269");
    // Freeze both background reads. A new request must finish through SQL
    // without waiting, starting another loader or seeing half a batch.
    const counted = db.query;
    for (const stage of ["failure", "delete", "drain"]) {
      db.writeIndex.clear();
      const entered = Promise.withResolvers(), resume = Promise.withResolvers();
      let pages = 0;
      db.query = async (sql, ...rest) => {
        const result = await counted(sql, ...rest);
        if (sql.includes("embedding, created_at, updated_at FROM $ids")) {
          const page = ++pages;
          assert.ok(rest[0].ids.length <= 128);
          if (page === 2) entered.resolve();
          if (page === 1 && stage === "failure") throw Error("injected first page failure");
          await resume.promise;
        }
        return result;
      };
      try {
        assert.deepEqual(await request("batch"), expectedBatch);
        assert.ok(jobs.size);
        await Promise.race([entered.promise, Promise.all(jobs).then(() => assert.fail("missing sibling page"))]);
        const before = hits;
        assert.deepEqual(await request("batch"), expectedBatch);
        assert.equal(hits, before);
        assert.equal(pages, 2);
        if (stage === "delete") await deleteMemoryById(db, "batch269", "batch", "hard-delete");
        if (stage === "drain") {
          await assert.rejects(maintainEmbeddedStore(db, assert.fail, 10, assert.fail), /storage_drain_timeout/);
        }
      } finally {
        resume.resolve();
        await Promise.all(jobs);
        db.query = counted;
      }
      if (stage === "delete") {
        assert.equal(pages, 2);
        assert.deepEqual(await recall("batch"), (await lookup(control, "batch")).map(row => row.id));
        await db.query("INSERT INTO semiote $rows RETURN NONE;", { rows: rows.slice(-1) });
      }
      assert.deepEqual(await recall("batch"), expectedBatch);
    }
    db.writeIndex.clear();
    // The tiny index cannot hold the partition. Every attempt must stay exact.
    for (let i = 0; i < 3; i++) {
      const result = await queryVectorLeg(limited, "batch", q, 5, resolveScopeFilter("user"), ACTIVE_MEMORY_FILTER, "semiote");
      assert.deepEqual(result.rows.map(row => String(row.id.id)), expectedBatch);
    }
    // The index must own its copy even if the SDK reuses a decoded array.
    let decoded;
    db.query = async (sql, ...rest) => {
      const result = await counted(sql, ...rest);
      if (sql.includes("embedding, created_at, updated_at FROM $ids")) {
        decoded ??= result[0].find(row => row.id.id === "batch269")?.embedding;
      }
      return result;
    };
    try { assert.deepEqual(await warm("batch"), expectedBatch); }
    finally { db.query = counted; }
    assert.ok(decoded);
    decoded[0] = -1;
    const beforeReuse = hits;
    assert.deepEqual((await lookup(db, "batch")).map(row => row.id), expectedBatch);
    assert.equal(hits, beforeReuse + 1);
    assert.deepEqual(await recall("batch"), expectedBatch);
    await db.query("UPDATE semiote SET embedding = [1, 0, 0] WHERE user_id = 'batch';");
    const tied = await lookup(control, "batch");
    const priorHits = hits;
    for (let i = 0; i < 4; i++) assert.deepEqual(await lookup(db, "batch"), tied);
    assert.equal(hits, priorHits);
    const byText = ["batch000", "batch001", "batch010", "batch100", "batch101"];
    for (let i = 0; i < 4; i++) assert.deepEqual(await recall("batch"), byText);
    assert.equal(hits, priorHits);
    await db.query("DELETE semiote WHERE user_id = 'batch';");
    assert.deepEqual(await lookup(db, "batch"), []);

    // IDs deliberately oppose text order. The SDK renders .800Z as .8Z.
    const fixtures = ["alpha", "zulu", "bravo"].map((l2, i) => ({
      id: "tie" + i, user_id: "ties", scope: "user", payload: { userId: "ties", l2 },
      embedding: q, created_at: new Date(i === 0 ? 800 : 886), updated_at: timestamp,
    }));
    await db.query("INSERT INTO semiote $rows RETURN NONE;", { rows: fixtures });
    for (const limit of [3, 2, 1]) {
      let ranks;
      await nativeRrfSearch(db, "ties", q, "", limit, resolveScopeFilter("user"), undefined,
        48, undefined, ACTIVE_MEMORY_FILTER, "semiote", {
          nowMs: 1000, onLegRanks: value => { ranks = value; },
        });
      const order = leg => Object.keys(ranks).filter(id => ranks[id][leg])
        .sort((a, b) => ranks[a][leg] - ranks[b][leg]);
      assert.deepEqual({ vector: order("vector"), recency: order("recency") },
        { vector: ["tie0", "tie2", "tie1"].slice(0, limit), recency: ["tie2", "tie1", "tie0"].slice(0, limit) });
    }

    await store(db, "persistent");
    assert.deepEqual(await warm(), ["persistent"]);

    const copy = join(process.env.HOME, "snapshot");
    await maintainEmbeddedStore(db, async path => cpSync(path, copy, { recursive: true }), 5000, async () => {});
    await store(db, "post-snapshot");
    assert.equal((await warm()).length, 2);
    assert.equal((await recall()).length, 2);
    await maintainEmbeddedStore(db, async path => {
      renameSync(path, path + "-previous");
      renameSync(copy, path);
    }, 5000, async () => {});
    assert.deepEqual(await warm(), ["persistent"]);
    assert.deepEqual(await recall(), ["persistent"]);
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
