// Run with the private embedded dependencies and Node 26.15.1:
// node --import tsx scripts/check-compact-index.mjs
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, renameSync, mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { packEmbedding } from "../src/storage/surreal/binary-embedding.ts";
import { convertEmbeddedVectors, openServiceStorage, maintainEmbeddedStore } from "../src/storage/service-storage.ts";
import { ensurePhase2Schema, patchSemioteProvenance, initializeSemioteSemiosis } from "../src/storage/surreal/phase2-store.ts";
import { nativeRrfSearch, queryVectorLeg } from "../src/recall/query/memory-query.ts";
import { resolveScopeFilter, resolveProjectBoundaryFilter } from "../src/recall/query/scope-predicate.ts";
import { ACTIVE_MEMORY_FILTER, SurrealClient } from "../src/storage/surreal/surreal-client.ts";
import { CompactWriteIndex } from "../src/storage/surreal/compact-write-index.ts";
import { queryTopMemoriesForNovelty, supersedeMemory, findSimilarMemories, upsertMemory, deleteMemoryById, restoreMemoryById } from "../src/storage/surreal/memory-crud-store.ts";

const config = { namespace: "main", database: "main", url: "", username: "", password: "" };
const q = [1, 0, 0];
const lookup = (db, user = "alpha", project, scope = "user", session, now) =>
  findSimilarMemories(db, user, q, 72, 5, scope, session, "semiote", now, project);
const store = (db, id, v = q, user = "alpha", scope = "user", session) =>
  upsertMemory(db, id, "synthetic " + id, user, v, {}, scope, session);

