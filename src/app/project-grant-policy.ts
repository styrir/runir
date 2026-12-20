import { closeSync, constants, existsSync, fstatSync, openSync, readSync } from "node:fs";
import { resolve } from "node:path";
import { parseEnv } from "node:util";
import type { HttpBindings } from "@hono/node-server";
import type { Context } from "hono";
import {
  createContextAuthority,
  type ContextOperation,
  type ContextPrincipal,
} from "./context-authority.js";
import {
  collectForbiddenGrantHashes,
  extractGrantHashesFromEnvJson,
  isGrantIdentifier,
  isLoopbackAddress,
  parseProjectList,
  SHA256_HEX_RE,
  sha256Hex,
} from "./scoped-authority.js";
import { runtime } from "./runtime.js";

const MAX_ENV_FILE_BYTES = 256 * 1024;
const UTF8_FATAL = new TextDecoder("utf-8", { fatal: true });
const PROJECT_GRANT_KEYS = new Set([
  "tokenSha256",
  "userId",
  "client",
  "provider",
  "project",
  "projects",
  "expiresAtMs",
]);

const FAMILY_CONFIG: Readonly<Record<ContextOperation, {
  enabledKey: string;
  grantsKey: string;
  principalPrefix: string;
  tokenRe: RegExp;
  deniedCode: "context_denied" | "passage_denied";
  invalidCode: "context_invalid" | "passage_invalid";
  unavailableCode: "context_unavailable" | "passage_unavailable";
}>> = {
  context: {
    enabledKey: "RUNIR_CONTEXT_ENABLED",
    grantsKey: "RUNIR_CONTEXT_GRANTS",
    principalPrefix: "local",
    tokenRe: /^Bearer (rctx_[a-f0-9]{64})$/,
    deniedCode: "context_denied",
    invalidCode: "context_invalid",
    unavailableCode: "context_unavailable",
  },
  passage: {
    enabledKey: "RUNIR_PASSAGE_ENABLED",
    grantsKey: "RUNIR_PASSAGE_GRANTS",
    principalPrefix: "passage",
    tokenRe: /^Bearer (rpsg_[a-f0-9]{64})$/,
    deniedCode: "passage_denied",
    invalidCode: "passage_invalid",
    unavailableCode: "passage_unavailable",
  },
};

const PEER_TRACKED_KEYS = [
  "RUNIR_CONTEXT_ENABLED",
  "RUNIR_CONTEXT_GRANTS",
  "RUNIR_PASSAGE_ENABLED",
  "RUNIR_PASSAGE_GRANTS",
  "RUNIR_SCOPED_AUTH_ENABLED",
  "RUNIR_SCOPED_GRANTS",
  "RUNIR_CLAUDE_HTTP_HOOK_ENABLED",
  "RUNIR_CLAUDE_HTTP_HOOK_GRANTS",
] as const;

const STATIC_SECRET_KEYS = [
  "RUNIR_API_KEY",
  "MAINTENANCE_SECRET",
  "RUNIR_EVIDENCE_SECRET",
] as const;

const STARTUP_PINNED_PEER_GRANTS = [
  "RUNIR_SCOPED_GRANTS",
  "RUNIR_CLAUDE_HTTP_HOOK_GRANTS",
] as const;

export type EnvFileSource = Readonly<{
  path: string;
  explicit: boolean;
}>;

type ParsedGrantRow = Readonly<{
  tokenSha256: string;
  userId: string;
  client: string;
  provider: string;
  /** One entry for a `project` grant; every listed key for a `projects` grant. */
  projects: readonly string[];
  expiresAtMs: number;
}>;

export type LiveProjectRecipient = Readonly<{
  tokenSha256: string;
  principal: ContextPrincipal;
  projects: readonly string[];
  expiresAtMs: number;
}>;

type ActiveGrantEntry = LiveProjectRecipient & Readonly<{
  revoke: () => void;
}>;

export interface LiveProjectGrantPolicy {
  readonly family: ContextOperation;
  readonly auth: ReturnType<typeof createContextAuthority>;
  sync(): boolean;
  lookupTokenHeader(authorizationHeader: string | undefined): LiveProjectRecipient | undefined;
  isActiveRecipient(recipient: LiveProjectRecipient): boolean;
}

