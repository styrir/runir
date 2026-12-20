import { resolveBindHost } from "../shared/bind-host.js";
import {
  ALLOWED_GRANT_KEYS,
  SHA256_HEX_RE,
  collectForbiddenGrantHashes,
  isGrantIdentifier,
  isLoopbackAddress,
  sha256Hex,
  type ScopedLocality,
  type ScopedServiceAuth,
} from "./scoped-authority.js";

export const CLAUDE_HTTP_HOOK_PATH = "/hooks/claude/user-prompt-submit";
export const CLAUDE_HTTP_HOOK_OPERATION = "hook:claude_user_prompt_submit";
export const CLAUDE_HTTP_HOOK_CLIENT = "claudecode";

const CLAUDE_HTTP_TOKEN_RE = /^rhh_([0-9a-f]{64})$/;

export type ClaudeHttpHookGrant = Readonly<{
  principalRef: string;
  tokenSha256: string;
  userId: string;
  client: typeof CLAUDE_HTTP_HOOK_CLIENT;
  provider: string;
  locality: ScopedLocality;
  project: string;
  operation: typeof CLAUDE_HTTP_HOOK_OPERATION;
  expiresAtMs: number;
}>;

export type ClaudeHttpHookAuth = ClaudeHttpHookGrant & Readonly<{
  checkActive: () => boolean;
}>;

export type ClaudeHttpHookAuthFailureReason =
  | "invalid_token_format"
  | "non_loopback_or_proxied"
  | "unknown_or_revoked_token"
  | "expired_token";

export type ClaudeHttpHookAuthOutcome =
  | { ok: true; grant: ClaudeHttpHookAuth }
  | {
    ok: false;
    status: 401 | 403;
    error: "unauthorized" | "forbidden";
    reason: ClaudeHttpHookAuthFailureReason;
    principalRef?: string;
  };

export interface ClaudeHttpHookPolicy {
  readonly enabled: true;
  authenticate(
    token: string,
    peerAddress: unknown,
    headers: { forwarded?: string; xForwardedFor?: string },
  ): ClaudeHttpHookAuthOutcome;
  revoke(tokenSha256: string): boolean;
}

export function isClaudeHttpHookTokenFormat(token: string): boolean {
  return CLAUDE_HTTP_TOKEN_RE.test(token);
}

/** Projects a verified Claude HTTP hook grant into the server-bound recall authority shape. */
export function toScopedRecallAuth(grant: ClaudeHttpHookAuth): ScopedServiceAuth {
  return Object.freeze({
    kind: "scoped" as const,
    principalRef: grant.principalRef,
    tokenKind: "hook" as const,
    userId: grant.userId,
    client: grant.client,
    provider: grant.provider,
    locality: grant.locality,
    project: grant.project,
    projects: Object.freeze([grant.project]),
    operation: "hook:recall" as const,
    operations: Object.freeze(["hook:recall" as const]),
    expiresAtMs: grant.expiresAtMs,
    checkActive: grant.checkActive,
  });
}

function parseGrantRow(
  row: unknown,
  index: number,
  forbiddenHashes: ReadonlySet<string>,
  seenHashes: ReadonlySet<string>,
): ClaudeHttpHookGrant | null {
  if (!row || typeof row !== "object" || Array.isArray(row)) return null;
  const proto = Object.getPrototypeOf(row);
  if (proto !== Object.prototype && proto !== null) return null;
  const keys = Object.keys(row);
  if (keys.length < 7 || keys.length > 8) return null;
  for (const key of keys) {
    if (!ALLOWED_GRANT_KEYS.has(key)) return null;
  }

  const record = row as Record<string, unknown>;
  const { tokenSha256, userId, client, provider, project, operations, expiresAtMs, locality } = record;
  if (typeof tokenSha256 !== "string" || !SHA256_HEX_RE.test(tokenSha256)) return null;
  if (forbiddenHashes.has(tokenSha256) || seenHashes.has(tokenSha256)) return null;
  if (!isGrantIdentifier(userId) || client !== CLAUDE_HTTP_HOOK_CLIENT || !isGrantIdentifier(provider) || !isGrantIdentifier(project)) {
    return null;
  }
  if (!Number.isSafeInteger(expiresAtMs) || (expiresAtMs as number) <= 0) return null;

  let resolvedLocality: ScopedLocality = "cloud";
  if (locality !== undefined) {
    if (locality !== "cloud" && locality !== "same_device") return null;
    resolvedLocality = locality;
  }

  if (!Array.isArray(operations) || operations.length !== 1 || operations[0] !== CLAUDE_HTTP_HOOK_OPERATION) {
    return null;
  }

  return Object.freeze({
    principalRef: `claude-http:${index}`,
    tokenSha256,
    userId,
    client: CLAUDE_HTTP_HOOK_CLIENT,
    provider,
    locality: resolvedLocality,
    project,
    operation: CLAUDE_HTTP_HOOK_OPERATION,
    expiresAtMs: expiresAtMs as number,
  });
}

