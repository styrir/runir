import { randomBytes } from "node:crypto";
import { createReadStream } from "node:fs";
import { mkdir, open, readdir, rename, rm, stat, truncate } from "node:fs/promises";
import type { FileHandle } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import { isProvenSourceTurn, userExtractionProject, type SourceTurn } from "./source-turn-identity.js";
import { redactSourceTurn } from "../shared/source-redaction.js";

const COMPACT_FILE_PREFIX = "turns.jsonl.compact.";

type ExtractionMarker = {
  op: "extracted"; id: string; userId: string; sessionId: string; hmac: string; keyFingerprint: string;
  userProject?: string; repeated?: true;
};

function contentKey(userId: string, project: string, fingerprint: string, hmac: string): string {
  return JSON.stringify([userId, project, fingerprint, hmac]);
}

function extractionMarker(turn: SourceTurn, repeated = false): ExtractionMarker {
  return { op: "extracted", id: turn.id, userId: turn.userId, sessionId: turn.sessionId,
    hmac: turn.contentHmac, keyFingerprint: turn.keyFingerprint, userProject: userExtractionProject(turn),
    repeated: repeated || undefined };
}

type SpoolEntry = { op: "put"; turn: SourceTurn; queuedAt?: string }
  | { op: "done" | "forget"; id: string }
  | ExtractionMarker;
type Pending = { offset: number; length: number; queuedAt: string; bytes: number; userProject?: string; userId: string; sessionId: string; hmac: string };
type AppendResult = { accepted: boolean[]; fresh: boolean[] };

export type SourceSpoolCounters = {
  appended: number;
  replayed: number;
  appendFailures: number;
  persistFailures: number;
  conflicts: number;
  pending: number;
  pendingBytes: number;
  oldestPendingAt?: string;
  oldestPendingAgeMs?: number;
};

/** Fsynced journal with bounded resident turn bodies. Pending metadata points to
 * journal offsets; drain reads one body at a time, up to its 1,000 / 64 MiB window. */
export class SourceTurnSpool {
  private readonly dir: string;
  private readonly file: string;
  private readonly pending = new Map<string, Pending>();
  private readonly knownIds = new Set<string>();
  private knownIdsSeeded = false;
  private readonly forgotten = new Set<string>();
  private readonly forgetting = new Map<string, number>();
  /** Tracks scope metadata for turns erased by rename when a subsequent dir fsync fails, so scope retry returns them. */
  private readonly unacknowledgedForgotten = new Map<string, { userId: string; sessionId: string }>();
  private readonly extracted = new Map<string, ExtractionMarker>();
  // Older journals can contain several actual extractions of the same text.
  private readonly userExtractions = new Map<string, number>();
  private readonly inFlight = new Map<string, Promise<unknown>>();
  private readonly activeReads = new Set<Promise<unknown>>();
  private serial: Promise<unknown> = Promise.resolve();
  private appendQueue: Array<{ turns: SourceTurn[]; resolve: (result: AppendResult) => void }> = [];
  private appendWriter: Promise<void> | undefined;
  private syncs = 0;
  private compactSequence = 0;
  private pendingDirSync = false;
  private rollbackFailed = false;
  private initialized = false;
  private readonly counts = { appended: 0, replayed: 0, appendFailures: 0, persistFailures: 0, conflicts: 0 };

  constructor(directory = process.env.RUNIR_SOURCE_SPOOL_DIR
    ?? join(homedir(), "Library", "Application Support", "Runir", "source-spool"),
    private readonly syncFile: (handle: FileHandle) => Promise<void> = (handle) => handle.sync()) {
    this.dir = directory;
    this.file = join(directory, "turns.jsonl");
  }

  private isForgottenOrForgetting(id: string): boolean {
    return this.forgotten.has(id) || this.forgetting.has(id);
  }

  private markForgetting(ids: Iterable<string>): void {
    for (const id of ids) this.forgetting.set(id, (this.forgetting.get(id) ?? 0) + 1);
  }

  private unmarkForgetting(ids: Iterable<string>): void {
    for (const id of ids) {
      const remaining = (this.forgetting.get(id) ?? 0) - 1;
      if (remaining > 0) this.forgetting.set(id, remaining);
      else this.forgetting.delete(id);
    }
  }

