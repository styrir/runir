import { execFileSync } from "node:child_process";
import { statSync } from "node:fs";
import { basename, dirname, isAbsolute } from "node:path";
import { resolveCanonicalContextIdentity } from "../identity/canonical-context.js";

const GIT_TIMEOUT_MS = 2000;

function gitRevParse(folder: string, args: string[], env: NodeJS.ProcessEnv): string | undefined {
  try {
    const out = execFileSync("git", ["-C", folder, "rev-parse", ...args], {
      encoding: "utf8",
      // Undefined entries are left out of the child environment.
      env: { ...env, GIT_DIR: undefined, GIT_WORK_TREE: undefined, GIT_COMMON_DIR: undefined, GIT_OPTIONAL_LOCKS: "0" },
      stdio: ["ignore", "pipe", "ignore"],
      timeout: GIT_TIMEOUT_MS,
    }).trim();
    return out || undefined;
  } catch {
    return undefined;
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
 * The project key the service derives for a hook request sent from `folder`, or undefined
 * when `folder` is missing, relative, unreadable or not a directory. The git remote is never used.
 */
export function projectKeyFromFolder(
  folder: string | undefined,
  env: NodeJS.ProcessEnv = process.env,
): string | undefined {
  if (!folder || !isAbsolute(folder) || !isDirectory(folder)) return undefined;
  return resolveCanonicalContextIdentity({
    userId: "",
    gitRepoRoot: mainCheckoutRoot(folder, env) ?? folder,
  }).projectKey;
}
