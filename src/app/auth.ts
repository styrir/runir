import type { MiddlewareHandler } from "hono";
import {
  isScopedTokenFormat,
  loadScopedServicePolicy,
  readPeerAddress,
  setRequestAuth,
  timingSafeSecretEqual,
  type ScopedServicePolicy,
} from "./scoped-authority.js";
import { isClaudeHttpHookTokenFormat } from "./claude-http-hook.js";

// Unauthenticated health probes.
const HEALTH_PATHS = new Set([
  "/health",
  "/ready",
]);

// Paths exempt from the RUNIR_API_KEY bearer middleware because each enforces
// its own dedicated secret (MAINTENANCE_SECRET or RUNIR_EVIDENCE_SECRET) inside
// the handler. Scoped hook/store tokens (`rhk_*`/`rst_*`) and Claude HTTP hook
// tokens (`rhh_*`) are still rejected fail-closed here so they can never reach
// maintenance or evidence routes even if optional secrets are unset.
const DEDICATED_SECRET_PATHS = new Set([
  "/hooks/maintenance",
  "/hooks/entity-repair",
  "/hooks/entity-candidates",
  "/hooks/evidence",
  "/hooks/enroll",
]);

function readBearerToken(header: string | undefined): string | null {
  if (!header) return null;
  const match = header.match(/^Bearer\s+(.+)$/i);
  return match?.[1] ?? null;
}

export function isApiAuthConfigured(): boolean {
  return Boolean(process.env.RUNIR_API_KEY);
}

function shouldFailClosedWithoutApiKey(): boolean {
  return process.env.NODE_ENV === "production" || process.env.RUNIR_REQUIRE_API_KEY === "1";
}

/**
 * True when requests are served WITHOUT auth: no RUNIR_API_KEY configured and
 * nothing forces fail-closed (NODE_ENV=production or RUNIR_REQUIRE_API_KEY=1).
 * Mirrors the middleware's fail-open branch below; bootstrap uses it to emit a
 * loud startup warning (Rúnir-o75n.1).
 */
export function isAuthFailOpen(): boolean {
  return !isApiAuthConfigured() && !shouldFailClosedWithoutApiKey();
}

export interface ApiAuthMiddlewareOptions {
  scopedPolicy?: ScopedServicePolicy | null;
}

export function createApiAuthMiddleware(options?: ApiAuthMiddlewareOptions): MiddlewareHandler {
  const hasInjectedPolicy = options !== undefined && Object.hasOwn(options, "scopedPolicy");
  const injectedPolicy = hasInjectedPolicy ? options.scopedPolicy ?? null : undefined;
  // When no policy is injected, load once per middleware instance (matching
  // registerContextRoute's startup snapshot contract) unless disabled/invalid.
  const startupPolicy = hasInjectedPolicy ? injectedPolicy : loadScopedServicePolicy();

  return async (c, next) => {
    if (HEALTH_PATHS.has(c.req.path)) {
      await next();
      return;
    }

    const presented = readBearerToken(c.req.header("Authorization"));

    if (DEDICATED_SECRET_PATHS.has(c.req.path)) {
      if (presented && (isScopedTokenFormat(presented) || isClaudeHttpHookTokenFormat(presented))) {
        c.header("Cache-Control", "no-store");
        return c.json({ error: "forbidden" }, 403);
      }
      await next();
      return;
    }

    const configuredKey = process.env.RUNIR_API_KEY;
    if (!configuredKey) {
      if (shouldFailClosedWithoutApiKey()) {
        return c.json({ error: "service auth is not configured" }, 503);
      }
      setRequestAuth(c.req.raw, { kind: "owner" });
      await next();
      return;
    }

    if (!presented) {
      return c.json({ error: "unauthorized" }, 401);
    }

    if (timingSafeSecretEqual(presented, configuredKey)) {
      setRequestAuth(c.req.raw, { kind: "owner" });
      await next();
      return;
    }

    const policy = hasInjectedPolicy ? (injectedPolicy ?? null) : startupPolicy;
    if (policy && isScopedTokenFormat(presented)) {
      c.header("Cache-Control", "no-store");
      const outcome = policy.authenticate(
        presented,
        readPeerAddress(c),
        {
          forwarded: c.req.header("Forwarded"),
          xForwardedFor: c.req.header("X-Forwarded-For"),
        },
        c.req.method,
        c.req.path,
      );
      if (!outcome.ok) {
        return c.json({ error: outcome.error }, outcome.status);
      }
      setRequestAuth(c.req.raw, outcome.auth);
      await next();
      return;
    }

    return c.json({ error: "unauthorized" }, 401);
  };
}
