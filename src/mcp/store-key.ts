import { readFileSync } from "node:fs";

const STORE_TOKEN_RE = /^rst_[a-f0-9]{64}$/;
const HOOK_TOKEN_RE = /^rhk_[a-f0-9]{64}$/;
const BEARER_RE = /\b(bearer)\s+[^\s"']+/gi;
const SCOPED_TOKEN_LITERAL_SOURCE = "(?:rhk|rst|rctx|rpsg|rses)_[a-f0-9]{64}";
const SCOPED_TOKEN_LITERAL_RE = new RegExp(`\\b${SCOPED_TOKEN_LITERAL_SOURCE}\\b`, "g");
const SCOPED_TOKEN_SUBSTRING_RE = new RegExp(SCOPED_TOKEN_LITERAL_SOURCE, "i");
const ALL_CREDENTIAL_ENV_KEYS = [
  "RUNIR_STORE_TOKEN",
  "RUNIR_HOOK_TOKEN",
  "RUNIR_PI_STORE_TOKEN",
  "RUNIR_PI_HOOK_TOKEN",
  "RUNIR_API_KEY",
  "RUNIR_CONTEXT_TOKEN",
  "RUNIR_SOURCE_TOKEN",
  "RUNIR_SESSION_SEARCH_TOKEN",
  "MINNI_MCP_TOKEN",
] as const;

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

/** Process env first, then explicit RUNIR_ENV_FILE; never a default env-file path. */
function readNamedToken(env: NodeJS.ProcessEnv, key: string): string | undefined {
  const direct = env[key]?.trim();
  if (direct) return direct;
  const filePath = env.RUNIR_ENV_FILE?.trim();
  if (!filePath) return undefined;
  return readEnvFileKey(filePath, key);
}

/**
 * The variable a scoped token is read from. For the Pi client (RUNIR_CLIENT=pi), Pi's
 * own RUNIR_PI_* name wins whenever it is set, as in the Pi extension, so a shell
 * profile's shared token for another agent never reaches Pi. Other clients read only
 * the shared name.
 */
export function scopedTokenName(
  env: NodeJS.ProcessEnv,
  sharedKey: "RUNIR_STORE_TOKEN" | "RUNIR_HOOK_TOKEN",
): string {
  if (env.RUNIR_CLIENT?.trim() === "pi") {
    const own = sharedKey.replace(/^RUNIR_/, "RUNIR_PI_");
    if (readNamedToken(env, own)) return own;
  }
  return sharedKey;
}

/** Resolve the raw store token value. Never falls back to owner RUNIR_API_KEY. */
export function readRawStoreToken(env: NodeJS.ProcessEnv): string | undefined {
  return readNamedToken(env, scopedTokenName(env, "RUNIR_STORE_TOKEN"));
}

/**
 * Resolve a validated scoped explicit-store credential (`rst_<64-hex>`).
 * Refuses owner keys, hook tokens, context tokens, or malformed values.
 */
export function resolveStoreToken(env: NodeJS.ProcessEnv): string | undefined {
  const raw = readRawStoreToken(env);
  return raw && STORE_TOKEN_RE.test(raw) ? raw : undefined;
}

/** Resolve any raw hook token value for distinct-credential checks. */
export function readRawHookToken(env: NodeJS.ProcessEnv): string | undefined {
  return readNamedToken(env, scopedTokenName(env, "RUNIR_HOOK_TOKEN"));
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

/**
 * True when `text` contains a Bearer prefix, any scoped token literal (`rhk_`/`rst_`/`rctx_`/`rpsg_`/`rses_`),
 * or any configured credential from `env` or `RUNIR_ENV_FILE`.
 */
export function containsConfiguredSecret(text: string, env: NodeJS.ProcessEnv): boolean {
  if (/\bbearer\s/i.test(text) || SCOPED_TOKEN_SUBSTRING_RE.test(text)) {
    return true;
  }
  const filePath = env.RUNIR_ENV_FILE?.trim();
  for (const key of ALL_CREDENTIAL_ENV_KEYS) {
    const direct = env[key]?.trim();
    if (direct && direct.length >= 8 && text.includes(direct)) return true;
    if (filePath) {
      const fromFile = readEnvFileKey(filePath, key);
      if (fromFile && fromFile.length >= 8 && text.includes(fromFile)) return true;
    }
  }
  return false;
}

/** Back-compat export name; returns only the validated scoped store token (never RUNIR_API_KEY). */
export const resolveStoreApiKey = resolveStoreToken;
