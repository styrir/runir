import { describe, it, expect, beforeEach, afterEach } from "vitest";
import { existsSync, writeFileSync } from "node:fs";
import path from "node:path";
import { claudeHooksAvailable } from "./helpers/skip-conditions.js";
import { startSessionEndHookFixture, transcripts } from "./helpers/session-end-hook.js";

const SKIP = !claudeHooksAvailable("runir-session-end.sh");
const basic = path.join(transcripts, "basic-conversation.jsonl");
let hook: Awaited<ReturnType<typeof startSessionEndHookFixture>>;

beforeEach(async () => { hook = await startSessionEndHookFixture(); });
afterEach(async () => { await hook.close(); });

function expectSparseClose() {
  // Missing or filtered content skips capture. SessionEnd sends a fallback to close the session.
  expect(hook.requests.map(({ url }) => url)).toEqual(["/hooks/session-end"]);
  expect(hook.requests[0].payload.messages).toEqual([{ role: "assistant", content: "[session ended]" }]);
}

describe.skipIf(SKIP)("session-end hook failure modes", () => {
  it("missing transcript_path in stdin → exits 0, no POST", async () => {
    await hook.run({ session_id: "fail-test-001" }).finished();
    expectSparseClose();
  });

  it("transcript_path pointing to non-existent file → exits 0, no POST", async () => {
    await hook.run({
      session_id: "fail-test-002",
      transcript_path: path.join(hook.home, "missing.jsonl"),
    }).finished();
    expectSparseClose();
  });

  it("empty transcript file → exits 0, no POST", async () => {
    const emptyFile = path.join(hook.home, "empty.jsonl");
    writeFileSync(emptyFile, "");
    await hook.run({ session_id: "fail-test-003", transcript_path: emptyFile }).finished();
    expectSparseClose();
  });

  it("server returns 500 → exits 0, state NOT updated", async () => {
    hook.failSessionEnd(500);
    await hook.run({
      session_id: "fail-test-004",
      transcript_path: basic,
      stop_hook_active: true,
    }).finished();

    expect(hook.requests.map(({ url }) => url)).toEqual(["/hooks/capture", "/hooks/session-end"]);
    expect(hook.workerLog()).toContain("http=500");
    expect(existsSync(hook.stateFile)).toBe(false);
  });

  it("server times out → exits 0", { timeout: 30000 }, async () => {
    const pending = hook.holdSessionEnd();
    const worker = hook.run({
      session_id: "fail-test-005",
      transcript_path: basic,
      stop_hook_active: true,
    });

    const [response] = await Promise.all([pending, worker.parent]);
    expect(response.destroyed).toBe(false);
    response.destroy();
    await worker.finished();
    expect(hook.workerLog()).toContain("http=000");
    expect(existsSync(hook.stateFile)).toBe(false);
  });

  it("all messages filtered → exits 0, no POST", async () => {
    await hook.run({
      session_id: "fail-test-006",
      transcript_path: path.join(transcripts, "non-message-types.jsonl"),
    }).finished();
    expectSparseClose();
  });

  it("hook stdout is empty — no context injection", async () => {
    const stdout = await hook.run({
      session_id: "fail-test-007",
      transcript_path: basic,
      stop_hook_active: true,
    }).finished();
    expect(stdout).toBe("");
    expect(hook.requests.map(({ url }) => url)).toEqual(["/hooks/capture", "/hooks/session-end"]);
  });

  it("stop_hook_active: true in stdin is ignored — hook still runs normally", async () => {
    await hook.run({
      session_id: "fail-test-008",
      transcript_path: basic,
      stop_hook_active: true,
    }).finished();
    expect(hook.requests.map(({ url }) => url)).toEqual(["/hooks/capture", "/hooks/session-end"]);
    const payload = hook.requests[1].payload;
    expect(payload).toMatchObject({ sessionId: "fail-test-008", userId: "test-user" });
    expect(payload.messages).toHaveLength(3);
  });
});