export interface CreateLiveProjectGrantPolicyOptions {
  family: ContextOperation;
  getHost: () => string | undefined;
  env?: NodeJS.ProcessEnv;
  execArgv?: readonly string[];
  cwd?: string;
}

/**
 * Discovers the existing operator env files passed to Node via `--env-file` or
 * `--env-file-if-exists` (preserving exact CLI order, matching `npm start` and
 * Node's own stacked env-file loading). Never reads client-facing `RUNIR_ENV_FILE`,
 * keeping service-only grant policy isolated from plugin/agent environments.
 */
export function resolveOperatorEnvFiles(
  execArgv: readonly string[],
  cwd: string,
): readonly EnvFileSource[] {
  const matched: EnvFileSource[] = [];
  for (let i = 0; i < execArgv.length; i++) {
    const arg = execArgv[i];
    if (arg.startsWith("--env-file=")) {
      const p = arg.slice("--env-file=".length).trim();
      if (p) matched.push({ path: resolve(cwd, p), explicit: true });
    } else if (arg === "--env-file" && i + 1 < execArgv.length) {
      const p = execArgv[++i].trim();
      if (p) matched.push({ path: resolve(cwd, p), explicit: true });
    } else if (arg.startsWith("--env-file-if-exists=")) {
      const p = arg.slice("--env-file-if-exists=".length).trim();
      if (p) matched.push({ path: resolve(cwd, p), explicit: false });
    } else if (arg === "--env-file-if-exists" && i + 1 < execArgv.length) {
      const p = execArgv[++i].trim();
      if (p) matched.push({ path: resolve(cwd, p), explicit: false });
    }
  }
  return matched;
}

/**
 * Opens once with O_NONBLOCK, verifies a regular file within MAX_ENV_FILE_BYTES,
 * reads bounded bytes, and decodes strict UTF-8 (fail-closed on FIFO/device/
 * oversized/invalid UTF-8).
 */
function readEnvFileRawStrict(filePath: string): { ok: true; raw: string } | { ok: false } {
  let fd: number | undefined;
  try {
    fd = openSync(filePath, constants.O_RDONLY | constants.O_NONBLOCK);
    const stat = fstatSync(fd);
    if (!stat.isFile() || stat.size > MAX_ENV_FILE_BYTES) {
      return { ok: false };
    }
    const buf = Buffer.allocUnsafe(MAX_ENV_FILE_BYTES + 1);
    let total = 0;
    while (total < buf.length) {
      const n = readSync(fd, buf, total, buf.length - total, null);
      if (n === 0) break;
      total += n;
      if (total > MAX_ENV_FILE_BYTES) return { ok: false };
    }
    return { ok: true, raw: UTF8_FATAL.decode(buf.subarray(0, total)) };
  } catch {
    return { ok: false };
  } finally {
    if (fd !== undefined) {
      try { closeSync(fd); } catch { /* best-effort */ }
    }
  }
}

function addStartupForbiddenHashes(target: Set<string>, baseEnv: NodeJS.ProcessEnv): void {
  for (const key of STATIC_SECRET_KEYS) {
    const secret = baseEnv[key];
    if (secret?.trim()) {
      target.add(sha256Hex(secret.trim()));
      if (secret !== secret.trim()) target.add(sha256Hex(secret));
    }
  }
  for (const key of STARTUP_PINNED_PEER_GRANTS) {
    const parsed = extractGrantHashesFromEnvJson(baseEnv[key]);
    if (parsed.ok) {
      for (const hash of parsed.hashes) target.add(hash);
    }
  }
}

