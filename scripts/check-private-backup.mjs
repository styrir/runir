// Opt-in B1 pin only. No download, service startup or installed store access.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { backupClosedStore, restoreBackup } from "../src/storage/private-backup.ts";
import { stageExecutable } from "../src/storage/private-backup-cli.ts";

mkdirSync(".styrir/tmp", { recursive: true });
const root = mkdtempSync(join(realpathSync(".styrir/tmp"), "backup-"));
try {
  const cli = resolve(process.argv[2]);
  const bin = await stageExecutable(cli, root, AbortSignal.timeout(30_000));
  const store = join(root, "rocks");
  const restored = join(root, "restored");
  const options = { cli, namespace: "probe", database: "probe", retain: 1 };
  const binding = { mode: "embedded", witness: randomUUID(),
    target: createHash("sha256").update(JSON.stringify([store, "probe", "probe"])).digest("hex") };
  writeFileSync(join(root, "binding.json"), JSON.stringify(binding), { mode: 0o600 });
  const sql = (path, statement) => JSON.parse(execFileSync(bin,
    ["sql", "--endpoint", `rocksdb://${path}`, "--ns", "probe", "--db", "probe", "--json", "--hide-welcome", "--log", "none"],
    { cwd: root, env: { HOME: root, TMPDIR: root }, input: `${statement}\n`, timeout: 30_000, killSignal: "SIGKILL" }));
  sql(store, `CREATE ONLY runir_binding:owner SET witness = '${binding.witness}'; CREATE ONLY probe:alpha SET n = 123;`);
  const impostor = join(root, "impostor");
  writeFileSync(impostor, "#!/bin/sh\necho '3.3.5 for macos on aarch64'\n", { mode: 0o700 });
  await assert.rejects(backupClosedStore(store, { ...options, cli: impostor }), /backup_cli_checksum/);
  const { path, ...metrics } = await backupClosedStore(store, options);
  await restoreBackup(path, restored, { ...options, binding });
  assert.deepEqual(sql(restored, "SELECT * FROM probe;"), [[{ id: "probe:alpha", n: 123 }]]);
  sql(store, "UPDATE runir_binding:owner SET witness = 'foreign';");
  await assert.rejects(backupClosedStore(store, options), /restore_witness_mismatch/);
  await restoreBackup(path, join(root, "after-failure"), { ...options, binding });
  console.log("PASS: pinned CLI, offline restore, trusted witness, last-good recovery", metrics);
} finally { rmSync(root, { force: true, recursive: true }); }
