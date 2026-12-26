// Compare registrations, not source locations. Run both trees with this file and one install.
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { join, resolve, sep } from "node:path";
import ts from "typescript";
import { createVitest, version } from "vitest/node";

const claimsFile = "test/regressions.json";
const json = file => JSON.parse(readFileSync(file, "utf8"));
const git = (...args) => execFileSync("git", args, { encoding: "utf8" }).trim();
const digest = value => createHash("sha256").update(value).digest("hex");

async function inventory(run) {
  const { scripts } = json("package.json");
  const slow = scripts["test:ci:slow"]?.match(/^RUNIR_TEST_SLOW_LANE=1 vitest run ((?:[\w./-]+\.test\.ts *)+)$/);
  if (!slow || scripts["test:ci:fast"] !== "vitest run" ||
      scripts["review-studio:test"] !== "vitest run --config tools/review-studio/vitest.config.ts")
    throw Error("Profile command changed. Reconcile test-guard with package.json first.");

  const profiles = {};
  for (const lane of ["fast", "studio", "slow"]) {
    const execute = run === "slow" ? lane === "slow" : run === "fast" && lane !== "slow";
    if (lane === "slow") process.env.RUNIR_TEST_SLOW_LANE = "1";
    const config = lane === "studio" ? "tools/review-studio/vitest.config.ts" : "vitest.config.ts";
    const filters = lane === "slow" ? slow[1].trim().split(/ +/) : [];
    const start = performance.now();
    const runner = await createVitest("test", { config, watch: false, maxWorkers: 4, allowOnly: false });
    try {
      const { testModules, unhandledErrors } = execute ? await runner.start(filters) : await runner.collect(filters);
      if (unhandledErrors.length) throw unhandledErrors[0];
      const cases = [];
      const files = new Set();
      for (const mod of testModules) {
        const file = mod.relativeModuleId;
        if (!mod.ok() || files.has(file) || !mod.children.size)
          throw Error(lane + " missing, repeated or failed module " + file + ": " + mod.errors().map(e => e.message));
        files.add(file);
        const startCount = cases.length;
        for (const t of mod.children.allTests()) {
          const { state, errors } = t.result();
          const { timeout, retry, repeats, mode } = t.options;
          if (!t.ok() || (execute && state !== "passed" && state !== "skipped"))
            throw Error(lane + " incomplete test " + file + " > " + t.fullName + ": " + errors?.[0]?.message);
          cases.push({ id: file + " > " + t.fullName, file, skip: state === "skipped" || mode === "todo" || mode === "skip",
            timeout, retry: retry ?? 0, repeats: repeats ?? 0 });
        }
        if (cases.length === startCount) throw Error("No registrations in " + file);
      }
      if (!cases.length || filters.some(f => !files.has(f)) || (filters.length && files.size !== filters.length)) throw Error("Missing collection in " + lane);
      const { exclude, hookTimeout, testTimeout, retry } = runner.config;
      profiles[lane] = { cases, exclude, hookTimeout, testTimeout, retry };
      console.log(lane, cases.length, "registered,", cases.filter(t => t.skip).length, "skipped,",
        execute ? "execution" : "collection", Math.round(performance.now() - start), "ms");
    } finally {
      await runner.close();
    }
  }
  return profiles;
}

// A commit's inventory is the same whenever the runtime, runner, installed lockfile, lane and
// this file match. RUNIR_TEST_INVENTORY names a directory that keeps one per commit, so the
// merge base is read back from the run that integrated it instead of being executed again.
// The directory stays outside the repository: a change under review must not supply its baseline.
function saved(commit, run) {
  if (!process.env.RUNIR_TEST_INVENTORY) return null;
  const dir = resolve(process.env.RUNIR_TEST_INVENTORY);
  if ((dir + sep).startsWith(realpathSync(git("rev-parse", "--show-toplevel")) + sep) ||
      (dir + sep).startsWith(resolve(git("rev-parse", "--show-toplevel")) + sep))
    throw Error("Keep RUNIR_TEST_INVENTORY outside the repository");
  const lock = existsSync("package-lock.json") ? digest(readFileSync("package-lock.json")) : "";
  const stamp = [process.version, version, run, lock, digest(readFileSync(import.meta.filename))].join(" ");
  return { dir, file: join(dir, commit + "-" + run + ".json"), stamp };
}