  syncCount(): number { return this.syncs; }

  /** Only a completed extraction is eligible for replay suppression. */
  async isExtracted(turn: SourceTurn): Promise<boolean> {
    return (await this.extractedBatch([turn]))[0] ?? false;
  }

  async extractedBatch(turns: SourceTurn[]): Promise<boolean[]> {
    await this.initialize();
    return this.sequence(async () => turns.map((turn) => {
      if (this.isForgottenOrForgetting(turn.id)) return false;
      const marker = this.extracted.get(turn.id);
      return marker?.userId === turn.userId && marker.hmac === turn.contentHmac
        && marker.keyFingerprint === turn.keyFingerprint;
    }));
  }

  /** The database snapshot is taken once, in journal order. New puts and markers
   * then extend the set. Tombstoned ids remain known for a live-row check. */
  async seedKnownIds(load: () => Promise<Array<{ id: string }>>): Promise<void> {
    await this.initialize();
    await this.sequence(async () => {
      if (this.knownIdsSeeded) return;
      for (const row of await load()) {
        this.knownIds.add(row.id);
      }
      this.knownIdsSeeded = true;
    });
  }

  private updateExtraction(id: string, next?: ExtractionMarker): void {
    const adjust = (marker: ExtractionMarker | undefined, delta: number) => {
      // A skipped copy blocks its own replay, but must never outlive the
      // original as a reason to suppress a new turn after Forget.
      if (!marker?.userProject || marker.repeated) return;
      const key = contentKey(marker.userId, marker.userProject, marker.keyFingerprint, marker.hmac);
      const count = (this.userExtractions.get(key) ?? 0) + delta;
      if (count) this.userExtractions.set(key, count);
      else this.userExtractions.delete(key);
    };
    adjust(this.extracted.get(id), -1);
    adjust(next, 1);
    if (next) this.extracted.set(id, next);
    else this.extracted.delete(id);
  }

  async seenCandidates(turns: SourceTurn[]): Promise<Array<{
    known: boolean; extracted: boolean; forgotten: boolean; repeated?: boolean;
  }>> {
    await this.initialize();
    return this.sequence(async () => turns.map((turn) => {
      const forgotten = this.isForgottenOrForgetting(turn.id);
      const marker = this.extracted.get(turn.id);
      const project = userExtractionProject(turn);
      const extracted = !forgotten && marker?.userId === turn.userId && marker.hmac === turn.contentHmac
        && marker.keyFingerprint === turn.keyFingerprint && marker.userProject === project;
      const repeated = !forgotten && project && (extracted
        ? marker.repeated || turn.identityQuality === "content_only"
        : this.userExtractions.has(contentKey(turn.userId, project, turn.keyFingerprint, turn.contentHmac)));
      return { known: !this.knownIdsSeeded || this.knownIds.has(turn.id), forgotten, extracted,
        ...(repeated ? { repeated: true } : {}) };
    }));
  }

  /** Acceptance is provisional until commitCapture has fsynced the journal. */
  async reserveCapture(turns: SourceTurn[]): Promise<AppendResult> {
    await this.initialize();
    return this.sequence(async () => {
      const accepted = turns.map((turn) => {
        if (this.isForgottenOrForgetting(turn.id)) return false;
        return true;
      });
      return { accepted, fresh: turns.map((turn, index) => accepted[index]!
        && (!this.pending.has(turn.id) || this.pending.get(turn.id)?.hmac !== turn.contentHmac)
        && turns.findIndex((item) => item.id === turn.id) === index) };
    });
  }

