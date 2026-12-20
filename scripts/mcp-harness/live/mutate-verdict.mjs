#!/usr/bin/env node
// Directed mutation check of the verdict and the bridge's halt gate. Each mutant
// injects one defect into a private copy of the harness, then runs check.mjs on
// that copy. A mutant is killed when check.mjs fails. Survivors are listed so a
// person can decide whether each is equivalent or a gap in the checks. Offline:
// no host, service, provider or network.
//   node scripts/mcp-harness/live/mutate-verdict.mjs [--only=<operator>]
import { cpSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import path from "node:path";
import { parseArgs } from "node:util";

const { values } = parseArgs({ options: { only: { type: "string" } } });
const HARNESS = path.resolve(import.meta.dirname, "..");
const ROOT = path.resolve(HARNESS, "../..");

// Each operator yields [label, file, mutate(text) -> text]; a mutate that
// changes nothing is reported as unrealized, not as killed or survived.
const occurrences = (text, needle) => {
  const at = [];
  for (let i = text.indexOf(needle); i >= 0; i = text.indexOf(needle, i + 1)) at.push(i);
  return at;
};
const lineOf = (text, index) => text.slice(0, index).split("\n").length;
const replaceAt = (text, index, needle, replacement) => text.slice(0, index) + replacement + text.slice(index + needle.length);
const prepend = (signature, body) => (text) => text.replace(signature, `${signature}\n  ${body}`);

const review = readFileSync(path.join(HARNESS, "live/review.mjs"), "utf8");
const OPERATORS = {
  // Trivial verdicts: every report accepted, or every report refused.
  "assess-always-unjudged": [["assess returns unjudged", "live/review.mjs", prepend("function assessReport(r){", "return 'unjudged'")]],
  "assess-always-blocked": [["assess returns blocked", "live/review.mjs", prepend("function assessReport(r){", "return 'blocked'")]],
  "judge-always-verified": [["judge returns verified", "live/review.mjs", prepend("export function judge(files,judgments){", "return 'verified'")]],
  "compare-always-unjudged": [["compare returns unjudged", "live/review.mjs", prepend("export function compare(rows){", "return 'unjudged'")]],
  "gate-never-halts": [["serviceEventHaltsTrial returns false", "live/nanogpt-adapter.mjs", prepend("export function serviceEventHaltsTrial(e) {", "return false;")]],
  // Control: a mutant that cannot run at all must be reported invalid, never killed.
  "control-syntax-error": [["review.mjs made unparseable", "live/review.mjs", prepend("function assessReport(r){", "%%%")]],
  "gate-always-halts": [["serviceEventHaltsTrial returns true", "live/nanogpt-adapter.mjs", prepend("export function serviceEventHaltsTrial(e) {", "return true;")]],
  // One refusal removed at a time: the condition still runs, its verdict is dropped.
  ...Object.fromEntries(["failed", "blocked"].map((verdict) => {
    const needle = `return '${verdict}'`;
    return [`drop-${verdict}`, occurrences(review, needle).map((at) =>
      [`review.mjs:${lineOf(review, at)} ${needle}`, "live/review.mjs", (text) => replaceAt(text, at, needle, "void 0")])];
  })),
};

const runCheck = (dir) => spawnSync(process.execPath, [path.join(dir, "live/check.mjs")], { cwd: ROOT, encoding: "utf8", timeout: 300_000 });
const scratch = path.join(ROOT, ".styrir/tmp");
mkdirSync(scratch, { recursive: true });

// The unmutated copy must pass, or every mutant would look killed.
{
  const work = mkdtempSync(path.join(scratch, "verdict-mutant-"));
  try {
    cpSync(HARNESS, path.join(work, "mcp-harness"), { recursive: true });
    if (runCheck(path.join(work, "mcp-harness")).status !== 0) throw Error("check.mjs fails on an unmutated copy");
  } finally { rmSync(work, { recursive: true, force: true }); }
}

if (values.only && !Object.hasOwn(OPERATORS, values.only)) throw Error(`unknown operator: ${values.only}`);
const results = [];
for (const [operator, mutants] of Object.entries(OPERATORS)) {
  if (values.only && values.only !== operator) continue;
  for (const [label, file, mutate] of mutants) {
    const work = mkdtempSync(path.join(scratch, "verdict-mutant-"));
    try {
      const dir = path.join(work, "mcp-harness");
      cpSync(HARNESS, dir, { recursive: true });
      const target = path.join(dir, file);
      const before = readFileSync(target, "utf8");
      const after = mutate(before);
      if (after === before) { results.push({ operator, label, outcome: "unrealized" }); continue; }
      writeFileSync(target, after);
      // A mutant that cannot even be loaded tests nothing: some checks run the
      // module in a child and would report its crash as a failed expectation.
      const load = spawnSync(process.execPath, ["--input-type=module", "-e", `await import(${JSON.stringify(target)})`], { cwd: ROOT, encoding: "utf8", timeout: 60_000 });
      if (load.status !== 0) { results.push({ operator, label, outcome: "invalid" }); continue; }
      const res = runCheck(dir);
      // Killed only when a check's expectation failed. A crash, a syntax error or
      // a timeout says nothing about the checks and is reported as invalid.
      const assertion = /AssertionError|ERR_ASSERTION/.test(res.stderr ?? "");
      results.push({ operator, label, outcome: res.status === 0 ? "survived" : res.status === 1 && !res.signal && assertion ? "killed" : "invalid" });
    } finally {
      rmSync(work, { recursive: true, force: true });
    }
  }
}

const byOperator = {};
for (const r of results) (byOperator[r.operator] ??= { killed: 0, survived: 0, invalid: 0, unrealized: 0 })[r.outcome]++;
for (const [operator, counts] of Object.entries(byOperator)) console.log(`${operator}: ${counts.killed} killed, ${counts.survived} survived, ${counts.invalid} invalid, ${counts.unrealized} unrealized`);
for (const r of results.filter((x) => x.outcome !== "killed")) console.log(`  ${r.outcome}: ${r.label}`);
// Survivors and invalid mutants need a person to look at them.
process.exitCode = results.some((r) => r.outcome === "survived" || r.outcome === "invalid") ? 1 : 0;
