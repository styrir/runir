import { createHash } from "node:crypto";
import type { HttpBindings } from "@hono/node-server";
import type { Hono } from "hono";
import { createContextAuthority, type ContextPrincipal } from "../context-authority.js";
import { extractScopedGrantHashes } from "../scoped-authority.js";
import type { RankedProjectReader } from "../project-context.js";
import { HOST, runtime } from "../runtime.js";
import { getEmbeddingFingerprint } from "../../storage/surreal/embedding-fingerprint-store.js";

const loopback = (address: unknown) => address === "127.0.0.1" || address === "::1";
const digest = (token: string) => createHash("sha256").update(token).digest("hex");
const denied = { ok: false, code: "context_denied" };
const unavailable = { ok: false, code: "context_unavailable" };

// Resolve the active storage binding only inside an authorized read. Keep
// fingerprint, ranks and hydration on the same client for the whole operation.
const read: RankedProjectReader = async request => {
  const { db, provider } = runtime;
  const { createRankedProjectReader } = await import("../../recall/query/ranked-project-reader.js");
  if (await getEmbeddingFingerprint(db) !== provider.fingerprint()) throw Error("Incompatible corpus");
  return createRankedProjectReader(db, async task => {
    const vector = await provider.embedQuery(task);
    if (vector.length !== provider.dimensions) throw Error("Invalid query dimensions");
    return vector;
  })(request);
};

function loadPolicy() {
  const env = process.env;
  if (env.RUNIR_CONTEXT_ENABLED !== "1" || !loopback(HOST) || !env.RUNIR_API_KEY?.trim()) return;
  const legacy = new Set([env.RUNIR_API_KEY, env.MAINTENANCE_SECRET, env.RUNIR_EVIDENCE_SECRET]
    .map(secret => digest(secret?.trim() ?? "")));
  const scopedHashes = extractScopedGrantHashes(env);
  if (scopedHashes === null && env.RUNIR_SCOPED_AUTH_ENABLED === "1") return;
  if (scopedHashes) {
    for (const hash of scopedHashes) legacy.add(hash);
  }
  const auth = createContextAuthority();
  const recipients = new Map<string, { principal: ContextPrincipal; expiresAtMs: number }>();
  try {
    const rows: unknown = JSON.parse(env.RUNIR_CONTEXT_GRANTS ?? "");
    if (!Array.isArray(rows) || !rows.length) return;
    for (const row of rows) {
      if (!row || typeof row !== "object" || Array.isArray(row) || Object.keys(row).length !== 6) return;
      const { tokenSha256, userId, client, provider, project, expiresAtMs } = row;
      if (typeof tokenSha256 !== "string" || !/^[0-9a-f]{64}$/.test(tokenSha256) ||
          legacy.has(tokenSha256) || recipients.has(tokenSha256) ||
          !Number.isSafeInteger(expiresAtMs) || expiresAtMs <= 0) return;
      // A fresh server reference per row prevents two credentials with identical
      // user/client/provider labels from pooling their projects or lifetimes.
      const principal = { principalRef: `local:${recipients.size}`, userId, client, provider };
      auth.grant({ ...principal, project }, expiresAtMs);
      recipients.set(tokenSha256, { principal, expiresAtMs });
    }
  } catch {
    return; // Reject the entire snapshot, never log malformed policy or use a partial map.
  }
  // Avoid loading the tokenizer into processes that don't use context.
  const load = async () => (await import("../project-context.js")).createProjectContextService(auth.withContext, read);
  let service: ReturnType<typeof load> | undefined;
  return { auth, recipients, service: () => service ??= load() };
}

/** Terminal route before the URL logger and general bearer middleware. */
export function registerContextRoute(app: Hono) {
  const policy = loadPolicy();
  app.all("/context", async c => {
    c.header("Cache-Control", "no-store");
    if (!policy || c.req.method !== "POST") return c.json(unavailable, 404);
    const token = /^Bearer (rctx_[a-f0-9]{64})$/.exec(c.req.header("Authorization") ?? "")?.[1];
    const recipient = token && policy.recipients.get(digest(token));
    const peer = (c.env as Partial<HttpBindings>)?.incoming?.socket?.remoteAddress;
    if (!recipient || Date.now() >= recipient.expiresAtMs || !loopback(peer) ||
        c.req.header("Forwarded") !== undefined || c.req.header("X-Forwarded-For") !== undefined) {
      return c.json(denied, 403);
    }
    if (c.req.header("Content-Type")?.split(";", 1)[0].trim().toLowerCase() !== "application/json") {
      return c.json({ ok: false, code: "context_invalid" }, 400);
    }
    // This terminal route bypasses general middleware. Admit the entire read,
    // including body parsing and embedding, on the current service owner.
    const work = runtime.db.work;
    if (work?.accepting === false) return c.json(unavailable, 503);
    const serve = async () => {
      const connection = c.req.raw;
      try {
        const input: unknown = await c.req.json().catch(() => undefined);
        const session = policy.auth.bindSession(connection, recipient.principal);
        const result = await (await policy.service()).assemble(session, input);
        if (Date.now() >= recipient.expiresAtMs) return c.json(denied, 403);
        if (result.ok) return c.json(result);
        return c.json(result, result.code === "context_denied" ? 403 : result.code === "context_invalid" ? 400 : 503);
      } catch {
        return c.json(unavailable, 503);
      } finally {
        policy.auth.endSession(connection);
      }
    };
    return work ? work.run(serve) : serve();
  });
}
