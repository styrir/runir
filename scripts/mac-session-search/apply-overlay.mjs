#!/usr/bin/env node
/**
 * Narrow, task-only Mac integration helper: extracts verbatim `1ecff63:apps/mac`
 * into an isolated scratch directory under `.styrir/`, applies the scoped
 * `scripts/mac-session-search/overlay/` Swift files, and registers ONLY the
 * isolated `RunirSessionSearch` library/daemon/test targets in scratch
 * `Package.swift` (leaving `runir-reader`, `MinniCore`, and `apps/mac` on
 * `origin/main` completely untouched).
 */
import { execFileSync, spawnSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

export const MAC_BASE_COMMIT = "1ecff63";

const SCRIPT_DIR = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = resolve(SCRIPT_DIR, "../..");
const OVERLAY_DIR = join(SCRIPT_DIR, "overlay");

const PRODUCT_ANCHOR = '        .library(name: "RunirSources", targets: ["RunirSources"]),';
const PRODUCT_INJECT = `${PRODUCT_ANCHOR}
        .library(name: "RunirSessionSearch", targets: ["RunirSessionSearch"]),
        .executable(name: "runir-session-searchd", targets: ["runir-session-searchd"]),`;

const TARGET_ANCHOR = '        .target(name: "RunirSources", dependencies: ["CSQLite"], exclude: ["README.md"], swiftSettings: holdCheck),';
const TARGET_INJECT = `${TARGET_ANCHOR}
        .target(name: "RunirSessionSearch", dependencies: ["RunirSources"], swiftSettings: holdCheck),
        .executableTarget(name: "runir-session-searchd", dependencies: ["RunirSessionSearch", "RunirSources"]),
        .testTarget(name: "RunirSessionSearchTests", dependencies: ["RunirSessionSearch", "RunirSources", "TestSupport"]),`;

export function prepareMacOverlayWorkspace(destDir, { forceClean = false } = {}) {
  const absDest = resolve(destDir);
  const macDir = join(absDest, "apps/mac");
  if (forceClean && existsSync(macDir)) {
    rmSync(macDir, { recursive: true, force: true });
  }
  if (!existsSync(join(macDir, "Package.swift"))) {
    mkdirSync(absDest, { recursive: true });
    const archive = spawnSync("git", ["archive", MAC_BASE_COMMIT, "apps/mac"], {
      cwd: REPO_ROOT,
      maxBuffer: 128 * 1024 * 1024,
    });
    if (archive.status !== 0) {
      throw new Error(`git archive ${MAC_BASE_COMMIT} apps/mac failed: ${archive.stderr?.toString("utf8")}`);
    }
    execFileSync("tar", ["-x", "-C", absDest], { input: archive.stdout });
  }

  // Apply scoped Swift overlay files into scratch apps/mac.
  cpSync(OVERLAY_DIR, macDir, { recursive: true, force: true });

  // Patch scratch Package.swift idempotently to register RunirSessionSearch targets only.
  const pkgPath = join(macDir, "Package.swift");
  let pkg = readFileSync(pkgPath, "utf8");
  if (!pkg.includes('name: "RunirSessionSearch"')) {
    if (!pkg.includes(PRODUCT_ANCHOR) || !pkg.includes(TARGET_ANCHOR)) {
      throw new Error("Unexpected 1ecff63 Package.swift structure");
    }
    pkg = pkg.replace(PRODUCT_ANCHOR, PRODUCT_INJECT).replace(TARGET_ANCHOR, TARGET_INJECT);
    writeFileSync(pkgPath, pkg);
  }
  return macDir;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const target = process.argv[2];
  if (!target) {
    console.error("Usage: node scripts/mac-session-search/apply-overlay.mjs <scratch-dir> [--clean]");
    process.exit(2);
  }
  const macDir = prepareMacOverlayWorkspace(target, { forceClean: process.argv.includes("--clean") });
  console.log(macDir);
}
