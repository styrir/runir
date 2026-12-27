import { projectKeyFromFolder } from "./folder-project.js";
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

/** A bound key, `null` when a folder binding was asked for but no folder is known, or undefined when unbound. */
export type BoundProject = string | null | undefined;

/** `RUNIR_MCP_PROJECT` value that binds each session to the project of the folder the host opened. */
const FOLDER_BINDING = "folder";

/** Folder bindings are resolved once per server: a checkout changed mid-session must not move the session. */
export function isFolderBinding(env: NodeJS.ProcessEnv = process.env): boolean {
  return env.RUNIR_MCP_PROJECT === FOLDER_BINDING;
}

/**
 * Optional trusted canonical project binding advertised in discovery/schemas: an explicit key, or
 * `folder` for the key the hooks produce for `CLAUDE_PROJECT_DIR`. Never inferred from cwd (Codex
 * starts plugin servers in the plugin's own folder), never used to rewrite or normalize caller
 * arguments, and never accepts malformed, non-canonical, quote/control-char, or secret-tainted
 * values. `folder` without a usable folder is `null`, which equals no caller's key, so every call
 * naming a project is refused.
 */
export function resolveBoundProject(env: NodeJS.ProcessEnv = process.env): BoundProject {
  const raw = env.RUNIR_MCP_PROJECT;
  if (typeof raw !== "string") return;
  if (isFolderBinding(env)) return projectKeyFromFolder(env.CLAUDE_PROJECT_DIR, env) ?? null;
  const trimmed = raw.trim();
  if (trimmed !== raw || !isCanonicalProjectKey(trimmed)) return;
  if (containsConfiguredSecret(trimmed, env)) return;
  return trimmed;
}

export function projectParamDescription(base: string, boundProject?: BoundProject): string {
  if (boundProject) {
    return `${base}. Bound project key for this session: "${boundProject}". Pass this exact string; never a bare name or path.`;
  }
  return `${base} (exact canonical key in "project:<name>" or "git:<key>" form; never a bare name or path).`;
}
