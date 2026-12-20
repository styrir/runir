import { createHash, timingSafeEqual } from "node:crypto";
import type { HttpBindings } from "@hono/node-server";
import type { Context } from "hono";
import {
  projectKeyFromGitRemote,
  projectKeyFromProjectId,
  resolveCanonicalContextIdentity,
  type CanonicalContextIdentity,
} from "../identity/canonical-context.js";
import { resolveBodyGitRemoteUrl, resolveBodyGitRepoRoot } from "../recall/body-resolution.js";
import { resolveBindHost } from "../shared/bind-host.js";

export type ScopedHookOperation = "hook:recall" | "hook:capture" | "hook:session_end";
export type ScopedStoreOperation = "memory:store";
export type ScopedServiceOperation = ScopedHookOperation | ScopedStoreOperation;
export type ScopedTokenKind = "hook" | "store";
export type ScopedLocality = "cloud" | "same_device";

export type ScopedServiceGrant = Readonly<{
  principalRef: string;
  tokenSha256: string;
  tokenKind: ScopedTokenKind;
  userId: string;
  client: string;
  provider: string;
  locality: ScopedLocality;
  /** Canonical project key (e.g. `project:north`), or `null` only for projectless user-scope `memory:store`
   *  and for a grant listing several projects (each request then resolves one of `projects`). */
  project: string | null;
  /** Every project the grant allows: one entry for a single-project grant, none for a projectless store grant. */
  projects: readonly string[];
  operations: readonly ScopedServiceOperation[];
  expiresAtMs: number;
}>;

export type ScopedServiceAuth = Readonly<{
  kind: "scoped";
  principalRef: string;
  tokenKind: ScopedTokenKind;
  userId: string;
  client: string;
  provider: string;
  locality: ScopedLocality;
  /** The request's project: the grant's own for a single-project grant, or the listed project
   *  resolved by `validateScopedRequestBody`. `null` before resolution on a multi-project grant. */
  project: string | null;
  projects: readonly string[];
  operation: ScopedServiceOperation;
  operations: readonly ScopedServiceOperation[];
  expiresAtMs: number;
  checkActive: () => boolean;
}>;

export type OwnerAuth = Readonly<{ kind: "owner" }>;
export type RequestAuth = OwnerAuth | ScopedServiceAuth;

export type ScopedGrantInput = Readonly<{
  tokenSha256: string;
  userId: string;
  client: string;
  provider: string;
  project: string | null;
  operations: readonly ScopedServiceOperation[];
  expiresAtMs: number;
  locality?: ScopedLocality;
}>;

export type ScopedAuthOutcome =
  | { ok: true; auth: ScopedServiceAuth }
  | { ok: false; status: 401 | 403; error: "unauthorized" | "forbidden" };

export interface ScopedServicePolicy {
  readonly enabled: true;
  authenticate(
    token: string,
    peerAddress: unknown,
    headers: { forwarded?: string; xForwardedFor?: string },
    method: string,
    path: string,
  ): ScopedAuthOutcome;
  revoke(tokenSha256: string): boolean;
  revokeByPrincipalRef(principalRef: string): boolean;
  revokeAll(): void;
}

const HOOK_OPERATIONS = new Set<ScopedServiceOperation>([
  "hook:recall",
  "hook:capture",
  "hook:session_end",
]);
const STORE_OPERATIONS = new Set<ScopedServiceOperation>(["memory:store"]);
const SCOPED_TOKEN_RE = /^(rhk|rst)_([0-9a-f]{64})$/;
export const SHA256_HEX_RE = /^[0-9a-f]{64}$/;
export const ALLOWED_GRANT_KEYS = new Set([
  "tokenSha256",
  "userId",
  "client",
  "provider",
  "project",
  "projects",
  "operations",
  "expiresAtMs",
  "locality",
]);