  async commitCapture(turns: SourceTurn[], completed: SourceTurn[], repeatedIds?: ReadonlySet<string>): Promise<void> {
    if (!turns.length && !completed.length) return;
    await this.initialize();
    try { await this.sequence(async () => {
      const staged = new Map<string, SourceTurn>();
      for (const turn of turns) {
        if (this.isForgottenOrForgetting(turn.id)) continue;
        const prior = this.pending.get(turn.id)?.hmac ?? staged.get(turn.id)?.contentHmac;
        if (!prior || prior !== turn.contentHmac) staged.set(turn.id, turn);
      }
      const puts = [...staged.values()];
      const markers = completed.filter((turn) => !this.isForgottenOrForgetting(turn.id))
        .map((turn) => extractionMarker(turn, repeatedIds?.has(turn.id)));
      if (!puts.length && !markers.length) return;
      const queuedAt = new Date().toISOString();
      const positions = await this.appendLines([
        ...puts.map((turn) => `${JSON.stringify({ op: "put", turn, queuedAt })}\n`),
        ...markers.map((marker) => `${JSON.stringify(marker)}\n`),
      ]);
      puts.forEach((turn, index) => {
        this.pending.set(turn.id, { ...positions[index]!, queuedAt, bytes: Buffer.byteLength(turn.content),
          userId: turn.userId, sessionId: turn.sessionId, hmac: turn.contentHmac });
        this.knownIds.add(turn.id);
        this.counts.appended++;
      });
      for (const marker of markers) {
        this.knownIds.add(marker.id);
        this.updateExtraction(marker.id, marker);
      }
    }); }
    catch (error) { this.counts.appendFailures += turns.length; throw error; }
  }

  async markExtracted(turns: SourceTurn[]): Promise<void> {
    if (!turns.length) return;
    await this.initialize();
    await this.sequence(async () => {
      const fresh = turns.filter((turn) => !this.isForgottenOrForgetting(turn.id) &&
        (this.extracted.get(turn.id)?.hmac !== turn.contentHmac
          || this.extracted.get(turn.id)?.userId !== turn.userId
          || this.extracted.get(turn.id)?.keyFingerprint !== turn.keyFingerprint));
      if (!fresh.length) return;
      const markers = fresh.map((turn) => extractionMarker(turn));
      await this.appendLines(markers.map((marker) => `${JSON.stringify(marker)}\n`));
      for (const marker of markers) {
        this.knownIds.add(marker.id);
        this.updateExtraction(marker.id, marker);
      }
    });
  }

  private sequence<T>(work: () => Promise<T>): Promise<T> {
    const next = this.serial.then(work, work);
    this.serial = next.catch(() => undefined);
    return next;
  }

  private async appendLines(lines: Iterable<string>): Promise<Array<{ offset: number; length: number }>> {
    if (this.rollbackFailed) throw new Error("source spool rollback failed");
    await this.flushDirSyncLocked();
    const handle = await open(this.file, "a", 0o600);
    let synced = false;
    let initialOffset: number | undefined;
    try {
      let offset = (await handle.stat()).size;
      initialOffset = offset;
      const positions: Array<{ offset: number; length: number }> = [];
      const chunks: string[] = [];
      for (const line of lines) {
        const length = Buffer.byteLength(line);
        positions.push({ offset, length });
        offset += length;
        chunks.push(line);
      }
      if (!chunks.length) return positions;
      await handle.writeFile(chunks.join(""), "utf8");
      await this.syncFile(handle);
      this.syncs++;
      synced = true;
      return positions;
    } catch (error) {
      // Unsynced marker bytes must not be carried into a later successful sync.
      if (initialOffset !== undefined) {
        try { await handle.truncate(initialOffset); }
        catch { this.rollbackFailed = true; }
      }
      throw error;
    } finally {
      // A close error after fsync cannot revoke a durable append.
      if (synced) await handle.close().catch(() => undefined);
      else await handle.close();
    }
  }

