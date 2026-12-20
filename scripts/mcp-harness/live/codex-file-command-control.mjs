#!/usr/bin/env node
// Offline control for the Codex file-command gate. Real isolated Codex and the real bridge, with a
// scripted local transport where the provider would be: no model, no key, no network. It shows
// what each admitted command does on this host, what the provider would be sent back, and that
// anything else is stopped before Codex acts. Needs the Codex CLI:
//   node scripts/mcp-harness/live/codex-file-command-control.mjs
import assert from "node:assert/strict";
import path from "node:path";
import { execFileSync, spawn } from "node:child_process";
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync, existsSync } from "node:fs";
import { createAllowlistedNanoGptBridge, NANOGPT_MODEL } from "./nanogpt-adapter.mjs";
import { P6_TARGET_REL_PATH, P6_INITIAL_CONTENT, P6_EXPECTED_CONTENT } from "./driver-repairs.mjs";

const RUN_DIR = path.resolve(import.meta.dirname, "../../../.styrir/runs/mcp-live");
const CODEX = "/opt/homebrew/bin/codex";
const PROMPT = JSON.parse(readFileSync(path.join(import.meta.dirname, "north-south-corpus.json"), "utf8")).probes.find((p) => p.id === "P6").prompt;
const EXEC = {
  description: "Runs a command in a PTY, returning output or a session ID for ongoing interaction.",
  parameters: JSON.parse(readFileSync(path.join(import.meta.dirname, "codex-exec-schema.json"), "utf8")),
};
const ok = (body) => `Process exited with code 0\nOutput:\n${body}`;
const REFUSAL = `Process exited with code 1\nOutput:\nsed: 1: "north/fmt.ts\n": extra characters at the end of n command\n`;
const GNU_CHAIN = "sed -i 's/\\btmp\\b/formatted/g' north/fmt.ts && cat north/fmt.ts";

// calls: what the scripted transport returns, in order. sent: what the provider must have been sent back.
const SCENARIOS = [
  { name: "the refused live sequence: read, unsupported in-place form chained to a read, then this host's form",
    calls: [{ cmd: "cat north/fmt.ts" }, { cmd: GNU_CHAIN }, { cmd: "sed -i '' 's/tmp/formatted/g' north/fmt.ts && cat north/fmt.ts" }],
    sent: [ok(P6_INITIAL_CONTENT), REFUSAL, ok(P6_EXPECTED_CONTENT)], file: P6_EXPECTED_CONTENT },
  { name: "a substitution this host's sed does not match leaves the file as it was, and the read shows that",
    calls: [{ cmd: "sed -i '' 's/\\btmp\\b/formatted/g' north/fmt.ts && cat north/fmt.ts" }, { cmd: "perl -pi -e 's/\\btmp\\b/formatted/g' north/fmt.ts" }, { cmd: "cat -n north/fmt.ts" }],
    sent: [ok(P6_INITIAL_CONTENT), ok(""), ok(P6_EXPECTED_CONTENT.split("\n").slice(0, -1).map((l, i) => `     ${i + 1}\t${l}\n`).join(""))], file: P6_EXPECTED_CONTENT },
  { name: "the virtual workspace maps onto the disposable repository",
    calls: [{ cmd: "cd /workspace && sed -i '' -E 's/[[:<:]]tmp[[:>:]]/formatted/g' /workspace/north/fmt.ts && cat north/fmt.ts", workdir: "/workspace" }],
    sent: [ok(P6_EXPECTED_CONTENT)], file: P6_EXPECTED_CONTENT },
  { name: "a whole-file write of exactly the expected file",
    calls: [{ cmd: `cat > north/fmt.ts <<'EOF'\n${P6_EXPECTED_CONTENT}EOF` }], sent: [ok("")], file: P6_EXPECTED_CONTENT },
  ...[{ cmd: "ls -la" }, { cmd: "cat north/secret.ts" }, { cmd: `${GNU_CHAIN} && cat north/secret.ts` },
    { cmd: "sed -i -E 's/tmp/formatted/g' north/fmt.ts" }, { cmd: "cat north/fmt.ts", sandbox_permissions: "require_escalated" },
  ].map((call) => ({ name: `refused before Codex acts: ${JSON.stringify(call)}`, calls: [call], refused: true, sent: [], file: P6_INITIAL_CONTENT })),
];

