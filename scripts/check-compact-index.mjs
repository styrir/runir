// Run with the private embedded dependencies and Node 26.15.1:
// node --import tsx scripts/check-compact-index.mjs
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, renameSync, mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { packEmbedding } from "../src/storage/surreal/binary-embedding.ts";
import { convertEmbeddedVectors, openServiceStorage, maintainEmbeddedStore } from "../src/storage/service-storage.ts";
import { createRankedProjectReader } from "../src/recall/query/ranked-project-reader.ts";
import { ensureEntityTables } from "../src/entities/entity-store.ts";
import { ensurePhase2Schema, patchSemioteProvenance, initializeSemioteSemiosis } from "../src/storage/surreal/phase2-store.ts";
import { nativeRrfSearch, queryVectorLeg } from "../src/recall/query/memory-query.ts";
import { resolveScopeFilter, resolveProjectBoundaryFilter } from "../src/recall/query/scope-predicate.ts";
import { ACTIVE_MEMORY_FILTER, SurrealClient } from "../src/storage/surreal/surreal-client.ts";
import { CompactWriteIndex } from "../src/storage/surreal/compact-write-index.ts";
import { recordRecallAccess, queryTopMemoriesForNovelty, supersedeMemory, findSimilarMemories, upsertMemory, deleteMemoryById, restoreMemoryById } from "../src/storage/surreal/memory-crud-store.ts";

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
    await assert.rejects(ensurePhase2Schema({ query: original }, 3), /^Error: storage_upgrade_required: found binary, expected arrays$/);
    assert.deepEqual(await recall(), []);
    db.vectorRows = () => assert.fail("a warm empty partition must not scan");
    try { assert.deepEqual(await recall(), []); }
    finally { db.vectorRows = stream; }
    await store(db, "visible", q, "alpha", "user", "prior");
    assert.deepEqual(await queryTopMemoriesForNovelty(db, "alpha", "user", "current", q), [1]);
    assert.deepEqual(await recall(), ["visible"]);
    db.writeIndex.clear();
    await store(db, "foreign", q, "beta");
    await store(db, "private", q, "alpha", "session", "one");
    const counters = async () => Object.fromEntries((await original(
      "SELECT id, payload.accessCount AS accesses, retrieved_count FROM semiote:visible, semiote:foreign, semiote:private;",
      {}, "unrelated",
    ))[0].map(row => [row.id.id, [row.accesses ?? 0, row.retrieved_count ?? 0]]));
    const beforeAccess = await counters();
    await recordRecallAccess(db, "alpha", ["visible"], resolveProjectBoundaryFilter("other", "strict"));
    assert.deepEqual(await counters(), beforeAccess);
    await recordRecallAccess(db, "alpha", ["visible", "semiote:visible", "foreign", "private", "missing"], resolveScopeFilter("user"));
    assert.deepEqual(await counters(), { ...beforeAccess, visible: beforeAccess.visible.map(n => n + 1) });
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
    await ensureEntityTables(db);
    const projectRead = createRankedProjectReader(db, async () => q);
    let streamed = 0;
    db.vectorRows = async function* (...args) {
      for await (const row of stream(...args)) {
        assert.ok(row.embedding instanceof ArrayBuffer);
        yield row;
        assert.equal(row.embedding, undefined, "release the vector before reading the next row");
        streamed++;
      }
    };
    try {
      const result = await projectRead({ scope: { userId: "alpha", project: "orders" }, task: "project", limit: 4 });
      assert.deepEqual(result.hits.map(row => row.id), ["project"]);
      assert.equal(streamed, 1);
    } finally { db.vectorRows = stream; }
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

    // A queued writer lets the held lookup score the rows the active write left
    // alone while it runs; only the refreshed row is added afterwards. A write
    // that settles first leaves a single ordinary score.
    const merging = target => queryTopMemoriesForNovelty(target, "merge", "user", "current", q, 2, "semiote");
    for (const i of [1, 3, 5, 7, 9]) await store(db, "merge" + i, [1, i / 10, 0], "merge");
    const score = db.writeIndex.score;
    // Keep three early candidates. Move the last row into second place, then
    // tie the leader, then exclude it. Also cover a write that finishes first.
    for (const change of ["middle", "tie", "excluded", "fast"]) {
      assert.deepEqual(await merging(db), await merging(control));
      const calls = [], gate = Promise.withResolvers();
      let scans = 0;
      db.vectorRows = (...args) => { scans++; return stream(...args); };
      db.writeIndex.score = function (...args) {
        const best = score.apply(this, args);
        calls.push({ active: this.writing > 0, size: best.length });
        return best;
      };
      try {
        const active = db.writeIndex.statement({ semiote: "merge9" }, async () => {
          await gate.promise;
          if (change === "excluded") {
            await original("UPDATE semiote:merge9 SET payload.sessionId = 'current';", {}, "unrelated");
          } else if (change !== "fast") {
            await original("UPDATE semiote:merge9 SET embedding = $vector;",
              { vector: packEmbedding([1, change === "tie" ? 0.1 : 0.2, 0]) }, "unrelated");
          }
        });
        const pending = merging(db);
        const queued = db.writeIndex.statement({ semiote: "absent" }, async () => {});
        if (change !== "fast") await new Promise(resolve => setImmediate(resolve));
        gate.resolve();
        const [, rows] = await Promise.all([active, pending, queued]);
        // The queued write can invalidate the first SQL read of a tie.
        if (change === "tie") assert.ok(scans === 1 || scans === 2);
        else assert.equal(scans, 0, change);
        assert.deepEqual(rows, await merging(control), change);
        assert.deepEqual(calls, change === "fast" ? [{ active: false, size: 3 }]
          : [{ active: true, size: 3 }, { active: false, size: 3 }], change);
      } finally { gate.resolve(); db.vectorRows = stream; delete db.writeIndex.score; }
    }

    // Later warm lookups follow the first instead of scanning, after the
    // writes queued behind it. Vectors and scopes stay per request.
    const as = (session, v = q) => target =>
      queryTopMemoriesForNovelty(target, "novel", "user", session, v, 10, "semiote");
    const both = (...others) => target => Promise.all([as("current"), ...others].map(read => read(target)));
    for (const others of [[as("current")], [as("current", [0.2, 1, 0])], [as("prior", [0.2, 1, 0])],
      [as("prior"), as("current", [0.2, 1, 0])], Array.from({ length: 127 }, () => as("current"))]) {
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

    // Finite writes landing during refreshes and hydrations delay mixed readers
    // without a database reduction or reload.
    const similar72 = target =>
      findSimilarMemories(target, "burst", q, 72, 5, "user", undefined, "semiote", Date.now());
    const recalled = () => queryVectorLeg(db, "burst", q, 5, resolveScopeFilter("user"), ACTIVE_MEMORY_FILTER, "semiote")
      .then(({ rows }) => rows.map(row => String(row.id.id)));
    const mixed = () => Promise.all([burst(db), similar72(db), recalled()]);
    // Recall has no SQL control, so its expectation is an undisturbed lookup.
    const expectedMixed = [expectedBurst, await similar72(control), await recalled()];
    await mixed();
    // A writer already active at entry is an ordinary miss: read the database
    // at once instead of waiting for it.
    const blocker = Promise.withResolvers(), settle = db.writeIndex.settle;
    let waits = 0;
    db.writeIndex.settle = function (...args) { waits++; return settle.apply(this, args); };
    const blocked = write(() => blocker.promise);
    try {
      assert.deepEqual(await recalled(), expectedMixed[2]);
      assert.equal(waits, 0, "an ordinary miss must not wait for writers");
    } finally { blocker.resolve(); delete db.writeIndex.settle; await blocked; }
    const staggered = [];
    const touch = () => staggered.push(write(() => new Promise(resolve => setTimeout(resolve, 5))));
    let landed = 0;
    db.query = (sql, ...rest) => {
      const result = uncountedQuery(sql, ...rest);
      if (sql.includes("FROM $") && landed < 3) { landed++; touch(); }
      return result;
    };
    db.vectorRows = () => assert.fail("finite writes must not force a scan");
    try {
      touch();
      assert.deepEqual(await mixed(), expectedMixed);
      assert.equal(landed, 3, "writes must land during index reads");
      await Promise.all(staggered);
    } finally { db.query = uncountedQuery; db.vectorRows = stream; }

    // Two writes invalidate the reduction while one stays active. The third,
    // fenced reduction waits it out and is not abandoned for the index.
    // One batch per reduction, so it cannot stop between batches.
    await store(db, "pairhit", q, "pair");
    await store(db, "pairkeep", [0, 1, 0], "pair");
    const pair = () => queryVectorLeg(db, "pair", q, 5, resolveScopeFilter("user"), ACTIVE_MEMORY_FILTER, "semiote")
      .then(({ rows }) => rows.map(row => String(row.id.id)));
    assert.deepEqual(await pair(), ["pairhit", "pairkeep"]);
    const active = Promise.withResolvers(), counted = db.writeIndex.lookup;
    let attempts = 0, fullScans = 0;
    db.writeIndex.lookup = function (...args) { attempts++; return counted.apply(this, args); };
    db.vectorRows = (...args) => { fullScans++; return stream(...args); };
    db.query = async (sql, ...rest) => {
      const rows = await uncountedQuery(sql, ...rest);
      if (sql.includes("cosine") && fullScans <= 2) {
        await write(async () => {});
        if (fullScans === 2) setImmediate(active.resolve);
      }
      return rows;
    };
    const unsettled = write(() => active.promise);
    try {
      assert.deepEqual(await pair(), ["pairhit", "pairkeep"]);
      assert.deepEqual({ attempts, fullScans }, { attempts: 1, fullScans: 3 });
    } finally {
      active.resolve();
      db.query = uncountedQuery;
      db.vectorRows = stream;
      delete db.writeIndex.lookup;
      await unsettled;
    }

    // A crowd shares one cold load, then never loads or scans again. Each request
    // keeps its own scope, vector and write cutoff.
    // Cutoffs only move forward: an earlier one reloads by design.
    let now = Date.now();
    const member = (target, i) => {
      const v = [1, (i % 4) / 7, 0];
      if (i % 3 === 0) return queryTopMemoriesForNovelty(target, "burst", "user", "current", v, 10, "semiote");
      if (i % 3 === 1) return findSimilarMemories(target, "burst", v, 72, 5, "user", undefined, "semiote", ++now);
      return queryVectorLeg(target, "burst", v, 5, resolveScopeFilter("user"), ACTIVE_MEMORY_FILTER, "semiote")
        .then(({ rows }) => rows.map(row => String(row.id.id)));
    };
    // Recall alone has no SQL control here, so compare it with a lone request.
    const expectedCrowd = [];
    for (let i = 0; i < 128; i++) expectedCrowd.push(await member(i % 3 === 2 ? db : control, i));
    db.writeIndex.clear();
    let streams = 0, memberships = 0;
    db.query = (sql, ...rest) => {
      if (sql.includes("SELECT id FROM semiote")) memberships++;
      return uncountedQuery(sql, ...rest);
    };
    db.vectorRows = (...args) => { streams++; return stream(...args); };
    try {
      for (const state of ["cold", "warm"]) {
        assert.deepEqual(await Promise.all(expectedCrowd.map((_, i) => member(db, i))), expectedCrowd, state);
        assert.deepEqual({ streams, memberships }, { streams: 1, memberships: 2 }, state);
      }
    } finally { db.query = uncountedQuery; db.vectorRows = stream; }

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
      let streams = 0, joined;
      db.vectorRows = async function* (sql, ...rest) {
        streams++;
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
        // A concurrent search joins the load instead of scanning.
        joined = recall("batch");
        await new Promise(resolve => setImmediate(resolve));
        assert.equal(streams, 1);
        if (stage === "delete") await deleteMemoryById(db, "batch269", "batch", "hard-delete");
        if (stage === "drain") {
          await assert.rejects(maintainEmbeddedStore(db, assert.fail, 10, assert.fail), /storage_drain_timeout/);
        }
      } finally {
        db.vectorRows = stream;
        resume.resolve();
      }
      const settled = (await lookup(control, "batch")).map(row => row.id);
      assert.deepEqual(await pending, settled);
      assert.deepEqual(await joined, settled);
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
    // A known overflow skips the load until a write. Each request then scans
    // once, and local scoring leaves one SQL ranking.
    let overBudget = 0, reductions = 0;
    limited.query = (sql, ...rest) => {
      if (sql.includes("cosine")) reductions++;
      return db.query(sql, ...rest);
    };
    limited.vectorRows = (...args) => { overBudget++; return stream(...args); };
    const oversized = () => queryVectorLeg(limited, "batch", q, 5, resolveScopeFilter("user"), ACTIVE_MEMORY_FILTER, "semiote")
      .then(({ rows }) => rows.map(row => String(row.id.id)));
    const crowd = async () => {
      overBudget = reductions = 0;
      for (const ids of await Promise.all(Array.from({ length: 8 }, oversized))) assert.deepEqual(ids, expectedBatch);
      return { overBudget, reductions };
    };
    assert.deepEqual(await crowd(), { overBudget: 8, reductions: 8 });
    await limited.writeIndex.statement({ semiote: "absent" }, async () => {});
    assert.deepEqual(await crowd(), { overBudget: 9, reductions: 8 }, "a write allows one new load attempt");
    assert.deepEqual(await crowd(), { overBudget: 8, reductions: 8 });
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
    assert.deepEqual(await oversized(), byText, "local scoring must leave ties to SQL order");
    assert.deepEqual(await lookup(limited, "batch"), tied);
    // SQL's dot product wraps for large integer components. These rows score 1
    // in Float64 but below zero in SQL, and stream first. Screening them would
    // drop every row that SQL ranks highest.
    const [[wrapped]] = await db.query("RETURN [vector::similarity::cosine($a, $a)];",
      { a: [4e9, 0] }, "unrelated");
    assert.ok(wrapped < 0, "native integer dot product no longer wraps; revisit screenBound");
    const edge = 2 ** 26;
    const vectors = [
      ...Array.from({ length: 6 }, () => [4e9, 0, 0]),
      ...Array.from({ length: 20 }, (_, i) => [1, (i + 1) / 50, 0]),
      [edge - 1, 0, 0], [edge, 0, 0], [0, 0, 0],
    ];
    await db.query("INSERT INTO semiote $rows RETURN NONE;", { rows: vectors.map((v, i) => ({
      id: "wrap" + String(i).padStart(3, "0"), user_id: "wrap", scope: "user",
      payload: { userId: "wrap" }, embedding: packEmbedding(v), created_at: timestamp, updated_at: timestamp,
    })) });
    for (const query of [q, [edge - 1, 0, 0], [edge, 0, 0], [4e9, 0, 0], [0, 0, 0]]) {
      const ask = target => findSimilarMemories(target, "wrap", query, 72, 5, "user", undefined, "semiote");
      assert.deepEqual(await ask(limited), await ask(control), "over-budget lookup for " + query);
    }
    await db.query("DELETE semiote WHERE user_id = 'wrap';");
    // Distinct scores inside the tie margin, best rows streamed last. Then
    // delete the leader after screening has already dropped the runners-up,
    // and check that a load this write overtook does not mark the scope.
    const askUser = (target, user) => lookup(target, user, undefined, "user", undefined, timestamp.getTime());
    const seed = (user, vector) => db.query("INSERT INTO semiote $rows RETURN NONE;", {
      rows: Array.from({ length: 100 }, (_, i) => ({
        id: user + String(i).padStart(3, "0"), user_id: user, scope: "user",
        payload: { userId: user }, embedding: packEmbedding(vector(i)), created_at: timestamp, updated_at: timestamp,
      })),
    });
    await seed("near", i => [1, (100 - i) * 1e-6, 0]);
    const near = await askUser(control, "near");
    assert.equal(near.length, 5);
    assert.deepEqual(await askUser(limited, "near"), near, "over-budget near ties keep SQL order");
    await seed("gone", i => [1, i / 100, 0]);
    let passes = 0, deleted = false;
    limited.vectorRows = async function* (sql, ...rest) {
      const scan = ++passes;
      yield* stream(sql, ...rest);
      // The first scan is the index load, the second the fallback.
      if (scan === 2) {
        deleted = true;
        await limited.writeIndex.statement({ removed: "gone000", userId: "gone" },
          () => original("DELETE semiote:gone000;", {}, "unrelated"));
      }
    };
    const afterDelete = await askUser(limited, "gone");
    assert.ok(deleted);
    assert.equal(passes, 3, "a deletion during the fallback forces one rescan");
    assert.deepEqual(afterDelete, await askUser(control, "gone"));
    assert.equal(afterDelete.length, 5);
    passes = 0;
    limited.vectorRows = async function* (sql, ...rest) {
      if (++passes === 1) await limited.writeIndex.statement({ semiote: "absent" }, async () => {});
      yield* stream(sql, ...rest);
    };
    await askUser(limited, "near");
    limited.vectorRows = (...args) => { passes++; return stream(...args); };
    passes = 0;
    await askUser(limited, "near");
    assert.equal(passes, 2, "an overtaken load must not mark the scope oversized");
    passes = 0;
    await askUser(limited, "near");
    assert.equal(passes, 1, "the current overflow skips the load");
    await askUser(limited, "gone");
    passes = 0;
    await askUser(limited, "near");
    assert.equal(passes, 2, "a second full load evicts the hint before vectors");
    limited.vectorRows = stream;
    await db.query("DELETE semiote WHERE user_id IN ['near', 'gone'];");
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
    const tieLookup = db.writeIndex.lookup;
    let tieLookups = 0;
    db.writeIndex.lookup = function (...args) { tieLookups++; return tieLookup.apply(this, args); };
    try { assert.deepEqual(await recall("batch"), byText); }
    finally { db.query = query; delete db.writeIndex.lookup; await Promise.all(writes); }
    assert.equal(tieLookups, 1, "a tie must not abandon its reduction for the index");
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