  async initialize(): Promise<void> {
    if (this.initialized) return;
    await this.sequence(async () => {
      if (this.initialized) return;
      await mkdir(this.dir, { recursive: true, mode: 0o700 });
      await this.cleanupCompactFilesLocked();
      const retainedRecordIds = new Set<string>();
      const { offset, remainderLength } = await this.forEachJournalLine((entry, rawLine, lineOffset) => {
        const length = rawLine.length;
        if (entry.op === "put") {
          retainedRecordIds.add(entry.turn.id);
          if (!this.forgotten.has(entry.turn.id)) {
            this.knownIds.add(entry.turn.id);
            this.pending.set(entry.turn.id, {
              offset: lineOffset, length, queuedAt: entry.queuedAt ?? entry.turn.occurredAt,
              bytes: Buffer.byteLength(entry.turn.content), userId: entry.turn.userId,
              sessionId: entry.turn.sessionId, hmac: entry.turn.contentHmac, userProject: userExtractionProject(entry.turn),
            });
          }
        } else if (entry.op === "extracted") {
          retainedRecordIds.add(entry.id);
          this.knownIds.add(entry.id);
          // Old capture markers follow their put in the same journal append.
          const put = this.pending.get(entry.id);
          if (put?.hmac === entry.hmac) entry.userProject ??= put.userProject;
          if (!this.forgotten.has(entry.id)) this.updateExtraction(entry.id, entry);
        } else {
          if (entry.op === "done") retainedRecordIds.add(entry.id);
          this.knownIds.add(entry.id);
          if (entry.op === "forget") this.forgotten.add(entry.id);
          this.pending.delete(entry.id);
          if (entry.op === "forget") this.updateExtraction(entry.id);
        }
      });
      if (remainderLength) await truncate(this.file, offset);
      if ([...this.forgotten].some((id) => retainedRecordIds.has(id))) {
        await this.compactJournalLocked([]);
      }
      await this.flushDirSyncLocked();
      this.counts.replayed += this.pending.size;
      this.initialized = true;
    });
  }

  async append(turn: SourceTurn): Promise<boolean> {
    return (await this.appendBatch([turn]))[0] ?? false;
  }

  async appendBatch(turns: SourceTurn[]): Promise<boolean[]> {
    return (await this.appendBatchWithFresh(turns)).accepted;
  }

  async appendBatchWithFresh(turns: SourceTurn[]): Promise<AppendResult> {
    try {
      for (const turn of turns) {
        if (!isProvenSourceTurn(turn) && redactSourceTurn(turn.content) !== turn.content) throw new Error("unredacted source turn");
      }
      await this.initialize();
      return await new Promise<AppendResult>((resolve) => {
        this.appendQueue.push({ turns, resolve });
        this.startAppendWriter();
      });
    } catch {
      this.counts.appendFailures += turns.length;
      return { accepted: turns.map(() => false), fresh: turns.map(() => false) };
    }
  }

  private startAppendWriter(): void {
    if (this.appendWriter) return;
    const writer = this.flushAppends();
    this.appendWriter = writer;
    void writer.finally(() => {
      this.appendWriter = undefined;
      if (this.appendQueue.length) this.startAppendWriter();
    });
  }

  private async flushAppends(): Promise<void> {
    // Allow simultaneous requests to join the same buffer. Requests arriving
    // during an in-flight sync are handled by the next iteration.
    await Promise.resolve();
    while (this.appendQueue.length) {
      const batch = this.appendQueue.splice(0);
      try {
        await this.sequence(async () => {
          const staged = new Map<string, SourceTurn>();
          const freshByRequest: boolean[][] = [];
          const accepted = batch.map(({ turns }) => {
            const fresh: boolean[] = [];
            freshByRequest.push(fresh);
            return turns.map((turn, turnIndex) => {
            if (this.isForgottenOrForgetting(turn.id)) { fresh[turnIndex] = false; return false; }
            const priorHmac = this.pending.get(turn.id)?.hmac ?? staged.get(turn.id)?.contentHmac;
            if (priorHmac && priorHmac !== turn.contentHmac) {
              this.counts.conflicts++;
              fresh[turnIndex] = false;
              return false;
            }
            fresh[turnIndex] = !priorHmac;
            if (!priorHmac) staged.set(turn.id, turn);
            return true;
            });
          });
          const fresh = [...staged.values()];
          if (fresh.length) {
            const queuedAt = new Date().toISOString();
            const positions = await this.appendLines(fresh.map((turn) => `${JSON.stringify({ op: "put", turn, queuedAt })}\n`));
            fresh.forEach((turn, index) => {
              this.pending.set(turn.id, {
                ...positions[index], queuedAt, bytes: Buffer.byteLength(turn.content),
                userId: turn.userId, sessionId: turn.sessionId, hmac: turn.contentHmac,
              });
              this.knownIds.add(turn.id);
              this.counts.appended++;
            });
          }
          batch.forEach((request, index) => request.resolve({ accepted: accepted[index]!, fresh: freshByRequest[index]! }));
        });
      } catch {
        for (const request of batch) {
          this.counts.appendFailures += request.turns.length;
          request.resolve({ accepted: request.turns.map(() => false), fresh: request.turns.map(() => false) });
        }
      }
    }
  }