function parseSnapshot(
  family: ContextOperation,
  effectiveEnv: NodeJS.ProcessEnv,
  baseEnv: NodeJS.ProcessEnv,
  host: string | undefined,
): Map<string, ParsedGrantRow> | null {
  const { enabledKey, grantsKey } = FAMILY_CONFIG[family];
  // Require the service's actual process-env RUNIR_API_KEY as well as effectiveEnv
  // so an env file can never enable project routes when legacy API auth is unset.
  if (
    effectiveEnv[enabledKey] !== "1"
    || !isLoopbackAddress(host)
    || !baseEnv.RUNIR_API_KEY?.trim()
    || !effectiveEnv.RUNIR_API_KEY?.trim()
  ) {
    return null;
  }
  const forbidden = collectForbiddenGrantHashes(family, effectiveEnv);
  if (!forbidden) return null;
  // Never allow live env-file edits to mask static owner secrets or startup-pinned peer grants.
  addStartupForbiddenHashes(forbidden, baseEnv);

  const byHash = new Map<string, ParsedGrantRow>();
  try {
    const rows: unknown = JSON.parse(effectiveEnv[grantsKey] ?? "");
    if (!Array.isArray(rows) || !rows.length) return null;
    for (const row of rows) {
      if (!row || typeof row !== "object" || Array.isArray(row)) return null;
      const proto = Object.getPrototypeOf(row);
      if (proto !== Object.prototype && proto !== null) return null;
      // Exactly six keys: either a single `project` or a `projects` list, never both.
      const keys = Object.keys(row);
      if (keys.length !== PROJECT_GRANT_KEYS.size - 1 || keys.some((k) => !PROJECT_GRANT_KEYS.has(k))) {
        return null;
      }
      const { tokenSha256, userId, client, provider, project, projects, expiresAtMs } = row as Record<string, unknown>;
      const projectList = Object.hasOwn(row, "projects")
        ? parseProjectList(projects)
        : isGrantIdentifier(project) ? Object.freeze([project]) : null;
      if (
        typeof tokenSha256 !== "string" || !SHA256_HEX_RE.test(tokenSha256)
        || forbidden.has(tokenSha256) || byHash.has(tokenSha256)
        || !isGrantIdentifier(userId) || !isGrantIdentifier(client)
        || !isGrantIdentifier(provider) || !projectList
        || !Number.isSafeInteger(expiresAtMs) || (expiresAtMs as number) <= 0
      ) {
        return null;
      }
      byHash.set(tokenSha256, {
        tokenSha256,
        userId,
        client,
        provider,
        projects: projectList,
        expiresAtMs: expiresAtMs as number,
      });
    }
  } catch {
    return null; // Reject malformed policy fail-closed; never log secrets or keep a partial map.
  }
  return byHash;
}

function sameGrantSpec(existing: ActiveGrantEntry, next: ParsedGrantRow): boolean {
  return existing.principal.userId === next.userId
    && existing.principal.client === next.client
    && existing.principal.provider === next.provider
    && existing.projects.length === next.projects.length
    && existing.projects.every((p, i) => p === next.projects[i])
    && existing.expiresAtMs === next.expiresAtMs;
}

function computeProcessEnvSignature(env: NodeJS.ProcessEnv, host: string | undefined): string {
  const parts: Array<string | undefined> = [host];
  for (const k of STATIC_SECRET_KEYS) parts.push(env[k]);
  for (const k of PEER_TRACKED_KEYS) parts.push(env[k]);
  return JSON.stringify(parts);
}

/**
 * Live-revocable project grant policy owner for `POST /context` and
 * `POST /context/passage`. Honors Node's `--env-file` / `--env-file-if-exists`
 * precedence (inline process env always wins over env files), keeps routes
 * disabled when off at startup, and performs strictly monotonic withdrawal-only
 * live reconciliation at admission, pre-read, and pre-delivery (including
 * mid-request in-flight work): removed/modified grants and fail-closed edits
 * revoke immediately while new or re-added grants require a restart.
 */
