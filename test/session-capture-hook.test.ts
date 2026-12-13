import { describe, it, expect, beforeEach, afterEach } from "vitest";
import { readFileSync } from "node:fs";
import path from "node:path";
import { claudeHooksAvailable } from "./helpers/skip-conditions.js";
import { startSessionEndHookFixture, transcripts } from "./helpers/session-end-hook.js";

const SKIP = !claudeHooksAvailable("runir-session-end.sh");
let hook: Awaited<ReturnType<typeof startSessionEndHookFixture>>;

beforeEach(async () => { hook = await startSessionEndHookFixture(); });
afterEach(async () => { await hook.close(); });

function run(transcript: string, sessionId: string) {
  return hook.run({
    session_id: sessionId,
    transcript_path: path.join(transcripts, transcript),
    stop_hook_active: true,
  }).finished();
}

describe.skipIf(SKIP)("session-end hook e2e", () => {
  it("successful capture — basic-conversation.jsonl → POST with 3 messages", async () => {
    const sessionId = "e2e-test-basic-001";
    await run("basic-conversation.jsonl", sessionId);

    expect(hook.requests.map(({ url }) => url)).toEqual(["/hooks/capture", "/hooks/session-end"]);
    const [capture, end] = hook.requests.map(({ payload }) => payload);
    expect(capture).toMatchObject({ sessionId, userId: "test-user" });
    expect(capture.messages).toHaveLength(3);
    expect(end).toMatchObject({ sessionId, userId: "test-user", messageOffset: 3 });
    expect(end.messages).toHaveLength(3);
  });

  it("all-filtered transcript → no POST sent", async () => {
    await run("non-message-types.jsonl", "e2e-test-filtered-001");

    // No capture POST. SessionEnd still closes the session with a sparse body.
    expect(hook.requests.map(({ url }) => url)).toEqual(["/hooks/session-end"]);
    expect(hook.requests[0].payload.messages).toEqual([{ role: "assistant", content: "[session ended]" }]);
  });

  it("state file updated after successful capture", async () => {
    const sessionId = "e2e-test-state-001";
    await run("basic-conversation.jsonl", sessionId);

    const state = JSON.parse(readFileSync(hook.stateFile, "utf8"));
    expect(state.sessions[sessionId].last_line).toBeGreaterThan(0);
    expect(state.sessions[sessionId].message_count).toBe(3);

    // A repeat sends only a close request with the final turn and the same offset.
    await run("basic-conversation.jsonl", sessionId);
    expect(hook.requests.map(({ url }) => url)).toEqual(["/hooks/capture", "/hooks/session-end", "/hooks/session-end"]);
    expect(hook.requests[2].payload.messageOffset).toBe(3);
    expect(hook.requests[2].payload.messages).toHaveLength(1);
    const repeated = JSON.parse(readFileSync(hook.stateFile, "utf8"));
    expect(repeated.sessions[sessionId].message_count).toBe(3);
  });
});