  private async readTurn(entry: Pending): Promise<SourceTurn> {
    const handle = await open(this.file, "r");
    try {
      const body = Buffer.allocUnsafe(entry.length);
      let read = 0;
      while (read < body.length) {
        const result = await handle.read(body, read, body.length - read, entry.offset + read);
        if (!result.bytesRead) throw new Error("source spool journal truncated");
        read += result.bytesRead;
      }
      const line = JSON.parse(body.toString("utf8")) as SpoolEntry;
      if (line.op !== "put") throw new Error("source spool journal offset mismatch");
      return line.turn;
    } finally { await handle.close(); }
  }

  private async writeBuffer(handle: FileHandle, data: Buffer): Promise<void> {
    let written = 0;
    while (written < data.length) {
      const result = await handle.write(data, written, data.length - written);
      written += result.bytesWritten;
    }
  }

  private async syncDirectory(): Promise<void> {
    let dirHandle: FileHandle | undefined;
    try {
      dirHandle = await open(this.dir, "r");
      await dirHandle.sync();
    } catch (error) {
      const code = (error as NodeJS.ErrnoException).code;
      const winPermUnsupported = process.platform === "win32" && code === "EPERM";
      if (code !== "EISDIR" && code !== "EINVAL" && !winPermUnsupported) throw error;
    } finally {
      await dirHandle?.close().catch(() => undefined);
    }
  }

  private async cleanupCompactFilesLocked(): Promise<void> {
    for (const name of await readdir(this.dir)) {
      if (!name.startsWith(COMPACT_FILE_PREFIX)) continue;
      await rm(join(this.dir, name), { force: true });
      this.pendingDirSync = true;
    }
  }

  private async flushDirSyncLocked(): Promise<void> {
    if (!this.pendingDirSync) return;
    await this.syncDirectory();
    this.pendingDirSync = false;
  }

  private async forEachJournalLine(
    visit: (entry: SpoolEntry, rawLine: Buffer, offset: number) => Promise<void> | void,
  ): Promise<{ offset: number; remainderLength: number }> {
    let existingSize = 0;
    try { existingSize = (await stat(this.file)).size; }
    catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
    if (!existingSize) return { offset: 0, remainderLength: 0 };
    let offset = 0;
    let remainder = Buffer.alloc(0);
    for await (const chunk of createReadStream(this.file) as AsyncIterable<Buffer>) {
      const data = Buffer.concat([remainder, chunk]);
      let start = 0;
      for (let end = data.indexOf(10, start); end >= 0; end = data.indexOf(10, start)) {
        const rawLine = data.subarray(start, end + 1);
        const entry = JSON.parse(data.subarray(start, end).toString("utf8")) as SpoolEntry;
        await visit(entry, rawLine, offset);
        offset += rawLine.length;
        start = end + 1;
      }
      remainder = data.subarray(start);
    }
    return { offset, remainderLength: remainder.length };
  }