function collect(dir, scratch, run, commit) {
  const store = commit && saved(commit, run);
  let profiles;
  if (store && existsSync(store.file)) {
    const kept = json(store.file);
    if (kept.stamp === store.stamp && kept.commit === commit) profiles = kept.profiles;
  }
  if (profiles) console.log("Reused the inventory recorded for", commit);
  else {
    const home = mkdtempSync(join(scratch, "home-"));
    const out = join(home, "cases.json");
    execFileSync(process.execPath, [import.meta.filename, "--inventory", out, run], {
      cwd: dir, timeout: 300_000, stdio: "inherit",
      env: { HOME: home, PATH: process.env.PATH, CI: "1", SURREAL_URL: "http://127.0.0.1:18000" },
    });
    profiles = json(out);
    if (store) {
      mkdirSync(store.dir, { recursive: true });
      writeFileSync(store.file, JSON.stringify({ stamp: store.stamp, commit, profiles }));
    }
  }
  if (Object.keys(profiles).sort().join() !== "fast,slow,studio") throw Error("Incomplete Vitest profiles");
  const tests = new Map();
  for (const [lane, profile] of Object.entries(profiles)) {
    if (!profile.cases.length) throw Error("Empty " + lane);
    for (const t of profile.cases) {
      if (!tests.has(t.id)) tests.set(t.id, { file: t.file, lanes: {} });
      const { lanes } = tests.get(t.id);
      if (lanes[lane]) throw Error("Duplicate registration in " + lane + ": " + t.id);
      lanes[lane] = t;
    }
  }
  console.log(tests.size, "distinct Vitest cases");
  const path = join(dir, claimsFile);
  const claims = existsSync(path) ? json(path) : {};
  if (!claims || typeof claims !== "object" || Array.isArray(claims)) throw Error("Invalid " + path);
  return { dir, profiles, tests, claims };
}

