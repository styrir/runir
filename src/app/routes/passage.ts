import type { HttpBindings } from "@hono/node-server";
import type { Hono } from "hono";
import { createContextAuthority, type ContextPrincipal } from "../context-authority.js";
import { collectForbiddenGrantHashes, isLoopbackAddress, sha256Hex } from "../scoped-authority.js";
import type { ProjectPassageReader } from "../project-passage.js";
import { HOST, runtime } from "../runtime.js";

const SHA256_HEX_RE = /^[0-9a-f]{64}$/;
const PASSAGE_TOKEN_RE = /^Bearer (rpsg_[a-f0-9]{64})$/;
const denied = { ok: false, code: "passage_denied" } as const;
const unavailable = { ok: false, code: "passage_unavailable" } as const;

function identifier(value: unknown): value is string {
  return typeof value === "string" && value.length > 0 && value.length <= 256 && value.trim() === value;
}

// Resolve the active storage binding only inside an authorized passage read.
const readPassage: ProjectPassageReader = async ({ scope, factId }) => {
  const { db } = runtime;
  const { readVerifiedProjectPassage } = await import("../../storage/surreal/verified-source-turns.js");
  return readVerifiedProjectPassage(db, factId, { userId: scope.userId, project: scope.project });
};

function loadPassagePolicy() {
  const env = process.env;
  if (env.RUNIR_PASSAGE_ENABLED !== "1" || !isLoopbackAddress(HOST) || !env.RUNIR_API_KEY?.trim()) return;
  const forbidden = collectForbiddenGrantHashes("passage", env);
  if (!forbidden) return;

  const auth = createContextAuthority();
  const recipients = new Map<string, { principal: ContextPrincipal; expiresAtMs: number }>();
  try {
    const rows: unknown = JSON.parse(env.RUNIR_PASSAGE_GRANTS ?? "");
    if (!Array.isArray(rows) || !rows.length) return;
    for (const row of rows) {
      if (!row || typeof row !== "object" || Array.isArray(row) || Object.keys(row).length !== 6) return;
      const { tokenSha256, userId, client, provider, project, expiresAtMs } = row as Record<string, unknown>;
      if (
        typeof tokenSha256 !== "string" || !SHA256_HEX_RE.test(tokenSha256)
        || forbidden.has(tokenSha256) || recipients.has(tokenSha256)
        || !identifier(userId) || !identifier(client)
        || !identifier(provider) || !identifier(project)
        || !Number.isSafeInteger(expiresAtMs) || (expiresAtMs as number) <= 0
      ) {
        return;
      }
      const principal: ContextPrincipal = {
        principalRef: `passage:${recipients.size}`,
        userId,
        client,
        provider,
      };
      auth.grant({ ...principal, project, operation: "passage" }, expiresAtMs as number);
      recipients.set(tokenSha256, { principal, expiresAtMs: expiresAtMs as number });
    }
  } catch {
    return; // Reject the entire snapshot fail-closed; never log malformed policy or use a partial map.
  }

  const load = async () => (await import("../project-passage.js")).createProjectPassageService(auth.withPassage, readPassage);
  let service: ReturnType<typeof load> | undefined;
  return { auth, recipients, service: () => service ??= load() };
}

/** Terminal loopback route before the URL logger and general bearer middleware. */
export function registerPassageRoute(app: Hono) {
  const policy = loadPassagePolicy();
  app.all("/context/passage", async (c) => {
    c.header("Cache-Control", "no-store");
    if (!policy || c.req.method !== "POST") return c.json(unavailable, 404);
    const token = PASSAGE_TOKEN_RE.exec(c.req.header("Authorization") ?? "")?.[1];
    const recipient = token && policy.recipients.get(sha256Hex(token));
    const peer = (c.env as Partial<HttpBindings>)?.incoming?.socket?.remoteAddress;
    if (
      !recipient
      || Date.now() >= recipient.expiresAtMs
      || !isLoopbackAddress(peer)
      || c.req.header("Forwarded") !== undefined
      || c.req.header("X-Forwarded-For") !== undefined
    ) {
      return c.json(denied, 403);
    }
    if (c.req.header("Content-Type")?.split(";", 1)[0].trim().toLowerCase() !== "application/json") {
      return c.json({ ok: false, code: "passage_invalid" }, 400);
    }
    const work = runtime.db.work;
    if (work?.accepting === false) return c.json(unavailable, 503);
    const serve = async () => {
      const connection = c.req.raw;
      try {
        const input: unknown = await c.req.json().catch(() => undefined);
        const session = policy.auth.bindSession(connection, recipient.principal);
        const result = await (await policy.service()).deliver(session, input);
        if (Date.now() >= recipient.expiresAtMs) return c.json(denied, 403);
        if (result.ok) return c.json(result);
        return c.json(
          result,
          result.code === "passage_denied" ? 403 : result.code === "passage_invalid" ? 400 : 503,
        );
      } catch {
        return c.json(unavailable, 503);
      } finally {
        policy.auth.endSession(connection);
      }
    };
    return work ? work.run(serve) : serve();
  });
}