  private async compactJournalLocked(targetIds: Iterable<string>, trackUnacknowledged = false): Promise<void> {
    if (this.rollbackFailed) throw new Error("source spool rollback failed");
    const allForgotten = new Set<string>(this.forgotten);
    for (const id of targetIds) allForgotten.add(id);
    const erasedScopeMeta = new Map<string, { userId: string; sessionId: string }>();
    if (trackUnacknowledged) {
      for (const id of targetIds) {
        const meta = this.pending.get(id) ?? this.extracted.get(id);
        if (meta) erasedScopeMeta.set(id, { userId: meta.userId, sessionId: meta.sessionId });
      }
    }
    const compactPath = join(
      this.dir,
      `${COMPACT_FILE_PREFIX}${process.pid}.${++this.compactSequence}.${randomBytes(6).toString("hex")}.tmp`,
    );
    const keptPendingOffsets = new Map<string, { offset: number; length: number }>();
    let compactHandle: FileHandle | undefined;
    let renamed = false;
    try {
      compactHandle = await open(compactPath, "wx", 0o600);
      let nextOffset = 0;
      await this.forEachJournalLine(async (entry, rawLine) => {
        if (entry.op === "forget") {
          allForgotten.add(entry.id);
        } else if (entry.op === "put") {
          if (allForgotten.has(entry.turn.id)) {
            if (trackUnacknowledged && !erasedScopeMeta.has(entry.turn.id)) {
              erasedScopeMeta.set(entry.turn.id, { userId: entry.turn.userId, sessionId: entry.turn.sessionId });
            }
          } else {
            await this.writeBuffer(compactHandle!, rawLine);
            if (this.pending.has(entry.turn.id)) {
              keptPendingOffsets.set(entry.turn.id, { offset: nextOffset, length: rawLine.length });
            }
            nextOffset += rawLine.length;
          }
        } else if (allForgotten.has(entry.id)) {
          if (trackUnacknowledged && entry.op === "extracted" && !erasedScopeMeta.has(entry.id)) {
            erasedScopeMeta.set(entry.id, { userId: entry.userId, sessionId: entry.sessionId });
          }
        } else {
          await this.writeBuffer(compactHandle!, rawLine);
          nextOffset += rawLine.length;
        }
      });
      if (allForgotten.size > 0) {
        const tombstones = Buffer.from(
          [...allForgotten].map((id) => `${JSON.stringify({ op: "forget", id })}\n`).join(""),
          "utf8",
        );
        await this.writeBuffer(compactHandle, tombstones);
      }
      await this.syncFile(compactHandle);
      this.syncs++;
      await compactHandle.close();
      compactHandle = undefined;
      await rename(compactPath, this.file);
      renamed = true;
      this.pendingDirSync = true;
      for (const [id, meta] of erasedScopeMeta.entries()) {
        this.unacknowledgedForgotten.set(id, meta);
      }
      for (const id of allForgotten) {
        this.knownIds.add(id);
        this.forgotten.add(id);
        this.pending.delete(id);
        this.updateExtraction(id);
      }
      for (const [id, entry] of this.pending.entries()) {
        const updated = keptPendingOffsets.get(id);
        if (updated) this.pending.set(id, { ...entry, offset: updated.offset, length: updated.length });
      }
      await this.cleanupCompactFilesLocked();
      await this.flushDirSyncLocked();
    } finally {
      if (compactHandle) await compactHandle.close().catch(() => undefined);
      if (!renamed) await rm(compactPath, { force: true }).catch(() => undefined);
    }
  }

  async drain(write: (turn: SourceTurn) => Promise<unknown>, maxTurns = 1_000): Promise<void> {
    await this.initialize();
    const window = [...this.pending.entries()];
    let processed = 0;
    let bytes = 0;
    const done: string[] = [];
    const releases: Array<() => void> = [];
    for (const [id, entry] of window) {
      if (processed >= Math.min(maxTurns, 1_000) || bytes + entry.bytes > 64 * 1024 * 1024) break;
      processed++;
      bytes += entry.bytes;
      let resolve!: () => void;
      const registered = new Promise<void>((done) => { resolve = done; });
      let readDone!: () => void;
      const reading = new Promise<void>((done) => { readDone = done; });
      let currentEntry: Pending | undefined;
      const eligible = await this.sequence(async () => {
        currentEntry = this.pending.get(id);
        if (!currentEntry || this.isForgottenOrForgetting(id)) return false;
        this.inFlight.set(id, registered);
        this.activeReads.add(reading);
        return true;
      });
      if (!eligible || !currentEntry) continue;
      let turn: SourceTurn;
      try {
        try {
          turn = await this.readTurn(currentEntry);
        } finally {
          readDone();
          this.activeReads.delete(reading);
        }
        await write(turn);
        done.push(id);
      } catch (error) {
        this.counts.persistFailures++;
        if (error instanceof Error && error.name === "SourceTurnConflictError") this.counts.conflicts++;
      } finally {
        releases.push(() => { resolve(); this.inFlight.delete(id); });
      }
    }
    try {
      await this.sequence(async () => {
        const eligible = done.filter((id) => this.pending.has(id) && !this.isForgottenOrForgetting(id));
        if (eligible.length) {
          await this.appendLines(eligible.map((id) => `${JSON.stringify({ op: "done", id })}\n`));
          eligible.forEach((id) => this.pending.delete(id));
        }
      });
    } catch { this.counts.persistFailures += done.length; }
    finally { releases.forEach((release) => release()); }
  }