async function verify() {
  const db = await openServiceStorage(config);
  const original = db.query.bind(db);
  // Independent full SQL ranking over decoded fixture rows.
  const control = { embedded: false, query: async (sql, vars) => {
    const [all] = await original("SELECT id, embedding FROM semiote WHERE embedding != NONE", {}, "unrelated");
    const vectors = Object.fromEntries(all.map(r => [r.id.id, Array.from(new Float64Array(r.embedding))]));
    return original(sql.replace("cosine(embedding,", "cosine($vectors[record::id(id)],"), { ...vars, vectors }, "unrelated");
  } };
  const stream = db.vectorRows.bind(db);
  const recall = async (user = "alpha", filter = resolveScopeFilter("user"), active = ACTIVE_MEMORY_FILTER) => {
    const { rows } = await queryVectorLeg(db, user, q, 5, filter, active, "semiote");
    return rows.map(row => String(row.id.id));
  };
  let hits = 0, loads = 0;
  db.query = async (sql, ...rest) => {
    const result = await original(sql, ...rest);
    if (sql.includes("FROM $ids") && sql.includes("embedding")) loads++;
    if (sql.includes("FROM $compactIds") && rest[0].compactIds.length <= 5 && result[0].length === rest[0].compactIds.length) hits++;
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
      db.vectorRows = async function* (...args) {
        for await (const row of stream(...args)) {
          entered.resolve();
          await resume.promise;
          yield row;
        }
      };
      try {
        const pending = recall();
        await Promise.race([entered.promise, pending.then(() => assert.fail("missing cold load"))]);
        let closed = false;
        const closing = db.close().then(() => { closed = true; });
        await new Promise(resolve => setImmediate(resolve));
        assert.equal(db.work.accepting, false);
        assert.equal(closed, false);
        resume.resolve();
        await Promise.all([closing, pending]);
      } finally { resume.resolve(); }
      console.log("crash recovery and shutdown during warmup passed");
      return;
    }
    await ensurePhase2Schema(db, 3);
    await store(db, "visible", q, "alpha", "user", "prior");
    assert.deepEqual(await queryTopMemoriesForNovelty(db, "alpha", "user", "current", q), [1]);
    assert.deepEqual(await recall(), ["visible"]);
    db.writeIndex.clear();
    await store(db, "foreign", q, "beta");
    await store(db, "private", q, "alpha", "session", "one");
    // Keep two active partitions, touch the first again and force an
    // eviction. The second must miss, with no cross-user candidates.
    const limited = { embedded: true, query: db.query, vectorRows: stream, writeIndex: new CompactWriteIndex(5500) };
    async function checkPartition(expectedHit, ...args) {
      let cold = false;
      limited.vectorRows = (...params) => { cold = true; return stream(...params); };
      limited.query = (sql, ...args) => {
        if (sql.includes("SELECT id FROM semiote")) cold = true;
        return db.query(sql, ...args);
      };
      assert.deepEqual(await lookup(limited, ...args), await lookup(control, ...args));
      assert.equal(!cold, expectedHit);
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
    assert.equal(hits, priorRecall + 2);
    assert.equal(loads, priorLoads, "recall should reuse vectors already loaded for writes");
    assert.deepEqual(await recall("beta"), ["foreign"]);
    assert.deepEqual(await recall("alpha", resolveScopeFilter("team", undefined, "missing")), []);
    assert.deepEqual(await recall("alpha", resolveScopeFilter("session")), []);
    assert.deepEqual(await recall("alpha", resolveScopeFilter("session", "one")), ["private"]);
    assert.deepEqual(await recall("alpha", resolveScopeFilter("session", "two")), []);
    assert.deepEqual(await recall("alpha", resolveProjectBoundaryFilter("orders", "strict")), ["project"]);
    assert.deepEqual(await recall("alpha", resolveProjectBoundaryFilter("other", "strict")), []);
    assert.ok(!JSON.stringify(db.writeIndex).includes("alpha"));

    // Novelty repeats cost one ranking query and keep the uncached SQL answer.
    // Excluded rows match the query exactly, so any leak scores 1.
    const novelty = (target, session = "current") =>
      queryTopMemoriesForNovelty(target, "novel", "user", session, q, 10, "semiote");
    const same = async (size, session) => {
      const expected = await novelty(control, session);
      assert.equal(expected.length, size);
      assert.deepEqual(await novelty(db, session), expected);
      return expected;
    };
    await store(db, "nprior", [1, 0.2, 0], "novel", "user", "prior");
    await store(db, "nunsessioned", [1, 0.4, 0], "novel");
    await store(db, "ncurrent", q, "novel", "user", "current");
    await store(db, "nscope", q, "novel", "session", "prior");
    await store(db, "nglobal", q, "novel", "global");
    await store(db, "nowner", q, "novel-other", "user", "prior");
    await store(db, "ninactive", q, "novel", "user", "prior");
    await deleteMemoryById(db, "ninactive", "novel");
    const eligible = await same(2);
    assert.ok(eligible.every(score => score < 1));
    const uncounted = db.query;
    let reads = 0;
    db.query = (...args) => { reads++; return uncounted(...args); };
    db.vectorRows = (...args) => { reads++; return stream(...args); };
    try { assert.deepEqual(await novelty(db), eligible); }
    finally { db.query = uncounted; db.vectorRows = stream; }
    assert.equal(reads, 1, "repeat novelty lookup must reuse the shared index");
    assert.equal((await same(2, "prior"))[0], 1, "another session must see the current session's row");
    await same(2);
    await deleteMemoryById(db, "nprior", "novel");
    await same(1);
    assert.ok(await restoreMemoryById(db, "nprior", "novel", "semiote"));
    await same(2);
    await store(db, "nlater", [1, 0.1, 0], "novel", "user", "later");
    await same(3);
    await db.queryTransaction("UPDATE semiote:nlater SET payload.sessionId = 'current';");
    await same(2);
    await deleteMemoryById(db, "nprior", "novel", "hard-delete");
    await same(1);

    // Start a lookup while a write is active, then submit another write. Only
    // a warm partition may hold the second one. Unrelated statements never wait.
    const overlap = async (effect, write, read = novelty) => {
      const events = [], gate = Promise.withResolvers(), counted = db.query;
      db.query = (sql, ...rest) => {
        if (sql.includes("cosine")) events.push("rank");
        return counted(sql, ...rest);
      };
      db.vectorRows = (...args) => { events.push("scan"); return stream(...args); };
      // verify-runir counts public lookups, so a held one must not re-enter it.
      const lookup = db.writeIndex.lookup;
      let lookups = 0;
      db.writeIndex.lookup = function (...args) { lookups++; return lookup.apply(this, args); };
      try {
        const active = db.writeIndex.statement(effect, async () => { await gate.promise; await write(); })
          .catch(error => error.message);
        const pending = read(db);
        let ran = false;
        const queued = db.writeIndex.statement({ semiote: "absent" }, async () => { ran = true; events.push("write"); });
        const held = !ran;
        await db.query("RETURN 1;", {}, "unrelated");
        gate.resolve();
        const [error, rows] = await Promise.all([active, pending, queued]);
        const seen = [...events];
        return { held, events: seen, lookups, error, rows, expected: await read(control) };
      } finally { gate.resolve(); db.query = counted; db.vectorRows = stream; delete db.writeIndex.lookup; }
    };
    const stale = await same(1);
    const settled = await overlap({ semiote: "nunsessioned" }, () => original(
      "UPDATE semiote:nunsessioned SET embedding = $vector;", { vector: packEmbedding([1, 0.05, 0]) }, "unrelated"));
    assert.ok(settled.held, "warm novelty must wait for the active write");
    assert.deepEqual(settled.events, ["rank", "write"], "one indexed ranking, then the held write");
    assert.equal(settled.lookups, 1, "one public lookup for a held read");
    assert.deepEqual(settled.rows, settled.expected);
    assert.notDeepEqual(settled.rows, stale);

    // More than one refresh page is pending.
    const backlog = await overlap({ semiote: Array.from({ length: 257 }, (_, i) => "absent" + i) }, async () => {});
    assert.equal(backlog.held, false, "a large refresh must not hold writes");
    assert.deepEqual(backlog.rows, backlog.expected);
    // An unknown write set clears the index, leaving a cold partition.
    const cold = await overlap(undefined, async () => {});
    assert.equal(cold.held, false, "a cold load must not hold writes");
    assert.deepEqual(cold.rows, cold.expected);

    // A failed write clears the index while the lookup is waiting for it.
    await same(1);
    const failure = await overlap({ semiote: "nunsessioned" }, async () => { throw Error("injected write failure"); });
    assert.equal(failure.error, "injected write failure");
    assert.ok(failure.held);
    assert.equal(failure.events[0], "write", "the held write must resume before any full read");
    assert.deepEqual(failure.rows, failure.expected);

    // Write similarity waits too, but never for an earlier cutoff: that
    // discards the partition and loads it cold.
    const similar = now => target =>
      findSimilarMemories(target, "novel", q, 72, 5, "user", undefined, "semiote", now);
    const clock = Date.now();
    await similar(clock)(db);
    const writeLookup = await overlap({ semiote: "nunsessioned" }, () => original(
      "UPDATE semiote:nunsessioned SET embedding = $vector;", { vector: packEmbedding([1, 0.3, 0]) }, "unrelated"),
      similar(clock + 1000));
    assert.ok(writeLookup.held, "warm write lookup must wait for the active write");
    assert.deepEqual(writeLookup.events, ["rank", "write"]);
    assert.equal(writeLookup.lookups, 1);
    assert.deepEqual(writeLookup.rows, writeLookup.expected);
    const rewound = await overlap({ semiote: "nunsessioned" }, async () => {}, similar(clock));
    assert.equal(rewound.held, false, "an earlier cutoff must not cold load while holding writes");
    assert.deepEqual(rewound.rows, rewound.expected);

    // Later warm lookups follow the first instead of scanning, after the
    // writes queued behind it. Vectors and scopes stay per request.
    const as = (session, v = q) => target =>
      queryTopMemoriesForNovelty(target, "novel", "user", session, v, 10, "semiote");
    const both = (...others) => target => Promise.all([as("current"), ...others].map(read => read(target)));
    for (const others of [[as("current")], [as("current", [0.2, 1, 0])], [as("prior", [0.2, 1, 0])],
      [as("prior"), as("current", [0.2, 1, 0])]]) {
      await as("current")(db);
      await as("prior")(db);
      const lined = await overlap({ semiote: "nunsessioned" }, async () => {}, both(...others));
      assert.ok(lined.held);
      assert.deepEqual(lined.events, ["rank", "write", ...others.map(() => "rank")],
        "later warm lookups must not scan");
      assert.equal(lined.lookups, 1 + others.length);
      assert.deepEqual(lined.rows, lined.expected);
    }
    // The same without any writer.
    const three = both(as("prior"), as("current", [0.2, 1, 0]));
    db.vectorRows = () => assert.fail("concurrent warm lookups must not scan");
    try { assert.deepEqual(await three(db), await three(control)); }
    finally { db.vectorRows = stream; }

    // Waiting lookups never hold a new writer, nor wait for it, even when that
    // writer only finishes after all of them.
    const expectedThree = await three(control);
    const gates = [0, 1, 2].map(() => Promise.withResolvers()), started = Promise.withResolvers();
    const write = run => db.writeIndex.statement({ semiote: "absent" }, run);
    try {
      const first = write(() => gates[0].promise);
      const pending = three(db);
      const second = write(() => { started.resolve(); return gates[1].promise; });
      gates[0].resolve();
      await started.promise;
      await new Promise(resolve => setImmediate(resolve));
      let ran = false;
      const third = write(() => { ran = true; return gates[2].promise; });
      assert.ok(ran, "a waiting lookup must not hold new writers");
      gates[1].resolve();
      assert.deepEqual(await pending, expectedThree);
      gates[2].resolve();
      await Promise.all([first, second, third]);
    } finally { for (const gate of gates) gate.resolve(); }

    // A write newer than the waiting lookup sends it to the database
    // reduction. Once that write settles the reduction would be repeated, so it
    // stops after the current batch and the warm index answers.
    const burstRows = Array.from({ length: 200 }, (_, i) => ({
      id: "burst" + i, user_id: "burst", scope: "user",
      payload: { userId: "burst", l2: "burst " + i, scope: "user", active: true },
      embedding: packEmbedding([1, i / 200, 0]), created_at: new Date(), updated_at: new Date(),
    }));
    await db.query("INSERT INTO semiote $rows RETURN NONE;", { rows: burstRows });
    const burst = target => queryTopMemoriesForNovelty(target, "burst", "user", "current", q, 10, "semiote");
    const expectedBurst = await burst(control);
    assert.equal(expectedBurst.length, 10);
    await burst(db);
    const holds = [0, 1, 2].map(() => Promise.withResolvers()), resumed = Promise.withResolvers();
    const uncountedQuery = db.query;
    let scans = 0, ranks = 0;
    try {
      const first = write(() => holds[0].promise);
      const pending = Promise.all([burst(db), burst(db)]);
      const second = write(() => { resumed.resolve(); return holds[1].promise; });
      holds[0].resolve();
      await resumed.promise;
      await new Promise(resolve => setImmediate(resolve));
      const third = write(() => holds[2].promise);
      db.query = (sql, ...rest) => {
        if (sql.includes("cosine")) ranks++;
        return uncountedQuery(sql, ...rest);
      };
      db.vectorRows = async function* (...args) {
        scans++;
        holds[2].resolve();
        await third;
        yield* stream(...args);
      };
      holds[1].resolve();
      assert.deepEqual(await pending, [expectedBurst, expectedBurst]);
      assert.equal(scans, 1, "a superseded reduction must not repeat");
      assert.equal(ranks, 2, "one abandoned batch of four, then the indexed answer");
      await Promise.all([first, second, third]);
    } finally {
      for (const hold of holds) hold.resolve();
      db.query = uncountedQuery;
      db.vectorRows = stream;
    }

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
    if (!failed && sql.includes("FROM $compactIds")) {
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
      embedding: packEmbedding([1, (269 - i) / 270, 0]), created_at: timestamp, updated_at: timestamp,
    }));
    await db.query("INSERT INTO semiote $rows RETURN NONE;", { rows });
    const expectedBatch = (await lookup(control, "batch")).map(row => row.id);
    assert.equal(expectedBatch[0], "batch269");
    // Freeze a provisional stream. Concurrent searches use their own
    // scoped SQL reduction. Interrupted loads must never become visible.
    for (const stage of ["failure", "delete", "drain"]) {
      db.writeIndex.clear();
      const entered = Promise.withResolvers(), resume = Promise.withResolvers();
      let captured;
      db.vectorRows = async function* (sql, ...rest) {
        for await (const row of stream(sql, ...rest)) {
          yield row;
          if (!captured && sql.includes("created_at")) {
            captured = new Float64Array(row[1]);
            assert.ok(captured.some(Boolean));
            entered.resolve();
            await resume.promise;
            if (stage === "failure") throw Error("injected stream failure");
          }
        }
      };
      const pending = recall("batch");
      try {
        await Promise.race([entered.promise, pending.then(() => assert.fail("missing stream"))]);
        assert.deepEqual(await recall("batch"), expectedBatch);
        if (stage === "delete") await deleteMemoryById(db, "batch269", "batch", "hard-delete");
        if (stage === "drain") {
          await assert.rejects(maintainEmbeddedStore(db, assert.fail, 10, assert.fail), /storage_drain_timeout/);
        }
      } finally {
        db.vectorRows = stream;
        resume.resolve();
      }
      assert.deepEqual(await pending, (await lookup(control, "batch")).map(row => row.id));
      db.writeIndex.clear();
      assert.ok(!captured.some(Boolean));
      if (stage === "delete") await db.query("INSERT INTO semiote $rows RETURN NONE;", { rows: rows.slice(-1) });
      assert.deepEqual(await recall("batch"), expectedBatch);
    }
    db.writeIndex.clear();
    // The tiny index cannot hold the partition. Every attempt must stay exact.
    for (let i = 0; i < 3; i++) {
      const result = await queryVectorLeg(limited, "batch", q, 5, resolveScopeFilter("user"), ACTIVE_MEMORY_FILTER, "semiote");
      assert.deepEqual(result.rows.map(row => String(row.id.id)), expectedBatch);
    }
    assert.deepEqual(await warm("batch"), expectedBatch);
    assert.deepEqual(await recall("batch"), expectedBatch);
    await db.query("UPDATE semiote SET embedding = $vector WHERE user_id = 'batch';", {vector: packEmbedding(q)});
    const tied = await lookup(control, "batch");
    const priorHits = hits;
    for (let i = 0; i < 4; i++) assert.deepEqual(await lookup(db, "batch"), tied);
    assert.equal(hits, priorHits);
    const byText = ["batch000", "batch001", "batch010", "batch100", "batch101"];
    for (let i = 0; i < 4; i++) assert.deepEqual(await recall("batch"), byText);
    assert.equal(hits, priorHits);
    // Keep invalidating a tie reduction. Once it gets exclusive access
    // the queued writes must settle and the request must still complete.
    const writes = [];
    const query = db.query;
    db.query = async (sql, ...rest) => {
      const result = await query(sql, ...rest);
      if (sql.includes("FROM $compactIds")) {
        const id = rows[writes.length].id;
        writes.push(original("UPDATE type::record('semiote', $id) SET confidence = 0.75", { id }, { semiote: id }));
      }
      return result;
    };
    try { assert.deepEqual(await recall("batch"), byText); }
    finally { db.query = query; await Promise.all(writes); }
    assert.ok(writes.length > 10);
    assert.deepEqual(await recall("batch"), byText);
    await db.query("DELETE semiote WHERE user_id = 'batch';");
    assert.deepEqual(await lookup(db, "batch"), []);

    // IDs deliberately oppose text order. The SDK renders .800Z as .8Z.
    const fixtures = ["alpha", "zulu", "bravo"].map((l2, i) => ({
      id: "tie" + i, user_id: "ties", scope: "user", payload: { userId: "ties", l2 },
      embedding: packEmbedding(q), created_at: new Date(i === 0 ? 800 : 886), updated_at: timestamp,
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

async function verifyMigration(mode) {
  if (mode === "migrate") {
    const db = await openServiceStorage(config);
    try {
      await ensurePhase2Schema(db, 3);
      const rows = Array.from({ length: 65 }, (_, i) => ({
        id: "original" + i, user_id: "alpha", payload: { userId: "alpha" },
        embedding: packEmbedding([i / 71, -2, 0.75]), created_at: new Date(), updated_at: new Date(),
      }));
      await db.query("INSERT INTO semiote $rows RETURN NONE", { rows });
      await store(db, "missing", []);
    } finally { await db.close(); }
    delete process.env.RUNIR_CONFIRM_FRESH;
    assert.equal(await convertEmbeddedVectors(config, "arrays"), 65);
    const transaction = SurrealClient.prototype.queryTransaction;
    SurrealClient.prototype.queryTransaction = async function (sql, ...rest) {
      await transaction.call(this, sql, ...rest);
      if (sql.includes("FOR $row IN $rows")) process.kill(process.pid, "SIGKILL");
    };
    await convertEmbeddedVectors(config, "binary");
    assert.fail("missed interruption");
  }
  await assert.rejects(openServiceStorage(config), /storage_upgrade_required/);
  assert.equal(await convertEmbeddedVectors(config, "binary"), 1);
  assert.equal(await convertEmbeddedVectors(config, "binary"), 0);
  const db = await openServiceStorage(config);
  try {
    await store(db, "later", q);
    await deleteMemoryById(db, "original0", "alpha", "hard-delete");
  } finally { await db.close(); }
  assert.equal(await convertEmbeddedVectors(config, "arrays"), 65);
  assert.equal(await convertEmbeddedVectors(config, "binary"), 65);
  const reopened = await openServiceStorage(config);
  try {
    const [rows] = await reopened.query("SELECT id, embedding FROM semiote");
    assert.equal(rows.length, 66);
    const values = new Map(rows.map(row => [row.id.id, row.embedding]));
    assert.ok(!values.has("original0") && values.has("missing") && !values.get("missing"));
    assert.deepEqual(values.get("later"), packEmbedding(q));
    for (let i = 1; i < 65; i++) assert.deepEqual(values.get("original" + i), packEmbedding([i / 71, -2, 0.75]));
    await reopened.query("DELETE semiote");
    console.log("migration, interruption, resume, rollback and subsequent writes passed");
  } finally { await reopened.close(); }
}

const root = realpathSync(tmpdir());
if (!process.argv[2]) {
  const home = mkdtempSync(join(root, "runir-compact-"));
  try {
    for (const mode of ["migrate", "resume", "create", "recover"]) {
      const result = spawnSync(process.execPath, ["--import", "tsx", import.meta.filename, home, mode], {
        env: { HOME: home, TMPDIR: home, PATH: process.env.PATH, RUNIR_CONFIRM_FRESH: mode === "migrate" ? "1" : "0" },
        stdio: "inherit", timeout: 90000,
      });
      if (result.error) throw result.error;
      if (mode === "create" || mode === "migrate") assert.equal(result.signal, "SIGKILL");
      else assert.equal(result.status, 0);
    }
  } finally { rmSync(home, { recursive: true, force: true }); }
} else {
  assert.equal(process.env.HOME, process.argv[2]);
  assert.match(process.argv[2], /\/runir-compact-[A-Za-z0-9]{6}$/);
  if (["migrate", "resume"].includes(process.argv[3])) await verifyMigration(process.argv[3]);
  else await verify();
}
