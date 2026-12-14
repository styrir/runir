#!/usr/bin/env node
/**
 * Clean-installation & embedded redistribution qualification probe (vk-4451 / B1).
 *
 * Runs entirely in an isolated temporary workspace and never touches live
 * services (:7700 / :8000), repository dependencies, or user home state.
 *
 * Usage:
 *   node scripts/embedded-distribution-probe.mjs [--json | --markdown]
 *                                                [--verify-backup-cli]
 *                                                [--check-local-cli]
 */

import { execFileSync, spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { createServer } from "node:net";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";

export const PINNED_MANIFEST = Object.freeze({
  assessmentId: "vk-4451",
  nodeEngineConstraint: ">=22.12",
  externalCurrent: Object.freeze({
    sdk: Object.freeze({
      name: "surrealdb",
      version: "2.0.3",
      resolved: "https://registry.npmjs.org/surrealdb/-/surrealdb-2.0.3.tgz",
      integrity:
        "sha512-60dXe7K+7M5EUr6VyIgd/SEUCKFXqc54JHUhCTG8IDlqp7pmuuQQWs2wpgulp2oSXpy+9jwKhgNR/mP3wrEgfw==",
      shasum: "07621e84dd1b702422f056c2ebc86b05a8042645",
      declaredLicense: "Apache-2.0",
      npmProvenance: "https://slsa.dev/provenance/v1",
    }),
    transitive: Object.freeze({
      "@surrealdb/cbor": Object.freeze({
        name: "@surrealdb/cbor",
        version: "2.0.0-alpha.4",
        resolved: "https://registry.npmjs.org/@surrealdb/cbor/-/cbor-2.0.0-alpha.4.tgz",
        integrity:
          "sha512-l/hNZ3ZCOJq8rzwx1y5ZV/8b2bYCWdhGqRVY33Pu50NAHyAW5qLsMn3ZBkZow77mAKwNCsbDsRGnyYEuU95mjw==",
        shasum: "0f94b22d9d4af357b8038b0ce11b79840226338d",
        declaredLicense: "Apache-2.0",
        npmProvenance: null,
      }),
      uuidv7: Object.freeze({
        name: "uuidv7",
        version: "1.2.1",
        resolved: "https://registry.npmjs.org/uuidv7/-/uuidv7-1.2.1.tgz",
        integrity:
          "sha512-4kPkK3/XTQW9Hbm4CaqfICn+kY9LJtDVEOfgsRRra/+n2Ofg4NqzRFceAkxvQ/Ud/6BpHOPzj8cirqM7TzTN5Q==",
        declaredLicense: "Apache-2.0",
      }),
    }),
    serverContainer: Object.freeze({
      image: "surrealdb/surrealdb:v3.1.4",
      ociDigest: "sha256:5757ed157c13b539bdc23a798ba2db1ffba6026deb3d15513058bffc77754a60",
    }),
  }),
  embeddedCandidate: Object.freeze({
    sdk: Object.freeze({
      name: "surrealdb",
      version: "2.2.2",
      resolved: "https://registry.npmjs.org/surrealdb/-/surrealdb-2.2.2.tgz",
      integrity:
        "sha512-AYgr3NlNAeTO0HHe4TIVTXJbTEOJUeEuffMuHzq7VmHdcwy5YKWizADpM+R7rQODNYJXEOaGTx92nsaAXOL29Q==",
      shasum: "5a85f2855848c7273c9791efca14f86344446443",
      declaredLicense: "Apache-2.0",
      npmProvenance: "https://slsa.dev/provenance/v1",
    }),
    sdkTransitive: Object.freeze({
      "@surrealdb/sqon": Object.freeze({
        name: "@surrealdb/sqon",
        version: "0.2.1",
        resolved: "https://registry.npmjs.org/@surrealdb/sqon/-/sqon-0.2.1.tgz",
        integrity:
          "sha512-syLKHRHMoyzbimUAOni3Jn8oeEIGXpsHJjIOaZ5qJ17BQHXQvlvlhqRL5/r83YKWz7ptgt2lVNyoU857lOfvAQ==",
        shasum: "e8c241cf5e66c3454f0319f500402df4051d1b24",
        declaredLicense: "Apache-2.0",
        npmProvenance: "https://slsa.dev/provenance/v1",
      }),
      "@surrealdb/cbor": Object.freeze({
        name: "@surrealdb/cbor",
        version: "2.0.0-alpha.4",
        resolved: "https://registry.npmjs.org/@surrealdb/cbor/-/cbor-2.0.0-alpha.4.tgz",
        integrity:
          "sha512-l/hNZ3ZCOJq8rzwx1y5ZV/8b2bYCWdhGqRVY33Pu50NAHyAW5qLsMn3ZBkZow77mAKwNCsbDsRGnyYEuU95mjw==",
        shasum: "0f94b22d9d4af357b8038b0ce11b79840226338d",
        declaredLicense: "Apache-2.0",
        npmProvenance: null,
      }),
    }),
    adapter: Object.freeze({
      name: "@surrealdb/node",
      version: "3.2.0",
      resolved: "https://registry.npmjs.org/@surrealdb/node/-/node-3.2.0.tgz",
      integrity:
        "sha512-ha8pr6rrDtfTuWYeb9WveAZmHMAbGJkFBwpKrKUFOv+3EmiCH/16TFXiQFOrmKu+JWXwbmva6Nd8QMP+jOlZEQ==",
      shasum: "e542af4d66ab77f5692a05aa91b5ae16464a3a6e",
      declaredLicense: "Apache-2.0",
      npmProvenance: "https://slsa.dev/provenance/v1",
    }),
    nativeLoader: Object.freeze({
      name: "@surrealdb/node-native",
      version: "3.3.5",
      resolved: "https://registry.npmjs.org/@surrealdb/node-native/-/node-native-3.3.5.tgz",
      integrity:
        "sha512-vDu+uXD+kh/a+mAgpczPiD8WzwIum+uxQGo8iRVZiVlyV4DW6a6iUgW9BlbhFnDlF465mnjYWdOHUlEJVO09Qw==",
      shasum: "9a65eda9942758fc857695396bb00a7cb5bc5316",
      declaredLicense: "Apache-2.0",
      sourceWorkspaceLicense: "BSL-1.1",
      npmProvenance: null,
    }),
    nativePlatforms: Object.freeze({
      "darwin-arm64": Object.freeze({
        name: "@surrealdb/node-native-darwin-arm64",
        version: "3.3.5",
        os: "darwin",
        cpu: "arm64",
        libc: null,
        resolved:
          "https://registry.npmjs.org/@surrealdb/node-native-darwin-arm64/-/node-native-darwin-arm64-3.3.5.tgz",
        integrity:
          "sha512-ZLRF6QhDrZhGbxl92TlU15/VQ3UQpXeyUdyiKswOsdPXAcQ1CgC0c+HrRTjB8J7oNXS8JWbVeysQjc9f92BKKA==",
        shasum: "5883ebb1438b19778cd98d158435a5108dcb1014",
        unpackedSize: 40659206,
        declaredLicense: "Apache-2.0",
        shippedLicenseFile: "BSL-1.1",
        npmProvenance: null,
      }),
      "darwin-x64": Object.freeze({
        name: "@surrealdb/node-native-darwin-x64",
        version: "3.3.5",
        os: "darwin",
        cpu: "x64",
        libc: null,
        resolved:
          "https://registry.npmjs.org/@surrealdb/node-native-darwin-x64/-/node-native-darwin-x64-3.3.5.tgz",
        integrity:
          "sha512-7RNEMwdt3m6CD+GJ3me5I8x099mCko2dnFH9xOKvkAAkHi3sybe+GdyHr8cDfLysKKg/ZJJQUxP53d63lQPIpQ==",
        shasum: "106d91c72a69bcfba6416c3b324e3db49eb27ab4",
        unpackedSize: 49358507,
        declaredLicense: "Apache-2.0",
        shippedLicenseFile: "BSL-1.1",
        npmProvenance: null,
      }),
      "linux-x64-gnu": Object.freeze({
        name: "@surrealdb/node-native-linux-x64-gnu",
        version: "3.3.5",
        os: "linux",
        cpu: "x64",
        libc: "glibc",
        resolved:
          "https://registry.npmjs.org/@surrealdb/node-native-linux-x64-gnu/-/node-native-linux-x64-gnu-3.3.5.tgz",
        integrity:
          "sha512-UpTNil89dCCRhp8wK7FHTxyixQc16n3GbQeQOigzFWmbsdEWTraU5raSxQeJEiIJCuTjEABQyrhPXTUjZ8pxhA==",
        shasum: "b3cb5d6d8289dc460a5ef470f204f4a0c7053909",
        unpackedSize: 52915504,
        declaredLicense: "Apache-2.0",
        shippedLicenseFile: "BSL-1.1",
        npmProvenance: null,
      }),
      "linux-x64-musl": Object.freeze({
        name: "@surrealdb/node-native-linux-x64-musl",
        version: "3.3.5",
        os: "linux",
        cpu: "x64",
        libc: "musl",
        resolved:
          "https://registry.npmjs.org/@surrealdb/node-native-linux-x64-musl/-/node-native-linux-x64-musl-3.3.5.tgz",
        integrity:
          "sha512-AbXX4t7VK/jn58uECFb3oCk62OrarRK+NPUGdpTCUE0bM3u94wE5qkf78u4uRxBA3UxNyc2a0Y8cPK/FsCC8pQ==",
        shasum: "cc3a7038b47bdc8105d19836771f3bd81b30613d",
        unpackedSize: 52916276,
        declaredLicense: "Apache-2.0",
        shippedLicenseFile: "BSL-1.1",
        npmProvenance: null,
      }),
      "linux-arm64-gnu": Object.freeze({
        name: "@surrealdb/node-native-linux-arm64-gnu",
        version: "3.3.5",
        os: "linux",
        cpu: "arm64",
        libc: "glibc",
        resolved:
          "https://registry.npmjs.org/@surrealdb/node-native-linux-arm64-gnu/-/node-native-linux-arm64-gnu-3.3.5.tgz",
        integrity:
          "sha512-gR27n6R7cPuR6FX1Iv4xw5e2+jtoEHpvmucxHnJA5+bMHkEVs6PiUzjuk/LPBvNdTpLPxBDxCWTSXUPf1aeHDQ==",
        shasum: "c7795155bd972c07cc7389180babebccfcb58c8a",
        unpackedSize: 47166195,
        declaredLicense: "Apache-2.0",
        shippedLicenseFile: "BSL-1.1",
        npmProvenance: null,
      }),
      "linux-arm64-musl": Object.freeze({
        name: "@surrealdb/node-native-linux-arm64-musl",
        version: "3.3.5",
        os: "linux",
        cpu: "arm64",
        libc: "musl",
        resolved:
          "https://registry.npmjs.org/@surrealdb/node-native-linux-arm64-musl/-/node-native-linux-arm64-musl-3.3.5.tgz",
        integrity:
          "sha512-YLjCOXHWRMaKugtgxsmu44kTb5fgSBVUxW1Vh4+5WFzMBJJ9NuoucxzWyzTS3HHMkKX7KGeJgk44A7Dvd61Fbw==",
        shasum: "05de09646660e101506b4f56fbf5932215f4c431",
        unpackedSize: 45618199,
        declaredLicense: "Apache-2.0",
        shippedLicenseFile: "BSL-1.1",
        npmProvenance: null,
      }),
      "win32-x64-msvc": Object.freeze({
        name: "@surrealdb/node-native-win32-x64-msvc",
        version: "3.3.5",
        os: "win32",
        cpu: "x64",
        libc: null,
        resolved:
          "https://registry.npmjs.org/@surrealdb/node-native-win32-x64-msvc/-/node-native-win32-x64-msvc-3.3.5.tgz",
        integrity:
          "sha512-9zG7ZaGUCj7NOUxXyljsleycdxppfrZr083B4xekr8AJ7u8UdqiLgZjptnLHkWsXa3mIgRACvVG7z4fJmToo7w==",
        shasum: "0ca3df4705e65e914ce7b4d503916b892ceddf6d",
        unpackedSize: 47001389,
        declaredLicense: "Apache-2.0",
        shippedLicenseFile: "BSL-1.1",
        npmProvenance: null,
      }),
      "win32-arm64-msvc": Object.freeze({
        name: "@surrealdb/node-native-win32-arm64-msvc",
        version: "3.3.5",
        os: "win32",
        cpu: "arm64",
        libc: null,
        resolved:
          "https://registry.npmjs.org/@surrealdb/node-native-win32-arm64-msvc/-/node-native-win32-arm64-msvc-3.3.5.tgz",
        integrity:
          "sha512-Cr+MZg0ojs3E07db7V6n3wC2qU3bN00kxt+e2H/Psvl/xqX9UO1KyD9zw9URJIzAsB+JGxT8ZPC64tXYkOSaKQ==",
        shasum: "e7c7515251fe67b213e8adf4848101b2682efe91",
        unpackedSize: 41607992,
        declaredLicense: "Apache-2.0",
        shippedLicenseFile: "BSL-1.1",
        npmProvenance: null,
      }),
    }),
  }),
  backupUtility: Object.freeze({
    embeddedLockstepTag: "v3.3.5",
    externalLegacyTag: "v3.1.4",
    licenseAsset: Object.freeze({
      url: "https://github.com/surrealdb/surrealdb/releases/download/v3.3.5/LICENSE",
      sha256: "98a94ac615f88370865016487b436fa404560910bd329794ed7502277a94b805",
      license: "BSL-1.1",
      changeDate: "2030-01-01",
      changeLicense: "Apache-2.0",
    }),
    v335Assets: Object.freeze({
      "darwin-arm64": Object.freeze({
        filename: "surreal-v3.3.5.darwin-arm64.tgz",
        url: "https://github.com/surrealdb/surrealdb/releases/download/v3.3.5/surreal-v3.3.5.darwin-arm64.tgz",
        sha256: "534140236e7246d86969015ba9ae8dd2f7f8f277ed1412cb17f3d397f95a1090",
        size: 91945266,
      }),
      "darwin-x64": Object.freeze({
        filename: "surreal-v3.3.5.darwin-amd64.tgz",
        url: "https://github.com/surrealdb/surrealdb/releases/download/v3.3.5/surreal-v3.3.5.darwin-amd64.tgz",
        sha256: "a274451b30cf639df3b180b0e82ab8f7c52bc5244fa66aa65155a085f3eb6d31",
        size: 104981054,
      }),
      "linux-x64": Object.freeze({
        filename: "surreal-v3.3.5.linux-amd64.tgz",
        url: "https://github.com/surrealdb/surrealdb/releases/download/v3.3.5/surreal-v3.3.5.linux-amd64.tgz",
        sha256: "8f3bc163405085343fc6db9746a8e0cd55503c939802ad2b35a466675a9c09cf",
        size: 105509109,
      }),
      "linux-arm64": Object.freeze({
        filename: "surreal-v3.3.5.linux-arm64.tgz",
        url: "https://github.com/surrealdb/surrealdb/releases/download/v3.3.5/surreal-v3.3.5.linux-arm64.tgz",
        sha256: "de945afaf48660a0d7370d7f631dc964a4cceb46b9cfe0c92ede9061df4cc5e6",
        size: 98212017,
      }),
      "win32-x64": Object.freeze({
        filename: "surreal-v3.3.5.windows-amd64.exe",
        url: "https://github.com/surrealdb/surrealdb/releases/download/v3.3.5/surreal-v3.3.5.windows-amd64.exe",
        sha256: "fb859638bd875d658d483897d8d0c3eca6215e94a2946ff75693456b45e3bbbc",
        size: 322004480,
      }),
    }),
    v314Assets: Object.freeze({
      "darwin-arm64": Object.freeze({
        filename: "surreal-v3.1.4.darwin-arm64.tgz",
        url: "https://github.com/surrealdb/surrealdb/releases/download/v3.1.4/surreal-v3.1.4.darwin-arm64.tgz",
        sha256: "a5cd2def542cad710581c5ca6f03f0c67fc640e96c790b10ae850ed781d5b39c",
        size: 41964173,
      }),
      "darwin-x64": Object.freeze({
        filename: "surreal-v3.1.4.darwin-amd64.tgz",
        url: "https://github.com/surrealdb/surrealdb/releases/download/v3.1.4/surreal-v3.1.4.darwin-amd64.tgz",
        sha256: "bed4ac044ae09e9768db8320bd80d8762e64640f27ce91ed05300117b3b5be47",
        size: 48919219,
      }),
      "linux-x64": Object.freeze({
        filename: "surreal-v3.1.4.linux-amd64.tgz",
        url: "https://github.com/surrealdb/surrealdb/releases/download/v3.1.4/surreal-v3.1.4.linux-amd64.tgz",
        sha256: "ff27994d8024dd35b8e862ca754eb2b478e3929cfcfbe17637f98a5efa5cbdb8",
        size: 52447936,
      }),
      "linux-arm64": Object.freeze({
        filename: "surreal-v3.1.4.linux-arm64.tgz",
        url: "https://github.com/surrealdb/surrealdb/releases/download/v3.1.4/surreal-v3.1.4.linux-arm64.tgz",
        sha256: "4c2f634b1a5e276b6d24e4f19bf8e5068a0760572ffec0536c3970165c2444d3",
        size: 47888652,
      }),
      "win32-x64": Object.freeze({
        filename: "surreal-v3.1.4.windows-amd64.exe",
        url: "https://github.com/surrealdb/surrealdb/releases/download/v3.1.4/surreal-v3.1.4.windows-amd64.exe",
        sha256: "13781bc97db9348498bd6b5e0090cf2770e9d296640be8adacf73956e8a568a1",
        size: 113688576,
      }),
    }),
  }),
});

export function detectLinuxLibc() {
  if (process.platform !== "linux") return null;
  try {
    const report = process.report?.getReport?.();
    const glibcVersion = report?.header?.glibcVersionRuntime;
    return glibcVersion ? "glibc" : "musl";
  } catch {
    return "glibc";
  }
}

export function resolveHostPlatformKey(
  platform = process.platform,
  arch = process.arch,
  libc = detectLinuxLibc(),
) {
  if (platform === "darwin" && (arch === "arm64" || arch === "x64")) {
    return `darwin-${arch}`;
  }
  if (platform === "linux" && (arch === "x64" || arch === "arm64")) {
    const abi = libc === "musl" ? "musl" : "gnu";
    return `linux-${arch}-${abi}`;
  }
  if (platform === "win32" && (arch === "x64" || arch === "arm64")) {
    return `win32-${arch}-msvc`;
  }
  return `${platform}-${arch}`;
}

/**
 * Enforces the vk-4451 rule: Unverified platform | unsupported | packaging owner.
 */
export function resolvePlatformSupport(targetKey, verifiedKeys) {
  const verifiedSet = new Set(verifiedKeys);
  const published = Object.hasOwn(PINNED_MANIFEST.embeddedCandidate.nativePlatforms, targetKey);
  if (!published) {
    return {
      platform: targetKey,
      published: false,
      status: "unsupported",
      reason: "No prebuilt @surrealdb/node-native platform package published",
      owner: "packaging owner",
    };
  }
  if (verifiedSet.has(targetKey)) {
    return {
      platform: targetKey,
      published: true,
      status: "probed-private-only",
      reason: "Clean installation probe passed on this host; public bundling still blocked by legal gate",
      owner: "packaging owner",
    };
  }
  return {
    platform: targetKey,
    published: true,
    status: "unsupported",
    reason: "Published upstream but unverified on this OS/architecture; unverified platform is unsupported",
    owner: "packaging owner",
  };
}

export function classifyLicenseText(text) {
  if (typeof text !== "string" || text.trim().length === 0) return "missing";
  if (/Business Source License 1\.1/i.test(text)) return "BSL-1.1";
  if (/Apache License\s+Version 2\.0/i.test(text)) return "Apache-2.0";
  if (/MIT License/i.test(text)) return "MIT";
  return "other";
}

/**
 * Audits installed package manifests vs shipped LICENSE files and detects
 * legal ambiguity that blocks public distribution.
 */
export function detectLicenseAuditFindings(packageRecords) {
  const findings = [];
  let legalDistributionBlocked = false;

  for (const pkg of packageRecords) {
    const fileKind = pkg.licenseFileKind ?? "missing";
    if (fileKind === "BSL-1.1") {
      legalDistributionBlocked = true;
    }
    if (pkg.declaredLicense && fileKind !== "missing" && pkg.declaredLicense !== fileKind) {
      legalDistributionBlocked = true;
      findings.push({
        severity: "blocker",
        code: "LICENSE_MANIFEST_CONTRADICTION",
        package: `${pkg.name}@${pkg.version}`,
        declaredLicense: pkg.declaredLicense,
        shippedLicenseFile: fileKind,
        owner: "release owner",
        detail: `package.json declares ${pkg.declaredLicense} while shipped LICENSE is ${fileKind}; automated SPDX scanners misclassify this artifact.`,
      });
    } else if (fileKind === "missing") {
      findings.push({
        severity: "notice-gap",
        code: "MISSING_SHIPPED_LICENSE_FILE",
        package: `${pkg.name}@${pkg.version}`,
        declaredLicense: pkg.declaredLicense ?? "unknown",
        shippedLicenseFile: "missing",
        owner: "packaging owner",
        detail: "Package tarball omits a LICENSE file; downstream redistributors must supply notice text explicitly.",
      });
    }
  }

  return {
    legalDistributionBlocked,
    disposition: legalDistributionBlocked
      ? "block distribution for operator decision"
      : "no-blocker-detected",
    owner: "release owner",
    findings,
  };
}

export function verifyLockfileIntegrity(lockfile, expectedPackages) {
  const packages = lockfile?.packages ?? {};
  const results = [];
  let allMatched = true;

  for (const expected of expectedPackages) {
    const key = `node_modules/${expected.name}`;
    const actual = packages[key];
    if (!actual) {
      allMatched = false;
      results.push({
        name: expected.name,
        expectedVersion: expected.version,
        ok: false,
        reason: "missing-from-lockfile",
      });
      continue;
    }
    const versionMatch = actual.version === expected.version;
    const resolvedMatch = !expected.resolved || actual.resolved === expected.resolved;
    const integrityMatch = !expected.integrity || actual.integrity === expected.integrity;
    const ok = versionMatch && resolvedMatch && integrityMatch;
    if (!ok) allMatched = false;
    results.push({
      name: expected.name,
      expectedVersion: expected.version,
      actualVersion: actual.version,
      versionMatch,
      resolvedMatch,
      integrityMatch,
      ok,
    });
  }

  return { ok: allMatched, checks: results };
}

function escapeRegExp(text) {
  return text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

export function sanitizeText(input, roots = {}) {
  if (typeof input !== "string") return input;
  let out = input;
  const pairs = [
    [roots.tempRoot, "<TMP_ROOT>"],
    [roots.realTempRoot, "<TMP_ROOT>"],
    [roots.repoRoot, "<REPO_ROOT>"],
    [roots.homeDir ?? os.homedir(), "<HOME>"],
  ].filter(([from]) => typeof from === "string" && from.length > 0);

  // Replace longest path prefixes first so subpaths do not partially survive.
  pairs.sort((a, b) => b[0].length - a[0].length);
  for (const [from, to] of pairs) {
    out = out.replaceAll(from, to);
  }

  const user = roots.username ?? (() => {
    try {
      return os.userInfo().username;
    } catch {
      return "";
    }
  })();
  if (user && user.length >= 3) {
    const re = new RegExp(`(?<=/Users/|/home/|\\\\Users\\\\)${escapeRegExp(user)}(?=[/\\\\]|$)`, "g");
    out = out.replace(re, "<USER>");
    const wordRe = new RegExp(`\\b${escapeRegExp(user)}\\b`, "g");
    out = out.replace(wordRe, "<USER>");
  }

  const host = roots.hostname ?? os.hostname();
  if (host && host.length >= 3) {
    out = out.replaceAll(host, "<HOST>");
  }

  // Scrub macOS /private/var/folders/... temp paths that slip through child stderr.
  out = out.replace(/\/private\/var\/folders\/[^\s'":,)]+/g, "<TMP_PATH>");
  out = out.replace(/\/var\/folders\/[^\s'":,)]+/g, "<TMP_PATH>");
  return out;
}

export function sanitizeReport(value, roots = {}) {
  if (typeof value === "string") return sanitizeText(value, roots);
  if (Array.isArray(value)) return value.map((item) => sanitizeReport(item, roots));
  if (value && typeof value === "object") {
    const out = {};
    for (const [k, v] of Object.entries(value)) {
      out[k] = sanitizeReport(v, roots);
    }
    return out;
  }
  return value;
}

function findNativeBinaries(dir, relBase = "") {
  if (!existsSync(dir)) return [];
  const hits = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    const rel = relBase ? `${relBase}/${entry.name}` : entry.name;
    if (entry.isDirectory()) {
      hits.push(...findNativeBinaries(full, rel));
    } else if (/\.(node|dll|dylib|so|exe)$/i.test(entry.name)) {
      hits.push({ path: rel, bytes: statSync(full).size });
    }
  }
  return hits;
}

function inspectInstalledPackages(projectDir, names) {
  const records = [];
  for (const name of names) {
    const pkgDir = path.join(projectDir, "node_modules", ...name.split("/"));
    if (!existsSync(pkgDir)) continue;
    const pkgJson = JSON.parse(readFileSync(path.join(pkgDir, "package.json"), "utf8"));
    const entries = readdirSync(pkgDir).sort();
    const licenseName = entries.find((f) => /^licen[cs]e(\.(md|txt))?$/i.test(f)) ?? null;
    const noticeName = entries.find((f) => /^notice(\.(md|txt))?$/i.test(f)) ?? null;
    const licenseText = licenseName
      ? readFileSync(path.join(pkgDir, licenseName), "utf8")
      : "";
    records.push({
      name: pkgJson.name,
      version: pkgJson.version,
      declaredLicense: pkgJson.license ?? null,
      licenseFileName: licenseName,
      licenseFileKind: classifyLicenseText(licenseText),
      noticeFileName: noticeName,
      hasInstallLifecycleScripts: Boolean(
        pkgJson.scripts?.preinstall || pkgJson.scripts?.install || pkgJson.scripts?.postinstall,
      ),
      files: entries,
    });
  }
  return records;
}

function runNpmCleanInstall(dir, deps) {
  mkdirSync(dir, { recursive: true });
  writeFileSync(
    path.join(dir, "package.json"),
    `${JSON.stringify({ name: "runir-clean-probe", private: true, type: "module", dependencies: deps }, null, 2)}\n`,
    "utf8",
  );
  const start = performance.now();
  execFileSync("npm", ["install", "--ignore-scripts", "--no-audit", "--no-fund"], {
    cwd: dir,
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
  });
  const elapsedMs = Math.round(performance.now() - start);
  const lockfile = JSON.parse(readFileSync(path.join(dir, "package-lock.json"), "utf8"));
  return { elapsedMs, lockfile };
}

function runExternalImportWithoutNativePath(dir) {
  const nodeDir = path.dirname(process.execPath);
  const res = spawnSync(
    process.execPath,
    [
      "--input-type=module",
      "-e",
      'import { Surreal } from "surrealdb"; console.log(JSON.stringify({ surrealExportType: typeof Surreal }));',
    ],
    {
      cwd: dir,
      encoding: "utf8",
      env: {
        PATH: nodeDir,
        HOME: dir,
      },
      timeout: 15_000,
    },
  );
  if (res.status !== 0) {
    return { ok: false, status: res.status, stderr: res.stderr.trim() };
  }
  return { ok: true, ...JSON.parse(res.stdout.trim()) };
}

async function freeLoopbackPort() {
  return await new Promise((resolve, reject) => {
    const server = createServer();
    server.listen(0, "127.0.0.1", () => {
      const addr = server.address();
      server.close(() => resolve(typeof addr === "object" && addr ? addr.port : 0));
    });
    server.on("error", reject);
  });
}

function probeEmbeddedRuntime(dir) {
  const scriptPath = path.join(dir, "runtime-probe.mjs");
  writeFileSync(
    scriptPath,
    `
import { Surreal } from "surrealdb";
import { createNodeEngines } from "@surrealdb/node";
import { spawnSync } from "node:child_process";
import path from "node:path";

async function runEngine(kind, url) {
  const db = new Surreal({ engines: createNodeEngines() });
  await db.connect(url);
  await db.use({ namespace: "runir_probe", database: "probe" });
  const versionObj = await db.version();
  const version = typeof versionObj === "string" ? versionObj : versionObj?.version ?? String(versionObj);
  await db.query(\`
    DEFINE ANALYZER IF NOT EXISTS mem_analyzer TOKENIZERS blank,class FILTERS lowercase,snowball(english);
    DEFINE TABLE IF NOT EXISTS semiote SCHEMALESS;
    DEFINE FIELD IF NOT EXISTS text_norm ON TABLE semiote TYPE option<string>;
    DEFINE FIELD IF NOT EXISTS embedding ON TABLE semiote TYPE option<array<float>>;
    DEFINE INDEX IF NOT EXISTS semiote_text_bm25 ON TABLE semiote COLUMNS text_norm FULLTEXT ANALYZER mem_analyzer BM25;
    DEFINE INDEX IF NOT EXISTS idx_semiote_embedding ON TABLE semiote FIELDS embedding HNSW DIMENSION 4 DIST COSINE TYPE F32 EFC 150 M 12;
    DEFINE TABLE IF NOT EXISTS session_watermarks SCHEMAFULL;
    DEFINE FIELD IF NOT EXISTS session_key ON TABLE session_watermarks TYPE string;
    DEFINE FIELD IF NOT EXISTS user_id ON TABLE session_watermarks TYPE string;
    DEFINE FIELD IF NOT EXISTS last_count ON TABLE session_watermarks TYPE int;
    DEFINE INDEX IF NOT EXISTS idx_sw_key_user ON TABLE session_watermarks FIELDS session_key, user_id UNIQUE;
  \`);
  const txResponses = await db.query(\`
    BEGIN TRANSACTION;
    CREATE semiote:s1 SET text_norm = "embedded qualification probe memory", embedding = [1.0, 0.0, 0.0, 0.0];
    CREATE semiote:s2 SET text_norm = "external deployment fallback path", embedding = [0.0, 1.0, 0.0, 0.0];
    CREATE session_watermarks SET session_key = "sess-1", user_id = "u-1", last_count = 7;
    RELATE semiote:s1->mentions->semiote:s2 SET weight = 1;
    COMMIT TRANSACTION;
  \`).responses();
  const bm25 = await db.query(
    "SELECT id, search::score(1) AS s FROM semiote WHERE text_norm @1@ $q ORDER BY s DESC;",
    { q: "qualification" },
  );
  const knn = await db.query(
    "SELECT id, vector::distance::knn() AS d FROM semiote WHERE embedding <|2,16|> [0.95, 0.05, 0.0, 0.0] ORDER BY d ASC;",
  );
  const exported = await db.export();
  const exportOk = typeof exported === "string" && exported.includes("semiote");

  let secondProcessLockRejected = null;
  let secondProcessError = null;
  if (kind !== "mem") {
    const child = spawnSync(
      process.execPath,
      [
        "--input-type=module",
        "-e",
        \`import { Surreal } from "surrealdb"; import { createNodeEngines } from "@surrealdb/node"; const db = new Surreal({ engines: createNodeEngines() }); try { await db.connect(\${JSON.stringify(url)}); await db.close(); console.log("OPENED"); } catch (e) { console.log("LOCKED:" + (e instanceof Error ? e.message : String(e))); process.exit(2); }\`,
      ],
      { cwd: process.cwd(), encoding: "utf8", timeout: 15000 },
    );
    secondProcessLockRejected = child.status === 2 && child.stdout.trim().startsWith("LOCKED:");
    secondProcessError = child.stdout.trim().replace(/^LOCKED:/, "");
  }

  await db.close();

  let persistedCount = null;
  let importRoundTripCount = null;
  if (kind !== "mem") {
    const db2 = new Surreal({ engines: createNodeEngines() });
    await db2.connect(url);
    await db2.use({ namespace: "runir_probe", database: "probe" });
    const rows = await db2.query("SELECT count() AS c FROM semiote GROUP ALL;");
    persistedCount = rows?.[0]?.[0]?.c ?? null;
    await db2.close();

    const db3 = new Surreal({ engines: createNodeEngines() });
    await db3.connect(url + "-restored");
    await db3.use({ namespace: "runir_probe", database: "probe" });
    await db3.import(exported);
    const rows3 = await db3.query("SELECT count() AS c FROM semiote GROUP ALL;");
    importRoundTripCount = rows3?.[0]?.[0]?.c ?? null;
    await db3.close();
  }

  return {
    kind,
    version,
    txOk: txResponses.every((r) => r.success),
    bm25Hits: Array.isArray(bm25?.[0]) ? bm25[0].length : 0,
    knnHits: Array.isArray(knn?.[0]) ? knn[0].length : 0,
    exportOk,
    exportBytes: typeof exported === "string" ? Buffer.byteLength(exported, "utf8") : 0,
    secondProcessLockRejected,
    secondProcessError,
    persistedCount,
    importRoundTripCount,
  };
}

const results = [
  await runEngine("mem", "mem://"),
  await runEngine("rocksdb", "rocksdb://" + path.join(process.cwd(), "store-rocksdb")),
  await runEngine("surrealkv", "surrealkv://" + path.join(process.cwd(), "store-surrealkv")),
];
console.log(JSON.stringify(results));
`,
    "utf8",
  );
  const res = spawnSync(process.execPath, [scriptPath], {
    cwd: dir,
    encoding: "utf8",
    timeout: 60_000,
  });
  if (res.status !== 0) {
    throw new Error(`Embedded runtime probe failed (exit ${res.status}): ${res.stderr.trim()}`);
  }
  return JSON.parse(res.stdout.trim());
}

function probePeerMismatch(dir) {
  runNpmCleanInstall(dir, {
    surrealdb: PINNED_MANIFEST.externalCurrent.sdk.version,
    "@surrealdb/node": PINNED_MANIFEST.embeddedCandidate.adapter.version,
    "@surrealdb/node-native": PINNED_MANIFEST.embeddedCandidate.nativeLoader.version,
  });
  const res = spawnSync(
    process.execPath,
    ["--input-type=module", "-e", 'import "@surrealdb/node"; console.log("LOADED");'],
    { cwd: dir, encoding: "utf8", timeout: 15_000 },
  );
  const stderr = res.stderr.trim();
  return {
    npmInstallAccepted: true,
    runtimeLoadFailed: res.status !== 0,
    missingExportDetected: /does not provide an export named 'LiveDispatcher'/.test(stderr),
    errorSummary: stderr.split("\n").find((l) => l.includes("SyntaxError:")) ?? stderr.slice(0, 200),
  };
}

function probeBackupCli335(root, embeddedDir, hostKey) {
  const cliKey = hostKey.startsWith("linux-") ? hostKey.replace(/-(gnu|musl)$/, "") : hostKey;
  const asset = PINNED_MANIFEST.backupUtility.v335Assets[cliKey];
  if (!asset) {
    return {
      skipped: true,
      reason: `No v3.3.5 backup CLI archive pinned for ${hostKey}`,
    };
  }
  const dlDir = path.join(root, "backup-cli-335");
  mkdirSync(dlDir, { recursive: true });
  const archivePath = path.join(dlDir, asset.filename);
  execFileSync("curl", ["-sSfL", "-o", archivePath, asset.url], {
    stdio: ["ignore", "pipe", "pipe"],
    timeout: 180_000,
  });
  const actualArchiveSha256 = createHash("sha256").update(readFileSync(archivePath)).digest("hex");
  const archiveShaMatch = actualArchiveSha256 === asset.sha256;
  if (!archiveShaMatch) {
    throw new Error(
      `Backup CLI checksum mismatch for ${asset.filename}: expected ${asset.sha256}, got ${actualArchiveSha256}`,
    );
  }
  const binDir = path.join(dlDir, "bin");
  mkdirSync(binDir, { recursive: true });
  execFileSync("tar", ["-xzf", archivePath, "-C", binDir], { stdio: "pipe" });
  const archiveEntries = readdirSync(binDir).sort();
  const surrealBin = path.join(binDir, "surreal");
  const binarySha256 = createHash("sha256").update(readFileSync(surrealBin)).digest("hex");
  const versionOutput = execFileSync(surrealBin, ["version"], { encoding: "utf8" }).trim();

  const engines = {};
  for (const kind of ["rocksdb", "surrealkv"]) {
    const srcUrl = `${kind}://${path.join(embeddedDir, `store-${kind}`)}`;
    const dumpPath = path.join(dlDir, `${kind}.surql`);
    const dstUrl = `${kind}://${path.join(dlDir, `restored-${kind}`)}`;
    execFileSync(
      surrealBin,
      ["export", "--endpoint", srcUrl, "--namespace", "runir_probe", "--database", "probe", dumpPath],
      { stdio: "pipe" },
    );
    const dumpText = readFileSync(dumpPath, "utf8");
    execFileSync(
      surrealBin,
      ["import", "--endpoint", dstUrl, "--namespace", "runir_probe", "--database", "probe", dumpPath],
      { stdio: "pipe" },
    );
    const check = spawnSync(
      process.execPath,
      [
        "--input-type=module",
        "-e",
        `import { Surreal } from "surrealdb"; import { createNodeEngines } from "@surrealdb/node"; const db = new Surreal({ engines: createNodeEngines() }); await db.connect(${JSON.stringify(dstUrl)}); await db.use({ namespace: "runir_probe", database: "probe" }); const rows = await db.query("SELECT count() AS c FROM semiote GROUP ALL;"); await db.close(); console.log(JSON.stringify({ count: rows?.[0]?.[0]?.c ?? null }));`,
      ],
      { cwd: embeddedDir, encoding: "utf8", timeout: 30_000 },
    );
    const restoredCount = check.status === 0 ? JSON.parse(check.stdout.trim()).count : null;
    engines[kind] = {
      offlineExportOk: dumpText.includes("semiote"),
      offlineImportAndEmbeddedReadCount: restoredCount,
    };
  }

  return {
    skipped: false,
    asset: asset.filename,
    archiveSha256Match: archiveShaMatch,
    archiveSha256: actualArchiveSha256,
    binarySha256,
    archiveEntries,
    licenseBundledInArchive: archiveEntries.some((f) => /^licen[cs]e/i.test(f)),
    versionOutput,
    engines,
  };
}

async function probeLocalLegacyCli(root, embeddedDir) {
  const verRes = spawnSync("surreal", ["version"], { encoding: "utf8", timeout: 10_000 });
  if (verRes.status !== 0) {
    return { present: false };
  }
  const versionOutput = verRes.stdout.trim();
  const is314 = versionOutput.startsWith("3.1.4");
  const offlineCompatibility = {};
  for (const kind of ["rocksdb", "surrealkv"]) {
    const srcUrl = `${kind}://${path.join(embeddedDir, `store-${kind}`)}`;
    const dumpPath = path.join(root, `legacy-${kind}.surql`);
    const res = spawnSync(
      "surreal",
      ["export", "--endpoint", srcUrl, "--namespace", "runir_probe", "--database", "probe", dumpPath],
      { encoding: "utf8", timeout: 15_000 },
    );
    const combined = `${res.stdout}\n${res.stderr}`.trim();
    offlineCompatibility[kind] = {
      ok: res.status === 0,
      errorLine:
        combined
          .split("\n")
          .find((l) => l.includes("ERROR")) ?? null,
    };
  }

  let logicalRoundTrip = null;
  if (is314) {
    const port = await freeLoopbackPort();
    const serverProc = spawn(
      "surreal",
      ["start", "--user", "root", "--pass", "root", "--bind", `127.0.0.1:${port}`, "memory"],
      { stdio: ["ignore", "pipe", "pipe"] },
    );
    try {
      const endpoint = `http://127.0.0.1:${port}`;
      let healthy = false;
      for (let i = 0; i < 40; i++) {
        try {
          const r = await fetch(`${endpoint}/health`);
          if (r.ok) {
            healthy = true;
            break;
          }
        } catch {
          // retry until ready
        }
        await new Promise((r) => setTimeout(r, 100));
      }
      if (!healthy) throw new Error("Ephemeral external surreal 3.1.4 server failed healthcheck");

      const rtScript = path.join(embeddedDir, "legacy-roundtrip.mjs");
      writeFileSync(
        rtScript,
        `
import { Surreal } from "surrealdb";
import { createNodeEngines } from "@surrealdb/node";
import { execFileSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";

const endpoint = process.env.PROBE_ENDPOINT;
const dumpFrom335 = process.env.PROBE_DUMP_335;
const dumpFrom314 = process.env.PROBE_DUMP_314;

const emb = new Surreal({ engines: createNodeEngines() });
await emb.connect("mem://");
await emb.use({ namespace: "runir_rt", database: "main" });
await emb.query("DEFINE TABLE semiote SCHEMALESS; CREATE semiote:e1 SET text_norm = 'logical portability check';");
writeFileSync(dumpFrom335, await emb.export(), "utf8");
await emb.close();

execFileSync("surreal", ["import", "--endpoint", endpoint, "--user", "root", "--pass", "root", "--ns", "runir_rt", "--db", "main", dumpFrom335], { stdio: "pipe" });

const ext = new Surreal();
await ext.connect(endpoint.replace(/^http/, "ws"));
await ext.signin({ username: "root", password: "root" });
await ext.use({ namespace: "runir_rt", database: "main" });
const extVer = await ext.version();
const tx = await ext.query("BEGIN TRANSACTION; CREATE semiote:e2 SET text_norm = 'from external 3.1.4'; COMMIT TRANSACTION;").responses();
await ext.close();

execFileSync("surreal", ["export", "--endpoint", endpoint, "--user", "root", "--pass", "root", "--ns", "runir_rt", "--db", "main", dumpFrom314], { stdio: "pipe" });
const emb2 = new Surreal({ engines: createNodeEngines() });
await emb2.connect("mem://");
await emb2.use({ namespace: "runir_rt", database: "main" });
await emb2.import(readFileSync(dumpFrom314, "utf8"));
const rows = await emb2.query("SELECT count() AS c FROM semiote GROUP ALL;");
await emb2.close();

console.log(JSON.stringify({
  externalVersion: typeof extVer === "string" ? extVer : extVer?.version ?? null,
  sdk222ToExternal314TxOk: tx.every((r) => r.success),
  roundTripCountInEmbedded335: rows?.[0]?.[0]?.c ?? null,
}));
`,
        "utf8",
      );
      const rt = spawnSync(process.execPath, [rtScript], {
        cwd: embeddedDir,
        encoding: "utf8",
        env: {
          ...process.env,
          PROBE_ENDPOINT: endpoint,
          PROBE_DUMP_335: path.join(root, "rt-from-335.surql"),
          PROBE_DUMP_314: path.join(root, "rt-from-314.surql"),
        },
        timeout: 30_000,
      });
      if (rt.status !== 0) {
        throw new Error(`Legacy 3.1.4 logical round-trip failed: ${rt.stderr.trim()}`);
      }
      logicalRoundTrip = JSON.parse(rt.stdout.trim());
    } finally {
      serverProc.kill("SIGTERM");
    }
  }

  return {
    present: true,
    versionOutput,
    offlineCompatibilityWith335Stores: offlineCompatibility,
    logicalRoundTrip,
  };
}

export async function runProbe(options = {}) {
  const verifyBackupCli = Boolean(options.verifyBackupCli);
  const checkLocalCli = Boolean(options.checkLocalCli);
  const tempRoot = mkdtempSync(path.join(os.tmpdir(), "runir-embedded-probe-"));
  const hostKey = resolveHostPlatformKey();

  try {
    // 1. External-only current pin (surrealdb@2.0.3)
    const extCurrentDir = path.join(tempRoot, "external-current");
    const extCurrentInstall = runNpmCleanInstall(extCurrentDir, {
      surrealdb: PINNED_MANIFEST.externalCurrent.sdk.version,
    });
    const extCurrentNativeBins = findNativeBinaries(path.join(extCurrentDir, "node_modules"));
    const extCurrentImport = runExternalImportWithoutNativePath(extCurrentDir);
    const extCurrentIntegrity = verifyLockfileIntegrity(extCurrentInstall.lockfile, [
      PINNED_MANIFEST.externalCurrent.sdk,
      PINNED_MANIFEST.externalCurrent.transitive["@surrealdb/cbor"],
    ]);
    const extCurrentPkgs = inspectInstalledPackages(extCurrentDir, ["surrealdb", "@surrealdb/cbor", "uuidv7"]);

    // 2. External-only upgraded SDK candidate (surrealdb@2.2.2)
    const extCandidateDir = path.join(tempRoot, "external-candidate");
    const extCandidateInstall = runNpmCleanInstall(extCandidateDir, {
      surrealdb: PINNED_MANIFEST.embeddedCandidate.sdk.version,
    });
    const extCandidateNativeBins = findNativeBinaries(path.join(extCandidateDir, "node_modules"));
    const extCandidateImport = runExternalImportWithoutNativePath(extCandidateDir);
    const extCandidateIntegrity = verifyLockfileIntegrity(extCandidateInstall.lockfile, [
      PINNED_MANIFEST.embeddedCandidate.sdk,
      PINNED_MANIFEST.embeddedCandidate.sdkTransitive["@surrealdb/sqon"],
      PINNED_MANIFEST.embeddedCandidate.sdkTransitive["@surrealdb/cbor"],
    ]);
    const extCandidatePkgs = inspectInstalledPackages(extCandidateDir, [
      "surrealdb",
      "@surrealdb/sqon",
      "@surrealdb/cbor",
      "uuidv7",
    ]);

    // 3. Reproduce broken peer dependency when surrealdb@2.0.3 pairs with @surrealdb/node@3.2.0
    const peerMismatch = probePeerMismatch(path.join(tempRoot, "peer-mismatch"));

    // 4. Embedded candidate clean install + unattended packaging + runtime + license audit
    const embeddedDir = path.join(tempRoot, "embedded-candidate");
    const embeddedInstall = runNpmCleanInstall(embeddedDir, {
      surrealdb: PINNED_MANIFEST.embeddedCandidate.sdk.version,
      "@surrealdb/node": PINNED_MANIFEST.embeddedCandidate.adapter.version,
      "@surrealdb/node-native": PINNED_MANIFEST.embeddedCandidate.nativeLoader.version,
    });
    const expectedPlatformPkg = PINNED_MANIFEST.embeddedCandidate.nativePlatforms[hostKey];
    const embeddedExpected = [
      PINNED_MANIFEST.embeddedCandidate.sdk,
      PINNED_MANIFEST.embeddedCandidate.sdkTransitive["@surrealdb/sqon"],
      PINNED_MANIFEST.embeddedCandidate.sdkTransitive["@surrealdb/cbor"],
      PINNED_MANIFEST.embeddedCandidate.adapter,
      PINNED_MANIFEST.embeddedCandidate.nativeLoader,
      ...(expectedPlatformPkg ? [expectedPlatformPkg] : []),
    ];
    const embeddedIntegrity = verifyLockfileIntegrity(embeddedInstall.lockfile, embeddedExpected);
    const embeddedNativeBins = findNativeBinaries(path.join(embeddedDir, "node_modules"));
    const embeddedPkgNames = [
      "surrealdb",
      "@surrealdb/sqon",
      "@surrealdb/cbor",
      "@surrealdb/node",
      "@surrealdb/node-native",
      ...(expectedPlatformPkg ? [expectedPlatformPkg.name] : []),
    ];
    const embeddedPackages = inspectInstalledPackages(embeddedDir, embeddedPkgNames);
    const licenseAudit = detectLicenseAuditFindings(embeddedPackages);
    const runtimeEngines = probeEmbeddedRuntime(embeddedDir);

    const runtimeAllOk =
      runtimeEngines.length === 3 &&
      runtimeEngines.every(
        (e) =>
          e.version === "surrealdb-3.3.5" &&
          e.txOk &&
          e.bm25Hits === 1 &&
          e.knnHits === 2 &&
          e.exportOk &&
          (e.kind === "mem" ||
            (e.secondProcessLockRejected === true &&
              e.persistedCount === 2 &&
              e.importRoundTripCount === 2)),
      );

    // 5. Optional lockstep backup CLI v3.3.5 verification
    const backupCli335 = verifyBackupCli
      ? probeBackupCli335(tempRoot, embeddedDir, hostKey)
      : { skipped: true, reason: "Pass --verify-backup-cli to download and verify v3.3.5 CLI archive" };

    // 6. Optional local legacy CLI cross-version probe
    const localCli = checkLocalCli
      ? await probeLocalLegacyCli(tempRoot, embeddedDir)
      : { skipped: true, reason: "Pass --check-local-cli to probe local surreal CLI compatibility" };

    const verifiedKeys = runtimeAllOk && embeddedIntegrity.ok ? [hostKey] : [];
    const platformMatrix = Object.keys(PINNED_MANIFEST.embeddedCandidate.nativePlatforms).map((k) =>
      resolvePlatformSupport(k, verifiedKeys),
    );

    const rawReport = {
      schemaVersion: 1,
      assessmentId: PINNED_MANIFEST.assessmentId,
      probedAtUtc: new Date().toISOString(),
      host: {
        platform: process.platform,
        arch: process.arch,
        libc: detectLinuxLibc(),
        platformKey: hostKey,
        nodeVersion: process.version,
        npmVersion: execFileSync("npm", ["--version"], { encoding: "utf8" }).trim(),
      },
      gates: {
        publicBundlingAllowed: false,
        legalSignoffGranted: false,
        legalDisposition: licenseAudit.disposition,
        unverifiedPlatformDisposition: "unsupported",
      },
      externalOnlyCurrent: {
        sdk: `${PINNED_MANIFEST.externalCurrent.sdk.name}@${PINNED_MANIFEST.externalCurrent.sdk.version}`,
        installElapsedMs: extCurrentInstall.elapsedMs,
        ignoreScriptsUsed: true,
        integrityOk: extCurrentIntegrity.ok,
        nativeBinaryCount: extCurrentNativeBins.length,
        importWithoutNativePath: extCurrentImport,
        packages: extCurrentPkgs,
      },
      externalOnlyCandidate: {
        sdk: `${PINNED_MANIFEST.embeddedCandidate.sdk.name}@${PINNED_MANIFEST.embeddedCandidate.sdk.version}`,
        installElapsedMs: extCandidateInstall.elapsedMs,
        ignoreScriptsUsed: true,
        integrityOk: extCandidateIntegrity.ok,
        nativeBinaryCount: extCandidateNativeBins.length,
        importWithoutNativePath: extCandidateImport,
        packages: extCandidatePkgs,
      },
      peerDependencyMismatchRepro: peerMismatch,
      embeddedCandidate: {
        pins: {
          sdk: `${PINNED_MANIFEST.embeddedCandidate.sdk.name}@${PINNED_MANIFEST.embeddedCandidate.sdk.version}`,
          adapter: `${PINNED_MANIFEST.embeddedCandidate.adapter.name}@${PINNED_MANIFEST.embeddedCandidate.adapter.version}`,
          nativeLoader: `${PINNED_MANIFEST.embeddedCandidate.nativeLoader.name}@${PINNED_MANIFEST.embeddedCandidate.nativeLoader.version}`,
          platformPackage: expectedPlatformPkg
            ? `${expectedPlatformPkg.name}@${expectedPlatformPkg.version}`
            : null,
        },
        installElapsedMs: embeddedInstall.elapsedMs,
        ignoreScriptsUsed: true,
        integrity: embeddedIntegrity,
        nativeBinariesInstalled: embeddedNativeBins,
        packages: embeddedPackages,
        licenseAudit,
        runtimeEngines,
        runtimeAllOk,
      },
      backupCli335,
      localCli,
      platformMatrix,
    };

    return sanitizeReport(rawReport, {
      tempRoot,
      realTempRoot: existsSync(tempRoot) ? path.resolve(tempRoot) : tempRoot,
      repoRoot: process.cwd(),
    });
  } finally {
    rmSync(tempRoot, { recursive: true, force: true });
  }
}

export function formatMarkdownReport(report) {
  const lines = [
    `# Clean Installation Probe Report (${report.assessmentId})`,
    "",
    `- **Probed at (UTC):** ${report.probedAtUtc}`,
    `- **Host:** \`${report.host.platformKey}\` (\`${report.host.platform}/${report.host.arch}\`, Node \`${report.host.nodeVersion}\`, npm \`${report.host.npmVersion}\`)`,
    `- **Public bundling allowed:** \`${report.gates.publicBundlingAllowed}\` (legal disposition: **${report.gates.legalDisposition}**)`,
    `- **Unverified platform disposition:** **${report.gates.unverifiedPlatformDisposition}**`,
    "",
    "## External-Only Path (No Native Requirements)",
    "",
    `| Variant | Ignore scripts | Lockfile SRI ok | Native binaries | Import w/o \`surreal\` on PATH |`,
    "| --- | --- | --- | ---: | --- |",
    `| Current (\`${report.externalOnlyCurrent.sdk}\`) | ${report.externalOnlyCurrent.ignoreScriptsUsed} | ${report.externalOnlyCurrent.integrityOk} | ${report.externalOnlyCurrent.nativeBinaryCount} | ${report.externalOnlyCurrent.importWithoutNativePath.ok} |`,
    `| Candidate (\`${report.externalOnlyCandidate.sdk}\`) | ${report.externalOnlyCandidate.ignoreScriptsUsed} | ${report.externalOnlyCandidate.integrityOk} | ${report.externalOnlyCandidate.nativeBinaryCount} | ${report.externalOnlyCandidate.importWithoutNativePath.ok} |`,
    "",
    "## Peer-Dependency Runtime Mismatch (`surrealdb@2.0.3` + `@surrealdb/node@3.2.0`)",
    "",
    `- npm accepted peer range: \`${report.peerDependencyMismatchRepro.npmInstallAccepted}\``,
    `- Runtime load failed: \`${report.peerDependencyMismatchRepro.runtimeLoadFailed}\``,
    `- Error: \`${report.peerDependencyMismatchRepro.errorSummary}\``,
    "",
    "## Embedded Candidate Runtime (`surrealdb@2.2.2` + `@surrealdb/node@3.2.0` + `@surrealdb/node-native@3.3.5`)",
    "",
    `- Unattended install (\`--ignore-scripts\`): \`${report.embeddedCandidate.installElapsedMs} ms\`, SRI integrity ok: \`${report.embeddedCandidate.integrity.ok}\`, native binaries installed: \`${report.embeddedCandidate.nativeBinariesInstalled.length}\``,
    "",
    "| Engine | Version | TX | BM25 | HNSW KNN | Export | 2nd-proc lock rejected | Persisted | Import round-trip |",
    "| --- | --- | --- | ---: | ---: | --- | --- | ---: | ---: |",
    ...report.embeddedCandidate.runtimeEngines.map(
      (e) =>
        `| \`${e.kind}\` | \`${e.version}\` | ${e.txOk} | ${e.bm25Hits} | ${e.knnHits} | ${e.exportOk} (${e.exportBytes} B) | ${e.secondProcessLockRejected ?? "n/a"} | ${e.persistedCount ?? "n/a"} | ${e.importRoundTripCount ?? "n/a"} |`,
    ),
    "",
    "## License Audit",
    "",
    `- Legal distribution blocked: \`${report.embeddedCandidate.licenseAudit.legalDistributionBlocked}\` (${report.embeddedCandidate.licenseAudit.disposition}, owner: ${report.embeddedCandidate.licenseAudit.owner})`,
    ...report.embeddedCandidate.licenseAudit.findings.map(
      (f) => `- **[${f.severity}]** \`${f.code}\` on \`${f.package}\`: ${f.detail}`,
    ),
    "",
    "## Platform Matrix",
    "",
    "| Platform | Published | Status | Owner |",
    "| --- | --- | --- | --- |",
    ...report.platformMatrix.map(
      (p) => `| \`${p.platform}\` | ${p.published} | **${p.status}** | ${p.owner} |`,
    ),
  ];

  if (report.backupCli335 && !report.backupCli335.skipped) {
    lines.push(
      "",
      "## Backup Utility (`surreal` v3.3.5 CLI)",
      "",
      `- Archive: \`${report.backupCli335.asset}\` (SHA-256 verified: \`${report.backupCli335.archiveSha256Match}\`, \`${report.backupCli335.archiveSha256}\`)`,
      `- Extracted binary: \`${report.backupCli335.versionOutput}\` (SHA-256 \`${report.backupCli335.binarySha256}\`)`,
      `- Archive entries: \`${report.backupCli335.archiveEntries.join(", ")}\` (LICENSE bundled: \`${report.backupCli335.licenseBundledInArchive}\`)`,
      `- Offline export/import RocksDB: export=${report.backupCli335.engines.rocksdb.offlineExportOk}, restored rows=${report.backupCli335.engines.rocksdb.offlineImportAndEmbeddedReadCount}`,
      `- Offline export/import SurrealKV: export=${report.backupCli335.engines.surrealkv.offlineExportOk}, restored rows=${report.backupCli335.engines.surrealkv.offlineImportAndEmbeddedReadCount}`,
    );
  }

  if (report.localCli && !report.localCli.skipped && report.localCli.present) {
    lines.push(
      "",
      "## Local CLI Cross-Version Compatibility",
      "",
      `- Local CLI version: \`${report.localCli.versionOutput}\``,
      `- Offline export of 3.3.5 RocksDB store: ok=\`${report.localCli.offlineCompatibilityWith335Stores.rocksdb.ok}\` (\`${report.localCli.offlineCompatibilityWith335Stores.rocksdb.errorLine ?? "none"}\`)`,
      `- Offline export of 3.3.5 SurrealKV store: ok=\`${report.localCli.offlineCompatibilityWith335Stores.surrealkv.ok}\` (\`${report.localCli.offlineCompatibilityWith335Stores.surrealkv.errorLine ?? "none"}\`)`,
    );
    if (report.localCli.logicalRoundTrip) {
      lines.push(
        `- Logical \`.surql\` round-trip (3.3.5 embedded -> external \`${report.localCli.logicalRoundTrip.externalVersion}\` -> 3.3.5 embedded): \`surrealdb@2.2.2\` WS tx ok=\`${report.localCli.logicalRoundTrip.sdk222ToExternal314TxOk}\`, restored count=\`${report.localCli.logicalRoundTrip.roundTripCountInEmbedded335}\``,
      );
    }
  }

  return `${lines.join("\n")}\n`;
}

function parseCliArgs(argv) {
  const args = new Set(argv.slice(2));
  if (args.has("--help") || args.has("-h")) {
    console.log(
      "Usage: node scripts/embedded-distribution-probe.mjs [--json | --markdown] [--verify-backup-cli] [--check-local-cli]",
    );
    process.exit(0);
  }
  return {
    markdown: args.has("--markdown"),
    verifyBackupCli: args.has("--verify-backup-cli"),
    checkLocalCli: args.has("--check-local-cli"),
  };
}

const isMain =
  typeof process.argv[1] === "string" &&
  import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href;

if (isMain) {
  const opts = parseCliArgs(process.argv);
  const report = await runProbe({
    verifyBackupCli: opts.verifyBackupCli,
    checkLocalCli: opts.checkLocalCli,
  });
  process.stdout.write(
    opts.markdown ? formatMarkdownReport(report) : `${JSON.stringify(report, null, 2)}\n`,
  );
}
