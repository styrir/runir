import { containsConfiguredSecret } from "./store-key.js";

// Canonical project keys only (`project:<slug>` or `git:<key>`), without quotes, whitespace, or ASCII controls.
const CANONICAL_BOUND_PROJECT_RE = /^(?:project|git):[^\s"'`]+$/;

function hasAsciiControlChar(value: string): boolean {
  for (let i = 0; i < value.length; i += 1) {
    const code = value.charCodeAt(i);
    if (code <= 0x1f || code === 0x7f) return true;
  }
  return false;
}

export const READ_ONLY_TOOL_ANNOTATIONS = {
  readOnlyHint: true,
  destructiveHint: false,
  idempotentHint: true,
  openWorldHint: false,
} as const;

/** Exact canonical project key (`project:<name>` or `git:<key>`, at most 256 characters, no controls). */
export function isCanonicalProjectKey(value: unknown): value is string {
  return typeof value === "string" && value.length <= 256 && !hasAsciiControlChar(value)
    && CANONICAL_BOUND_PROJECT_RE.test(value);
}

/**
 * Optional explicit trusted canonical project binding advertised in discovery/schemas.
 * Never inferred from cwd, never used to rewrite or normalize caller arguments, and never
 * accepts malformed, non-canonical, quote/control-char, or secret-tainted values.
 */
export function resolveBoundProject(env: NodeJS.ProcessEnv = process.env): string | undefined {
  const raw = env.RUNIR_MCP_PROJECT;
  if (typeof raw !== "string") return;
  const trimmed = raw.trim();
  if (trimmed !== raw || !isCanonicalProjectKey(trimmed)) return;
  if (containsConfiguredSecret(trimmed, env)) return;
  return trimmed;
}

export function projectParamDescription(base: string, boundProject?: string): string {
  if (boundProject) {
    return `${base}. Bound project key for this session: "${boundProject}". Pass this exact string; never a bare name or path.`;
  }
  return `${base} (exact canonical key in "project:<name>" or "git:<key>" form; never a bare name or path).`;
}