export function createLiveProjectGrantPolicy(options: CreateLiveProjectGrantPolicyOptions): LiveProjectGrantPolicy {
  const { family, getHost } = options;
  const env = options.env ?? process.env;
  const execArgv = options.execArgv ?? process.execArgv;
  const cwd = options.cwd ?? process.cwd();
  const cfg = FAMILY_CONFIG[family];
  // Match Node's actual startup env-file loading: ignore optional --env-file-if-exists
  // files that did not exist at startup so npm start without .env does zero disk I/O
  // and never silently switches to a file created later.
  const sourceFiles = resolveOperatorEnvFiles(execArgv, cwd).filter(
    (src) => src.explicit || existsSync(src.path),
  );

  const entries = new Map<string, ActiveGrantEntry>();
  const fileOwnedKeys = new Set<string>();
  const inlinePinnedKeys = new Set<string>();
  let nextPrincipalSeq = 0;
  let active = false;
  let syncing = false;
  let lastRawSnapshot: string | null | undefined;
  let lastProcSig: string | undefined;

  function revokeAllActive(): void {
    for (const entry of entries.values()) {
      entry.revoke();
    }
    entries.clear();
    active = false;
  }

  function buildEffectiveEnv(isStartup: boolean): { ok: true; effectiveEnv: NodeJS.ProcessEnv; changed: boolean } | { ok: false } {
    const procSig = computeProcessEnvSignature(env, getHost());
    if (sourceFiles.length === 0) {
      const changed = procSig !== lastProcSig;
      lastProcSig = procSig;
      return { ok: true, effectiveEnv: env, changed };
    }

    const raws: string[] = [];
    for (const src of sourceFiles) {
      const read = readEnvFileRawStrict(src.path);
      if (!read.ok) {
        lastRawSnapshot = null;
        lastProcSig = procSig;
        return { ok: false };
      }
      raws.push(read.raw);
    }

    const rawSnapshot = JSON.stringify(raws);
    const changed = rawSnapshot !== lastRawSnapshot || procSig !== lastProcSig;
    lastRawSnapshot = rawSnapshot;
    lastProcSig = procSig;
    if (!changed) {
      return { ok: true, effectiveEnv: env, changed: false };
    }

    const combinedParsed: Record<string, string> = Object.create(null) as Record<string, string>;
    try {
      for (const raw of raws) {
        const parsed = parseEnv(raw);
        for (const [k, v] of Object.entries(parsed)) {
          if (typeof v === "string") combinedParsed[k] = v;
        }
      }
    } catch {
      lastRawSnapshot = null;
      return { ok: false };
    }

    if (isStartup) {
      // Match Node's documented --env-file precedence: an inline process environment
      // variable already set before file loading wins over the env file. Only keys
      // that came from (or agree with) the env file at startup are file-owned.
      for (const key of [...STATIC_SECRET_KEYS, ...PEER_TRACKED_KEYS]) {
        const hasFile = Object.hasOwn(combinedParsed, key);
        const procVal = env[key];
        if (procVal !== undefined && (!hasFile || procVal !== combinedParsed[key])) {
          inlinePinnedKeys.add(key);
        } else if (hasFile) {
          fileOwnedKeys.add(key);
        }
      }
    } else {
      for (const key of PEER_TRACKED_KEYS) {
        if (!inlinePinnedKeys.has(key) && Object.hasOwn(combinedParsed, key)) {
          fileOwnedKeys.add(key);
        }
      }
    }

    const merged: NodeJS.ProcessEnv = Object.create(null) as NodeJS.ProcessEnv;
    for (const key of STATIC_SECRET_KEYS) {
      if (inlinePinnedKeys.has(key)) {
        if (env[key] !== undefined) merged[key] = env[key];
      } else if (Object.hasOwn(combinedParsed, key)) {
        merged[key] = combinedParsed[key];
      } else if (!fileOwnedKeys.has(key) && env[key] !== undefined) {
        merged[key] = env[key];
      }
    }
    for (const key of PEER_TRACKED_KEYS) {
      if (inlinePinnedKeys.has(key)) {
        if (env[key] !== undefined) merged[key] = env[key];
      } else if (Object.hasOwn(combinedParsed, key)) {
        merged[key] = combinedParsed[key];
      } else if (!fileOwnedKeys.has(key) && env[key] !== undefined) {
        merged[key] = env[key];
      }
    }
    return { ok: true, effectiveEnv: merged, changed: true };
  }

  function reconcile(isStartup: boolean): boolean {
    if (syncing) return active;
    // Monotonic: once disabled at startup or after a live rollback/fail-closed event,
    // never re-enable at runtime without a service restart.
    if (!isStartup && !active) return false;
    syncing = true;
    try {
      const envResult = buildEffectiveEnv(isStartup);
      if (!envResult.ok) {
        revokeAllActive();
        return false;
      }
      if (!isStartup && !envResult.changed) {
        return active;
      }
      const parsed = parseSnapshot(family, envResult.effectiveEnv, env, getHost());
      if (!parsed) {
        revokeAllActive();
        return false;
      }

      if (isStartup) {
        for (const [hash, next] of parsed) {
          const principal: ContextPrincipal = Object.freeze({
            principalRef: `${cfg.principalPrefix}:${nextPrincipalSeq++}`,
            userId: next.userId,
            client: next.client,
            provider: next.provider,
          });
          // A grant listing several projects authorizes each listed project for the same principal.
          const revokes = next.projects.map((project) =>
            auth.grant({ ...principal, project, operation: family }, next.expiresAtMs));
          const revoke = () => { for (const r of revokes) r(); };
          entries.set(hash, Object.freeze({
            tokenSha256: hash,
            principal,
            projects: next.projects,
            expiresAtMs: next.expiresAtMs,
            revoke,
          }));
        }
        active = entries.size > 0;
        return active;
      }

      // Live reconciliation is strictly withdrawal-only: revoke removed or modified
      // grants immediately, leave unchanged grants untouched so concurrent unaffected
      // requests succeed, and NEVER add or re-issue grants without a restart.
      for (const [hash, existing] of [...entries.entries()]) {
        const next = parsed.get(hash);
        if (!next || !sameGrantSpec(existing, next)) {
          existing.revoke();
          entries.delete(hash);
        }
      }
      if (entries.size === 0) {
        active = false;
      }
      return active;
    } finally {
      syncing = false;
    }
  }

  const auth = createContextAuthority({
    onRevalidate: () => {
      reconcile(false);
    },
  });

  reconcile(true);

  return Object.freeze({
    family,
    auth,
    sync: () => reconcile(false),
    lookupTokenHeader(authorizationHeader: string | undefined): LiveProjectRecipient | undefined {
      if (!active) return undefined;
      const token = cfg.tokenRe.exec(authorizationHeader ?? "")?.[1];
      if (!token) return undefined;
      return entries.get(sha256Hex(token));
    },
    isActiveRecipient(recipient: LiveProjectRecipient): boolean {
      return active && entries.get(recipient.tokenSha256) === recipient;
    },
  });
}

