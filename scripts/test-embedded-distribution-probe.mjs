#!/usr/bin/env node
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {
  PINNED_MANIFEST,
  classifyLicenseText,
  detectLicenseAuditFindings,
  detectLinuxLibc,
  evaluateProbe,
  findNativeBinaries,
  inspectProductLock,
  formatMarkdownReport,
  resolveHostPlatformKey,
  resolvePlatformSupport,
  sanitizeReport,
  sanitizeText,
  verifyLockfileIntegrity,
} from "./embedded-distribution-probe.mjs";

const EXACT_SEMVER_RE = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/;
const SRI_SHA512_RE = /^sha512-[A-Za-z0-9+/]+={0,2}$/;
const SHA256_HEX_RE = /^[0-9a-f]{64}$/;

test("PINNED_MANIFEST records exact versions and valid checksums for all SDK, engine, and backup pins", () => {
  const npmPackages = [
    ...PINNED_MANIFEST.sdkPeers,
    PINNED_MANIFEST.externalCurrent.sdk,
    ...Object.values(PINNED_MANIFEST.externalCurrent.transitive),
    PINNED_MANIFEST.embeddedCandidate.sdk,
    ...Object.values(PINNED_MANIFEST.embeddedCandidate.sdkTransitive),
    PINNED_MANIFEST.embeddedCandidate.adapter,
    PINNED_MANIFEST.embeddedCandidate.nativeLoader,
    ...Object.values(PINNED_MANIFEST.embeddedCandidate.nativePlatforms),
  ];

  assert.equal(Object.keys(PINNED_MANIFEST.embeddedCandidate.nativePlatforms).length, 8);
  for (const pkg of npmPackages) {
    assert.match(pkg.version, EXACT_SEMVER_RE, `non-exact version for ${pkg.name}: ${pkg.version}`);
    assert.match(pkg.integrity, SRI_SHA512_RE, `invalid SRI integrity for ${pkg.name}`);
    assert.match(pkg.resolved, /^https:\/\/registry\.npmjs\.org\//, `unexpected registry URL for ${pkg.name}`);
  }

  assert.match(PINNED_MANIFEST.backupUtility.licenseAsset.sha256, SHA256_HEX_RE);
  for (const group of [PINNED_MANIFEST.backupUtility.v335Assets, PINNED_MANIFEST.backupUtility.v314Assets]) {
    assert.equal(Object.keys(group).length, 5);
    for (const asset of Object.values(group)) {
      assert.match(asset.sha256, SHA256_HEX_RE, `invalid sha256 for ${asset.filename}`);
      assert.match(asset.url, /^https:\/\/github\.com\/surrealdb\/surrealdb\/releases\/download\//);
      assert.ok(asset.size > 0);
    }
  }
});

test("resolvePlatformSupport marks every unverified or unpublished platform unsupported", () => {
  const unverified = resolvePlatformSupport("linux-x64-gnu", ["darwin-arm64"]);
  assert.equal(unverified.published, true);
  assert.equal(unverified.status, "unsupported");
  assert.equal(unverified.owner, "packaging owner");

  const verified = resolvePlatformSupport("darwin-arm64", ["darwin-arm64"]);
  assert.equal(verified.published, true);
  assert.equal(verified.status, "probed-private-only");

  const unpublished = resolvePlatformSupport("freebsd-x64", ["darwin-arm64"]);
  assert.equal(unpublished.published, false);
  assert.equal(unpublished.status, "unsupported");
});

test("resolveHostPlatformKey maps darwin, linux (glibc/musl), and win32 consistently", () => {
  assert.equal(detectLinuxLibc("linux", () => ({ header: { glibcVersionRuntime: "2.39" } })), "glibc");
  assert.equal(detectLinuxLibc("linux", () => ({ sharedObjects: ["/lib/ld-musl-x86_64.so.1"] })), "musl");
  const unknown = detectLinuxLibc("linux", () => { throw new Error("disabled"); });
  assert.equal(resolveHostPlatformKey("linux", "x64", unknown), "linux-x64-unknown");
  assert.equal(resolveHostPlatformKey("darwin", "arm64", null), "darwin-arm64");
  assert.equal(resolveHostPlatformKey("linux", "x64", "glibc"), "linux-x64-gnu");
  assert.equal(resolveHostPlatformKey("linux", "arm64", "musl"), "linux-arm64-musl");
  assert.equal(resolveHostPlatformKey("win32", "x64", null), "win32-x64-msvc");
});

test("detectLicenseAuditFindings blocks distribution on Apache-2.0 vs BSL-1.1 contradiction and flags missing LICENSE files", () => {
  assert.equal(classifyLicenseText("Business Source License 1.1\nParameters\n"), "BSL-1.1");
  assert.equal(classifyLicenseText("Apache License\nVersion 2.0, January 2004"), "Apache-2.0");
  assert.equal(classifyLicenseText(""), "missing");

  const audit = detectLicenseAuditFindings([
    {
      name: "@surrealdb/node",
      version: "3.2.0",
      declaredLicense: "Apache-2.0",
      licenseFileKind: "missing",
    },
    {
      name: "@surrealdb/node-native-darwin-arm64",
      version: "3.3.5",
      declaredLicense: "Apache-2.0",
      licenseFileKind: "BSL-1.1",
    },
  ]);

  assert.equal(audit.legalDistributionBlocked, true);
  assert.equal(audit.disposition, "block distribution for operator decision");
  assert.equal(audit.owner, "release owner");
  assert.ok(audit.findings.some((f) => f.code === "LICENSE_MANIFEST_CONTRADICTION"));
  assert.ok(audit.findings.some((f) => f.code === "MISSING_SHIPPED_LICENSE_FILE"));
});

test("verifyLockfileIntegrity fails closed on tampered integrity hash or missing package", () => {
  const pkg = PINNED_MANIFEST.embeddedCandidate.sdk;
  const goodLock = {
    packages: {
      [`node_modules/${pkg.name}`]: {
        version: pkg.version,
        resolved: pkg.resolved,
        integrity: pkg.integrity,
      },
    },
  };
  assert.equal(verifyLockfileIntegrity(goodLock, [pkg]).ok, true);

  const tamperedLock = {
    packages: {
      [`node_modules/${pkg.name}`]: {
        version: pkg.version,
        resolved: pkg.resolved,
        integrity: "sha512-TAMPERED==",
      },
    },
  };
  const tamperedRes = verifyLockfileIntegrity(tamperedLock, [pkg]);
  assert.equal(tamperedRes.ok, false);
  assert.equal(tamperedRes.checks[0].integrityMatch, false);

  const missingRes = verifyLockfileIntegrity({ packages: {} }, [pkg]);
  assert.equal(missingRes.ok, false);
  assert.equal(missingRes.checks[0].reason, "missing-from-lockfile");

  const lock = JSON.parse(readFileSync(new URL("../package-lock.json", import.meta.url), "utf8"));
  const baseline = inspectProductLock(lock);
  assert.equal(baseline.ok, true);
  assert.equal(baseline.nativePeerRequired, true);
  assert.equal(baseline.startUsesEsbuild, true);
  assert.deepEqual(baseline.embeddedPackages, []);
  const nested = "node_modules/example/node_modules/@surrealdb/node-native-darwin-arm64";
  lock.packages[nested] = { version: "3.3.5" };
  assert.equal(inspectProductLock(lock).ok, false);
  delete lock.packages[nested];
  lock.packages["node_modules/uuidv7"].integrity = "sha512-TAMPERED==";
  assert.equal(inspectProductLock(lock).ok, false);

  const root = mkdtempSync(path.join(os.tmpdir(), "runir-native-scan-"));
  try {
    mkdirSync(path.join(root, "nested"));
    writeFileSync(path.join(root, "nested", "addon.node"), "x");
    assert.deepEqual(findNativeBinaries(root), [{ path: "nested/addon.node", bytes: 1 }]);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("sanitizeText and sanitizeReport scrub home paths, repo roots, temp dirs, usernames, and hostnames", () => {
  const roots = {
    homeDir: "/Users/alice",
    repoRoot: "/Users/alice/Code/runir",
    tempRoot: "/tmp/runir-embedded-probe-abc",
    username: "alice",
    hostname: "workstation.local",
  };
  const dirty = {
    msg: "failed at /Users/alice/Code/runir/scripts/x.mjs and /tmp/runir-embedded-probe-abc/db on workstation.local at /home/alice/cache",
    macTmp: "file:///private/var/folders/aa/bb/T/runir-probe/index.mjs",
    nested: ["/Users/alice/.config/runir"],
  };

  const cleaned = sanitizeReport(dirty, roots);
  const serialized = JSON.stringify(cleaned);
  assert.equal(serialized.includes("alice"), false);
  assert.equal(sanitizeText("@alice/alice-native@1.2.3", roots), "@alice/alice-native@1.2.3");
  assert.equal(serialized.includes("workstation.local"), false);
  assert.equal(serialized.includes("/private/var/folders"), false);
  assert.equal(cleaned.nested[0], "<HOME>/.config/runir");
  assert.match(sanitizeText("/Users/alice/Code/runir/file.ts", roots), /^<REPO_ROOT>\/file\.ts$/);
});

test("formatMarkdownReport renders gate dispositions and platform statuses clearly", () => {
  const options = { verifyBackupCli: true, checkLocalCli: true };
  const report = {
    productLock: inspectProductLock(),
    assessmentId: "vk-4451",
    probedAtUtc: "2026-12-14T00:00:00.000Z",
    host: {
      platformKey: "darwin-arm64",
      platform: "darwin",
      arch: "arm64",
      nodeVersion: "v26.13.1",
      npmVersion: "11.20.0",
    },
    gates: {
      publicBundlingAllowed: false,
      legalSignoffGranted: false,
      legalDisposition: "block distribution for operator decision",
      unverifiedPlatformDisposition: "unsupported",
    },
    externalOnlyCurrent: {
      sdk: "surrealdb@2.0.3",
      ignoreScriptsUsed: true,
      integrityOk: true,
      nativeBinaryCount: 0,
      importWithoutNativePath: { ok: true },
    },
    externalOnlyCandidate: {
      sdk: "surrealdb@2.2.2",
      ignoreScriptsUsed: true,
      integrityOk: true,
      nativeBinaryCount: 0,
      importWithoutNativePath: { ok: true },
    },
    peerDependencyMismatchRepro: {
      npmInstallAccepted: true,
      missingExportDetected: true,
      runtimeLoadFailed: true,
      errorSummary: "SyntaxError: missing LiveDispatcher",
    },
    embeddedCandidate: {
      installElapsedMs: 500,
      integrity: { ok: true },
      nativeBinariesInstalled: [{ path: "x.node", bytes: 10 }],
      licenseAudit: {
        legalDistributionBlocked: true,
        disposition: "block distribution for operator decision",
        owner: "release owner",
        findings: [{ code: "LICENSE_MANIFEST_CONTRADICTION", shippedLicenseFile: "BSL-1.1" }],
      },
      runtimeEngines: ["mem", "rocksdb", "surrealkv"].map((kind) => ({
        kind, version: "surrealdb-3.3.5", txOk: true, bm25Hits: 1, knnHits: 2, exportOk: true,
        secondProcessLockRejected: true, persistedCount: 2, importRoundTripCount: 2,
      })),
    },
    backupCli335: {
      skipped: false, archiveSha256Match: true, archiveEntries: ["surreal"],
      engines: {
        rocksdb: { offlineExportOk: true, offlineImportAndEmbeddedReadCount: 2 },
        surrealkv: { offlineExportOk: true, offlineImportAndEmbeddedReadCount: 2 },
      },
    },
    localCli: {
      present: true,
      externalClients: { current: { transactionReadback: true }, candidate: { transactionReadback: true } },
      offlineCompatibilityWith335Stores: { rocksdb: { invalidRevision: true }, surrealkv: { invalidRevision: true } },
      logicalRoundTrip: { externalVersion: "surrealdb-3.1.4", sdk222ToExternal314TxOk: true, roundTripCountInEmbedded335: 2 },
    },
  };
  const verdict = evaluateProbe(report, options);
  assert.equal(verdict.fullyProbed, true);
  assert.equal(evaluateProbe(report, {}).fullyProbed, false);
  const md = formatMarkdownReport({ ...report, ...verdict });
  assert.match(md, /better-sqlite3@12\.9\.0/);
  assert.match(md, /esbuild@0\.28\.1/);
  assert.match(md, /SurrealClient \(current, --no-addons\): transaction readback=true/);
  assert.match(md, /\x60darwin-arm64\x60.*probed-private-only/);
  assert.match(md, /Public bundling allowed.*`false`/);
  assert.match(md, /block distribution for operator decision/);
  assert.match(md, /`linux-x64-gnu`.*unsupported/);

  for (const [failure, breakCheck] of [
    ["runtimeAllOk", (r) => { r.embeddedCandidate.runtimeEngines[1].persistedCount = 0; }],
    ["runtimeAllOk", (r) => { r.embeddedCandidate.runtimeEngines[1].kind = "mem"; }],
    ["externalSdks", (r) => { r.externalOnlyCandidate.nativeBinaryCount = 1; }],
    ["externalClients", (r) => { r.localCli.externalClients.current.transactionReadback = false; }],
    ["peerMismatch", (r) => { r.peerDependencyMismatchRepro.npmInstallAccepted = false; }],
    ["backup", (r) => { r.backupCli335.skipped = true; }],
    ["legacy", (r) => { r.localCli.logicalRoundTrip.roundTripCountInEmbedded335 = 1; }],
  ]) {
    const broken = structuredClone(report);
    breakCheck(broken);
    const failed = evaluateProbe(broken, options);
    assert.deepEqual(failed.failures, [failure]);
    assert.equal(failed.fullyProbed, false);
    assert.ok(failed.platformMatrix.every((p) => p.status === "unsupported"));
  }
});
