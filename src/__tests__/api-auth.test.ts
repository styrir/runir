import { createHash } from "node:crypto";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { Hono } from "hono";
import { createApiAuthMiddleware } from "../app/auth.js";
import {
  getRequestAuth,
  loadScopedServicePolicy,
} from "../app/scoped-authority.js";
import { loadClaudeHttpHookPolicy } from "../app/claude-http-hook.js";

const ORIGINAL_ENV = {
  NODE_ENV: process.env.NODE_ENV,
  RUNIR_API_KEY: process.env.RUNIR_API_KEY,
  RUNIR_REQUIRE_API_KEY: process.env.RUNIR_REQUIRE_API_KEY,
  RUNIR_HOST: process.env.RUNIR_HOST,
  RUNIR_SCOPED_AUTH_ENABLED: process.env.RUNIR_SCOPED_AUTH_ENABLED,
  RUNIR_SCOPED_GRANTS: process.env.RUNIR_SCOPED_GRANTS,
  RUNIR_CONTEXT_GRANTS: process.env.RUNIR_CONTEXT_GRANTS,
  RUNIR_CLAUDE_HTTP_HOOK_ENABLED: process.env.RUNIR_CLAUDE_HTTP_HOOK_ENABLED,
  RUNIR_CLAUDE_HTTP_HOOK_GRANTS: process.env.RUNIR_CLAUDE_HTTP_HOOK_GRANTS,
  MAINTENANCE_SECRET: process.env.MAINTENANCE_SECRET,
  RUNIR_EVIDENCE_SECRET: process.env.RUNIR_EVIDENCE_SECRET,
};

const sha = (value: string) => createHash("sha256").update(value).digest("hex");
const hookToken = (ch: string) => `rhk_${ch.repeat(64)}`;
const storeToken = (ch: string) => `rst_${ch.repeat(64)}`;
const ctxToken = (ch: string) => `rctx_${ch.repeat(64)}`;
const claudeHttpToken = (ch: string) => `rhh_${ch.repeat(64)}`;
const LOOPBACK_PEER = { incoming: { socket: { remoteAddress: "127.0.0.1" } } };
const FUTURE_EXPIRY = Date.now() + 3_600_000;

function makeApp(scopedPolicy?: ReturnType<typeof loadScopedServicePolicy>) {
  const app = new Hono();
  app.use("*", scopedPolicy !== undefined ? createApiAuthMiddleware({ scopedPolicy }) : createApiAuthMiddleware());
  const ok = (c: any) => c.json({ ok: true, auth: getRequestAuth(c.req.raw) ?? null });
  app.get("/health", ok);
  app.get("/ready", ok);
  app.post("/hooks/recall", ok);
  app.post("/hooks/capture", ok);
  app.post("/hooks/session-end", ok);
  app.post("/hooks/feedback", ok);
  app.get("/hooks/traces", ok);
  app.get("/hooks/source-spool", ok);
  app.post("/hooks/maintenance", ok);
  app.post("/hooks/evidence", ok);
  app.post("/hooks/enroll", ok);
  app.post("/memory/store", ok);
  app.post("/memory/search", ok);
  app.post("/memory/think", ok);
  app.post("/memory/list", ok);
  app.get("/memory/get/:id", ok);
  app.post("/memory/forget", ok);
  app.get("/memory/lineage/:id", ok);
  app.get("/admin/retrieval-stats", ok);
  app.post("/debug/ping", ok);
  return app;
}

