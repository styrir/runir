import { readFileSync } from "node:fs";

const STORE_TOKEN_RE = /^rst_[a-f0-9]{64}$/;
const HOOK_TOKEN_RE = /^rhk_[a-f0-9]{64}$/;
const BEARER_RE = /\b(bearer)\s+[^\s"']+/gi;
const SCOPED_TOKEN_LITERAL_RE = /\b(rhk|rst|rctx|rpsg|rses)_[a-f0-9]{64}\b/g;

function readEnvFileKey(filePath: string, key: string): string | undefined {
  try {
    const prefix = `${key}=`;
    for (const line of readFileSync(filePath, "utf8").split(/\r?\n/)) {
      const trimmed = line.trim();
      if (!trimmed || trimmed.startsWith("#") || !trimmed.startsWith(prefix)) {
        continue;
      }
      const raw = trimmed.slice(prefix.length).trim();
      const unquoted = raw.match(/^(["'])(.*)\1$/)?.[2] ?? raw;
      return unquoted.trim() || undefined;
    }
  } catch {
    // Missing or unreadable file is a normal miss when RUNIR_ENV_FILE is set explicitly.
    return undefined;
  }
  return undefined;
}

/**
 * Resolve the raw RUNIR_STORE_TOKEN value (process env first, then explicit RUNIR_ENV_FILE).
 * Never falls back to owner RUNIR_API_KEY and never invents a default env-file path.
 */
export function readRawStoreToken(env: NodeJS.ProcessEnv): string | undefined {
  const direct = env.RUNIR_STORE_TOKEN?.trim();
  if (direct) return direct;
  const filePath = env.RUNIR_ENV_FILE?.trim();
  if (!filePath) return undefined;
  return readEnvFileKey(filePath, "RUNIR_STORE_TOKEN");
}

/**
 * Resolve a validated scoped explicit-store credential (`rst_<64-hex>`).
 * Refuses owner keys, hook tokens, context tokens, or malformed values.
 */
export function resolveStoreToken(env: NodeJS.ProcessEnv): string | undefined {
  const raw = readRawStoreToken(env);
  return raw && STORE_TOKEN_RE.test(raw) ? raw : undefined;
}

/** Resolve any raw RUNIR_HOOK_TOKEN value for distinct-credential checks. */
export function readRawHookToken(env: NodeJS.ProcessEnv): string | undefined {
  const direct = env.RUNIR_HOOK_TOKEN?.trim();
  if (direct) return direct;
  const filePath = env.RUNIR_ENV_FILE?.trim();
  if (!filePath) return undefined;
  return readEnvFileKey(filePath, "RUNIR_HOOK_TOKEN");
}

export function resolveHookToken(env: NodeJS.ProcessEnv): string | undefined {
  const raw = readRawHookToken(env);
  return raw && HOOK_TOKEN_RE.test(raw) ? raw : undefined;
}

/** Redact Bearer headers and scoped token literals from diagnostics. */
export function redactStoreSecrets(text: string): string {
  return text
    .replace(BEARER_RE, "$1 [REDACTED]")
    .replace(SCOPED_TOKEN_LITERAL_RE, "[REDACTED]");
}

export type ScopedTokenRole = "store" | "hook" | "context" | "source" | "session_search";

/** True when `token` matches any other scoped credential slot in `env`. */
export function hasScopedTokenCollision(
  token: string,
  role: ScopedTokenRole,
  env: NodeJS.ProcessEnv,
): boolean {
  const peers: Array<[ScopedTokenRole, string | undefined]> = [
    ["store", readRawStoreToken(env)],
    ["hook", readRawHookToken(env)],
    ["context", env.RUNIR_CONTEXT_TOKEN?.trim()],
    ["source", env.RUNIR_SOURCE_TOKEN?.trim()],
    ["session_search", env.RUNIR_SESSION_SEARCH_TOKEN?.trim()],
  ];
  return peers.some(([other, value]) => other !== role && value !== undefined && token === value);
}

/** Back-compat export name; returns only the validated scoped store token (never RUNIR_API_KEY). */
export const resolveStoreApiKey = resolveStoreToken;
