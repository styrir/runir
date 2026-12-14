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
import { createHash, randomUUID } from "node:crypto";
import {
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
import { fileURLToPath, pathToFileURL } from "node:url";

const repoRoot = path.resolve(fileURLToPath(new URL("../", import.meta.url)));
const readJson = (file) => JSON.parse(readFileSync(file, "utf8"));

export const PINNED_MANIFEST = Object.freeze({
  assessmentId: "vk-4451",
  nodeEngineConstraint: ">=22.12",
  sdkPeers: [
    {
      name: "tslib",
      version: "2.8.1",
      resolved: "https://registry.npmjs.org/tslib/-/tslib-2.8.1.tgz",
      integrity: "sha512-oJFu94HQb+KVduSUQL7wnpmqnfmLsOA/nAh6b6EH0wCEoK0/mPeXU6c3wKDV83MkOuHPRHtSXKKU99IBazS/2w==",
    },
    {
      name: "typescript",
      version: "5.9.3",
      resolved: "https://registry.npmjs.org/typescript/-/typescript-5.9.3.tgz",
      integrity: "sha512-jl1vZzPDinLr9eUt3J/t7V6FgNEw9QjvBPdysz9KfQDD41fQrC2Y4vKQdiaUpFT4bXlb1RHhLpp8wtm6M5TgSw==",
    },
  ],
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

export function detectLinuxLibc(platform = process.platform, getReport = () => process.report.getReport()) {
  if (platform !== "linux") return null;
  try {
    const report = getReport();
    if (report.header?.glibcVersionRuntime) return "glibc";
    if (report.sharedObjects?.some((p) => /(?:ld-|libc\.)musl-/.test(p))) return "musl";
  } catch {
    // Unknown libc is not evidence for a glibc or musl build.
  }
  return null;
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
    const abi = libc === "musl" ? "musl" : libc === "glibc" ? "gnu" : "unknown";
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
  if (/Permission to use, copy, modify, and\/or distribute this software for any\s+purpose with or without fee is hereby granted\./i.test(text)) return "0BSD";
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
    if (pkg.declaredLicense && !["missing", "other"].includes(fileKind) && pkg.declaredLicense !== fileKind) {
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
    } else if (fileKind === "other") {
      legalDistributionBlocked = true;
      findings.push({
        severity: "blocker",
        code: "UNRECOGNIZED_LICENSE",
        package: `${pkg.name}@${pkg.version}`,
        detail: "Shipped license text requires manual review.",
        owner: "release owner",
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
    const resolvedMatch = Boolean(expected.resolved) && actual.resolved === expected.resolved;
    const integrityMatch = Boolean(expected.integrity) && actual.integrity === expected.integrity;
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
  if (user) {
    const re = new RegExp(`(?<=/Users/|/home/|\\\\Users\\\\)${escapeRegExp(user)}(?=[/\\\\]|$)`, "g");
    out = out.replace(re, "<USER>");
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

export function findNativeBinaries(dir, relBase = "") {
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

const { externalCurrent, embeddedCandidate, sdkPeers } = PINNED_MANIFEST;
const currentPins = [externalCurrent.sdk, ...Object.values(externalCurrent.transitive), ...sdkPeers];
const candidatePins = [
  embeddedCandidate.sdk,
  ...Object.values(embeddedCandidate.sdkTransitive),
  externalCurrent.transitive.uuidv7,
  ...sdkPeers,
];

// Check the product separately: the SDK fixtures are NOT a service installation.
export function inspectProductLock(
  lock = readJson(path.join(repoRoot, "package-lock.json")),
  manifest = readJson(path.join(repoRoot, "package.json")),
) {
  const packages = lock.packages;
  const pkg = (name) => packages["node_modules/" + name];
  const integrity = verifyLockfileIntegrity(lock, currentPins);
  const embeddedName = /(?:^|\/|npm:)@surrealdb\/node(?:-native(?:-[^/@]+)?)?(?:\/|@|$)/;
  const embeddedPackages = Object.entries(packages)
    .filter(([key, p]) => [key, p.name, p.resolved].some((s) => embeddedName.test(s)))
    .map(([key]) => key);
  const declared = { ...manifest.dependencies, ...manifest.devDependencies, ...manifest.optionalDependencies };
  const declaredEmbedded = Object.entries(declared).some(([name, spec]) =>
    embeddedName.test(name) || embeddedName.test(spec));
  const sdkRange = manifest.dependencies.surrealdb;
  const sqlite = pkg("better-sqlite3");
  const mem = pkg("mem0ai");
  const nativePeerRequired = Boolean(manifest.dependencies.mem0ai &&
    mem.peerDependencies["better-sqlite3"] && !mem.peerDependenciesMeta?.["better-sqlite3"]?.optional &&
    sqlite.peer && !sqlite.optional && !sqlite.dev && sqlite.hasInstallScript);
  const startUsesEsbuild = Boolean(manifest.scripts.start.includes("tsx/esm") &&
    manifest.devDependencies.tsx && pkg("tsx").dependencies.esbuild &&
    pkg("esbuild").optionalDependencies["@esbuild/darwin-arm64"] === pkg("@esbuild/darwin-arm64").version);
  return {
    ok: integrity.ok && !declaredEmbedded && embeddedPackages.length === 0 && sdkRange === "^2.0.3" &&
      packages[""].dependencies.surrealdb === sdkRange && nativePeerRequired && startUsesEsbuild &&
      mem.version === "3.0.13" && sqlite.version === "12.9.0" &&
      pkg("tsx").version === "4.22.5" && pkg("esbuild").version === "0.28.1",
    sdkRange, integrity, declaredEmbedded, embeddedPackages, nativePeerRequired, startUsesEsbuild,
    nativeDependencyExamples: [
      `mem0ai@${mem.version} -> better-sqlite3@${sqlite.version} (required peer, install script)`,
      `start -> tsx@${pkg("tsx").version} -> esbuild@${pkg("esbuild").version} (platform binary)`,
    ],
  };
}

function isolatedEnv(dir) {
  return { PATH: process.env.PATH, HOME: dir, TMPDIR: dir, XDG_CONFIG_HOME: dir, XDG_CACHE_HOME: dir };
}

// Pin SDK peers too: npm otherwise resolves them independently in each fixture.
// No package code is loaded before checking the entire generated lock.
function runNpmCleanInstall(dir, sdkPins, platformPkg = null) {
  mkdirSync(dir, { recursive: true });
  const required = platformPkg
    ? [...sdkPins, embeddedCandidate.adapter, embeddedCandidate.nativeLoader]
    : sdkPins;
  const deps = Object.fromEntries(required.map((p) => [p.name, p.version]));
  writeFileSync(path.join(dir, "package.json"), JSON.stringify({
    name: "runir-clean-probe", private: true, type: "module", dependencies: deps,
  }));
  const start = performance.now();
  const result = spawnSync("npm", ["install", "--ignore-scripts", "--no-audit", "--no-fund"], {
    cwd: dir,
    env: { ...isolatedEnv(dir), npm_config_cache: path.join(path.dirname(dir), "npm-cache") },
    encoding: "utf8",
    timeout: 120_000,
  });
  const elapsedMs = Math.round(performance.now() - start);
  const npmInstallAccepted = result.status === 0;
  if (!npmInstallAccepted) throw new Error(`Fixture npm install failed (exit ${result.status})`);
  const lock = readJson(path.join(dir, "package-lock.json"));
  const expected = platformPkg ? [...required, ...Object.values(embeddedCandidate.nativePlatforms)] : required;
  const integrity = verifyLockfileIntegrity(lock, expected);
  if (!integrity.ok || !lock.packages[""] || Object.keys(lock.packages).length !== expected.length + 1) {
    throw new Error("Unexpected package set or version/URL/SRI mismatch: " +
      integrity.checks.filter((c) => !c.ok).map((c) => c.name).join(", "));
  }
  const installed = platformPkg ? [...required, platformPkg] : required;
  const packages = inspectInstalledPackages(dir, installed.map((p) => p.name));
  if (packages.some((p, i) => p.name !== installed[i].name || p.version !== installed[i].version)) {
    throw new Error("Unexpected installed package identity");
  }
  const binaries = findNativeBinaries(path.join(dir, "node_modules"));
  if (platformPkg
    ? binaries.length !== 1 || !binaries[0].path.startsWith(platformPkg.name + "/") || !binaries[0].path.endsWith(".node")
    : binaries.length !== 0 || packages.some((p) => p.licenseFileKind === "BSL-1.1" || p.declaredLicense === "BSL-1.1")) {
    throw new Error("Unexpected native or BSL package layout");
  }
  return { elapsedMs, npmInstallAccepted, integrity, packages, binaries };
}

function runExternal(dir, source, env = {}) {
  const res = spawnSync(process.execPath, [
    "--no-addons", "--no-global-search-paths", "--experimental-strip-types", "--input-type=module", "-e",
    `import { createRequire } from "node:module";
     const require = createRequire(import.meta.url);
     for (const name of ["@surrealdb/node", "@surrealdb/node-native"]) {
       try { require.resolve(name); throw new Error("Resolved embedded dependency"); }
       catch (e) { if (e.code !== "MODULE_NOT_FOUND") throw e; }
     }
     ${source}`,
  ], {
    cwd: dir, encoding: "utf8", env: { ...isolatedEnv(dir), PATH: "", ...env }, timeout: 20_000,
  });
  if (res.status !== 0) throw new Error(`Isolated external client failed (exit ${res.status})`);
  return JSON.parse(res.stdout);
}

function probeExternalSdk(dir, pins) {
  const install = runNpmCleanInstall(dir, pins);
  const imported = runExternal(dir, `
    import { Surreal } from "surrealdb";
    console.log(JSON.stringify({ ok: typeof Surreal === "function" }));
  `);
  if (!imported.ok) throw new Error("External SDK import failed");
  return {
    sdk: "surrealdb@" + pins[0].version,
    installElapsedMs: install.elapsedMs,
    ignoreScriptsUsed: true,
    integrityOk: install.integrity.ok,
    integrity: install.integrity,
    nativeBinaryCount: install.binaries.length,
    importWithoutNativePath: imported,
    packages: install.packages,
  };
}

function probeExternalClient(dir, endpoint, password, database) {
  // Stage the actual client dependency closure, not a reimplementation of its SQL.
  // Node's type stripper needs explicit .ts extensions instead of build-time .js.
  for (const file of [
    "storage/surreal/surreal-client.ts", "domain/memory/search-hit-lineage.ts",
    "domain/memory/processing-lineage.ts", "identity/canonical-context.ts",
  ]) {
    const source = readFileSync(path.join(repoRoot, "src", file), "utf8");
    mkdirSync(path.dirname(path.join(dir, file)), { recursive: true });
    writeFileSync(path.join(dir, file), source.replace(/(from "\.[^"]+)\.js"/g, '$1.ts"'));
  }
  return runExternal(dir, `
    import { SurrealClient } from "./storage/surreal/surreal-client.ts";
    const db = new SurrealClient({
      url: process.env.ENDPOINT, username: "root", password: process.env.PASSWORD,
      namespace: "runir_probe", database: process.env.DATABASE,
    });
    try {
      const marker = crypto.randomUUID();
      await db.queryTransaction("CREATE external_probe:check SET marker = $marker;", { marker });
      const [rows] = await db.query("SELECT marker FROM external_probe:check;");
      console.log(JSON.stringify({ transactionReadback: rows.length === 1 && rows[0].marker === marker }));
    } finally { await db.close(); }
  `, { ENDPOINT: endpoint, PASSWORD: password, DATABASE: database });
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
    txOk: txResponses.length > 0 && txResponses.every((r) => r.success),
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
    env: isolatedEnv(dir),
    encoding: "utf8",
    timeout: 60_000,
  });
  if (res.status !== 0) {
    throw new Error(`Embedded runtime probe failed (exit ${res.status}): ${res.stderr.trim()}`);
  }
  return JSON.parse(res.stdout.trim());
}

function probePeerMismatch(dir, platformPkg) {
  const { npmInstallAccepted } = runNpmCleanInstall(dir, currentPins, platformPkg);
  const res = spawnSync(
    process.execPath,
    ["--input-type=module", "-e", 'import "@surrealdb/node"; console.log("LOADED");'],
    { cwd: dir, env: isolatedEnv(dir), encoding: "utf8", timeout: 15_000 },
  );
  const stderr = res.stderr.trim();
  return {
    npmInstallAccepted,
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
  const cliOptions = { cwd: dlDir, env: isolatedEnv(dlDir), stdio: "pipe", timeout: 30_000 };
  execFileSync("curl", ["-q", "-sSfL", "-o", archivePath, asset.url], {
    ...cliOptions,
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
  execFileSync("tar", ["-xzf", archivePath, "-C", binDir], cliOptions);
  const archiveEntries = readdirSync(binDir).sort();
  const surrealBin = path.join(binDir, "surreal");
  const binarySha256 = createHash("sha256").update(readFileSync(surrealBin)).digest("hex");
  const versionOutput = execFileSync(surrealBin, ["version"], { ...cliOptions, encoding: "utf8" }).trim();
  if (!/^3\.3\.5(?:\s|$)/.test(versionOutput)) throw new Error("Wrong backup CLI version");

  const engines = {};
  for (const kind of ["rocksdb", "surrealkv"]) {
    const srcUrl = `${kind}://${path.join(embeddedDir, `store-${kind}`)}`;
    const dumpPath = path.join(dlDir, `${kind}.surql`);
    const dstUrl = `${kind}://${path.join(dlDir, `restored-${kind}`)}`;
    execFileSync(
      surrealBin,
      ["export", "--endpoint", srcUrl, "--namespace", "runir_probe", "--database", "probe", dumpPath],
      cliOptions,
    );
    const dumpText = readFileSync(dumpPath, "utf8");
    execFileSync(
      surrealBin,
      ["import", "--endpoint", dstUrl, "--namespace", "runir_probe", "--database", "probe", dumpPath],
      cliOptions,
    );
    const check = spawnSync(
      process.execPath,
      [
        "--input-type=module",
        "-e",
        `import { Surreal } from "surrealdb"; import { createNodeEngines } from "@surrealdb/node"; const db = new Surreal({ engines: createNodeEngines() }); await db.connect(${JSON.stringify(dstUrl)}); await db.use({ namespace: "runir_probe", database: "probe" }); const rows = await db.query("SELECT count() AS c FROM semiote GROUP ALL;"); await db.close(); console.log(JSON.stringify({ count: rows?.[0]?.[0]?.c ?? null }));`,
      ],
      { cwd: embeddedDir, env: isolatedEnv(embeddedDir), encoding: "utf8", timeout: 30_000 },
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

async function probeLocalLegacyCli(root, embeddedDir, currentDir, candidateDir) {
  const cliOptions = { cwd: root, env: isolatedEnv(root), encoding: "utf8", timeout: 15_000 };
  const verRes = spawnSync("surreal", ["version"], cliOptions);
  if (verRes.status !== 0 || !/^3\.1\.4(?:\s|$)/.test(verRes.stdout)) {
    throw new Error("--check-local-cli requires surreal 3.1.4 on PATH");
  }
  const versionOutput = verRes.stdout.trim();
  const offlineCompatibility = {};
  for (const kind of ["rocksdb", "surrealkv"]) {
    const srcUrl = `${kind}://${path.join(embeddedDir, `store-${kind}`)}`;
    const dumpPath = path.join(root, `legacy-${kind}.surql`);
    const res = spawnSync(
      "surreal",
      ["export", "--endpoint", srcUrl, "--namespace", "runir_probe", "--database", "probe", dumpPath],
      cliOptions,
    );
    const combined = `${res.stdout}\n${res.stderr}`.trim();
    offlineCompatibility[kind] = {
      ok: res.status === 0,
      invalidRevision: res.status !== null && res.status !== 0 && combined.includes("Invalid revision"),
      errorLine:
        combined
          .split("\n")
          .find((l) => l.includes("ERROR")) ?? null,
    };
  }

  let logicalRoundTrip;
  let externalClients;
  {
    const port = await freeLoopbackPort();
    if (!port || port === 7700 || port === 8000) throw new Error("Unsafe probe port");
    const password = randomUUID();
    const serverProc = spawn(
      "surreal",
      ["start", "--user", "root", "--pass", password, "--bind", `127.0.0.1:${port}`, "memory"],
      { cwd: root, env: isolatedEnv(root), stdio: "ignore" },
    );
    const stopped = new Promise((resolve) => serverProc.once("close", resolve));
    let launchFailed = false;
    serverProc.on("error", () => { launchFailed = true; });
    try {
      const endpoint = `http://127.0.0.1:${port}`;
      let healthy = false;
      for (let i = 0; i < 40; i++) {
        try {
          const r = await fetch(`${endpoint}/health`, { signal: AbortSignal.timeout(500), redirect: "error" });
          if (r.ok) {
            healthy = true;
            break;
          }
        } catch {
          // retry until ready
        }
        if (launchFailed || serverProc.exitCode !== null) break;
        await new Promise((r) => setTimeout(r, 100));
      }
      if (!healthy) throw new Error("Ephemeral external surreal 3.1.4 server failed healthcheck");

      externalClients = {
        current: probeExternalClient(currentDir, endpoint, password, "current"),
        candidate: probeExternalClient(candidateDir, endpoint, password, "candidate"),
      };

      // This separate mixed-environment migration check is not external-only evidence.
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

execFileSync("surreal", ["import", "--endpoint", endpoint, "--user", "root", "--pass", process.env.PROBE_PASSWORD, "--ns", "runir_rt", "--db", "main", dumpFrom335], { stdio: "pipe" });

const ext = new Surreal();
await ext.connect(endpoint.replace(/^http/, "ws"));
await ext.signin({ username: "root", password: process.env.PROBE_PASSWORD });
await ext.use({ namespace: "runir_rt", database: "main" });
const extVer = await ext.version();
const tx = await ext.query("BEGIN TRANSACTION; CREATE semiote:e2 SET text_norm = 'from external 3.1.4'; COMMIT TRANSACTION;").responses();
await ext.close();

execFileSync("surreal", ["export", "--endpoint", endpoint, "--user", "root", "--pass", process.env.PROBE_PASSWORD, "--ns", "runir_rt", "--db", "main", dumpFrom314], { stdio: "pipe" });
const emb2 = new Surreal({ engines: createNodeEngines() });
await emb2.connect("mem://");
await emb2.use({ namespace: "runir_rt", database: "main" });
await emb2.import(readFileSync(dumpFrom314, "utf8"));
const rows = await emb2.query("SELECT count() AS c FROM semiote GROUP ALL;");
await emb2.close();

console.log(JSON.stringify({
  externalVersion: typeof extVer === "string" ? extVer : extVer?.version ?? null,
  sdk222ToExternal314TxOk: tx.length > 0 && tx.every((r) => r.success),
  roundTripCountInEmbedded335: rows?.[0]?.[0]?.c ?? null,
}));
`,
        "utf8",
      );
      const rt = spawnSync(process.execPath, [rtScript], {
        cwd: embeddedDir,
        encoding: "utf8",
        env: {
          ...isolatedEnv(embeddedDir),
          PROBE_PASSWORD: password,
          PROBE_ENDPOINT: endpoint,
          PROBE_DUMP_335: path.join(root, "rt-from-335.surql"),
          PROBE_DUMP_314: path.join(root, "rt-from-314.surql"),
        },
        timeout: 30_000,
      });
      if (rt.status !== 0) {
        throw new Error(`Legacy 3.1.4 logical round-trip failed (exit ${rt.status})`);
      }
      logicalRoundTrip = JSON.parse(rt.stdout.trim());
    } finally {
      serverProc.kill("SIGTERM");
      const kill = setTimeout(() => serverProc.kill("SIGKILL"), 5000);
      await stopped;
      clearTimeout(kill);
    }
  }

  return {
    present: true,
    versionOutput,
    externalClients,
    offlineCompatibilityWith335Stores: offlineCompatibility,
    logicalRoundTrip,
  };
}

export function evaluateProbe(report, { verifyBackupCli, checkLocalCli }) {
  const { host, productLock, embeddedCandidate: embedded, peerDependencyMismatchRepro: mismatch,
    backupCli335: backup, localCli: legacy } = report;
  const persistent = ["rocksdb", "surrealkv"];
  const engines = embedded.runtimeEngines;
  const runtimeAllOk = engines.length === 3 && ["mem", ...persistent].every((kind) => {
    const e = engines.find((engine) => engine.kind === kind);
    return e?.version === "surrealdb-3.3.5" && e.txOk === true && e.bm25Hits === 1 &&
      e.knnHits === 2 && e.exportOk === true && (kind === "mem" ||
        (e.secondProcessLockRejected === true && e.persistedCount === 2 && e.importRoundTripCount === 2));
  });
  const checks = {
    productLock: productLock.ok,
    externalSdks: [report.externalOnlyCurrent, report.externalOnlyCandidate].every((s) =>
      s.integrityOk && s.nativeBinaryCount === 0 && s.importWithoutNativePath.ok),
    peerMismatch: mismatch.npmInstallAccepted && mismatch.runtimeLoadFailed && mismatch.missingExportDetected,
    embeddedIntegrity: embedded.integrity.ok && embedded.nativeBinariesInstalled.length === 1,
    licenseBlocker: embedded.licenseAudit.legalDistributionBlocked && embedded.licenseAudit.findings.some(
      (f) => f.code === "LICENSE_MANIFEST_CONTRADICTION" && f.shippedLicenseFile === "BSL-1.1"),
    runtimeAllOk,
  };
  if (verifyBackupCli) {
    checks.backup = backup.skipped === false && backup.archiveSha256Match && persistent.every((kind) =>
      backup.engines[kind]?.offlineExportOk && backup.engines[kind]?.offlineImportAndEmbeddedReadCount === 2);
  }
  if (checkLocalCli) {
    checks.externalClients = legacy.externalClients?.current?.transactionReadback &&
      legacy.externalClients?.candidate?.transactionReadback;
    checks.legacy = legacy.present && legacy.logicalRoundTrip?.externalVersion === "surrealdb-3.1.4" &&
      persistent.every((kind) => legacy.offlineCompatibilityWith335Stores[kind]?.invalidRevision) &&
      legacy.logicalRoundTrip?.sdk222ToExternal314TxOk && legacy.logicalRoundTrip?.roundTripCountInEmbedded335 === 2;
  }
  const failures = Object.keys(checks).filter((key) => checks[key] !== true);
  const fullyProbed = failures.length === 0 && Boolean(verifyBackupCli && checkLocalCli);
  const platformMatrix = Object.keys(embeddedCandidate.nativePlatforms).map((key) =>
    resolvePlatformSupport(key, fullyProbed ? [host.platformKey] : []));
  return { failures, fullyProbed, runtimeAllOk, platformMatrix };
}

export async function runProbe(options = {}) {
  const { verifyBackupCli, checkLocalCli } = options;
  const hostKey = resolveHostPlatformKey();
  const expectedPlatformPkg = embeddedCandidate.nativePlatforms[hostKey];
  if (!expectedPlatformPkg) throw new Error("Unsupported platform or unknown libc");
  const productLock = inspectProductLock();
  if (!productLock.ok) throw new Error("Product lock or native dependency baseline changed; reassess");
  const tempRoot = mkdtempSync(path.join(os.tmpdir(), "runir-embedded-probe-"));
  try {
    const extCurrentDir = path.join(tempRoot, "external-current");
    const extCandidateDir = path.join(tempRoot, "external-candidate");
    const externalOnlyCurrent = probeExternalSdk(extCurrentDir, currentPins);
    const externalOnlyCandidate = probeExternalSdk(extCandidateDir, candidatePins);
    const peerMismatch = probePeerMismatch(path.join(tempRoot, "peer-mismatch"), expectedPlatformPkg);
    const embeddedDir = path.join(tempRoot, "embedded-candidate");
    const embeddedInstall = runNpmCleanInstall(embeddedDir, candidatePins, expectedPlatformPkg);
    const licenseAudit = detectLicenseAuditFindings(embeddedInstall.packages);
    const runtimeEngines = probeEmbeddedRuntime(embeddedDir);
    const backupCli335 = verifyBackupCli
      ? probeBackupCli335(tempRoot, embeddedDir, hostKey)
      : { skipped: true, reason: "Pass --verify-backup-cli to download and verify v3.3.5 CLI archive" };
    const localCli = checkLocalCli
      ? await probeLocalLegacyCli(tempRoot, embeddedDir, extCurrentDir, extCandidateDir)
      : { skipped: true, reason: "Pass --check-local-cli to exercise the real external clients and migration" };

    const rawReport = {
      schemaVersion: 2,
      assessmentId: PINNED_MANIFEST.assessmentId,
      probedAtUtc: new Date().toISOString(),
      host: {
        platform: process.platform,
        arch: process.arch,
        libc: detectLinuxLibc(),
        platformKey: hostKey,
        nodeVersion: process.version,
        npmVersion: execFileSync("npm", ["--version"], {
          cwd: tempRoot, env: isolatedEnv(tempRoot), encoding: "utf8",
        }).trim(),
      },
      gates: {
        publicBundlingAllowed: false,
        legalSignoffGranted: false,
        legalDisposition: "block distribution for operator decision",
        unverifiedPlatformDisposition: "unsupported",
      },
      productLock,
      externalOnlyCurrent,
      externalOnlyCandidate,
      peerDependencyMismatchRepro: peerMismatch,
      embeddedCandidate: {
        pins: {
          sdk: `${PINNED_MANIFEST.embeddedCandidate.sdk.name}@${PINNED_MANIFEST.embeddedCandidate.sdk.version}`,
          adapter: `${PINNED_MANIFEST.embeddedCandidate.adapter.name}@${PINNED_MANIFEST.embeddedCandidate.adapter.version}`,
          nativeLoader: `${PINNED_MANIFEST.embeddedCandidate.nativeLoader.name}@${PINNED_MANIFEST.embeddedCandidate.nativeLoader.version}`,
          platformPackage: `${expectedPlatformPkg.name}@${expectedPlatformPkg.version}`,
        },
        installElapsedMs: embeddedInstall.elapsedMs,
        ignoreScriptsUsed: true,
        integrity: embeddedInstall.integrity,
        nativeBinariesInstalled: embeddedInstall.binaries,
        packages: embeddedInstall.packages,
        licenseAudit,
        runtimeEngines,
      },
      backupCli335,
      localCli,
    };
    const { runtimeAllOk, ...verdict } = evaluateProbe(rawReport, options);
    rawReport.embeddedCandidate.runtimeAllOk = runtimeAllOk;
    return sanitizeReport({ ...rawReport, ...verdict }, { tempRoot, repoRoot });
  } catch (error) {
    throw new Error(sanitizeText(error.message, { tempRoot, repoRoot }), { cause: error });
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
    `- **Full private probe:** ${report.fullyProbed}; failed checks: ${report.failures.join(", ") || "none"}`,
    "",
    "## Product lockfile (service has other native dependencies)",
    "",
    `- Embedded packages: ${report.productLock.embeddedPackages.length}; SDK pins match: ${report.productLock.integrity.ok}`,
    ...report.productLock.nativeDependencyExamples.map((entry) => "- " + entry),
    "",
    "## Isolated external database SDKs (no embedded addon)",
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
      ...Object.entries(report.localCli.externalClients).map(([name, client]) =>
        `- SurrealClient (${name}, --no-addons): transaction readback=${client.transactionReadback}`),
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
  if ((args.has("--markdown") && args.has("--json")) ||
      [...args].some((arg) => !["--json", "--markdown", "--verify-backup-cli", "--check-local-cli"].includes(arg))) {
    throw new Error("Invalid probe options; see --help");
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
  try {
    const opts = parseCliArgs(process.argv);
    const report = await runProbe(opts);
    process.stdout.write(
      opts.markdown ? formatMarkdownReport(report) : `${JSON.stringify(report, null, 2)}\n`,
    );
    if (report.failures.length) process.exitCode = 1;
  } catch (error) {
    console.error("Probe failed; unsupported, no distribution:", sanitizeText(error.message, { repoRoot }));
    process.exitCode = 1;
  }
}
