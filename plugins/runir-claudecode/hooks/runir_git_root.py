#!/usr/bin/env python3
"""Main checkout root of the git repository containing a working folder.

Hooks send it as ``gitRepoRoot`` beside ``path`` so a linked worktree or a
subfolder resolves to the same project as the main checkout. Any failure
(not a repository, git missing or slow, bare repository) yields ``None`` and
the hook sends ``path`` alone, as before. The git remote is never sent.

CLI: ``python3 runir_git_root.py <folder>`` prints the root, or nothing.
"""

import os
import subprocess
import sys
from typing import Optional

TIMEOUT_SECONDS = 2.0


def _rev_parse(cwd: str, *args: str) -> Optional[str]:
    env = {k: v for k, v in os.environ.items() if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR")}
    env["GIT_OPTIONAL_LOCKS"] = "0"
    result = subprocess.run(
        ["git", "-C", cwd, "rev-parse", *args],
        capture_output=True, text=True, timeout=TIMEOUT_SECONDS, env=env,
    )
    out = result.stdout.strip()
    return out if result.returncode == 0 and out else None


def main_checkout_root(cwd: Optional[str]) -> Optional[str]:
    if not cwd or not os.path.isdir(cwd):
        return None
    try:
        common = _rev_parse(cwd, "--path-format=absolute", "--git-common-dir")
        if not common:
            return None
        if os.path.basename(common) == ".git":
            return os.path.dirname(common)
        return _rev_parse(cwd, "--show-toplevel")
    except Exception:
        return None


if __name__ == "__main__":
    root = main_checkout_root(sys.argv[1] if len(sys.argv) > 1 else None)
    if root:
        print(root)