function main() {
  const run = process.argv[2] ?? "collect";
  if (!["collect", "fast", "slow"].includes(run)) throw Error("Expected collect, fast or slow");
  const base = git("merge-base", "HEAD", process.env.RUNIR_TEST_BASE || "origin/main");
  mkdirSync(".styrir/tmp", { recursive: true });
  const scratch = mkdtempSync(resolve(".styrir/tmp/test-guard-"));
  try {
    const dir = join(scratch, "base");
    mkdirSync(dir);
    const archive = join(scratch, "base.tar");
    git("archive", "--output", archive, base);
    execFileSync("tar", ["-xf", archive, "-C", dir]);
    symlinkSync(resolve("node_modules"), join(dir, "node_modules"));
    console.log("Node", process.version, "Vitest", version, "merge base", base);
    const before = collect(dir, scratch, run, base);
    console.log("Candidate");
    // Only a committed tree has a name that a later run can ask for.
    const head = git("status", "--porcelain") ? null : git("rev-parse", "HEAD");
    const after = collect(".", scratch, run, head);
    review(before, after, base);
    if (run === "collect" && git("diff", "--name-only", base, "--", "scripts/*test-guard.mjs"))
      execFileSync(process.execPath, ["scripts/check-test-guard.mjs"], { stdio: "inherit" });
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
}

function review(before, after, base) {
  const issues = [];
  const approvals = JSON.parse(process.env.RUNIR_TEST_APPROVALS || "{}");
  const moved = new Set();
  const reasons = new Set();
  const longer = (next, prior) => prior > 0 && (next <= 0 || next > prior);
  const lanes = t => Object.keys(t.lanes).sort().join(",");
  for (const [lane, profile] of Object.entries(after.profiles)) {
    const prior = before.profiles[lane];
    for (const pattern of profile.exclude)
      if (!prior.exclude.includes(pattern)) issues.push(lane + " new exclusion: " + pattern);
    for (const key of ["testTimeout", "hookTimeout"])
      if (longer(profile[key], prior[key])) issues.push(lane + " increased " + key);
    if (profile.retry && JSON.stringify(profile.retry) !== JSON.stringify(prior.retry))
      issues.push(lane + " new retry policy");
  }

  for (const [id, claim] of Object.entries(after.claims)) {
    if (!after.tests.has(id)) {
      issues.push("Remove stale entry: " + id);
      continue;
    }
    if (!claim || typeof claim !== "object" || Array.isArray(claim))
      throw Error("Invalid claim: " + id);
    if ("skip" in claim && (typeof claim.skip !== "string" ||
        [...new Set(claim.skip.split(","))].sort().join(",") !== claim.skip))
      issues.push("Invalid skip lanes: " + id);
    if (!claim.skip && !before.claims[id] && before.tests.has(id) && lanes(before.tests.get(id)) === lanes(after.tests.get(id)))
      issues.push("Unexpected claim for unchanged case: " + id);
    if (claim.regression) {
      const reason = claim.regression.trim().toLowerCase();
      if (reasons.has(reason)) issues.push("Repeated regression: " + id);
      reasons.add(reason);
    }
  }

  for (const [id, test] of after.tests) {
    const claim = after.claims[id];
    let old = before.tests.get(id);
    const changed = !old || lanes(old) !== lanes(test);
    if (changed && claim?.from) {
      const from = claim.from;
      const source = before.tests.get(from);
      if (!source || moved.has(from) || (old ? from !== id : after.tests.has(from)) ||
          (lanes(source) !== lanes(test) && claim.lanes !== lanes(test)) ||
          JSON.stringify(claim) === JSON.stringify(before.claims[id])) {
        issues.push("Invalid move or missing destination lanes: " + id);
        continue;
      }
      console.log("Review move:", from, "=>", id, lanes(source), "=>", lanes(test));
      moved.add(from);
      old = source;
    } else if (old && changed) {
      issues.push("Pair the profile transfer in " + claimsFile + ": " + id + " to " + lanes(test));
    } else if (!old) {
      const { regression, gap } = claim ?? {};
      if (![regression, gap].every(s => typeof s === "string" && s.trim()) || regression.trim() === gap.trim())
        issues.push(claimsFile + ": give a distinct regression and gap for " + JSON.stringify(id));
    }
    // Collection can see a gated suite, but ctx.skip() only takes effect during execution.
    const skips = typeof claim?.skip === "string" ? claim.skip.split(",") : [];
    const newSkip = Object.entries(test.lanes).some(([lane, t]) => t.skip && !old?.lanes[lane]?.skip);
    const skipChange = skips.length && JSON.stringify(claim) !== JSON.stringify(before.claims[id]);
    if (skips.length && (skips.some(lane => !Object.hasOwn(test.lanes, lane)) ||
        typeof claim.reason !== "string" || !claim.reason.trim()))
      issues.push("Name the skipped lanes and reason: " + id);
    if ((changed || newSkip || skipChange) && claim) {
      const hash = digest(JSON.stringify([base, id, lanes(test), claim, digest(readFileSync(test.file))]));
      if (approvals[id] !== hash)
        issues.push("Requires independent review of exact ID: " + JSON.stringify({ [id]: hash }));
    }
    for (const [lane, t] of Object.entries(test.lanes)) {
      const prior = old?.lanes[lane];
      if (t.skip && !prior?.skip && !skips.includes(lane)) issues.push(lane + " new skip: " + id);
      if (longer(t.timeout, prior?.timeout ?? before.profiles[lane].testTimeout))
        issues.push(lane + " timeout increase: " + id);
      const retryChanged = JSON.stringify(t.retry) !== JSON.stringify(prior?.retry ?? 0);
      if ((retryChanged && t.retry) || t.repeats > (prior?.repeats ?? 0))
        issues.push(lane + " new retry or repeat: " + id);
    }
  }
  for (const id of before.tests.keys())
    if (!after.tests.has(id) && !moved.has(id)) console.log("Review deletion:", id);

  reviewSources(before, after, issues);
  const changed = git("diff", "--name-only", base).split("\n");
  for (const [runner, pattern] of [["Python", /\.py$/], ["Pi", /^plugins\/runir-pi\//]]) {
    const paths = changed.filter(path => pattern.test(path));
    console.log(runner, "outside Vitest budget. Changed paths:", paths.join(", ") || "none");
  }
  if (issues.length) throw Error(issues.join("\n"));
}

// Compare syntax per file and enclosing test. Comments and embedded programs are not calls.
function hazards(file, source, renames = new Map()) {
  const tree = ts.createSourceFile(file, source, ts.ScriptTarget.Latest);
  const hits = [];
  const timers = new Map([["sleep", 0], ["sleepSync", 0], ["delay", 0], ["setTimeout", 1],
    ["setInterval", 1], ["waitFor", null], ["waitUntil", null]]);
  function visit(node, scope) {
    function record(reason, duration, text = node.getText(tree)) {
      const prefix = (renames.get(scope) ?? scope) + " " + reason + " ";
      const literal = duration && ts.isNumericLiteral(duration);
      const shape = literal ? text.slice(0, duration.getStart(tree) - node.getStart(tree)) +
        "<ms>" + text.slice(duration.end - node.getStart(tree)) : text;
      hits.push({ key: prefix + shape.replace(/\s+/g, " "), ms: literal ? Number(duration.text) : 0,
        message: prefix + text });
    }
    if (ts.isImportDeclaration(node)) {
      const imports = node.importClause?.namedBindings;
      const promises = /^(node:)?timers\/promises$/.test(node.moduleSpecifier.text);
      if (imports && ts.isNamedImports(imports)) for (const spec of imports.elements) {
        const name = (spec.propertyName ?? spec.name).text;
        if (timers.has(name)) timers.set(spec.name.text, promises ? 0 : timers.get(name));
      }
    }
    if (ts.isCallExpression(node)) {
      const fn = node.expression.getText(tree);
      const name = fn.split(".").at(-1);
      if (/^(it|test|describe|suite)(\.|$)/.test(fn) && node.arguments[0])
        scope += " > " + (node.arguments[0].text ?? node.arguments[0].getText(tree));
      if (timers.has(name)) record("wait", node.arguments[timers.get(name)]);
      else if (/^Atomics\.wait|^scheduler\.wait/.test(fn))
        record("wait", node.arguments[fn === "scheduler.wait" ? 0 : 3]);
      if (["only", "retry", "retryTimes"].includes(name)) record("test control");
      if (["beforeAll", "afterAll", "beforeEach", "afterEach"].includes(name) && node.arguments.length > 1)
        record("hook deadline", null, name + " " + node.arguments[1].getText(tree));
    }
    if (ts.isWhileStatement(node) || ts.isDoStatement(node) || ts.isForStatement(node)) {
      const condition = ts.isForStatement(node) ? node.condition : node.expression;
      if (!condition || /Date|performance|hrtime|now\(|^true$/.test(condition.getText(tree)) ||
          ts.isEmptyStatement(node.statement) || (ts.isBlock(node.statement) && !node.statement.statements.length))
        record("busy wait");
    }
    ts.forEachChild(node, child => visit(child, scope));
  }
  visit(tree, file);
  return hits;
}

function reviewSources(before, after, issues) {
  const files = data => new Set(Array.from(data.tests.values(), t => t.file));
  const prior = files(before);
  const current = files(after);
  const paths = git("ls-files", "-z", "--cached", "--others", "--exclude-standard").split("\0");
  for (const file of paths) {
    if (!/\.[cm]?[jt]sx?$/.test(file) || !existsSync(file)) continue;
    const path = join(before.dir, file);
    const suite = /\.(test|spec)\.[^.]+$/.test(file);
    if (!suite && !/(^test\/|\/__tests__\/|^src\/testing\/|vitest\.config\.)/.test(file)) continue;
    const source = readFileSync(file, "utf8");
    const old = existsSync(path) ? readFileSync(path, "utf8") : "";
    if (suite && !current.has(file) && (prior.has(file) || !existsSync(path)))
      issues.push("Missing collection: " + file);
    if (source === old) continue;
    const renames = new Map();
    for (const [id, claim] of Object.entries(after.claims)) {
      if (!before.tests.has(id) && before.tests.get(claim.from)?.file === file && after.tests.get(id)?.file === file)
        renames.set(claim.from, id);
    }
    // Consume the smallest sufficient wait once, even if calls were reordered.
    const allowed = hazards(file, old, renames).sort((a, b) => a.ms - b.ms);
    for (const hit of hazards(file, source)) {
      const index = allowed.findIndex(prior => prior.key === hit.key && prior.ms >= hit.ms);
      if (index < 0) issues.push("new " + hit.message.slice(0, 180));
      else allowed.splice(index, 1);
    }
  }
}

if (process.argv[2] === "--inventory") {
  writeFileSync(process.argv[3], JSON.stringify(await inventory(process.argv[4])));
} else {
  main();
}
