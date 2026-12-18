import { isProxy } from "node:util/types";

/** Local project context only. Neither API-key auth nor Minni delivery grants imply this capability. */
export type ContextPrincipal = Readonly<{
  principalRef: string;
  userId: string;
  client: string;
  provider: string;
}>;

export type ContextOperation = "context" | "passage";
export type ContextScope = ContextPrincipal & Readonly<{ project: string }>;
export type ContextGrantInput = ContextScope & Readonly<{ operation?: ContextOperation }>;

const deniedByOp = Object.freeze({
  context: Object.freeze({ ok: false, code: "context_denied" } as const),
  passage: Object.freeze({ ok: false, code: "passage_denied" } as const),
});
const unavailableByOp = Object.freeze({
  context: Object.freeze({ ok: false, code: "context_unavailable" } as const),
  passage: Object.freeze({ ok: false, code: "passage_unavailable" } as const),
});

function isOperation(value: unknown): value is ContextOperation {
  return value === "context" || value === "passage";
}

function identifier(value: unknown): value is string {
  return typeof value === "string" && value.length > 0 && value.length <= 256 && value.trim() === value;
}

function snapshot({ principalRef, userId, client, provider }: ContextPrincipal): ContextPrincipal {
  if (![principalRef, userId, client, provider].every(identifier)) {
    throw new TypeError("Invalid context principal");
  }
  return Object.freeze({ principalRef, userId, client, provider });
}

function grantKey(
  { principalRef, userId, client, provider }: ContextPrincipal,
  project: string,
  operation: ContextOperation,
): string {
  return JSON.stringify([principalRef, userId, client, provider, project, operation]);
}

// Only the scope portion of a request belongs here. Identity assertions may
// narrow access, but neither a project alias nor a caller label selects a user.
function requestedProject(input: unknown, principal: ContextPrincipal): string | undefined {
  if (!input || typeof input !== "object" || isProxy(input) || Array.isArray(input)) return;
  const prototype = Object.getPrototypeOf(input);
  if (prototype !== Object.prototype && prototype !== null) return;
  const project = Object.getOwnPropertyDescriptor(input, "project")?.value;
  for (const key of Reflect.ownKeys(input)) {
    if (key === "project") continue;
    if (!Object.hasOwn(principal, key)
      || Object.getOwnPropertyDescriptor(input, key)?.value !== principal[key as keyof ContextPrincipal]) return;
  }
  return identifier(project) ? project : undefined;
}

export interface ContextAuthorityOptions {
  /** Optional server-owned live policy sync invoked before admission and before delivery. */
  onRevalidate?: () => void;
}

/**
 * Empty, per-server registry. Keep management methods at the authenticated
 * transport / policy owner; give the context service only withContext. A
 * connection is a server-owned object, not a native session ID from the wire.
 */
export function createContextAuthority(options?: ContextAuthorityOptions) {
  const onRevalidate = options?.onRevalidate;
  const current = new WeakMap<object, object>();
  const sessions = new WeakMap<object, { connection: object; principal: ContextPrincipal }>();
  const grants = new Map<string, { scope: ContextScope; expiresAtMs: number }>();

  function revalidate(): boolean {
    try {
      onRevalidate?.();
      return true;
    } catch {
      return false;
    }
  }

  function bindSession(connection: object, verified: ContextPrincipal): object {
    // Invalidate pending work even if switching to the same account or if
    // validating the new identity fails. Handles have no serializable claims.
    current.delete(connection);
    const principal = snapshot(verified);
    const session = Object.freeze({});
    sessions.set(session, { connection, principal });
    current.set(connection, session);
    return session;
  }

  function endSession(connection: object): void {
    current.delete(connection);
  }

  function grant(approved: ContextGrantInput, expiresAtMs?: number): () => void {
    const project = approved.project;
    const operation = approved.operation ?? "context";
    if (!identifier(project) || !isOperation(operation) || (expiresAtMs !== undefined && !Number.isFinite(expiresAtMs))) {
      throw new TypeError("Invalid context grant");
    }
    const scope = Object.freeze({ ...snapshot(approved), project });
    const key = grantKey(scope, project, operation);
    const entry = { scope, expiresAtMs: expiresAtMs ?? Infinity };
    grants.set(key, entry);
    return function revoke() {
      if (grants.get(key) === entry) grants.delete(key);
    };
  }

  // The callback prepares a value privately; its return is the only delivery
  // path. Pass the server scope to retrieval, never the original request.
  async function withOperation<T, Op extends ContextOperation>(
    operation: Op,
    session: unknown,
    requestedScope: unknown,
    read: (scope: ContextScope) => T | Promise<T>,
  ) {
    const denied = deniedByOp[operation];
    const unavailable = unavailableByOp[operation];
    if (!session || typeof session !== "object") return denied;
    const binding = sessions.get(session);
    if (!binding) return denied;
    const { connection, principal } = binding;
    const project = requestedProject(requestedScope, principal);
    if (!project) return denied;
    if (!revalidate()) return denied;
    const key = grantKey(principal, project, operation);
    const entry = grants.get(key);
    if (!entry) return denied;
    // Compare identities, not labels: revoke/reissue and switch/back must
    // invalidate in-flight reads even when every visible field is identical.
    const authorized = () => current.get(connection) === session
      && grants.get(key) === entry && Date.now() < entry.expiresAtMs;
    if (!authorized()) return denied;
    try {
      const value = await read(entry.scope);
      return revalidate() && authorized() ? { ok: true, value } as const : denied;
    } catch {
      return revalidate() && authorized() ? unavailable : denied;
    }
  }

  function withContext<T>(
    session: unknown,
    requestedScope: unknown,
    read: (scope: ContextScope) => T | Promise<T>,
  ) {
    return withOperation("context", session, requestedScope, read);
  }

  function withPassage<T>(
    session: unknown,
    requestedScope: unknown,
    read: (scope: ContextScope) => T | Promise<T>,
  ) {
    return withOperation("passage", session, requestedScope, read);
  }

  return Object.freeze({ bindSession, endSession, grant, withContext, withPassage });
}
