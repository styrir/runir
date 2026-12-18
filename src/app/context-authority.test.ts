import { describe, expect, it, vi } from "vitest";
import { createContextAuthority, type ContextScope } from "./context-authority.js";

const first = { principalRef: "p1", userId: "u1", client: "codex", provider: "openai" };
const second = { principalRef: "p2", userId: "u2", client: "claude", provider: "anthropic" };
const project = "project:shared";
const denied = { ok: false, code: "context_denied" };
const privateResult = { items: ["private text"], count: 1 };

describe("local context authority", () => {
  it("scopes reads to the authenticated session and exact user, client, provider and project grant", async () => {
    const auth = createContextAuthority();
    const session = auth.bindSession({}, first);
    const other = auth.bindSession({}, second);
    const read = vi.fn((scope: ContextScope) => `${scope.userId}:${scope.project}`);
    expect(await auth.withContext(session, { project }, read)).toStrictEqual(denied);
    const approved = { ...first, project };
    const revoke = auth.grant(approved);
    approved.project = "project:substitute";
    auth.grant({ ...second, project });

    for (const impostor of [
      null, { ...session }, first, { ...first, project }, Object.create(session),
      createContextAuthority().bindSession({}, first),
      auth.bindSession({}, { ...first, principalRef: second.principalRef }),
      auth.bindSession({}, { ...first, userId: second.userId }),
      auth.bindSession({}, { ...first, client: second.client }),
      auth.bindSession({}, { ...first, provider: second.provider }),
    ]) {
      expect(await auth.withContext(impostor, { project }, read)).toStrictEqual(denied);
    }
    for (const forged of [
      {}, { project: "project:substitute" }, { project: `${project} ` }, Object.create({ project }),
      { project, userId: second.userId }, { project, principalRef: second.principalRef },
      { project, client: second.client }, { project, provider: second.provider },
      { project, sessionId: "switched" }, { project, get provider() { throw Error("untrusted"); } },
      new Proxy({ project }, { ownKeys() { throw Error("untrusted"); } }),
    ]) {
      expect(await auth.withContext(session, forged, read)).toStrictEqual(denied);
    }
    expect(read).not.toHaveBeenCalled();
    expect(await auth.withContext(session, { project }, read)).toStrictEqual({ ok: true, value: `u1:${project}` });
    expect(read).toHaveBeenCalledWith({ ...first, project });
    revoke();
    expect(await auth.withContext(session, { project }, read)).toStrictEqual(denied);
    expect(await auth.withContext(other, { project, ...second }, read)).toStrictEqual({ ok: true, value: `u2:${project}` });
    expect(read).toHaveBeenLastCalledWith({ ...second, project });
    expect(read).toHaveBeenCalledTimes(2);

    // Separate operation grants: context grants never satisfy passage reads and vice versa.
    const passageDenied = { ok: false, code: "passage_denied" };
    const passageRead = vi.fn((scope: ContextScope) => `passage:${scope.userId}:${scope.project}`);
    const revokeCtx = auth.grant({ ...first, project });
    expect(await auth.withPassage(session, { project }, passageRead)).toStrictEqual(passageDenied);
    expect(passageRead).not.toHaveBeenCalled();
    expect(() => auth.grant({ ...first, project, operation: "admin" as never })).toThrow(TypeError);
    const revokePassage = auth.grant({ ...first, project, operation: "passage" });
    expect(await auth.withPassage(session, { project }, passageRead)).toStrictEqual({
      ok: true,
      value: `passage:u1:${project}`,
    });
    expect(passageRead).toHaveBeenCalledOnce();
    revokeCtx();
    expect(await auth.withContext(session, { project }, read)).toStrictEqual(denied);
    expect(await auth.withPassage(session, { project }, passageRead)).toStrictEqual({
      ok: true,
      value: `passage:u1:${project}`,
    });
    revokePassage();
    expect(await auth.withPassage(session, { project }, passageRead)).toStrictEqual(passageDenied);
  });

  it("withholds pending results and errors after grant or session changes", async () => {
    const auth = createContextAuthority();
    const connection = {};
    const approved = { ...first, project };
    auth.grant({ ...second, project });
    const initial = auth.bindSession(connection, first);
    auth.grant(approved);
    const failed = () => Promise.reject(Error(JSON.stringify(privateResult)));
    expect(await auth.withContext(initial, { project }, failed)).toStrictEqual({ ok: false, code: "context_unavailable" });
    vi.useFakeTimers();
    try {
      for (const change of ["revoke", "reissue", "switch", "reconnect", "close", "expire", "reject"]) {
        const session = auth.bindSession(connection, first);
        const revoke = auth.grant(approved, Date.now() + 100);
        const gate = Promise.withResolvers<typeof privateResult>();
        const read = vi.fn(() => gate.promise);
        const pending = auth.withContext(session, { project }, read);
        expect(read).toHaveBeenCalledOnce();
        switch (change) {
          case "reissue": revoke(); auth.grant(approved); break;
          case "switch": auth.bindSession(connection, second); break;
          case "reconnect": auth.bindSession(connection, first); break;
          case "close": auth.endSession(connection); break;
          case "expire": vi.advanceTimersByTime(100); break;
          default: revoke();
        }
        if (change === "reject") gate.reject(Error(JSON.stringify(privateResult)));
        else gate.resolve(privateResult);
        expect(await pending, change).toStrictEqual(denied);
        if (change !== "reissue") expect(await auth.withContext(session, { project }, read)).toStrictEqual(denied);
        expect(read).toHaveBeenCalledOnce();
      }
      // In-flight passage revocation/reissue/switch/reconnect/close/expire/reject.
      const passageDenied = { ok: false, code: "passage_denied" };
      const passageSession = auth.bindSession(connection, first);
      const revokePassageErr = auth.grant({ ...approved, operation: "passage" });
      expect(await auth.withPassage(passageSession, { project }, failed)).toStrictEqual({
        ok: false,
        code: "passage_unavailable",
      });
      revokePassageErr();
      for (const change of ["revoke", "reissue", "switch", "reconnect", "close", "expire", "reject"]) {
        const session = auth.bindSession(connection, first);
        const revoke = auth.grant({ ...approved, operation: "passage" }, Date.now() + 100);
        const gate = Promise.withResolvers<typeof privateResult>();
        const read = vi.fn(() => gate.promise);
        const pending = auth.withPassage(session, { project }, read);
        expect(read).toHaveBeenCalledOnce();
        switch (change) {
          case "reissue": revoke(); auth.grant({ ...approved, operation: "passage" }); break;
          case "switch": auth.bindSession(connection, second); break;
          case "reconnect": auth.bindSession(connection, first); break;
          case "close": auth.endSession(connection); break;
          case "expire": vi.advanceTimersByTime(100); break;
          default: revoke();
        }
        if (change === "reject") gate.reject(Error(JSON.stringify(privateResult)));
        else gate.resolve(privateResult);
        expect(await pending, `passage:${change}`).toStrictEqual(passageDenied);
        if (change !== "reissue") expect(await auth.withPassage(session, { project }, read)).toStrictEqual(passageDenied);
        expect(read).toHaveBeenCalledOnce();
      }
    } finally {
      vi.useRealTimers();
    }
  });
});