const CANONICAL_PROJECT_KEY_RE = /^project:[^\s"'`A-Z]+$|^git:[0-9a-f]{24}$/;

/**
 * Parses a grant's `projects` list: a non-empty array of unique canonical project keys
 * (`project:<lowercase name>` or `git:<24-hex fingerprint>`). Returns null fail-closed.
 */
export function parseProjectList(value: unknown): readonly string[] | null {
  if (!Array.isArray(value) || value.length === 0) return null;
  const seen = new Set<string>();
  for (const key of value) {
    if (!isGrantIdentifier(key) || !CANONICAL_PROJECT_KEY_RE.test(key) || seen.has(key)) return null;
    seen.add(key);
  }
  return Object.freeze([...seen]);
}

const requestAuthMap = new WeakMap<Request, RequestAuth>();

export function setRequestAuth(request: Request, auth: RequestAuth): void {
  requestAuthMap.set(request, auth);
}

export function getRequestAuth(request: Request): RequestAuth | undefined {
  return requestAuthMap.get(request);
}

export function isLoopbackAddress(address: unknown): boolean {
  return address === "127.0.0.1" || address === "::1" || address === "::ffff:127.0.0.1";
}

export function sha256Hex(value: string): string {
  return createHash("sha256").update(value).digest("hex");
}

export function timingSafeSecretEqual(presented: string, expected: string): boolean {
  const a = createHash("sha256").update(presented).digest();
  const b = createHash("sha256").update(expected).digest();
  return timingSafeEqual(a, b);
}

export function isScopedTokenFormat(token: string): boolean {
  return SCOPED_TOKEN_RE.test(token);
}

export function isGrantIdentifier(value: unknown): value is string {
  return typeof value === "string" && value.length > 0 && value.length <= 256 && value.trim() === value;
}

export function requiredScopedOperation(method: string, path: string): ScopedServiceOperation | null {
  if (method.toUpperCase() !== "POST") return null;
  switch (path) {
    case "/hooks/recall":
      return "hook:recall";
    case "/hooks/capture":
      return "hook:capture";
    case "/hooks/session-end":
      return "hook:session_end";
    case "/memory/store":
      return "memory:store";
    default:
      return null;
  }
}

export function extractGrantHashesFromEnvJson(raw: string | undefined): { ok: true; hashes: Set<string> } | { ok: false } {
  const hashes = new Set<string>();
  if (!raw?.trim()) return { ok: true, hashes };
  try {
    const parsed: unknown = JSON.parse(raw);
    if (!Array.isArray(parsed)) return { ok: false };
    for (const row of parsed) {
      if (!row || typeof row !== "object" || Array.isArray(row)) return { ok: false };
      const hash = (row as Record<string, unknown>).tokenSha256;
      if (typeof hash !== "string" || !SHA256_HEX_RE.test(hash)) return { ok: false };
      hashes.add(hash);
    }
    return { ok: true, hashes };
  } catch {
    return { ok: false };
  }
}

export type GrantFamily = "scoped" | "context" | "passage" | "claude_http_hook";

const GRANT_FAMILY_ENV: Record<GrantFamily, { grantsKey: string; enabledKey: string }> = {
  scoped: { grantsKey: "RUNIR_SCOPED_GRANTS", enabledKey: "RUNIR_SCOPED_AUTH_ENABLED" },
  context: { grantsKey: "RUNIR_CONTEXT_GRANTS", enabledKey: "RUNIR_CONTEXT_ENABLED" },
  passage: { grantsKey: "RUNIR_PASSAGE_GRANTS", enabledKey: "RUNIR_PASSAGE_ENABLED" },
  claude_http_hook: { grantsKey: "RUNIR_CLAUDE_HTTP_HOOK_GRANTS", enabledKey: "RUNIR_CLAUDE_HTTP_HOOK_ENABLED" },
};

/**
 * Collects all forbidden credential digests for `self` grant family: static owner/admin
 * secrets plus every peer grant family's token hashes. Returns null fail-closed when any
 * peer family's grants JSON is malformed (strict for scoped except optional disabled
 * claude_http_hook; enabled-gated for other peers).
 */
export function collectForbiddenGrantHashes(
  self: GrantFamily,
  env: NodeJS.ProcessEnv = process.env,
): Set<string> | null {
  const forbidden = new Set<string>();
  for (const secret of [env.RUNIR_API_KEY, env.MAINTENANCE_SECRET, env.RUNIR_EVIDENCE_SECRET]) {
    if (secret?.trim()) {
      forbidden.add(sha256Hex(secret.trim()));
      if (secret !== secret.trim()) forbidden.add(sha256Hex(secret));
    }
  }
  for (const family of ["scoped", "context", "passage", "claude_http_hook"] as const) {
    if (family === self) continue;
    const { grantsKey, enabledKey } = GRANT_FAMILY_ENV[family];
    const parsed = extractGrantHashesFromEnvJson(env[grantsKey]);
    if (!parsed.ok) {
      if ((self === "scoped" && family !== "claude_http_hook") || env[enabledKey] === "1") return null;
      continue;
    }
    for (const hash of parsed.hashes) forbidden.add(hash);
  }
  return forbidden;
}

function parseGrantRow(
  row: unknown,
  index: number,
  forbiddenHashes: ReadonlySet<string>,
  seenHashes: ReadonlySet<string>,
): ScopedServiceGrant | null {
  if (!row || typeof row !== "object" || Array.isArray(row)) return null;
  const proto = Object.getPrototypeOf(row);
  if (proto !== Object.prototype && proto !== null) return null;
  const keys = Object.keys(row);
  if (keys.length < 7 || keys.length > 8) return null;
  for (const key of keys) {
    if (!ALLOWED_GRANT_KEYS.has(key)) return null;
  }

  const record = row as Record<string, unknown>;
  const { tokenSha256, userId, client, provider, project, projects, operations, expiresAtMs, locality } = record;
  if (typeof tokenSha256 !== "string" || !SHA256_HEX_RE.test(tokenSha256)) return null;
  if (forbiddenHashes.has(tokenSha256) || seenHashes.has(tokenSha256)) return null;
  if (!isGrantIdentifier(userId) || !isGrantIdentifier(client) || !isGrantIdentifier(provider)) return null;
  if (!Number.isSafeInteger(expiresAtMs) || (expiresAtMs as number) <= 0) return null;

  let resolvedLocality: ScopedLocality = "cloud";
  if (locality !== undefined) {
    if (locality !== "cloud" && locality !== "same_device") return null;
    resolvedLocality = locality;
  }

  if (!Array.isArray(operations) || operations.length === 0 || operations.length > 3) return null;
  const uniqueOps = new Set<ScopedServiceOperation>();
  let hasHook = false;
  let hasStore = false;
  for (const op of operations) {
    if (typeof op !== "string") return null;
    if (HOOK_OPERATIONS.has(op as ScopedServiceOperation)) {
      hasHook = true;
      uniqueOps.add(op as ScopedServiceOperation);
    } else if (STORE_OPERATIONS.has(op as ScopedServiceOperation)) {
      hasStore = true;
      uniqueOps.add(op as ScopedServiceOperation);
    } else {
      return null;
    }
  }
  // Reject duplicate ops or mixed hook + store privileges in one credential.
  if (uniqueOps.size !== operations.length || (hasHook && hasStore)) return null;

  const tokenKind: ScopedTokenKind = hasHook ? "hook" : "store";

  // Hook grants MUST bind an exact project key. Explicit store grants bind either an
  // exact project key or explicit null (projectless user-scope personal preferences only).
  // A grant may instead list several exact canonical keys in `projects` (never both fields).
  let resolvedProject: string | null;
  let resolvedProjects: readonly string[];
  if (Object.hasOwn(record, "projects")) {
    if (Object.hasOwn(record, "project")) return null;
    const list = parseProjectList(projects);
    if (!list) return null;
    resolvedProject = list.length === 1 ? list[0] : null;
    resolvedProjects = list;
  } else if (project === null) {
    if (tokenKind !== "store") return null;
    resolvedProject = null;
    resolvedProjects = Object.freeze([]);
  } else if (isGrantIdentifier(project)) {
    resolvedProject = project;
    resolvedProjects = Object.freeze([project]);
  } else {
    return null;
  }

  return Object.freeze({
    principalRef: `scoped:${index}`,
    tokenSha256,
    tokenKind,
    userId,
    client,
    provider,
    locality: resolvedLocality,
    project: resolvedProject,
    projects: resolvedProjects,
    operations: Object.freeze([...uniqueOps]),
    expiresAtMs: expiresAtMs as number,
  });
}

export function createScopedServicePolicy(grants: readonly ScopedServiceGrant[]): ScopedServicePolicy {
  type ActiveEntry = { grant: ScopedServiceGrant };
  const active = new Map<string, ActiveEntry>();
  for (const grant of grants) {
    active.set(grant.tokenSha256, { grant });
  }

  return Object.freeze({
    enabled: true as const,
    authenticate(
      token: string,
      peerAddress: unknown,
      headers: { forwarded?: string; xForwardedFor?: string },
      method: string,
      path: string,
    ): ScopedAuthOutcome {
      const match = SCOPED_TOKEN_RE.exec(token);
      if (!match) {
        return { ok: false, status: 401, error: "unauthorized" };
      }
      if (!isLoopbackAddress(peerAddress) || headers.forwarded !== undefined || headers.xForwardedFor !== undefined) {
        return { ok: false, status: 403, error: "forbidden" };
      }

      const prefixKind: ScopedTokenKind = match[1] === "rhk" ? "hook" : "store";
      const hash = sha256Hex(token);
      const entry = active.get(hash);
      if (!entry || entry.grant.tokenKind !== prefixKind || Date.now() >= entry.grant.expiresAtMs) {
        return { ok: false, status: 401, error: "unauthorized" };
      }

      const operation = requiredScopedOperation(method, path);
      if (!operation || !entry.grant.operations.includes(operation)) {
        return { ok: false, status: 403, error: "forbidden" };
      }

      const grant = entry.grant;
      const checkActive = () => active.get(hash) === entry && Date.now() < grant.expiresAtMs;
      if (!checkActive()) {
        return { ok: false, status: 401, error: "unauthorized" };
      }

      return {
        ok: true,
        auth: Object.freeze({
          kind: "scoped" as const,
          principalRef: grant.principalRef,
          tokenKind: grant.tokenKind,
          userId: grant.userId,
          client: grant.client,
          provider: grant.provider,
          locality: grant.locality,
          project: grant.project,
          projects: grant.projects,
          operation,
          operations: grant.operations,
          expiresAtMs: grant.expiresAtMs,
          checkActive,
        }),
      };
    },
    revoke(tokenSha256: string): boolean {
      return active.delete(tokenSha256);
    },
    revokeByPrincipalRef(principalRef: string): boolean {
      let removed = false;
      for (const [hash, entry] of active) {
        if (entry.grant.principalRef === principalRef) {
          active.delete(hash);
          removed = true;
        }
      }
      return removed;
    },
    revokeAll(): void {
      active.clear();
    },
  });
}

/**
 * Loads the server-side scoped service policy snapshot fail-closed.
 * Returns null when disabled, misconfigured, non-loopback, or on any malformed/colliding row.
 * Never logs raw credentials or partial policy snapshots.
 */
export function loadScopedServicePolicy(
  env: NodeJS.ProcessEnv = process.env,
  bindHost: string = resolveBindHost(env),
): ScopedServicePolicy | null {
  if (env.RUNIR_SCOPED_AUTH_ENABLED !== "1") return null;
  if (!isLoopbackAddress(bindHost) || !env.RUNIR_API_KEY?.trim()) return null;

  const forbiddenHashes = collectForbiddenGrantHashes("scoped", env);
  if (!forbiddenHashes) return null;

  try {
    const rows: unknown = JSON.parse(env.RUNIR_SCOPED_GRANTS ?? "");
    if (!Array.isArray(rows) || rows.length === 0) return null;
    const seen = new Set<string>();
    const parsed: ScopedServiceGrant[] = [];
    for (let i = 0; i < rows.length; i++) {
      const grant = parseGrantRow(rows[i], i, forbiddenHashes, seen);
      if (!grant) return null;
      seen.add(grant.tokenSha256);
      parsed.push(grant);
    }
    return createScopedServicePolicy(parsed);
  } catch {
    return null;
  }
}

export function readPeerAddress(c: Context): unknown {
  return (c.env as Partial<HttpBindings> | undefined)?.incoming?.socket?.remoteAddress;
}

function matchesGrantedProject(claimed: string, granted: string): boolean {
  if (claimed === granted) return true;
  if (!claimed.includes(":") && projectKeyFromProjectId(claimed) === granted) return true;
  return false;
}

export type ScopedBodyValidation =
  | { ok: true; auth: ScopedServiceAuth }
  | { ok: false; status: 403; error: "forbidden" };

/**
 * The project a request names, for a grant that lists several: an explicit
 * `projectKey` / `project` / `projectId`, else the git remote, else the working
 * folder, derived exactly as owner requests derive it (`resolveBodyCanonicalContext`).
 */
function requestedProjectKey(body: Record<string, unknown>): string | undefined {
  for (const field of ["projectKey", "project", "projectId"] as const) {
    const val = body[field];
    if (typeof val === "string" && val) return val.includes(":") ? val : projectKeyFromProjectId(val);
  }
  const path = typeof body.path === "string" ? body.path : undefined;
  return resolveCanonicalContextIdentity({
    userId: "",
    path,
    gitRemoteUrl: resolveBodyGitRemoteUrl(body),
    gitRepoRoot: resolveBodyGitRepoRoot(body, path),
  }).projectKey;
}

/**
 * Validates that request body identity/project claims do not conflict with the
 * server-bound scoped grant. Absent claims are filled server-side; conflicting
 * user, client, provider, or project claims are rejected fail-closed.
 *
 * Returns the auth to use for the rest of the request. A single-project grant is
 * returned unchanged. A grant listing several projects is narrowed to the project
 * the request names (see `requestedProjectKey`); an unlisted or missing project is
 * the same uniform 403.
 */
export function validateScopedRequestBody(
  authIn: ScopedServiceAuth,
  body: Record<string, unknown>,
): ScopedBodyValidation {
  const deny: ScopedBodyValidation = { ok: false, status: 403, error: "forbidden" };
  if (!authIn.checkActive()) return deny;
  let auth = authIn;
  if (authIn.projects.length > 1) {
    const requested = requestedProjectKey(body);
    if (!requested || !authIn.projects.includes(requested)) return deny;
    auth = Object.freeze({ ...authIn, project: requested });
  }

  if (body.userId !== undefined) {
    if (typeof body.userId !== "string" || body.userId !== auth.userId) return deny;
  }
  if (body.provider !== undefined) {
    if (typeof body.provider !== "string" || body.provider !== auth.provider) return deny;
  }
  if (body.client !== undefined) {
    if (typeof body.client !== "string" || body.client !== auth.client) return deny;
  }
  if (body.principalRef !== undefined) {
    if (typeof body.principalRef !== "string" || body.principalRef !== auth.principalRef) return deny;
  }

  for (const field of ["project", "projectId", "projectKey"] as const) {
    const val = body[field];
    if (val === undefined) continue;
    if (auth.project === null) {
      // Projectless user-scope grant cannot accept any project selector.
      return deny;
    }
    if (typeof val !== "string" || val.trim() !== val || !val.length) return deny;
    if (field === "projectKey" || field === "project") {
      if (!matchesGrantedProject(val, auth.project)) return deny;
    } else if (!matchesGrantedProject(val, auth.project)) {
      return deny;
    }
  }

  // If the grant itself is git-remote-bound, reject a conflicting gitRemoteUrl.
  if (auth.project?.startsWith("git:")) {
    const rawGitRemote = typeof body.gitRemoteUrl === "string"
      ? body.gitRemoteUrl
      : (body.git && typeof body.git === "object" && !Array.isArray(body.git)
        ? (body.git as Record<string, unknown>).remoteUrl
        : undefined);
    if (typeof rawGitRemote === "string" && rawGitRemote.trim()) {
      if (projectKeyFromGitRemote(rawGitRemote) !== auth.project) return deny;
    }
  }

  return { ok: true, auth };
}

/**
 * Builds a server-bound CanonicalContextIdentity from a scoped grant.
 * Project authority comes solely from `auth.project` — never from `cwd`,
 * `path`, `gitRepoRoot` basename, `gitRemoteUrl`, or caller `sessionId`.
 * For a grant listing several projects, pass the auth returned by
 * `validateScopedRequestBody`, whose `project` is the listed project the request named.
 */
export function buildScopedCanonicalContext(
  auth: ScopedServiceAuth,
  sessionId?: string,
  workspacePath?: string,
): CanonicalContextIdentity {
  const projectKey = auth.project ?? undefined;
  return {
    userId: auth.userId,
    projectKey,
    contextScopeKind: sessionId ? "session" : projectKey ? "project" : "agent",
    raw: {
      sessionId,
      path: workspacePath,
      projectId: projectKey,
    },
    derivation: {
      projectKey: projectKey
        ? { value: projectKey, source: "projectId", marker: "explicit" }
        : { source: "absent", marker: "absent" },
      contextScopeKind: sessionId
        ? { value: "session", source: "sessionId" }
        : projectKey
          ? { value: "project", source: "projectId" }
          : { value: "agent", source: "default" },
      agentId: { source: "absent" },
      resolvedTaskId: { source: "absent" },
    },
  };
}
