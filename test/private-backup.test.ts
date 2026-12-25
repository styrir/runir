import { createHash, randomUUID } from "node:crypto";
import { existsSync, linkSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { copyFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Writable } from "node:stream";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { backupClosedStore, restoreBackup } from "../src/storage/private-backup.js";
import { verifyRestoreIdentity } from "../scripts/private-restore-identity.mjs";
import * as runner from "../src/storage/private-backup-cli.js";

// The native handles and typed comparisons run in check-private-backup.mjs.
const validation = vi.hoisted(() => ({ required: false, failed: false }));
vi.mock("../src/storage/private-engine.mjs", () => ({
  privateEngine: async () => ({
    connect: async () => {}, use: async () => {}, close: async () => {},
    async query(sql: string) {
      if (sql.includes("INFO FOR DB")) return [validation.required ? [{ table: "probe", fields: ["label"] }] : []];
      if (sql.includes(".migrations")) return [validation.failed
        ? { guaranteed: [], verification: [{ failures: 1, finished: true }] }
        : { guaranteed: ["label"] }];
      return [];
    },
  }),
}));
vi.mock("../scripts/private-restore-identity.mjs", () => ({
  verifyRestoreIdentity: vi.fn(async () => ({ equivalent: true, tables: 2, indexes: 0, rows: 2 })),
}));

// A real child and filesystem, replacing just the platform-specific executable
// and, for the two mid-stream failures, the destination device.
const device = vi.hoisted(() => ({ stream: undefined as Writable | undefined }));
vi.mock("node:fs", async load => {
  const fs = await load<typeof import("node:fs")>();
  return { ...fs, createWriteStream: (...args: Parameters<typeof fs.createWriteStream>) =>
    device.stream ?? fs.createWriteStream(...args) };
});
vi.mock("node:fs/promises", { spy: true });

let root: string, store: string, cli: string, backups: string;
const witness = randomUUID();
const options = () => ({ cli, namespace: "probe", database: "probe", retain: 1,
  binding: { mode: "embedded" as const, witness,
    target: createHash("sha256").update(JSON.stringify([store, "probe", "probe"])).digest("hex") } });
const fixture = (exporter: string, version = "4.1.0 for macos on aarch64") => writeFileSync(cli, `#!/bin/sh
case "$1" in
 version) echo '${version}';;
 export) ${exporter};;
 import) /bin/mkdir "\${3#surrealkv://}/manifest" && /usr/bin/touch "\${3#surrealkv://}/manifest/0.manifest";;
 sql) read -r query; echo '[["${witness}"]]';;
 *) exit 1;;
esac\n`, { mode: 0o700 });

beforeEach(() => {
  root = mkdtempSync(join(realpathSync(tmpdir()), "offline-"));
  store = join(root, "kv");
  backups = join(root, "backups");
  cli = join(root, "cli");
  mkdirSync(store);
  mkdirSync(join(store, "manifest"));
  writeFileSync(join(store, "manifest/0.manifest"), "fixture");
  writeFileSync(join(root, "binding.json"), JSON.stringify(options().binding), { mode: 0o600 });
  fixture("printf original");
  vi.spyOn(runner, "stageExecutable").mockResolvedValue(cli);
});
afterEach(() => {
  validation.required = validation.failed = false;
  vi.restoreAllMocks();
  device.stream = undefined;
  rmSync(root, { recursive: true, force: true });
});

it("reaps interrupted exporters and preserves the last verified generation", async () => {
  const { path } = await backupClosedStore(store, options());
  const resumeAfterSnapshot = vi.fn(async () => {});
  const snapshot = () => backupClosedStore(store, { ...options(), resumeAfterSnapshot });
  const outside = join(root, "outside");
  writeFileSync(outside, "private");
  const entry = join(store, "table.sst");
  for (const link of [symlinkSync, linkSync]) {
    link(outside, entry);
    await expect(snapshot()).rejects.toThrow("unsafe_backup_file");
    rmSync(entry);
  }
  // Same length as the manifest, so only a digest comparison can detect this.
  vi.mocked(copyFile).mockImplementationOnce(async (_, to) => writeFileSync(to, "corrupt"));
  await expect(snapshot()).rejects.toThrow("snapshot_integrity_failed");
  vi.mocked(copyFile).mockRejectedValueOnce(Object.assign(Error("disk full"), { code: "ENOSPC" }));
  await expect(snapshot()).rejects.toMatchObject({ code: "ENOSPC" });
  expect(resumeAfterSnapshot).not.toHaveBeenCalled();
  expect(readdirSync(backups).map(id => join(backups, id))).toEqual([path]);
  expect(readFileSync(join(path, "data.surql"), "utf8")).toBe("original");

  fixture("exit 0", "4.1.00 for macos on aarch64");
  await expect(backupClosedStore(store, options())).rejects.toThrow("backup_cli_version");
  fixture("printf partial; kill -KILL $$");
  await expect(backupClosedStore(store, options())).rejects.toThrow("backup_cli_failed:export");
  fixture(`echo $$ > '${root}/pid'; exec /usr/bin/yes`);
  for (const fault of ["full", "abort"]) {
    const controller = new AbortController();
    device.stream = new Writable({ write(_bytes, _encoding, done) {
      if (fault === "full") return done(Object.assign(Error("disk full"), { code: "ENOSPC" }));
      controller.abort();
      done();
    } });
    await expect(backupClosedStore(store, { ...options(), signal: controller.signal })).rejects.toThrow(
      fault === "full" ? /disk full/ : /abort/i);
    const pid = Number(readFileSync(join(root, "pid"), "utf8"));
    expect(() => process.kill(pid, 0)).toThrow(/ESRCH/);
    expect(readdirSync(backups).map(id => join(backups, id))).toEqual([path]);
    expect(readFileSync(join(path, "data.surql"), "utf8")).toBe("original");
  }
});

it("rotates only intact owned backups and refuses damaged or in-place restores", async () => {
  const first = await backupClosedStore(store, options());
  const data = join(first.path, "data.surql");
  // The fake CLI still returns the right witness. Neither a missing row
  // nor a same-count edit may publish or rotate away the only good copy.
  for (const reason of ["count_mismatch", "row_mismatch"]) {
    vi.mocked(verifyRestoreIdentity).mockRejectedValueOnce(Error(`restore_identity:${reason}`));
    await expect(backupClosedStore(store, options())).rejects.toThrow(`restore_identity:${reason}`);
    expect(readdirSync(backups).map(id => join(backups, id))).toEqual([first.path]);
    expect(readFileSync(data, "utf8")).toBe("original");
  }
  expect(statSync(first.path).mode & 0o777).toBe(0o700);
  expect(statSync(data).mode & 0o777).toBe(0o600);
  const target = join(root, "restored");
  expect(JSON.parse(readFileSync(join(first.path, "manifest.json"), "utf8"))).not.toHaveProperty("guarantees");
  await restoreBackup(first.path, target, options());
  await expect(restoreBackup(first.path, target, options())).rejects.toThrow(/EEXIST/);
  expect(existsSync(join(target, "manifest/0.manifest"))).toBe(true);
  validation.required = validation.failed = true;
  await expect(backupClosedStore(store, options())).rejects.toThrow("restore_field_verification_failed");
  expect(readdirSync(backups).map(id => join(backups, id))).toEqual([first.path]);
  validation.failed = false;
  writeFileSync(data, "tampered"); // same length
  const absent = join(root, "absent");
  await expect(restoreBackup(first.path, absent, options())).rejects.toThrow("backup_integrity_failed");
  expect(existsSync(absent)).toBe(false);
  // A different installation's checksummed generation is not a rotation candidate.
  const foreign = { ...options(), database: "other" };
  foreign.binding.target = createHash("sha256").update(JSON.stringify([store, "probe", "other"])).digest("hex");
  writeFileSync(join(root, "binding.json"), JSON.stringify(foreign.binding));
  const other = await backupClosedStore(store, foreign);
  writeFileSync(join(root, "binding.json"), JSON.stringify(options().binding));
  const second = await backupClosedStore(store, options());
  validation.failed = true;
  await expect(restoreBackup(second.path, absent, options())).rejects.toThrow("restore_field_verification_failed");
  expect(existsSync(absent)).toBe(false);
  validation.failed = false;
  expect(readFileSync(data, "utf8")).toBe("tampered");
  rmSync(data);
  symlinkSync(join(second.path, "data.surql"), data);
  await expect(restoreBackup(first.path, absent, options())).rejects.toThrow("unsafe_backup_file");
  const third = await backupClosedStore(store, options());
  expect(existsSync(second.path)).toBe(false);
  expect(readdirSync(backups).sort().map(id => join(backups, id))).toEqual([first.path, other.path, third.path]);
});
