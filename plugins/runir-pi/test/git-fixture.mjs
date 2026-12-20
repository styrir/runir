// Disposable git checkout with a linked worktree, a subfolder, a folder outside
// git, and a PATH whose `git` always fails. Shared by the Pi harnesses to check
// that requests name the main checkout as gitRepoRoot.
import { execFileSync } from "node:child_process";
import { chmodSync, mkdirSync, mkdtempSync, realpathSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

export function makeGitFolderFixture() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "runir-pi-git-")));
  const main = join(root, "checkouts", "north");
  const worktree = join(root, "worktrees", "feature-x");
  const subfolder = join(main, "src", "deep");
  const plain = join(root, "plain", "west");
  mkdirSync(subfolder, { recursive: true });
  mkdirSync(plain, { recursive: true });
  writeFileSync(join(main, "README.md"), "fixture\n");
  const git = (...args) => execFileSync("git", args, { cwd: main, stdio: "ignore" });
  git("init", "-q");
  git("add", "README.md");
  git("-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "fixture");
  git("worktree", "add", "-q", worktree, "-b", "feature-x");
  const failingBin = join(root, "failing-git-bin");
  mkdirSync(failingBin);
  writeFileSync(join(failingBin, "git"), "#!/bin/sh\nexit 128\n");
  chmodSync(join(failingBin, "git"), 0o755);
  return { root, main, worktree, subfolder, plain, failingGitPath: `${failingBin}:${process.env.PATH ?? ""}` };
}
