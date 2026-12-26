// Exercise real collection and a moving merge base without touching any product test.
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

mkdirSync(".styrir/tmp", { recursive: true });
const cwd = mkdtempSync(resolve(".styrir/tmp/guard-check-"));
const kept = mkdtempSync(join(tmpdir(), "guard-inventory-"));
const put = (file, content) => writeFileSync(join(cwd, file), content);
const git = (...args) => execFileSync("git", args, { cwd, stdio: "pipe" });
const file = "test/main.test.ts";
const original = 'import { it } from "vitest"; it.each([1,2])("row %i", () => {}); it("old", () => {});';
function check(source, expected = [], approvals = {}, lane = "collect") {
  put(file, source);
  const { status, stderr } = spawnSync(process.execPath, [resolve("scripts/test-guard.mjs"), lane], {
    cwd, encoding: "utf8", env: { ...process.env, RUNIR_TEST_BASE: "HEAD", RUNIR_TEST_APPROVALS: JSON.stringify(approvals) },
  });
  assert.equal(status, expected.length ? 1 : 0, stderr);
  for (const message of expected) assert.ok(stderr.includes(message), stderr);
  return stderr;
}
function integrate() {
  git("add", ".");
  git("-c", "user.name=styrir", "-c", "user.email=304483768+styrir@users.noreply.github.com",
    "-c", "commit.gpgSign=false", "commit", "-m", "Guard fixture");
}
try {
  git("init", "-q");
  put(".gitignore", ".styrir/\nnode_modules\n");
  symlinkSync(resolve("node_modules"), join(cwd, "node_modules"));
  mkdirSync(join(cwd, "test"));
  mkdirSync(join(cwd, "tools/review-studio"), { recursive: true });
  put("package.json", JSON.stringify({ scripts: {
    "test:ci:fast": "vitest run",
    "test:ci:slow": "RUNIR_TEST_SLOW_LANE=1 vitest run test/shared.test.ts",
    "review-studio:test": "vitest run --config tools/review-studio/vitest.config.ts",
  } }));
  put("vitest.config.ts", 'export default { test: { include: ["test/*.test.ts"] } }');
  const studio = "tools/review-studio/vitest.config.ts";
  put(studio, 'export default { test: { include: ["test/shared.test.ts"] } }');
  put("test/shared.test.ts", 'import { it } from "vitest"; it("shared", () => {})');
  put("test/transfer.test.ts", 'import { it } from "vitest"; it("transfer", () => {})');
  put(file, original);
  integrate();
  const added = "give a distinct regression and gap";
  const swap = original.replace("old", "new");
  check(swap, [added]);
  check(swap.replace("[1,2]", "[1]"), [added]);
  check(original.replace('it("old", () => {});', 'it("old", ctx => ctx.skip());'), ["new skip"], {}, "fast");
  check(original.replace('it("old",', 'it("old", { timeout: 0 },'), ["timeout increase"]);
  check(original.replace("[1,2]", "[1,2,3]"), [added, "row 3"]);
  check(original.replace("[1,2]", "[1,1]"), ["Duplicate registration"]);
  check(original.replace('it("old"', 'it.skip("old"'), ["new skip"]);
  check(original.replace('it("old"', 'it.only("old"'), ["Unexpected .only"]);
  check(original.replace('it("old", () => {});', 'it("old", { retry: 1, timeout: 90000 }, () => { setTimeout(done, 10); while(Date.now() < end) {} });'),
    ["new retry", "timeout increase", "wait setTimeout", "busy wait"]);
  put(studio, 'export default { test: { include: ["missing/*.test.ts"] } }');
  check(original, ["Missing collection"]);
  put(studio, 'export default { test: { include: ["test/shared.test.ts"] } }');
  put("test/hidden.spec.ts", original);
  check(original, ["Missing collection: test/hidden.spec.ts"]);
  rmSync(join(cwd, "test/hidden.spec.ts"));
  const claims = "test/regressions.json";
  const id = file + " > new";
  put(studio, 'export default { test: { include: ["test/*.test.ts"], exclude: ["unused"] } }');
  check(original, ["new exclusion", "Pair the profile transfer"]);
  put(studio, 'export default { test: { include: ["test/shared.test.ts"] } }');
  for (const entry of [{ from: file + " > old" }, { regression: "Expired rows leak", gap: "Only fresh rows covered" }]) {
    put(claims, JSON.stringify({ [id]: entry }));
    const source = entry.from ? swap : original + ' it("new", () => {});';
    const log = check(source, ["Requires independent review"]);
    const approval = JSON.parse(log.match(/exact ID: (.*)/)[1]);
    check(source, [], approval);
    if (!entry.from) check(source + " // changed", ["Requires independent review"], approval);
  }
  const transfer = "test/transfer.test.ts > transfer";
  put(studio, 'export default { test: { include: ["test/shared.test.ts", "test/transfer.test.ts"] } }');
  put(claims, JSON.stringify({ [transfer]: { from: transfer, lanes: "fast,studio" } }));
  const move = check(original, ["Requires independent review"]);
  check(original, [], JSON.parse(move.match(/exact ID: (.*)/)[1]));
  put(studio, 'export default { test: { include: ["test/shared.test.ts"] } }');

  const shared = "test/shared.test.ts";
  const gated = shared + " > gated";
  const initial = 'import { it } from "vitest"; it("shared", () => {})';
  put(shared, initial + '; import { writeFileSync } from "node:fs"; it.skipIf(!process.env.RUNIR_TEST_SLOW_LANE)("gated", () => writeFileSync(".styrir/ran", ""))');
  const claim = { regression: "Container fails readiness", gap: "Stub cannot detect startup failure", reason: "Requires containers" };
  put(claims, JSON.stringify({ [gated]: { ...claim, skip: "fast" } }));
  check(original, ["studio new skip"]);
  put(claims, JSON.stringify({ [gated]: { ...claim, skip: "fast,studio" } }));
  const approval = check(original, ["Requires independent review"]);
  check(original, [], JSON.parse(approval.match(/exact ID: (.*)/)[1]), "slow");
  assert.ok(existsSync(join(cwd, ".styrir/ran")));
  put(shared, initial);
  put(claims, "{}");
  check(original.split(' it("old"')[0]);
  integrate();
  check(original, [added]);
  const nested = 'import { describe, it } from "vitest"; import {setTimeout as sleep} from "node:timers/promises";' +
    'describe("left", () => it("same", () => sleep(100)));' +
    'describe("right", () => it("same", () => sleep(20)));';
  put(file, nested);
  integrate();
  // A recorded commit is read back instead of executed; a record from another guard or runtime is not.
  const record = (dir = kept) => {
    const { status, stdout, stderr } = spawnSync(process.execPath, [resolve("scripts/test-guard.mjs"), "fast"], {
      cwd, encoding: "utf8", env: { ...process.env, RUNIR_TEST_BASE: "HEAD", RUNIR_TEST_INVENTORY: dir },
    });
    if (dir !== kept) return assert.ok(status === 1 && stderr.includes("outside the repository"), stderr);
    assert.equal(status, 0, stderr);
    return [stdout.split("Reused the inventory").length - 1, stdout.split(/fast \d+ registered, \d+ skipped, execution/).length - 1];
  };
  assert.deepEqual(record(), [1, 1]);
  assert.deepEqual(record(), [2, 0]);
  const [entry] = readdirSync(kept);
  writeFileSync(join(kept, entry), readFileSync(join(kept, entry), "utf8").replace('"stamp":"', '"stamp":"other '));
  assert.deepEqual(record(), [1, 1]);
  put("package-lock.json", "{}");
  assert.deepEqual(record(), [0, 2]);
  rmSync(join(cwd, "package-lock.json"));
  record(join(cwd, ".styrir/inventory"));
  const left = file + " > left > same";
  put(claims, JSON.stringify({ [left]: { skip: ["fast"], reason: "Wrong type" } }));
  check(nested, ["Invalid skip lanes"]);
  put(claims, JSON.stringify({ [file + " > left > renamed"]: { from: left } }));
  const shorter = nested.replace("same", "renamed").replace("100", "10");
  const rename = check(shorter, ["Requires independent review"]);
  check(shorter, [], JSON.parse(rename.match(/exact ID: (.*)/)[1]));
  check(shorter.replace("20", "21"), ["right > same wait sleep(21)"]);
  check(shorter.replace("sleep(10)", "(sleep(5), sleep(5))"), ["wait sleep(5)"]);
  console.log("Test guard controls passed");
} finally {
  rmSync(cwd, { recursive: true, force: true });
  rmSync(kept, { recursive: true, force: true });
}