export function createClaudeHttpHookPolicy(grants: readonly ClaudeHttpHookGrant[]): ClaudeHttpHookPolicy {
  const active = new Map<string, ClaudeHttpHookGrant>();
  for (const grant of grants) {
    active.set(grant.tokenSha256, grant);
  }

  return Object.freeze({
    enabled: true as const,
    authenticate(
      token: string,
      peerAddress: unknown,
      headers: { forwarded?: string; xForwardedFor?: string },
    ): ClaudeHttpHookAuthOutcome {
      if (!isLoopbackAddress(peerAddress) || headers.forwarded !== undefined || headers.xForwardedFor !== undefined) {
        return { ok: false, status: 403, error: "forbidden", reason: "non_loopback_or_proxied" };
      }
      if (!CLAUDE_HTTP_TOKEN_RE.test(token)) {
        return { ok: false, status: 401, error: "unauthorized", reason: "invalid_token_format" };
      }
      const hash = sha256Hex(token);
      const grant = active.get(hash);
      if (!grant) {
        return { ok: false, status: 401, error: "unauthorized", reason: "unknown_or_revoked_token" };
      }
      if (Date.now() >= grant.expiresAtMs) {
        return {
          ok: false,
          status: 401,
          error: "unauthorized",
          reason: "expired_token",
          principalRef: grant.principalRef,
        };
      }
      const checkActive = () => active.get(hash) === grant && Date.now() < grant.expiresAtMs;
      return {
        ok: true,
        grant: Object.freeze({
          ...grant,
          checkActive,
        }),
      };
    },
    revoke(tokenSha256: string): boolean {
      return active.delete(tokenSha256);
    },
  });
}

/**
 * Loads the disabled-by-default Claude UserPromptSubmit HTTP hook policy fail-closed.
 * Returns null unless RUNIR_CLAUDE_HTTP_HOOK_ENABLED=1 on loopback with RUNIR_API_KEY
 * and a valid, non-colliding RUNIR_CLAUDE_HTTP_HOOK_GRANTS array.
 */
export function loadClaudeHttpHookPolicy(
  env: NodeJS.ProcessEnv = process.env,
  bindHost: string = resolveBindHost(env),
): ClaudeHttpHookPolicy | null {
  if (env.RUNIR_CLAUDE_HTTP_HOOK_ENABLED !== "1") return null;
  if (!isLoopbackAddress(bindHost) || !env.RUNIR_API_KEY?.trim()) return null;

  const forbiddenHashes = collectForbiddenGrantHashes("claude_http_hook", env);
  if (!forbiddenHashes) return null;

  try {
    const rows: unknown = JSON.parse(env.RUNIR_CLAUDE_HTTP_HOOK_GRANTS ?? "");
    if (!Array.isArray(rows) || rows.length === 0) return null;
    const seen = new Set<string>();
    const parsed: ClaudeHttpHookGrant[] = [];
    for (let i = 0; i < rows.length; i++) {
      const grant = parseGrantRow(rows[i], i, forbiddenHashes, seen);
      if (!grant) return null;
      seen.add(grant.tokenSha256);
      parsed.push(grant);
    }
    return createClaudeHttpHookPolicy(parsed);
  } catch {
    return null;
  }
}