type ProjectRouteResult =
  | { ok: true; value: unknown }
  | { ok: false; code: string };

/**
 * Shared terminal loopback route handler for `POST /context` and
 * `POST /context/passage`: enforces method check before policy sync,
 * admission/pre-delivery live revocation, fail-closed error suppression,
 * loopback/proxy checks, and service work-owner admission.
 */
export function createLoopbackProjectRouteHandler<Service>(options: {
  family: ContextOperation;
  getHost: () => string | undefined;
  loadService: (auth: LiveProjectGrantPolicy["auth"]) => Promise<Service>;
  execute: (service: Service, session: object, input: unknown) => Promise<ProjectRouteResult>;
}) {
  const cfg = FAMILY_CONFIG[options.family];
  const denied = Object.freeze({ ok: false, code: cfg.deniedCode } as const);
  const invalid = Object.freeze({ ok: false, code: cfg.invalidCode } as const);
  const unavailable = Object.freeze({ ok: false, code: cfg.unavailableCode } as const);

  const policy = createLiveProjectGrantPolicy({ family: options.family, getHost: options.getHost });
  let servicePromise: Promise<Service> | undefined;
  const getService = () => {
    if (!servicePromise) {
      servicePromise = options.loadService(policy.auth).catch((err) => {
        servicePromise = undefined;
        throw err;
      });
    }
    return servicePromise;
  };

  return async (c: Context) => {
    c.header("Cache-Control", "no-store");
    if (c.req.method !== "POST" || !policy.sync()) return c.json(unavailable, 404);
    const recipient = policy.lookupTokenHeader(c.req.header("Authorization"));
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
      return c.json(invalid, 400);
    }
    // Terminal route bypasses general middleware: admit the entire read on the current service owner.
    const work = runtime.db.work;
    if (work?.accepting === false) return c.json(unavailable, 503);
    const serve = async () => {
      const connection = c.req.raw;
      try {
        const input: unknown = await c.req.json().catch(() => undefined);
        const session = policy.auth.bindSession(connection, recipient.principal);
        const result = await options.execute(await getService(), session, input);
        policy.sync();
        if (!policy.isActiveRecipient(recipient) || Date.now() >= recipient.expiresAtMs) {
          return c.json(denied, 403);
        }
        if (result.ok) return c.json(result);
        return c.json(
          result,
          result.code === cfg.deniedCode ? 403 : result.code === cfg.invalidCode ? 400 : 503,
        );
      } catch {
        policy.sync();
        if (!policy.isActiveRecipient(recipient) || Date.now() >= recipient.expiresAtMs) {
          return c.json(denied, 403);
        }
        return c.json(unavailable, 503);
      } finally {
        policy.auth.endSession(connection);
      }
    };
    return work ? work.run(serve) : serve();
  };
}