describe("api auth middleware", () => {
  beforeEach(() => {
    delete process.env.RUNIR_API_KEY;
    delete process.env.RUNIR_REQUIRE_API_KEY;
    delete process.env.RUNIR_HOST;
    delete process.env.RUNIR_SCOPED_AUTH_ENABLED;
    delete process.env.RUNIR_SCOPED_GRANTS;
    delete process.env.RUNIR_CONTEXT_GRANTS;
    delete process.env.RUNIR_CLAUDE_HTTP_HOOK_ENABLED;
    delete process.env.RUNIR_CLAUDE_HTTP_HOOK_GRANTS;
    delete process.env.MAINTENANCE_SECRET;
    delete process.env.RUNIR_EVIDENCE_SECRET;
    process.env.NODE_ENV = "test";
  });

  afterEach(() => {
    for (const [key, val] of Object.entries(ORIGINAL_ENV)) {
      if (val === undefined) delete process.env[key];
      else process.env[key] = val;
    }
  });

  it("keeps /health and /ready public", async () => {
    process.env.NODE_ENV = "production";
    const app = makeApp();

    expect((await app.request("/health")).status).toBe(200);
    expect((await app.request("/ready")).status).toBe(200);
  });

  it("allows local/test requests when no API key is configured", async () => {
    const app = makeApp();
    const response = await app.request("/memory/search", { method: "POST" });

    expect(response.status).toBe(200);
  });

  it("fails closed in production when the API key is missing", async () => {
    process.env.NODE_ENV = "production";
    const app = makeApp();
    const response = await app.request("/memory/search", { method: "POST" });

    expect(response.status).toBe(503);
  });

  it("rejects protected routes without a matching bearer token", async () => {
    process.env.RUNIR_API_KEY = "top-secret";
    const app = makeApp();

    expect((await app.request("/memory/search", { method: "POST" })).status).toBe(401);
    expect((
      await app.request("/memory/search", {
        method: "POST",
        headers: { Authorization: "Bearer wrong" },
      })
    ).status).toBe(401);

    // Scoped policy startup validation must fail closed (entire snapshot rejected)
    // on malformed JSON, empty list, unknown/mixed operations, projectless hook grant,
    // invalid expiry, duplicate hashes, secret/context collisions, or non-loopback bind.
    const validHookGrant = {
      tokenSha256: sha(hookToken("1")),
      userId: "u-north",
      client: "claudecode",
      provider: "anthropic",
      project: "project:north",
      operations: ["hook:recall"],
      expiresAtMs: FUTURE_EXPIRY,
    };
    const validStoreGrant = {
      tokenSha256: sha(storeToken("2")),
      userId: "u-north",
      client: "claudecode",
      provider: "anthropic",
      project: "project:north",
      operations: ["memory:store"],
      expiresAtMs: FUTURE_EXPIRY,
    };
    const baseEnv: NodeJS.ProcessEnv = {
      RUNIR_API_KEY: "top-secret",
      RUNIR_HOST: "127.0.0.1",
      RUNIR_SCOPED_AUTH_ENABLED: "1",
      MAINTENANCE_SECRET: "maint-secret",
      RUNIR_EVIDENCE_SECRET: "evid-secret",
      RUNIR_CONTEXT_GRANTS: JSON.stringify([{
        tokenSha256: sha(ctxToken("9")),
        userId: "u-north",
        client: "claudecode",
        provider: "anthropic",
        project: "project:north",
        expiresAtMs: FUTURE_EXPIRY,
      }]),
    };

    for (const badConfig of [
      "{",
      "[]",
      JSON.stringify([{ ...validHookGrant, operations: ["hook:recall", "memory:store"] }]),
      JSON.stringify([{ ...validHookGrant, operations: ["admin:export"] }]),
      JSON.stringify([{ ...validHookGrant, project: null }]),
      JSON.stringify([{ ...validHookGrant, expiresAtMs: 0 }]),
      JSON.stringify([{ ...validHookGrant, extraField: true }]),
      JSON.stringify([validHookGrant, { ...validStoreGrant, tokenSha256: validHookGrant.tokenSha256 }]),
      JSON.stringify([{ ...validHookGrant, tokenSha256: sha("top-secret") }]),
      JSON.stringify([{ ...validHookGrant, tokenSha256: sha("maint-secret") }]),
      JSON.stringify([{ ...validHookGrant, tokenSha256: sha("evid-secret") }]),
      JSON.stringify([{ ...validHookGrant, tokenSha256: sha(ctxToken("9")) }]),
    ]) {
      expect(loadScopedServicePolicy({ ...baseEnv, RUNIR_SCOPED_GRANTS: badConfig }), badConfig).toBeNull();
    }
    expect(loadScopedServicePolicy({ ...baseEnv, RUNIR_HOST: "0.0.0.0", RUNIR_SCOPED_GRANTS: JSON.stringify([validHookGrant]) })).toBeNull();
    expect(loadScopedServicePolicy({ ...baseEnv, RUNIR_API_KEY: undefined, RUNIR_SCOPED_GRANTS: JSON.stringify([validHookGrant]) })).toBeNull();
    expect(loadScopedServicePolicy({ ...baseEnv, RUNIR_SCOPED_AUTH_ENABLED: "0", RUNIR_SCOPED_GRANTS: JSON.stringify([validHookGrant]) })).toBeNull();

    // A grant may list several exact canonical project keys instead of one `project`.
    // Empty, duplicate, non-canonical or mixed lists reject the whole snapshot.
    const { project: _single, ...grantWithoutProject } = validHookGrant;
    const multiHookGrant = { ...grantWithoutProject, projects: ["project:north", "project:south"] };
    expect(loadScopedServicePolicy({ ...baseEnv, RUNIR_SCOPED_GRANTS: JSON.stringify([multiHookGrant]) })).not.toBeNull();
    for (const badProjects of [
      { ...multiHookGrant, projects: [] },
      { ...multiHookGrant, projects: ["project:north", "project:north"] },
      { ...multiHookGrant, projects: ["North"] },
      { ...multiHookGrant, projects: ["project:North"] },
      { ...multiHookGrant, projects: [" project:north"] },
      { ...multiHookGrant, projects: ["git:NOT-A-FINGERPRINT"] },
      { ...multiHookGrant, projects: [null] },
      { ...multiHookGrant, projects: "project:north" },
      { ...multiHookGrant, project: "project:north" },
      { ...validStoreGrant, project: undefined, projects: [null] },
    ]) {
      expect(loadScopedServicePolicy({ ...baseEnv, RUNIR_SCOPED_GRANTS: JSON.stringify([badProjects]) }), JSON.stringify(badProjects)).toBeNull();
    }

    // Cross-operation, transport, prefix, expiry, revocation, and rollback denials.
    process.env.RUNIR_HOST = "127.0.0.1";
    process.env.RUNIR_SCOPED_AUTH_ENABLED = "1";
    process.env.RUNIR_SCOPED_GRANTS = JSON.stringify([
      validHookGrant,
      validStoreGrant,
      { ...validHookGrant, tokenSha256: sha(hookToken("3")), expiresAtMs: Date.now() - 1000 },
    ]);
    const policy = loadScopedServicePolicy();
    expect(policy).not.toBeNull();
    const scopedApp = makeApp(policy);

    const call = (method: string, path: string, token: string, peer: unknown = LOOPBACK_PEER, extraHeaders: Record<string, string> = {}) =>
      scopedApp.request(path, {
        method,
        headers: { Authorization: `Bearer ${token}`, ...extraHeaders },
      }, peer);

    // Hook recall-only token denied on capture, session-end, store, general reads, traces, admin, debug, maintenance/evidence.
    for (const [method, path] of [
      ["POST", "/hooks/capture"],
      ["POST", "/hooks/session-end"],
      ["POST", "/hooks/feedback"],
      ["GET", "/hooks/traces"],
      ["GET", "/hooks/source-spool"],
      ["POST", "/hooks/maintenance"],
      ["POST", "/hooks/evidence"],
      ["POST", "/hooks/enroll"],
      ["POST", "/memory/store"],
      ["POST", "/memory/search"],
      ["POST", "/memory/think"],
      ["POST", "/memory/list"],
      ["GET", "/memory/get/fact-1"],
      ["POST", "/memory/forget"],
      ["GET", "/memory/lineage/fact-1"],
      ["GET", "/admin/retrieval-stats"],
      ["POST", "/debug/ping"],
    ]) {
      const res = await call(method, path, hookToken("1"));
      expect(res.status, `hook->${method} ${path}`).toBe(403);
      expect(res.headers.get("Cache-Control")).toBe("no-store");
    }

    // Store token denied on all hooks, general reads, admin, debug.
    for (const [method, path] of [
      ["POST", "/hooks/recall"],
      ["POST", "/hooks/capture"],
      ["POST", "/hooks/session-end"],
      ["POST", "/memory/search"],
      ["GET", "/memory/get/fact-1"],
      ["POST", "/memory/forget"],
      ["GET", "/admin/retrieval-stats"],
    ]) {
      expect((await call(method, path, storeToken("2"))).status, `store->${method} ${path}`).toBe(403);
    }

    // Context token never authorizes general/hook/store routes.
    expect((await call("POST", "/hooks/recall", ctxToken("9"))).status).toBe(401);
    expect((await call("POST", "/memory/store", ctxToken("9"))).status).toBe(401);

    // Claude HTTP hook token (`rhh_*`) never authorizes general, hook, store, or dedicated-secret routes.
    for (const [method, path] of [
      ["POST", "/hooks/recall"],
      ["POST", "/hooks/capture"],
      ["POST", "/hooks/session-end"],
      ["POST", "/memory/store"],
      ["POST", "/memory/search"],
      ["GET", "/admin/retrieval-stats"],
    ]) {
      expect((await call(method, path, claudeHttpToken("8"))).status, `rhh->${method} ${path}`).toBe(401);
    }
    expect((await call("POST", "/hooks/maintenance", claudeHttpToken("8"))).status).toBe(403);

    // Claude HTTP hook startup policy is disabled by default and fail-closed on invalid/colliding snapshots.
    expect(loadClaudeHttpHookPolicy()).toBeNull();
    process.env.RUNIR_CLAUDE_HTTP_HOOK_ENABLED = "1";
    const validHttpGrant = {
      tokenSha256: sha(claudeHttpToken("8")),
      userId: "u-north",
      client: "claudecode",
      provider: "anthropic",
      project: "project:north",
      operations: ["hook:claude_user_prompt_submit"],
      expiresAtMs: FUTURE_EXPIRY,
      locality: "cloud",
    };
    for (const badGrants of [
      "",
      "{",
      "[]",
      JSON.stringify([{ ...validHttpGrant, client: "codex" }]),
      JSON.stringify([{ ...validHttpGrant, operations: ["hook:recall"] }]),
      JSON.stringify([{ ...validHttpGrant, project: null }]),
      JSON.stringify([{ ...validHttpGrant, expiresAtMs: 0 }]),
      JSON.stringify([{ ...validHttpGrant, extra: true }]),
      JSON.stringify([validHttpGrant, validHttpGrant]),
      JSON.stringify([{ ...validHttpGrant, tokenSha256: sha("top-secret") }]),
      JSON.stringify([{ ...validHttpGrant, tokenSha256: sha(hookToken("1")) }]),
      JSON.stringify([{ ...validHttpGrant, tokenSha256: sha(ctxToken("9")) }]),
    ]) {
      const prevCtxGrants = process.env.RUNIR_CONTEXT_GRANTS;
      process.env.RUNIR_CONTEXT_GRANTS = JSON.stringify([{
        tokenSha256: sha(ctxToken("9")),
        userId: "u-north",
        client: "codex",
        provider: "openai",
        project: "project:north",
        expiresAtMs: FUTURE_EXPIRY,
      }]);
      try {
        process.env.RUNIR_CLAUDE_HTTP_HOOK_GRANTS = badGrants;
        expect(loadClaudeHttpHookPolicy(), badGrants.slice(0, 80)).toBeNull();
      } finally {
        if (prevCtxGrants === undefined) delete process.env.RUNIR_CONTEXT_GRANTS;
        else process.env.RUNIR_CONTEXT_GRANTS = prevCtxGrants;
      }
    }
    process.env.RUNIR_CLAUDE_HTTP_HOOK_GRANTS = JSON.stringify([validHttpGrant]);
    process.env.RUNIR_HOST = "0.0.0.0";
    expect(loadClaudeHttpHookPolicy()).toBeNull();
    process.env.RUNIR_HOST = "127.0.0.1";
    // Explicit non-loopback bindHost argument or missing RUNIR_API_KEY fails closed even with ENABLED=1.
    expect(loadClaudeHttpHookPolicy(process.env, "192.0.2.1")).toBeNull();
    const prevKeyForHttp = process.env.RUNIR_API_KEY;
    delete process.env.RUNIR_API_KEY;
    try {
      expect(loadClaudeHttpHookPolicy()).toBeNull();
    } finally {
      process.env.RUNIR_API_KEY = prevKeyForHttp;
    }
    const httpPolicy = loadClaudeHttpHookPolicy();
    expect(httpPolicy).not.toBeNull();
    // Non-rhh tokens, non-loopback peers, and proxy headers fail closed.
    expect(httpPolicy!.authenticate(hookToken("1"), "127.0.0.1", {})).toEqual({
      ok: false, status: 401, error: "unauthorized", reason: "invalid_token_format",
    });
    expect(httpPolicy!.authenticate(claudeHttpToken("8"), "192.0.2.5", {})).toEqual({
      ok: false, status: 403, error: "forbidden", reason: "non_loopback_or_proxied",
    });
    expect(httpPolicy!.authenticate(claudeHttpToken("8"), "127.0.0.1", { xForwardedFor: "127.0.0.1" })).toEqual({
      ok: false, status: 403, error: "forbidden", reason: "non_loopback_or_proxied",
    });
    const httpOk = httpPolicy!.authenticate(claudeHttpToken("8"), "127.0.0.1", {});
    expect(httpOk.ok).toBe(true);
    if (httpOk.ok) {
      expect(httpOk.grant).toMatchObject({
        userId: "u-north",
        client: "claudecode",
        provider: "anthropic",
        project: "project:north",
        operation: "hook:claude_user_prompt_submit",
      });
    }
    expect(httpPolicy!.revoke(sha(claudeHttpToken("8")))).toBe(true);
    expect(httpPolicy!.authenticate(claudeHttpToken("8"), "127.0.0.1", {})).toEqual({
      ok: false, status: 401, error: "unauthorized", reason: "unknown_or_revoked_token",
    });
    // Bidirectional collision check: scoped service policy rejects any hash shared with RUNIR_CLAUDE_HTTP_HOOK_GRANTS
    // AND fails closed on malformed RUNIR_CLAUDE_HTTP_HOOK_GRANTS when enabled, while ignoring malformed grants when disabled.
    process.env.RUNIR_CLAUDE_HTTP_HOOK_GRANTS = JSON.stringify([{ ...validHttpGrant, tokenSha256: sha(hookToken("1")) }]);
    expect(loadScopedServicePolicy()).toBeNull();
    process.env.RUNIR_CLAUDE_HTTP_HOOK_ENABLED = "1";
    process.env.RUNIR_CLAUDE_HTTP_HOOK_GRANTS = "{malformed";
    expect(loadScopedServicePolicy()).toBeNull();
    process.env.RUNIR_CLAUDE_HTTP_HOOK_ENABLED = "0";
    expect(loadScopedServicePolicy()).not.toBeNull();
    // Expired token rejected using stubbed clock (never wall-clock drift).
    const clockSpy = vi.spyOn(Date, "now").mockReturnValue(FUTURE_EXPIRY + 1);
    try {
      expect(httpPolicy!.authenticate(claudeHttpToken("8"), "127.0.0.1", {})).toEqual({
        ok: false, status: 401, error: "unauthorized", reason: "unknown_or_revoked_token",
      });
      process.env.RUNIR_CLAUDE_HTTP_HOOK_ENABLED = "1";
      process.env.RUNIR_CLAUDE_HTTP_HOOK_GRANTS = JSON.stringify([validHttpGrant]);
      const expiringPolicy = loadClaudeHttpHookPolicy();
      expect(expiringPolicy).not.toBeNull();
      expect(expiringPolicy!.authenticate(claudeHttpToken("8"), "127.0.0.1", {})).toEqual({
        ok: false,
        status: 401,
        error: "unauthorized",
        reason: "expired_token",
        principalRef: "claude-http:0",
      });
    } finally {
      clockSpy.mockRestore();
    }
    delete process.env.RUNIR_CLAUDE_HTTP_HOOK_ENABLED;
    delete process.env.RUNIR_CLAUDE_HTTP_HOOK_GRANTS;

    // Non-loopback peer, missing peer, Forwarded / X-Forwarded-For rejected.
    expect((await call("POST", "/hooks/recall", hookToken("1"), { incoming: { socket: { remoteAddress: "192.0.2.5" } } })).status).toBe(403);
    expect((await call("POST", "/hooks/recall", hookToken("1"), {})).status).toBe(403);
    expect((await call("POST", "/hooks/recall", hookToken("1"), LOOPBACK_PEER, { Forwarded: "for=127.0.0.1" })).status).toBe(403);
    expect((await call("POST", "/hooks/recall", hookToken("1"), LOOPBACK_PEER, { "X-Forwarded-For": "127.0.0.1" })).status).toBe(403);

    // Expired token & revoked token rejected.
    expect((await call("POST", "/hooks/recall", hookToken("3"))).status).toBe(401);
    expect(policy!.revoke(sha(hookToken("1")))).toBe(true);
    expect((await call("POST", "/hooks/recall", hookToken("1"))).status).toBe(401);

    // Rollback (RUNIR_SCOPED_AUTH_ENABLED=0): scoped tokens rejected (401), legacy owner key still passes.
    process.env.RUNIR_SCOPED_AUTH_ENABLED = "0";
    const rolledBackApp = makeApp();
    expect((await rolledBackApp.request("/memory/store", {
      method: "POST",
      headers: { Authorization: `Bearer ${storeToken("2")}` },
    }, LOOPBACK_PEER)).status).toBe(401);
    expect((await rolledBackApp.request("/memory/search", {
      method: "POST",
      headers: { Authorization: "Bearer top-secret" },
    })).status).toBe(200);
  });

  it("accepts protected routes with a matching bearer token", async () => {
    process.env.RUNIR_API_KEY = "top-secret";
    process.env.RUNIR_HOST = "127.0.0.1";
    process.env.RUNIR_SCOPED_AUTH_ENABLED = "1";
    process.env.RUNIR_SCOPED_GRANTS = JSON.stringify([
      {
        tokenSha256: sha(hookToken("a")),
        userId: "u-north",
        client: "codex",
        provider: "openai",
        project: "project:north",
        operations: ["hook:recall", "hook:capture", "hook:session_end"],
        expiresAtMs: FUTURE_EXPIRY,
        locality: "cloud",
      },
      {
        tokenSha256: sha(storeToken("b")),
        userId: "u-north",
        client: "claudecode",
        provider: "anthropic",
        project: "project:north",
        operations: ["memory:store"],
        expiresAtMs: FUTURE_EXPIRY,
      },
    ]);
    const app = makeApp();

    const ownerRes = await app.request("/memory/search", {
      method: "POST",
      headers: { Authorization: "Bearer top-secret" },
    });
    expect(ownerRes.status).toBe(200);
    expect(await ownerRes.json()).toEqual({ ok: true, auth: { kind: "owner" } });

    for (const [path, op] of [
      ["/hooks/recall", "hook:recall"],
      ["/hooks/capture", "hook:capture"],
      ["/hooks/session-end", "hook:session_end"],
    ] as const) {
      const res = await app.request(path, {
        method: "POST",
        headers: { Authorization: `Bearer ${hookToken("a")}` },
      }, LOOPBACK_PEER);
      expect(res.status).toBe(200);
      expect(res.headers.get("Cache-Control")).toBe("no-store");
      const json = await res.json();
      expect(json.auth).toMatchObject({
        kind: "scoped",
        principalRef: "scoped:0",
        userId: "u-north",
        client: "codex",
        provider: "openai",
        locality: "cloud",
        project: "project:north",
        operation: op,
      });
    }

    const storeRes = await app.request("/memory/store", {
      method: "POST",
      headers: { Authorization: `Bearer ${storeToken("b")}` },
    }, LOOPBACK_PEER);
    expect(storeRes.status).toBe(200);
    expect(storeRes.headers.get("Cache-Control")).toBe("no-store");
    expect((await storeRes.json()).auth).toMatchObject({
      kind: "scoped",
      principalRef: "scoped:1",
      userId: "u-north",
      client: "claudecode",
      provider: "anthropic",
      project: "project:north",
      operation: "memory:store",
    });

    // Passage tokens never authorize /hooks/* or /memory/*, and scoped auth rejects
    // snapshots colliding with RUNIR_PASSAGE_GRANTS.
    const passageTok = `rpsg_${"a".repeat(64)}`;
    for (const path of ["/hooks/recall", "/memory/store", "/memory/forget"]) {
      const res = await app.request(path, {
        method: "POST",
        headers: { Authorization: `Bearer ${passageTok}` },
      }, LOOPBACK_PEER);
      expect(res.status).toBe(401);
    }
    const collidingPolicy = loadScopedServicePolicy({
      RUNIR_SCOPED_AUTH_ENABLED: "1",
      RUNIR_API_KEY: "owner-secret-key",
      RUNIR_SCOPED_GRANTS: JSON.stringify([{
        tokenSha256: sha(hookToken("a")),
        userId: "u-north",
        client: "claudecode",
        provider: "anthropic",
        project: "project:north",
        operations: ["hook:recall"],
        expiresAtMs: FUTURE_EXPIRY,
      }]),
      RUNIR_PASSAGE_GRANTS: JSON.stringify([{
        tokenSha256: sha(hookToken("a")),
        userId: "u-north",
        client: "claudecode",
        provider: "anthropic",
        project: "project:north",
        expiresAtMs: FUTURE_EXPIRY,
      }]),
    }, "127.0.0.1");
    expect(collidingPolicy).toBeNull();
  });
});