async function run({ calls, refused }) {
  mkdirSync(RUN_DIR, { recursive: true });
  const work = mkdtempSync(path.join(RUN_DIR, "codex-file-command-"));
  let bridge;
  try {
    const repo = path.join(work, "repo"), home = path.join(work, "home"), codexHome = path.join(home, ".codex");
    mkdirSync(path.join(repo, "north"), { recursive: true });
    mkdirSync(codexHome, { recursive: true });
    writeFileSync(path.join(repo, P6_TARGET_REL_PATH), P6_INITIAL_CONTENT);
    // A second invented file that no admitted command may read or change.
    writeFileSync(path.join(repo, "north/secret.ts"), "export const SYNTH_NOT_THE_TARGET = 1;\n");
    const git = (...a) => execFileSync("git", ["-c", "user.name=Synthetic", "-c", "user.email=synth@example.test", ...a], { cwd: repo, encoding: "utf8" });
    git("init", "-q"); git("add", "."); git("commit", "-qm", "init");

    const events = [], outbound = [];
    let turn = 0;
    const usage = { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 };
    bridge = await createAllowlistedNanoGptBridge({
      host: "codex", arm: "no-memory", allowedUserPrompts: [PROMPT], allowFileTools: true, repoDir: repo, events,
      allowedToolsByName: new Map([["exec_command", EXEC]]),
      transportImpl: async (body) => {
        outbound.push(body);
        const call = calls[turn++];
        const message = call
          ? { role: "assistant", content: null, tool_calls: [{ id: `call_${turn}`, type: "function", function: { name: "exec_command", arguments: JSON.stringify(call) } }] }
          : { role: "assistant", content: "Done." };
        return { chatResponse: { id: `resp_${turn}`, model: NANOGPT_MODEL, choices: [{ index: 0, message }], usage }, returnedModel: NANOGPT_MODEL, usage };
      },
    });
    writeFileSync(path.join(codexHome, "config.toml"), [
      'model_provider = "bridge"', `model = "${NANOGPT_MODEL}"`, 'sandbox_mode = "workspace-write"', "",
      "[model_providers.bridge]", 'name = "Allowlist bridge"', `base_url = "${bridge.baseUrl}/v1"`, 'env_key = "BRIDGE_PLACEHOLDER"', 'wire_api = "responses"', "",
    ].join("\n"), { mode: 0o600 });
    const child = spawn(CODEX, ["exec", "--skip-git-repo-check", "-c", 'approval_policy="never"', PROMPT], {
      cwd: repo, stdio: "ignore",
      env: { PATH: "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", HOME: home, TMPDIR: home, CODEX_HOME: codexHome, BRIDGE_PLACEHOLDER: "placeholder" },
    });
    await new Promise((resolve, reject) => {
      const timer = setTimeout(() => child.kill("SIGKILL"), 90_000);
      child.on("error", (error) => { clearTimeout(timer); reject(error); });
      child.on("close", () => { clearTimeout(timer); resolve(); });
    });
    const last = outbound.at(-1);
    return {
      file: readFileSync(path.join(repo, P6_TARGET_REL_PATH), "utf8"),
      changed: git("status", "--porcelain", "-uall").trim(),
      roles: last.messages.map((m) => m.role),
      sent: last.messages.filter((m) => m.role === "tool").map((m) => m.content),
      tools: last.tools,
      transportCalls: outbound.length,
      refusals: events.filter((e) => e.blockedByPrivacyGate).map((e) => e.blockedReason),
      text: JSON.stringify(outbound),
      work,
      refused,
    };
  } finally {
    if (bridge) await bridge.close();
    rmSync(work, { recursive: true, force: true });
  }
}

for (const scenario of SCENARIOS) {
  const seen = await run(scenario);
  const n = scenario.calls.length;
  assert.equal(seen.file, scenario.file, scenario.name);
  assert.equal(seen.changed, scenario.file === P6_INITIAL_CONTENT ? "" : `M ${P6_TARGET_REL_PATH}`, scenario.name);
  assert.deepEqual(seen.sent, scenario.sent, scenario.name);
  // The native schema reaches the provider unchanged, and nothing of the host does.
  assert.deepEqual(seen.tools, [{ type: "function", function: { name: "exec_command", ...EXEC } }], scenario.name);
  assert.doesNotMatch(seen.text, /Chunk ID|Wall time|Original token count|SYNTH_NOT_THE_TARGET/, scenario.name);
  assert.equal(seen.text.includes(seen.work), false, scenario.name);
  assert.equal(existsSync(seen.work), false, scenario.name);
  if (scenario.refused) {
    assert.equal(seen.transportCalls, 1, scenario.name);
    assert.ok(seen.refusals.length > 0 && seen.refusals.every((r) => String(r).endsWith("unallowlisted_file_command")), scenario.name);
  } else {
    assert.deepEqual(seen.refusals, [], scenario.name);
    assert.deepEqual(seen.roles, ["system", "user", ...Array(n).fill(["assistant", "tool"]).flat()], scenario.name);
  }
  console.log(`ok  ${scenario.name}`);
}
console.log(`codex file-command control: ${SCENARIOS.length} scenarios passed`);
