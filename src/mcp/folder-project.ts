import { execFileSync } from "node:child_process";
import { statSync } from "node:fs";
import { basename, dirname, isAbsolute } from "node:path";
import { resolveCanonicalContextIdentity } from "../identity/canonical-context.js";

const GIT_TIMEOUT_MS = 2000;
/** Git's own answers that the folder has no checkout: outside any repository, or inside a bare one. */
const NO_CHECKOUT_RE = /not a git repository|must be run in a work tree/;

export type FolderProject =
  | { status: "bound"; key: string }
  | { status: "no_folder" }
  | { status: "lookup_failed" };

/** Git's answer, undefined when it says there is no checkout. Throws on any other failure. */
function gitRevParse(folder: string, args: string[], env: NodeJS.ProcessEnv): string | undefined {
  try {
    return execFileSync("git", ["-C", folder, "rev-parse", ...args], {
      encoding: "utf8",
      // Undefined entries are left out of the child environment.
      env: {
        ...env, GIT_DIR: undefined, GIT_WORK_TREE: undefined, GIT_COMMON_DIR: undefined,
        GIT_OPTIONAL_LOCKS: "0", LC_ALL: "C",
      },
      stdio: ["ignore", "pipe", "pipe"],
      timeout: GIT_TIMEOUT_MS,
    }).trim() || undefined;
  } catch (error) {
    if (NO_CHECKOUT_RE.test(String((error as { stderr?: unknown }).stderr ?? ""))) return undefined;
    throw error;
  }
}

function isDirectory(folder: string): boolean {
  try {
    return statSync(folder).isDirectory();
  } catch {
    return false;
  }
}

/** Same rule as the hooks' `runir_git_root.py`: a worktree or subfolder names the main checkout. */
function mainCheckoutRoot(folder: string, env: NodeJS.ProcessEnv): string | undefined {
  const common = gitRevParse(folder, ["--path-format=absolute", "--git-common-dir"], env);
  if (!common) return undefined;
  return basename(common) === ".git" ? dirname(common) : gitRevParse(folder, ["--show-toplevel"], env);
}

/**
 * The project key the service derives for a hook request sent from `folder`. A folder without a
 * checkout is keyed by its own name. Hooks do that on any git failure too, but here a failure
 * is reported, so a worktree is never bound to the wrong project. The git remote is never used.
 */
export function resolveFolderProject(
  folder: string | undefined,
  env: NodeJS.ProcessEnv = process.env,
): FolderProject {
  if (!folder || !isAbsolute(folder) || !isDirectory(folder)) return { status: "no_folder" };
  try {
    const gitRepoRoot = mainCheckoutRoot(folder, env) ?? folder;
    const key = resolveCanonicalContextIdentity({ userId: "", gitRepoRoot }).projectKey;
    return key ? { status: "bound", key } : { status: "no_folder" };
  } catch {
    return { status: "lookup_failed" };
  }
}
