// Shared by the Claude Code and Codex hook contract scripts: a disposable git
// checkout with a linked worktree, a subfolder, a folder outside git, and a PATH
// whose `git` always fails. Used to check that each host's hooks name the main
// checkout, so a worktree or subfolder resolves to the main checkout's project key.
import { execFileSync } from "node:child_process";
import { chmod, mkdir, writeFile } from "node:fs/promises";
import * as path from "node:path";
import { resolveBodyCanonicalContext } from "../src/recall/body-resolution.js";

export type GitFolderFixture = {
  main: string;
  worktree: string;
  subfolder: string;
  plain: string;
  /** PATH value whose first `git` exits non-zero. */
  failingGitPath: string;
};

export async function makeGitFolderFixture(root: string): Promise<GitFolderFixture> {
  const main = path.join(root, "checkouts", "north");
  const worktree = path.join(root, "worktrees", "feature-x");
  const subfolder = path.join(main, "src", "deep");
  const plain = path.join(root, "plain", "west");
  await mkdir(subfolder, { recursive: true });
  await mkdir(plain, { recursive: true });
  await writeFile(path.join(main, "README.md"), "fixture\n", "utf8");
  const git = (...args: string[]) => execFileSync("git", args, { cwd: main, stdio: "ignore" });
  git("init", "-q");
  git("add", "README.md");
  git("-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "fixture");
  git("worktree", "add", "-q", worktree, "-b", "feature-x");
  const failingBin = path.join(root, "failing-git-bin");
  await mkdir(failingBin, { recursive: true });
  await writeFile(path.join(failingBin, "git"), "#!/bin/sh\nexit 128\n", "utf8");
  await chmod(path.join(failingBin, "git"), 0o755);
  return { main, worktree, subfolder, plain, failingGitPath: `${failingBin}:${process.env.PATH ?? ""}` };
}

/** The project key the service derives from a hook body, exactly as it does for owner requests. */
export function folderProjectKey(body: Record<string, unknown> | undefined): string | undefined {
  if (!body) return undefined;
  return resolveBodyCanonicalContext(body, "contract-user", typeof body.path === "string" ? body.path : undefined).projectKey;
}

export async function waitForBody<T extends { bodyJson: any }>(
  requests: T[],
  match: (body: any) => boolean,
  timeoutMs = 8000,
): Promise<any> {
  const started = Date.now();
  for (;;) {
    const found = requests.find((request) => match(request.bodyJson));
    if (found) return found.bodyJson;
    if (Date.now() - started > timeoutMs) return undefined;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
}
