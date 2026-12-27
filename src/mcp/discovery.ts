import { resolveFolderProject } from "./folder-project.js";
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

/** A bound key, `null` when a folder binding was asked for but none is known, or undefined when unbound. */
export type BoundProject = string | null | undefined;

/** `RUNIR_MCP_PROJECT` value that binds each session to the project of the folder the host opened. */
const FOLDER_BINDING = "folder";

/**
 * Optional explicit trusted canonical project binding advertised in discovery/schemas.
 * Never inferred from cwd, never used to rewrite or normalize caller arguments, and never
 * accepts malformed, non-canonical, quote/control-char, or secret-tainted values.
 */
function resolveExplicitProject(env: NodeJS.ProcessEnv): string | undefined {
  const raw = env.RUNIR_MCP_PROJECT;
  if (typeof raw !== "string") return;
  const trimmed = raw.trim();
  if (trimmed !== raw || !isCanonicalProjectKey(trimmed)) return;
  if (containsConfiguredSecret(trimmed, env)) return;
  return trimmed;
}

/**
 * Reads this server's binding: the explicit key, or with `RUNIR_MCP_PROJECT=folder` the key the hooks
 * produce for `CLAUDE_PROJECT_DIR` (Codex starts plugin servers in the plugin's own folder, so cwd is
 * never used). The folder's answer is settled when the reader is created and kept, so a checkout changed
 * mid-session can't move the session to another project. Without a folder the binding is `null`, which
 * equals no caller's key, so every call naming a project is refused. A failed git lookup is also `null`,
 * and is tried again on the next read.
 */
export function createBoundProjectReader(env: NodeJS.ProcessEnv = process.env): () => BoundProject {
  if (env.RUNIR_MCP_PROJECT !== FOLDER_BINDING) return () => resolveExplicitProject(env);
  let settled: string | null | undefined;
  const read = (): string | null => {
    if (settled !== undefined) return settled;
    const project = resolveFolderProject(env.CLAUDE_PROJECT_DIR, env);
    if (project.status === "lookup_failed") return null;
    settled = project.status === "bound" ? project.key : null;
    return settled;
  };
  read();
  return read;
}

/**
 * The project of a save that names none. In folder mode it is the folder's, or `null` when none is known,
 * and that save is refused. Otherwise it stays unnamed: an explicit key may sit beside a projectless
 * store grant, which refuses any project.
 */
export function defaultSaveProject(boundProject: BoundProject, env: NodeJS.ProcessEnv = process.env): BoundProject {
  return env.RUNIR_MCP_PROJECT === FOLDER_BINDING ? boundProject : undefined;
}

export function projectParamDescription(base: string, boundProject?: BoundProject): string {
  if (boundProject) {
    return `${base}. Bound project key for this session: "${boundProject}". Pass this exact string; never a bare name or path.`;
  }
  return `${base} (exact canonical key in "project:<name>" or "git:<key>" form; never a bare name or path).`;
}
