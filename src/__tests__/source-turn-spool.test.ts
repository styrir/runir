import { createHmac } from "node:crypto";
import { appendFile, mkdtemp, readdir, readFile, rm, stat, truncate, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import { SourceTurnSpool } from "../capture/source-turn-spool.js";
import { isProvenSourceTurn, prepareSourceTurn, type SourceTurn } from "../capture/source-turn-identity.js";
import { redactSourceTurnWithProof } from "../shared/source-redaction.js";
import { upsertSourceTurn } from "../storage/surreal/session-turn-store.js";
import type { SurrealClient } from "../storage/surreal/surreal-store.js";

const directories: string[] = [];
async function directory(): Promise<string> {
  const path = await mkdtemp(join(tmpdir(), "runir-source-spool-test-"));
  directories.push(path);
  return path;
}
afterEach(async () => {
  for (const path of directories.splice(0)) await rm(path, { recursive: true, force: true });
});
const turn = (overrides: Partial<Parameters<typeof prepareSourceTurn>[0]> = {}) => prepareSourceTurn({
  userId: "synthetic", client: "pi", sessionId: "s", turnKey: "pi:a", role: "user",
  content: "synthetic source text", occurredAt: "2026-09-25T00:00:00.000Z", scope: "user",
  ...overrides,
}, "synthetic-key");

describe("durable source spool", () => {
  it("commits put and extraction marker in one sync, with restart replay", async () => {
    const path = await directory();
    const item = turn();
    const spool = new SourceTurnSpool(path);
    expect((await spool.reserveCapture([item])).accepted).toEqual([true]);
    expect(spool.syncCount()).toBe(0);
    await spool.commitCapture([item], [item]);
    expect(spool.syncCount()).toBe(1);
    const restarted = new SourceTurnSpool(path);
    expect(await restarted.isExtracted(item)).toBe(true);
    expect(await restarted.seenCandidates([item])).toEqual([{ known: true, extracted: true, forgotten: false }]);

    // Neither a legacy put nor a project-only marker establishes automation.
    const projectKey = "project:one";
    const old = turn({ projectKey, turnKey: "old" });
    const journal = join(path, "turns.jsonl");
    await appendFile(journal, [
      { op: "put", turn: old },
      { op: "extracted", id: old.id, userId: old.userId, sessionId: old.sessionId,
        hmac: old.contentHmac, keyFingerprint: old.keyFingerprint, userProject: projectKey },
    ].map((entry) => JSON.stringify(entry) + "\n").join(""));
    const scheduled = (turnKey: string) => turn({ projectKey, turnKey, origin: "automation" });
    const first = scheduled("first");
    const copy = scheduled("copy");
    const next = new SourceTurnSpool(path);
    expect((await next.seenCandidates([first]))[0]?.repeated).toBeFalsy();
    await next.commitCapture([first], [first]);
    const loaded = new SourceTurnSpool(path);
    expect((await loaded.seenCandidates([copy]))[0]?.repeated).toBe(true);
    await loaded.commitCapture([copy], [copy], new Set([copy.id]));
    const recovered = new SourceTurnSpool(path);
    await recovered.forget([first.id]);
    const [replay, fresh] = await recovered.seenCandidates([copy, scheduled("fresh")]);
    expect(replay).toMatchObject({ extracted: true, repeated: true });
    expect(fresh?.repeated).toBeFalsy();
  });

  it.each([
    ["http://127.0.0.1/path", "http://[IP_1]/path"],
    ["http://127.0.0.1:7700/path", "http://[IP_1]:7700/path"],
    ["https://[2001:db8::1]/path", "https://[[IP_1]]/path"],
    ["https://[2001:db8::1]:7700/path", "https://[[IP_1]]:7700/path"],
  ])("drains proof-free IP URL replay through the retained-turn guard: %s", async (raw, stored) => {
    const path = await directory();
    const redacted = redactSourceTurnWithProof(raw);
    const item = prepareSourceTurn({
      userId: "synthetic", client: "pi", sessionId: "s", turnKey: "pi:a", role: "user",
      content: redacted.text, redactionProof: redacted.proof,
      occurredAt: "2026-09-25T00:00:00.000Z", scope: "user",
    }, "synthetic-key");
    const hmac = createHmac("sha256", "synthetic-key").update(stored).digest("hex");
    expect(item.content).toBe(stored);
    expect(item.contentHmac).toBe(hmac);
    expect(isProvenSourceTurn(item)).toBe(true);
    expect(await new SourceTurnSpool(path).append(item)).toBe(true);

    const query = vi.fn().mockResolvedValue([[]]);
    const db = { query } as unknown as SurrealClient;
    const replay = new SourceTurnSpool(path);
    await replay.initialize();
    expect(replay.snapshot()).toMatchObject({ pending: 1, replayed: 1 });
    const seen: SourceTurn[] = [];
    await replay.drain(async (replayed) => {
      seen.push(replayed);
      return upsertSourceTurn(db, replayed);
    });
    expect(seen).toHaveLength(1);
    expect(seen[0]).not.toHaveProperty("redactionProof");
    expect(isProvenSourceTurn(seen[0]!)).toBe(false);
    expect(seen[0]).toEqual(JSON.parse(JSON.stringify(item)));
    const write = query.mock.calls.find(([sql]) => String(sql).includes("CREATE type::record('session_turn', $id)"));
    expect(write?.[1]).toMatchObject({
      id: item.id, hmac, keyFingerprint: item.keyFingerprint, redactionVersion: item.redactionVersion,
      chunks: [{ id: `${item.id}_0`, index: 0, content: stored, norm: stored.toLowerCase() }],
    });
    expect(item.content).toBe(stored);
    expect(item.contentHmac).toBe(hmac);
    expect(replay.snapshot()).toMatchObject({ pending: 0, persistFailures: 0 });
    const final = new SourceTurnSpool(path);
    await final.initialize();
    expect(final.snapshot().pending).toBe(0);

    query.mockClear();
    const unredacted = { ...item, content: raw };
    await expect(upsertSourceTurn(db, unredacted)).rejects.toThrow("unredacted source turn");
    expect(query).not.toHaveBeenCalled();
    expect(await final.append(unredacted)).toBe(false);
    expect(final.snapshot().pending).toBe(0);
  });

  it("commits failed extraction puts once and leaves retry eligible", async () => {
    const path = await directory();
    const item = turn();
    const spool = new SourceTurnSpool(path);
    await spool.reserveCapture([item]);
    await spool.commitCapture([item], []);
    expect(spool.syncCount()).toBe(1);
    expect(await new SourceTurnSpool(path).isExtracted(item)).toBe(false);
  });

  it("supersedes an unextracted put with changed text and marks the new body durably", async () => {
    const path = await directory();
    const oldTurn = turn();
    const changed = prepareSourceTurn({ userId: "synthetic", client: "pi", sessionId: "s",
      turnKey: "pi:a", role: "user", content: "changed synthetic source text",
      occurredAt: "2026-09-25T00:00:00.000Z", scope: "user" }, "synthetic-key");
    const spool = new SourceTurnSpool(path);
    await spool.commitCapture([oldTurn], []); // put-only after an extraction failure
    expect((await spool.reserveCapture([changed])).accepted).toEqual([true]);
    await spool.commitCapture([changed], [changed]);
    const replay = new SourceTurnSpool(path);
    expect(await replay.isExtracted(changed)).toBe(true);
    expect(await replay.isExtracted(oldTurn)).toBe(false);
    const drained: string[] = [];
    await replay.drain(async (item) => { drained.push(item.content); return "inserted"; });
    expect(drained).toEqual([changed.content]);
    expect((await replay.reserveCapture([changed])).accepted).toEqual([true]);
    expect(await replay.isExtracted(changed)).toBe(true);
  });

  it("keeps a pre-sync crash retry eligible and a post-sync crash complete", async () => {
    const path = await directory();
    const item = turn();
    const interrupted = new SourceTurnSpool(path, async (handle) => {
      await handle.truncate(0); // Simulate losing all unsynced bytes on crash.
      throw new Error("crash before sync");
    });
    await expect(interrupted.commitCapture([item], [item])).rejects.toThrow();
    const retry = new SourceTurnSpool(path);
    expect(await retry.isExtracted(item)).toBe(false);
    await retry.commitCapture([item], [item]);
    expect(await new SourceTurnSpool(path).isExtracted(item)).toBe(true);
  });

  it("removes failed marker bytes before a durable put-only fallback", async () => {
    const path = await directory();
    const item = turn();
    let attempts = 0;
    const spool = new SourceTurnSpool(path, async (handle) => {
      if (++attempts === 1) throw new Error("synthetic commit failure");
      await handle.sync();
    });
    await expect(spool.commitCapture([item], [item])).rejects.toThrow("synthetic commit failure");
    await spool.commitCapture([item], []);
    const restarted = new SourceTurnSpool(path);
    expect(await restarted.isExtracted(item)).toBe(false);
    expect(restarted.snapshot().pending).toBe(1);
    await restarted.commitCapture([], [item]);
    expect(await new SourceTurnSpool(path).isExtracted(item)).toBe(true);
  });

  it("treats an id as unresolved until the seed completes", async () => {
    const spool = new SourceTurnSpool(await directory());
    const item = turn();
    expect(await spool.seenCandidates([item])).toEqual([{ known: true, extracted: false, forgotten: false }]);
    let release!: () => void;
    let entered!: () => void;
    const blocked = new Promise<void>((resolve) => { release = resolve; });
    const loading = new Promise<void>((resolve) => { entered = resolve; });
    const seeding = spool.seedKnownIds(async () => { entered(); await blocked; return []; });
    await loading;
    const racingCapture = spool.seenCandidates([item]);
    release();
    await seeding;
    expect(await racingCapture).toEqual([{ known: false, extracted: false, forgotten: false }]);
    expect(await spool.seenCandidates([item])).toEqual([{ known: false, extracted: false, forgotten: false }]);
  });

  it("seeds known ids once and keeps forgotten ids unresolved", async () => {
    const spool = new SourceTurnSpool(await directory());
    const item = turn();
    let loads = 0;
    await spool.seedKnownIds(async () => { loads++; return [{ id: item.id,
      userId: item.userId, hmac: item.contentHmac, keyFingerprint: item.keyFingerprint }]; });
    await spool.seedKnownIds(async () => { loads++; return []; });
    expect(loads).toBe(1);
    expect(await spool.seenCandidates([item])).toEqual([{ known: true, extracted: false, forgotten: false }]);
    await spool.forget([item.id]);
    expect(await spool.seenCandidates([item])).toEqual([{ known: true, extracted: false, forgotten: true }]);
  });

  it("trusts a matching marker over a stale startup row snapshot", async () => {
    const spool = new SourceTurnSpool(await directory());
    const item = turn();
    await spool.commitCapture([item], [item]);
    await spool.seedKnownIds(async () => [{ id: item.id, userId: "other",
      hmac: item.contentHmac, keyFingerprint: item.keyFingerprint }]);
    expect(await spool.seenCandidates([item])).toEqual([{ known: true, extracted: true, forgotten: false }]);
  });
  it("retains known ids beyond the former 4096-entry boundary", async () => {
    const spool = new SourceTurnSpool(await directory());
    const item = turn();
    await spool.seedKnownIds(async () => [item, ...Array.from({ length: 5_000 }, (_, index) => ({ id: `other-${index}` }))]);
    expect(await spool.seenCandidates([item])).toEqual([{ known: true, extracted: false, forgotten: false }]);
  });
  it("marks only one concurrent append of the same turn as fresh", async () => {
    const spool = new SourceTurnSpool(await directory());
    const [first, retry] = await Promise.all([
      spool.appendBatchWithFresh([turn()]), spool.appendBatchWithFresh([turn()]),
    ]);
    expect(first.accepted).toEqual([true]);
    expect(retry.accepted).toEqual([true]);
    expect([first.fresh[0], retry.fresh[0]].sort()).toEqual([false, true]);
    expect(spool.snapshot().appended).toBe(1);
  });

  it("marks extraction separately from persistence and clears it on session forget", async () => {
    const path = await directory();
    const spool = new SourceTurnSpool(path);
    const extractedTarget = turn({ userId: "u-north", sessionId: "sess-1", turnKey: "pi:ext", content: "MARKER_EXTRACTED_TARGET_200" });
    const drainedOnlyTarget = turn({ userId: "u-north", sessionId: "sess-1", turnKey: "pi:drained", content: "MARKER_DRAINED_TARGET_201" });
    const pendingTarget = turn({ userId: "u-north", sessionId: "sess-1", turnKey: "pi:pending", content: "MARKER_PENDING_TARGET_202" });
    const prefixSiblingDrained = turn({ userId: "u-north", sessionId: "sess-10", turnKey: "pi:sib-d", content: "MARKER_PREFIX_SIBLING_DRAINED_203" });
    const prefixSiblingPending = turn({ userId: "u-north", sessionId: "sess-10", turnKey: "pi:sib-p", content: "MARKER_PREFIX_SIBLING_PENDING_204" });
    const otherUserSameSession = turn({ userId: "u-south", sessionId: "sess-1", turnKey: "pi:south", content: "MARKER_OTHER_USER_205" });
    const prefixUserSibling = turn({ userId: "u-north-2", sessionId: "sess-1", turnKey: "pi:north2", content: "MARKER_PREFIX_USER_206" });

    expect(await spool.appendBatch([extractedTarget, drainedOnlyTarget, prefixSiblingDrained])).toEqual([true, true, true]);
    await spool.drain(async () => "inserted");
    expect(await spool.isExtracted(extractedTarget)).toBe(false);
    await spool.markExtracted([extractedTarget]);
    expect(await spool.isExtracted(extractedTarget)).toBe(true);
    expect(await spool.appendBatch([pendingTarget, prefixSiblingPending, otherUserSameSession, prefixUserSibling])).toEqual([true, true, true, true]);

    const forgotSess = await spool.forgetSession("u-north", "sess-1");
    expect(forgotSess.sort()).toEqual([extractedTarget.id, drainedOnlyTarget.id, pendingTarget.id].sort());
    expect(await spool.isExtracted(extractedTarget)).toBe(false);
    const afterSessRaw = await readFile(join(path, "turns.jsonl"), "utf8");
    expect(afterSessRaw).not.toContain("MARKER_EXTRACTED_TARGET_200");
    expect(afterSessRaw).not.toContain("MARKER_DRAINED_TARGET_201");
    expect(afterSessRaw).not.toContain("MARKER_PENDING_TARGET_202");
    expect(afterSessRaw).toContain("MARKER_PREFIX_SIBLING_DRAINED_203");
    expect(afterSessRaw).toContain("MARKER_PREFIX_SIBLING_PENDING_204");
    expect(afterSessRaw).toContain("MARKER_OTHER_USER_205");
    expect(afterSessRaw).toContain("MARKER_PREFIX_USER_206");
    expect(await spool.forgetSession("u-north", "sess-1")).toEqual([]);

    const forgotUser = await spool.forgetUser("u-north");
    expect(forgotUser.sort()).toEqual([prefixSiblingDrained.id, prefixSiblingPending.id].sort());
    const afterUserRaw = await readFile(join(path, "turns.jsonl"), "utf8");
    expect(afterUserRaw).not.toContain("MARKER_PREFIX_SIBLING_DRAINED_203");
    expect(afterUserRaw).not.toContain("MARKER_PREFIX_SIBLING_PENDING_204");
    expect(afterUserRaw).toContain("MARKER_OTHER_USER_205");
    expect(afterUserRaw).toContain("MARKER_PREFIX_USER_206");

    const restarted = new SourceTurnSpool(path);
    await restarted.initialize();
    const surviving: string[] = [];
    await restarted.drain(async (item) => { surviving.push(item.content); });
    expect(surviving).toEqual(["MARKER_OTHER_USER_205", "MARKER_PREFIX_USER_206"]);
    expect(await restarted.append(drainedOnlyTarget)).toBe(false);
    expect(await restarted.append(prefixSiblingDrained)).toBe(false);
  });
  it("replays an extraction-complete marker after restart", async () => {
    const path = await directory();
    const item = turn();
    const first = new SourceTurnSpool(path);
    await first.append(item);
    await first.markExtracted([item]);
    const restarted = new SourceTurnSpool(path);
    expect(await restarted.isExtracted(item)).toBe(true);
  });
  it("fsyncs before acceptance, replays after a restart and tombstones after persistence", async () => {
    const path = await directory();
    const first = new SourceTurnSpool(path);
    expect(await first.append(turn())).toBe(true);
    expect(await first.journalBytes()).toBeGreaterThan(0);
    const replay = new SourceTurnSpool(path);
    await replay.initialize();
    expect(replay.snapshot()).toMatchObject({ pending: 1, replayed: 1 });
    const seen: string[] = [];
    await replay.drain(async (item) => { seen.push(item.id); });
    expect(seen).toEqual([turn().id]);
    const final = new SourceTurnSpool(path);
    await final.initialize();
    expect(final.snapshot().pending).toBe(0);
  });

  it("group commits concurrent appends and resolves each only after its own sync", async () => {
    const path = await directory();
    let syncs = 0;
    let entered!: () => void;
    let release!: () => void;
    const atFirstSync = new Promise<void>((resolve) => { entered = resolve; });
    const hold = new Promise<void>((resolve) => { release = resolve; });
    const spool = new SourceTurnSpool(path, async (handle) => {
      syncs++;
      if (syncs === 1) { entered(); await hold; }
      await handle.sync();
    });
    const first = spool.append(turn());
    await atFirstSync;
    const secondTurn = prepareSourceTurn({ userId: "synthetic", client: "pi", sessionId: "s",
      turnKey: "pi:b", role: "user", content: "second synthetic source", occurredAt: "2026-09-25T00:00:00.000Z",
      scope: "user" }, "synthetic-key");
    let secondDone = false;
    const second = spool.append(secondTurn).then((accepted) => { secondDone = true; return accepted; });
    release();
    expect(await first).toBe(true);
    expect(secondDone).toBe(false);
    expect(await second).toBe(true);
    expect(syncs).toBe(2);
    const replay = new SourceTurnSpool(path);
    await replay.initialize();
    expect(replay.snapshot().pending).toBe(2);
  });

  it("uses at most two syncs for concurrent requests and rejects a mismatched proof", async () => {
    const spool = new SourceTurnSpool(await directory());
    const turns = Array.from({ length: 12 }, (_, index) => prepareSourceTurn({
      userId: "synthetic", client: "pi", sessionId: "group", turnKey: `pi:${index}`,
      role: "user", content: `source ${index}`, occurredAt: "2026-09-25T00:00:00.000Z", scope: "user",
    }, "synthetic-key"));
    expect((await Promise.all(turns.map((item) => spool.append(item)))).every(Boolean)).toBe(true);
    expect(spool.syncCount()).toBeLessThanOrEqual(2);
    const forged = { ...turns[0]!, content: "password: synthetic-secret-value", redactionProof: turns[0]!.redactionProof };
    expect(await spool.append(forged)).toBe(false);
  });

  it("rejects every waiter when its shared sync fails", async () => {
    const spool = new SourceTurnSpool(await directory(), async () => { throw new Error("synthetic sync failure"); });
    const turns = Array.from({ length: 4 }, (_, index) => prepareSourceTurn({
      userId: "synthetic", client: "pi", sessionId: "failure", turnKey: `pi:${index}`,
      role: "user", content: `source ${index}`, occurredAt: "2026-09-25T00:00:00.000Z", scope: "user",
    }, "synthetic-key"));
    expect(await Promise.all(turns.map((item) => spool.append(item)))).toEqual([false, false, false, false]);
    expect(spool.snapshot()).toMatchObject({ pending: 0, appended: 0, appendFailures: 4 });
  });

  it("syncs a drain window once and replays every turn if the done sync fails", async () => {
    const path = await directory();
    let syncs = 0;
    const spool = new SourceTurnSpool(path, async (handle) => {
      syncs++;
      if (syncs === 2) throw new Error("synthetic crash before done sync");
      await handle.sync();
    });
    const turns = [turn(), prepareSourceTurn({ userId: "synthetic", client: "pi", sessionId: "s",
      turnKey: "pi:b", role: "user", content: "second source", occurredAt: "2026-09-25T00:00:00.000Z",
      scope: "user" }, "synthetic-key")];
    expect((await spool.appendBatch(turns)).every(Boolean)).toBe(true);
    const durableBytes = (await stat(join(path, "turns.jsonl"))).size;
    await spool.drain(async () => undefined);
    expect(syncs).toBe(2);
    await truncate(join(path, "turns.jsonl"), durableBytes);
    const replay = new SourceTurnSpool(path);
    await replay.initialize();
    expect(replay.snapshot().pending).toBe(2);
    await replay.drain(async () => undefined);
    const final = new SourceTurnSpool(path);
    await final.initialize();
    expect(final.snapshot().pending).toBe(0);
  });

  it("does not complete forget until its tombstone is synced", async () => {
    const path = await directory();
    let syncs = 0;
    let entered!: () => void;
    let release!: () => void;
    const atTombstoneSync = new Promise<void>((resolve) => { entered = resolve; });
    const hold = new Promise<void>((resolve) => { release = resolve; });
    const spool = new SourceTurnSpool(path, async (handle) => {
      syncs++;
      if (syncs === 2) { entered(); await hold; }
      await handle.sync();
    });
    await spool.append(turn());
    let completed = false;
    const forgetting = spool.forgetSession("synthetic", "s").then(() => { completed = true; });
    await atTombstoneSync;
    expect(completed).toBe(false);
    release();
    await forgetting;
    expect(syncs).toBe(2);
    const replay = new SourceTurnSpool(path);
    await replay.initialize();
    expect(replay.snapshot().pending).toBe(0);

    const failPath = await directory();
    let failSyncs = 0;
    const failingSpool = new SourceTurnSpool(failPath, async (handle) => {
      failSyncs++;
      if (failSyncs === 2) throw new Error("synthetic forget sync failure");
      await handle.sync();
    });
    const target = turn({ sessionId: "s-fail", turnKey: "pi:fail-target", content: "MARKER_FAIL_TARGET_300" });
    const neighbor = turn({ sessionId: "s-keep", turnKey: "pi:fail-keep", content: "MARKER_FAIL_NEIGHBOR_304" });
    expect(await failingSpool.appendBatch([target, neighbor])).toEqual([true, true]);
    await expect(failingSpool.forgetSession("synthetic", "s-fail")).rejects.toThrow("synthetic forget sync failure");
    expect(await readdir(failPath)).toEqual(["turns.jsonl"]);
    expect(failingSpool.snapshot().pending).toBe(2);
    const retryIds = await failingSpool.forgetSession("synthetic", "s-fail");
    expect(retryIds).toEqual([target.id]);
    expect(await readdir(failPath)).toEqual(["turns.jsonl"]);
    const afterRetryRaw = await readFile(join(failPath, "turns.jsonl"), "utf8");
    expect(afterRetryRaw).not.toContain("MARKER_FAIL_TARGET_300");
    expect(afterRetryRaw).toContain("MARKER_FAIL_NEIGHBOR_304");

    await writeFile(
      join(failPath, "turns.jsonl.compact.88888.1.stale.tmp"),
      '{"op":"put","turn":{"content":"MARKER_STALE_INPROCESS_TEMP_305"}}\n',
      "utf8",
    );
    expect(await failingSpool.forgetSession("synthetic", "s-nonexistent")).toEqual([]);
    expect(await readdir(failPath)).toEqual(["turns.jsonl"]);

    let dirSyncAttempts = 0;
    const realSyncDirectory = failingSpool["syncDirectory"].bind(failingSpool);
    failingSpool["syncDirectory"] = async () => {
      dirSyncAttempts++;
      if (dirSyncAttempts === 1) throw new Error("synthetic dir sync failure");
      return realSyncDirectory();
    };
    await failingSpool.markExtracted([neighbor]);
    await expect(failingSpool.forgetSession("synthetic", "s-keep")).rejects.toThrow("synthetic dir sync failure");
    expect(await failingSpool.isExtracted(neighbor)).toBe(false);
    expect(await failingSpool.append(neighbor)).toBe(false);
    const postFailAppend = turn({ sessionId: "s-after-dirsync", turnKey: "pi:after-ds", content: "MARKER_AFTER_DIRSYNC_307" });
    expect(await failingSpool.append(postFailAppend)).toBe(true);
    expect(dirSyncAttempts).toBe(2);
    expect(await failingSpool.forgetSession("synthetic", "s-keep")).toEqual([neighbor.id]);
    expect(await failingSpool.forgetSession("synthetic", "s-keep")).toEqual([]);

    const restarted = new SourceTurnSpool(failPath);
    await restarted.initialize();
    expect(restarted.snapshot().pending).toBe(1);
    const restartedRaw = await readFile(join(failPath, "turns.jsonl"), "utf8");
    expect(restartedRaw).not.toContain("MARKER_FAIL_NEIGHBOR_304");
    expect(restartedRaw).toContain("MARKER_AFTER_DIRSYNC_307");

    const rollbackPath = await directory();
    const rollbackSpool = new SourceTurnSpool(rollbackPath, async (handle) => {
      handle.truncate = async () => { throw new Error("synthetic truncate failure"); };
      throw new Error("synthetic append sync failure");
    });
    expect(await rollbackSpool.append(turn({ sessionId: "s-rb", turnKey: "pi:rb", content: "MARKER_ROLLBACK_FAIL_306" }))).toBe(false);
    await expect(rollbackSpool.forgetSession("synthetic", "s-nonexistent")).rejects.toThrow("source spool rollback failed");
    await expect(rollbackSpool.forget([])).rejects.toThrow("source spool rollback failed");
  });

  it("retains a failed write for replay and honors a forget tombstone", async () => {
    const path = await directory();
    const spool = new SourceTurnSpool(path);
    const targetInitial = turn({ content: "MARKER_INITIAL_FORGET_101" });
    const targetSuperseded = turn({ content: "MARKER_SUPERSEDED_FORGET_102" });
    const neighbor = turn({ sessionId: "s-keep", turnKey: "pi:keep", content: "MARKER_NEIGHBOR_KEEP_103" });
    await spool.commitCapture([targetInitial], []);
    await spool.commitCapture([targetSuperseded], []);
    await spool.append(neighbor);
    await spool.drain(async () => { throw new Error("synthetic DB failure"); });
    expect(spool.snapshot()).toMatchObject({ pending: 2, persistFailures: 2 });
    await spool.forget([targetSuperseded.id]);
    const files = await readdir(path);
    expect(files).toEqual(["turns.jsonl"]);
    const raw = await readFile(join(path, "turns.jsonl"), "utf8");
    expect(raw).not.toContain("MARKER_INITIAL_FORGET_101");
    expect(raw).not.toContain("MARKER_SUPERSEDED_FORGET_102");
    expect(raw).toContain("MARKER_NEIGHBOR_KEEP_103");
    expect(raw).toContain(`"op":"forget","id":"${targetSuperseded.id}"`);
    const replay = new SourceTurnSpool(path);
    await replay.initialize();
    expect(replay.snapshot().pending).toBe(1);
    const drained: string[] = [];
    await replay.drain(async (item) => { drained.push(item.content); });
    expect(drained).toEqual(["MARKER_NEIGHBOR_KEEP_103"]);
    expect(await replay.append(targetSuperseded)).toBe(false);
    expect(await readFile(join(path, "turns.jsonl"), "utf8")).not.toContain("MARKER_SUPERSEDED_FORGET_102");
  });

  it("refuses same-ID different-HMAC text while the turn is pending", async () => {
    const path = await directory();
    const spool = new SourceTurnSpool(path);
    const original = turn();
    expect(await spool.append(original)).toBe(true);
    const conflict = { ...original, content: "different synthetic text", contentHmac: "different-synthetic-hmac" };
    expect(await spool.append(conflict)).toBe(false);
    expect(spool.snapshot()).toMatchObject({ pending: 1, conflicts: 1 });
  });

  it("counts failed appends and never accepts an unfsynced turn", async () => {
    const path = await directory();
    const file = join(path, "occupied");
    await writeFile(file, "synthetic");
    const spool = new SourceTurnSpool(file);
    expect(await spool.append(turn())).toBe(false);
    expect(spool.snapshot()).toMatchObject({ appendFailures: 1, pending: 0 });
  });

  it("waits for an in-flight write before the forget tombstone and rejects replay", async () => {
    const path = await directory();
    const spool = new SourceTurnSpool(path);
    const target = turn({ content: "MARKER_INFLIGHT_TARGET_401" });
    const neighbor = turn({ sessionId: "s-keep", turnKey: "pi:keep", content: "MARKER_NEIGHBOR_402" });
    const concurrentNeighbor = turn({ sessionId: "s-concurrent", turnKey: "pi:concurrent", content: "MARKER_CONCURRENT_APPEND_403" });
    await spool.appendBatch([target, neighbor]);
    await spool.markExtracted([target]);
    let finish!: () => void;
    let started!: () => void;
    const writing = new Promise<void>((resolve) => { finish = resolve; });
    const begun = new Promise<void>((resolve) => { started = resolve; });
    const drainedIds: string[] = [];
    const draining = spool.drain(async (item) => {
      drainedIds.push(item.id);
      if (item.id === target.id) { started(); await writing; }
    });
    await begun;
    let forgot = false;
    const forgetting = spool.forget([target.id]).then(() => { forgot = true; });
    await Promise.resolve();
    expect(forgot).toBe(false);
    expect(await spool.seenCandidates([target])).toEqual([{ known: true, extracted: false, forgotten: true }]);
    expect(await spool.isExtracted(target)).toBe(false);
    const concurrentAppended = spool.append(concurrentNeighbor);
    const concurrentTargetResend = spool.append(target);
    finish();
    const [neighborAccepted, targetResendAccepted] = await Promise.all([
      concurrentAppended, concurrentTargetResend, draining, forgetting,
    ]);
    expect(neighborAccepted).toBe(true);
    expect(targetResendAccepted).toBe(false);
    expect(drainedIds).toEqual([target.id, neighbor.id]);
    expect(spool.snapshot()).toMatchObject({ pending: 1, persistFailures: 0 });
    const raw = await readFile(join(path, "turns.jsonl"), "utf8");
    expect(raw).not.toContain("MARKER_INFLIGHT_TARGET_401");
    expect(raw).toContain("MARKER_NEIGHBOR_402");
    expect(raw).toContain("MARKER_CONCURRENT_APPEND_403");
    const ops = raw.trim().split("\n").map((line) => (JSON.parse(line) as { op: string }).op);
    expect(ops.every((op) => ["put", "done", "extracted", "forget"].includes(op))).toBe(true);
    const replay = new SourceTurnSpool(path);
    await replay.initialize();
    expect(await replay.append(target)).toBe(false);
    const replayDrained: string[] = [];
    await replay.drain(async (item) => { replayDrained.push(item.content); });
    expect(replayDrained).toEqual(["MARKER_CONCURRENT_APPEND_403"]);
  });

  it("serializes forget after eligibility and before the body write", async () => {
    const path = await directory();
    const spool = new SourceTurnSpool(path);
    await spool.append(turn());
    const rows = new Set<string>();
    let release!: () => void;
    let entered!: () => void;
    const pause = new Promise<void>((resolve) => { release = resolve; });
    const atRead = new Promise<void>((resolve) => { entered = resolve; });
    const original = spool["readTurn"].bind(spool);
    spool["readTurn"] = async (entry) => { entered(); await pause; return original(entry); };
    const draining = spool.drain(async (item) => { rows.add(item.id); });
    await atRead;
    const forgetting = spool.forget([turn().id]).then(() => { rows.delete(turn().id); });
    release();
    await Promise.all([draining, forgetting]);
    expect(rows.size).toBe(0);
    expect(spool.snapshot().pending).toBe(0);

    const multiPath = await directory();
    const multiSpool = new SourceTurnSpool(multiPath);
    const firstNeighbor = turn({ sessionId: "s-n1", turnKey: "pi:n1", content: "MARKER_MULTI_N1_404" });
    const middleTarget = turn({ sessionId: "s-target", turnKey: "pi:mid", content: "MARKER_MULTI_TARGET_405" });
    const trailingNeighbor = turn({ sessionId: "s-n2", turnKey: "pi:n2", content: "MARKER_MULTI_N2_406" });
    await multiSpool.appendBatch([firstNeighbor, middleTarget, trailingNeighbor]);
    let atFirstWrite!: () => void;
    let releaseFirstWrite!: () => void;
    const firstWriteStarted = new Promise<void>((resolve) => { atFirstWrite = resolve; });
    const firstWriteHold = new Promise<void>((resolve) => { releaseFirstWrite = resolve; });
    const drainedContents: string[] = [];
    const multiDrain = multiSpool.drain(async (item) => {
      drainedContents.push(item.content);
      if (item.id === firstNeighbor.id) { atFirstWrite(); await firstWriteHold; }
    });
    await firstWriteStarted;
    await multiSpool.forget([middleTarget.id]);
    releaseFirstWrite();
    await multiDrain;
    expect(drainedContents).toEqual(["MARKER_MULTI_N1_404", "MARKER_MULTI_N2_406"]);
    expect(multiSpool.snapshot()).toMatchObject({ pending: 0, persistFailures: 0 });
    const multiRaw = await readFile(join(multiPath, "turns.jsonl"), "utf8");
    expect(multiRaw).not.toContain("MARKER_MULTI_TARGET_405");
    expect(multiRaw).toContain("MARKER_MULTI_N1_404");
    expect(multiRaw).toContain("MARKER_MULTI_N2_406");
  });

  it("spools beyond the 1,000-turn worker batch without dropping a turn", async () => {
    const path = await directory();
    const spool = new SourceTurnSpool(path);
    const turns = Array.from({ length: 1_001 }, (_, index) => prepareSourceTurn({
      userId: "synthetic", client: "pi", sessionId: "full-queue", turnKey: `pi:${index}`,
      role: "user", content: `synthetic turn ${index}`, occurredAt: "2026-09-25T00:00:00.000Z", scope: "user",
    }, "synthetic-key"));
    expect((await spool.appendBatch(turns)).every(Boolean)).toBe(true);
    expect(spool.snapshot().pending).toBe(1_001);
    expect(spool.snapshot().pendingBytes).toBe(turns.reduce((sum, item) => sum + Buffer.byteLength(item.content), 0));
    expect(spool.snapshot().oldestPendingAgeMs).toBeGreaterThanOrEqual(0);
    const restarted = new SourceTurnSpool(path);
    await restarted.initialize();
    expect(restarted.snapshot()).toMatchObject({ pending: 1_001, replayed: 1_001 });
    expect([...restarted["pending"].values()].every((item) => !("turn" in item))).toBe(true);
    let written = 0;
    await spool.drain(async () => { written++; });
    expect(written).toBe(1_000);
    expect(spool.snapshot().pending).toBe(1);
    await spool.drain(async () => { written++; });
    expect(written).toBe(1_001);
    expect(spool.snapshot().pending).toBe(0);
  });

  it("limits each journal drain window to 64 MiB without rejecting fsynced appends", async () => {
    const spool = new SourceTurnSpool(await directory());
    const turns = Array.from({ length: 260 }, (_, index) => prepareSourceTurn({
      userId: "synthetic", client: "pi", sessionId: "byte-window", turnKey: `pi:${index}`,
      role: "user", content: "x".repeat(256 * 1024),
      occurredAt: "2026-09-25T00:00:00.000Z", scope: "user",
    }, "synthetic-key"));
    expect((await spool.appendBatch(turns)).every(Boolean)).toBe(true);
    expect(spool.snapshot().pendingBytes).toBeGreaterThan(64 * 1024 * 1024);
    let written = 0;
    await spool.drain(async () => { written++; });
    expect(written).toBeGreaterThan(0);
    expect(written).toBeLessThan(260);
    await spool.drain(async () => { written++; });
    expect(written).toBe(260);
    expect(spool.snapshot().pendingBytes).toBe(0);
  });

  it("truncates an unacknowledged torn final line before the next append", async () => {
    const path = await directory();
    const first = new SourceTurnSpool(path);
    await first.append(turn());
    await appendFile(join(path, "turns.jsonl"), '{"op":"put","turn":');
    const replay = new SourceTurnSpool(path);
    await replay.initialize();
    expect(replay.snapshot().pending).toBe(1);
    const next = prepareSourceTurn({
      userId: "synthetic", client: "pi", sessionId: "s", turnKey: "pi:b", role: "assistant",
      content: "another synthetic turn", occurredAt: "2026-09-25T00:00:00.000Z", scope: "user",
    }, "synthetic-key");
    expect(await replay.append(next)).toBe(true);
    const final = new SourceTurnSpool(path);
    await final.initialize();
    expect(final.snapshot().pending).toBe(2);

    const recoveryPath = await directory();
    const legacyForgotten = turn({ sessionId: "s-legacy", turnKey: "pi:legacy-forget", content: "MARKER_LEGACY_FORGOTTEN_302" });
    const survivingNeighbor = turn({ sessionId: "s-keep", turnKey: "pi:legacy-keep", content: "MARKER_SURVIVING_NEIGHBOR_303" });
    await writeFile(join(recoveryPath, "turns.jsonl"), [
      JSON.stringify({ op: "put", turn: legacyForgotten, queuedAt: "2026-09-25T00:00:00.000Z" }),
      JSON.stringify({ op: "put", turn: survivingNeighbor, queuedAt: "2026-09-25T00:00:01.000Z" }),
      JSON.stringify({ op: "forget", id: legacyForgotten.id }),
      '{"op":"put","turn":',
    ].join("\n"), "utf8");
    await writeFile(
      join(recoveryPath, "turns.jsonl.compact.99999.1.deadbeef.tmp"),
      '{"op":"put","turn":{"content":"MARKER_TEMP_LEFTOVER_301"}}\n',
      "utf8",
    );
    const recovered = new SourceTurnSpool(recoveryPath);
    await recovered.initialize();
    expect(await readdir(recoveryPath)).toEqual(["turns.jsonl"]);
    const recoveredRaw = await readFile(join(recoveryPath, "turns.jsonl"), "utf8");
    expect(recoveredRaw).not.toContain("MARKER_TEMP_LEFTOVER_301");
    expect(recoveredRaw).not.toContain("MARKER_LEGACY_FORGOTTEN_302");
    expect(recoveredRaw).toContain("MARKER_SURVIVING_NEIGHBOR_303");
    expect(recoveredRaw).toContain(`"op":"forget","id":"${legacyForgotten.id}"`);
    expect(recovered.snapshot().pending).toBe(1);
    const drained: string[] = [];
    await recovered.drain(async (item) => { drained.push(item.content); });
    expect(drained).toEqual(["MARKER_SURVIVING_NEIGHBOR_303"]);
    expect(await recovered.append(legacyForgotten)).toBe(false);
  });
});