  private async quiesceAndForget(
    resolveTargetsLocked: () => Promise<string[]>,
    trackUnacknowledged = false,
  ): Promise<string[]> {
    await this.initialize();
    await this.appendWriter;
    const marked = new Set<string>();
    try {
      while (true) {
        const step = await this.sequence(async () => {
          if (this.rollbackFailed) throw new Error("source spool rollback failed");
          const matched = await resolveTargetsLocked();
          const newlyMarked: string[] = [];
          for (const id of matched) {
            if (!marked.has(id)) {
              marked.add(id);
              newlyMarked.push(id);
            }
          }
          if (newlyMarked.length) this.markForgetting(newlyMarked);
          if (marked.size) {
            const waits: Promise<unknown>[] = [];
            for (const id of marked) {
              const flight = this.inFlight.get(id);
              if (flight) waits.push(flight);
            }
            for (const read of this.activeReads) waits.push(read);
            if (waits.length) return { done: false as const, waits };
          }
          if (marked.size && [...marked].some((id) => !this.forgotten.has(id))) {
            await this.compactJournalLocked(marked, trackUnacknowledged);
          } else {
            await this.cleanupCompactFilesLocked();
            await this.flushDirSyncLocked();
          }
          if (trackUnacknowledged) {
            for (const id of marked) this.unacknowledgedForgotten.delete(id);
          }
          return { done: true as const, waits: [] as Promise<unknown>[] };
        });
        if (step.done) break;
        await Promise.all(step.waits.map((waiting) => waiting.catch(() => undefined)));
      }
      return [...marked];
    } finally {
      if (marked.size) this.unmarkForgetting(marked);
    }
  }

  async forget(ids: string[]): Promise<void> {
    const uniqueIds = [...new Set(ids.filter(Boolean))];
    await this.quiesceAndForget(async () => uniqueIds);
  }

  private async findScopeIdsLocked(
    matches: (meta: { userId: string; sessionId: string }) => boolean,
  ): Promise<string[]> {
    const found = new Set<string>();
    for (const [id, entry] of this.unacknowledgedForgotten.entries()) {
      if (matches(entry)) found.add(id);
    }
    for (const [id, entry] of this.pending.entries()) {
      if (matches(entry)) found.add(id);
    }
    for (const [id, entry] of this.extracted.entries()) {
      if (matches(entry)) found.add(id);
    }
    await this.forEachJournalLine((entry) => {
      if (entry.op === "put" && matches(entry.turn)) found.add(entry.turn.id);
      else if (entry.op === "extracted" && matches(entry)) found.add(entry.id);
    });
    return [...found];
  }

  async forgetSession(userId: string, sessionId: string): Promise<string[]> {
    return this.quiesceAndForget(
      () => this.findScopeIdsLocked((entry) => entry.userId === userId && entry.sessionId === sessionId),
      true,
    );
  }

  async forgetUser(userId: string): Promise<string[]> {
    return this.quiesceAndForget(
      () => this.findScopeIdsLocked((entry) => entry.userId === userId),
      true,
    );
  }

  snapshot(): SourceSpoolCounters {
    const pending = [...this.pending.values()];
    return {
      ...this.counts, pending: pending.length,
      pendingBytes: pending.reduce((sum, item) => sum + item.bytes, 0),
      oldestPendingAt: pending[0]?.queuedAt,
      oldestPendingAgeMs: pending[0] ? Math.max(0, Date.now() - Date.parse(pending[0].queuedAt)) : undefined,
    };
  }

  async journalBytes(): Promise<number> {
    try { return (await stat(this.file)).size; }
    catch { return 0; }
  }
}
