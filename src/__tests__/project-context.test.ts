import { get_encoding } from "tiktoken";
import { expect, it, vi } from "vitest";
import { createContextAuthority } from "../app/context-authority.js";
import { createProjectContextService, type RankedProjectReader } from "../app/project-context.js";

const project = "project:alpha";
const principal = { userId: "u", principalRef: "p", client: "codex", provider: "openai" };
const request = { task: "fix indexing", project, token_budget: 500 };
const fact = {
  userId: "u", project, scope: "user", active: true, sourceType: "semiote",
  text: "index by key", id: "z", score: 2, raw_source_text: "private", path: "/private",
} as const;
const item = { text: fact.text, source: { type: "semiote", id: "z" } };
const denied = { ok: false, code: "context_denied" };
const unavailable = { ok: false, code: "context_unavailable" };
const success = (items: unknown[], truncated = false) => ({ ok: true, value: { items, truncated } });

function setup() {
  const auth = createContextAuthority();
  const session = auth.bindSession({}, principal);
  const revoke = auth.grant({ ...principal, project });
  const read = vi.fn<RankedProjectReader>().mockResolvedValue({ hits: [fact], hasMore: false });
  return { auth, session, revoke, read, ...createProjectContextService(auth.withContext, read) };
}

it("binds ranked reads to each recipient and suppresses revoked context and truncation counts", async () => {
  const { auth, session, revoke, read, assemble, snapshot } = setup();
  const other = { ...principal, client: "claude", provider: "anthropic" };
  const second = auth.bindSession({}, other);
  expect(await assemble(second, request)).toStrictEqual(denied);
  expect(await assemble(session, { ...request, project: "project:other" })).toStrictEqual(denied);
  expect(await assemble(session, { ...request, includeActivity: true })).toStrictEqual({ ok: false, code: "context_invalid" });
  expect(read).not.toHaveBeenCalled();

  auth.grant({ ...other, project });
  for (const [handle, recipient] of [[session, principal], [second, other]]) {
    expect(await assemble(handle, request)).toStrictEqual(success([item]));
    expect(read).toHaveBeenLastCalledWith({
      scope: { ...recipient, project }, task: request.task, includeActivity: false,
      expandProjects: false, order: "score-desc,id-asc", limit: 50,
    });
  }
  const gate = Promise.withResolvers<Awaited<ReturnType<RankedProjectReader>>>();
  read.mockReturnValueOnce(gate.promise);
  const pending = assemble(session, request);
  expect(read).toHaveBeenCalledTimes(3);
  revoke();
  gate.resolve({ hits: [fact], hasMore: true });
  expect(await pending).toStrictEqual(denied);
  expect(snapshot()).toMatchObject({
    operations: { assemble: 6 }, outcomes: { denied: 3, ok: 2, invalid: 1 }, truncations: 0,
  });
});

it("fits the serialized Unicode envelope at the exact boundary without reordering or refilling", async () => {
  const { session, read, assemble, snapshot } = setup();
  const encoder = get_encoding("cl100k_base");
  const count = (value: unknown) => encoder.encode(JSON.stringify(value), [], []).length;
  const text = "🧭漢字\n\"\\<|endoftext|>".repeat(3);
  const prefix = [item, { text, source: { type: "semiote", id: "A" } }];
  const full = success([...prefix, { text: "tail", source: { type: "semiote", id: "a" } }]);
  const run = (token_budget: number) => assemble(session, { ...request, token_budget });
  try {
    const floor = count(success([]));
    for (const invalid of [floor - 1, 50.5, Infinity]) {
      expect(await run(invalid)).toStrictEqual({ ok: false, code: "context_invalid" });
    }
    expect(read).not.toHaveBeenCalled();
    read.mockResolvedValue({ hits: [
      { ...fact, id: "a", score: 1, text: "tail" }, { ...fact, id: "A", score: 1, text }, fact,
    ], hasMore: false });
    expect(await run(count(full))).toStrictEqual(full);
    const budget = count(full) - 1;
    const cut = await run(budget);
    expect(count(cut)).toBeLessThanOrEqual(budget);
    expect(cut).toStrictEqual(success(prefix, true));
    expect(await run(count(success(prefix, true)) - 1)).toStrictEqual(success([item], true));
    read.mockResolvedValue({ hits: [{ ...fact, text: text.repeat(1000) }, { ...fact, id: "a", score: 1 }], hasMore: false });
    expect(await run(500)).toStrictEqual(success([], true));
    expect(await run(floor)).toStrictEqual(success([], true));
    expect(snapshot().truncations).toBe(4);
  } finally {
    encoder.free();
  }
});

it("distinguishes no matches from reader failures and rejects mixed or unapproved sources", async () => {
  const { session, read, assemble, snapshot } = setup();
  read.mockResolvedValueOnce({ hits: [], hasMore: false });
  expect(await assemble(session, request)).toStrictEqual(success([]));
  read.mockRejectedValueOnce(Error("private error"));
  expect(await assemble(session, request)).toStrictEqual(unavailable);
  const violations = [
    { project: "project:other" }, { userId: "v" }, { scope: "session" }, { active: false },
    { sourceType: "activity" }, { id: "/private" }, { score: NaN },
  ];
  for (const fields of violations) {
    read.mockResolvedValueOnce({ hits: [fact, { ...fact, id: "b", ...fields }], hasMore: false });
    expect(await assemble(session, request), JSON.stringify(fields)).toStrictEqual(unavailable);
  }
  expect(snapshot().outcomes).toMatchObject({ empty: 1, unavailable: violations.length + 1 });
});
