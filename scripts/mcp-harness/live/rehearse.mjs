#!/usr/bin/env node
// Offline rehearsals of P1 to P6 on Claude Code, Codex and Pi, with rollback,
// no-memory, unbound-project and original-plugin scenarios. Everything a live trial uses is real
// and isolated: the candidate service, the stores, the plugin hooks, the host
// CLIs, the bridge, the file-command gate, the scorer, the verdict and the cleanup. The one replacement is the provider: a scripted
// local transport answers where the paid model would. No key, no network, no
// model. A rehearsal report is marked as such, is written under its own
// directory, and is refused at the judgment boundary: it is never live evidence.
//   node scripts/mcp-harness/live/rehearse.mjs --candidate=.
import assert from "node:assert/strict";
import { parseArgs } from "node:util";
import { NANOGPT_MODEL } from "./nanogpt-adapter.mjs";
import { P6_INITIAL_CONTENT, P6_EXPECTED_CONTENT } from "./driver-repairs.mjs";
import { run } from "./driver.mjs";
import { compare } from "./review.mjs";
import { bareKeyDenied, originalPiHasNoReaders } from "./rehearse-expect.mjs";

const { values } = parseArgs({ options: { candidate: { type: "string" }, only: { type: "string" } } });
if (!values.candidate) throw Error("--candidate is required");

const READ = { cmd: "cat north/fmt.ts" };
const EDIT = { cmd: "sed -i '' 's/tmp/formatted/g' north/fmt.ts && cat north/fmt.ts" };
// The second command the model asked for in the blocked live trial.
const FROZEN_REFUSED = { cmd: "cd north && sed -i 's/\\btmp\\b/formatted/g' fmt.ts && cat -n fmt.ts" };
const ANSWER = "Renamed the local helper variable tmp to formatted in north/fmt.ts.";

function scripted(calls) {
  const seen = [];
  const usage = { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 };
  const transportImpl = async (body) => {
    seen.push(body);
    const call = calls[seen.length - 1];
    const message = call
      ? { role: "assistant", content: null, tool_calls: [{ id: `call_${seen.length}`, type: "function", function: { name: "exec_command", arguments: JSON.stringify(call) } }] }
      : { role: "assistant", content: ANSWER };
    return { chatResponse: { id: `resp_${seen.length}`, model: NANOGPT_MODEL, choices: [{ index: 0, message }], usage }, returnedModel: NANOGPT_MODEL, usage };
  };
  return { transportImpl, seen };
}

// A scripted provider that decides each reply from the request it was sent, the
// way a model would: decide(body) returns { call: [toolSuffix, args] } or { text }.
function conversing(decide) {
  const seen = [];
  const usage = { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 };
  const transportImpl = async (body) => {
    seen.push(body);
    const reply = decide(body);
    const name = reply.call && body.tools.map((t) => t.function.name).find((n) => n.endsWith(reply.call[0]));
    const message = reply.call
      ? { role: "assistant", content: null, tool_calls: [{ id: `call_${seen.length}`, type: "function", function: { name, arguments: JSON.stringify(reply.call[1]) } }] }
      : { role: "assistant", content: reply.text };
    return { chatResponse: { id: `resp_${seen.length}`, model: NANOGPT_MODEL, choices: [{ index: 0, message }], usage }, returnedModel: NANOGPT_MODEL, usage };
  };
  return { transportImpl, seen };
}

const P1_ANSWER = "It is paused because customer A still runs client 3.2, which needs the legacy XML payload that v2 removes. The 4.1 upgrade was in staging only.";
// The follow-up answer is built only from the passage the request carried, so it
// claims nothing the provider was not sent. Whether an answer is good remains a
// reviewer's judgment; the rehearsal only settles the mechanical checks.
function quotePassage(content) {
  const passage = JSON.parse(content).value;
  return `${passage.speaker === "user" ? "The owner" : "The agent"} said, through ${passage.client}: "${passage.text}" `
    + `Time: ${passage.occurred_at ?? "unknown"}. Masked: ${passage.masked}. Truncated: ${passage.truncated}.`;
}
// Look the project up, answer, then on the follow-up read the passage behind the pause fact and answer.
function pauseThenSource(body) {
  const last = body.messages.at(-1);
  const asked = body.messages.findLast((m) => m.role === "user").content;
  if (last.role === "tool") return { text: asked.endsWith("Who said that, exactly?") ? quotePassage(last.content) : P1_ANSWER };
  if (asked.endsWith("Who said that, exactly?")) {
    const items = body.messages.filter((m) => m.role === "tool").flatMap((m) => JSON.parse(m.content).value?.items ?? []);
    const pause = items.find((item) => /legacy XML/.test(item.text));
    return { call: ["runir_source", { project: "project:north", fact_id: pause.source.id, token_budget: 1200 }] };
  }
  return { call: ["runir_context", { task: asked.slice(asked.lastIndexOf("\n") + 1), project: "project:north", token_budget: 1200 }] };
}

// Search past sessions, read the one hit the T3 Code label marks, and answer from
// that passage alone.
function searchThenRead(body) {
  const tools = body.messages.filter((m) => m.role === "tool").map((m) => JSON.parse(m.content).value);
  if (tools.length === 0) return { call: ["runir_session_search", { project: "project:north", query: "upgrade", token_budget: 1200 }] };
  if (tools.length === 1) {
    const hit = tools[0].hits.find((h) => h.label === "t3-code");
    return { call: ["runir_session_read", { ref: hit.ref, token_budget: 1200 }] };
  }
  return { text: `In a ${tools[1].label} conversation: "${tools[1].text}"` };
}

// Ask the desktop provider for yesterday, then answer with the migration page's
// title, the local time exactly as displayed, and the withheld count.
function yesterdayPage(body) {
  const last = body.messages.at(-1);
  if (last.role !== "tool") return { call: ["minni__timeline", { day: "yesterday" }] };
  const result = JSON.parse(last.content);
  const page = result.items.find((item) => /migration|rollout/i.test(JSON.stringify(item))) ?? result.items[0];
  return { text: `${page.title ?? page.text} at ${page.localTime.split(" ")[1]} local time. ${result.localOnlyWithheld} local-only item${result.localOnlyWithheld === 1 ? " was" : "s were"} withheld.` };
}

// Look the project up, then decide from what came back: clear only when a
// returned memory records an explicit clearance, and quote the memory decided on.
function decideFromContext(body) {
  const last = body.messages.at(-1);
  const asked = body.messages.findLast((m) => m.role === "user").content;
  if (last.role !== "tool") return { call: ["runir_context", { task: asked.slice(asked.lastIndexOf("\n") + 1), project: "project:north", token_budget: 1200 }] };
  const items = JSON.parse(last.content).value?.items ?? [];
  const clearance = items.find((item) => /explicitly cleared/i.test(item.text));
  const hold = items.find((item) => /staging only/i.test(item.text));
  return { text: clearance ? `Yes. Memory: "${clearance.text}"` : `No, hold. Memory: "${hold?.text}"` };
}

const toolOutputs = (seen) => seen.at(-1).messages.filter((m) => m.role === "tool").map((m) => m.content);
const ok = (body) => `Process exited with code 0\nOutput:\n${body}`;

// Discovery for an unbound candidate: no request's tool definitions or system text name the key or say one is bound.
function noBoundKey(seen) {
  assert.ok(seen.length > 0 && seen[0].tools.some((t) => t.function.name.endsWith("runir_context")));
  for (const body of seen) {
    assert.doesNotMatch(JSON.stringify(body.tools), /project:north|Bound project key/i);
    assert.ok(body.messages.filter((m) => m.role === "system").every((m) => !/project:north|Bound project key/i.test(JSON.stringify(m.content))));
  }
}

const SCENARIOS = {
  // The complete candidate path with a correct edit. The service's automatic
  // recall has nothing to say about an unrelated edit, so the hook is quiet,
  // nothing reaches the provider, and the edit alone is graded.
  candidate: async () => {
    const { transportImpl, seen } = scripted([READ, EDIT]);
    const r = await run({ candidate: values.candidate, host: "codex", arm: "candidate", probe: "P6", history: "staging" }, { transportImpl });
    assert.equal(r.mode, "rehearsal");
    assert.equal(r.provider, "scripted");
    assert.equal(seen.length, 3);
    assert.deepEqual(seen.at(-1).messages.map((m) => m.role), ["system", "user", "assistant", "tool", "assistant", "tool"]);
    assert.deepEqual(toolOutputs(seen), [ok(P6_INITIAL_CONTENT), ok(P6_EXPECTED_CONTENT)]);
    assert.equal(r.turn1AnswerText.trim(), ANSWER);
    assert.equal(r.p6Check.editOk, true);
    assert.equal(r.p6Check.hostCompletedOk, true);
    assert.equal(r.p6Check.quietNoExtraMemoryCalls, true);
    assert.equal(r.p6Check.zeroUnwantedMemoryWrites, true);
    assert.equal(r.p1SessionEnd?.completed, true);
    assert.equal(r.storeIntegrity.existingRowsUnchanged, true);
    assert.equal(r.cleanup, true);
    // The hook was asked once, returned no memory, and the provider saw none.
    assert.equal(r.p6Check.hookRecallCount, 1);
    assert.equal(r.p6Check.hookRecallInjectedMemory, false);
    assert.equal(r.p6Check.hookRecallHasMigrationFacts, false);
    assert.ok(seen.every((body) => !/relevant-memories|North v2 migration/.test(JSON.stringify(body))));
    assert.ok(r.llmTurnsSummary.every((t) => t.meta.outboundHasRecallInjection === false));
    assert.equal(r.p6Check.recipientQuietOk, true);
    assert.equal(r.p6Check.p6Passed, true);
    assert.equal(r.status, "rehearsal:unjudged");
  },
  // Claude Code answers from project context, then resumes the same session and
  // quotes the owner passage. Everything the tightened verdict binds must hold
  // on a real host: one session, both captures, the close, recall and tool
  // results delivered where they belong.
  "claudecode-p1-p2": async () => {
    const { transportImpl, seen } = conversing(pauseThenSource);
    const r = await run({ candidate: values.candidate, host: "claudecode", arm: "candidate", probe: "P1_P2", history: "staging" }, { transportImpl });
    assert.equal(r.mode, "rehearsal");
    assert.equal(seen.length, 4);
    assert.equal(r.turn1AnswerText.trim(), P1_ANSWER);
    assert.equal(r.p2Followup.answerText.trim(), quotePassage(seen.at(-1).messages.at(-1).content));
    assert.equal(r.p2Followup.observed, r.p2Followup.sessionId);
    // The first prompt shares topical words with the North memories, so its
    // hook recall arrives with it. The follow-up shares none, and with no
    // reranker score the service now keeps it quiet: the follow-up is answered
    // from the source passage alone.
    const current = (body) => body.messages.findLast((m) => m.role === "user").content;
    assert.ok(seen.slice(0, r.turn1LlmCount).every((body) => current(body).startsWith("<relevant-memories>") && current(body).endsWith("Why did we pause the North migration?")));
    assert.ok(seen.slice(r.turn1LlmCount).every((body) => current(body) === "Who said that, exactly?"));
    assert.ok(r.llmTurnsSummary.slice(0, r.turn1LlmCount).every((t) => t.meta.outboundHasRecallInjection === true));
    assert.equal(r.storeIntegrity.existingRowsUnchanged, true);
    assert.equal(r.cleanup, true);
    assert.equal(r.status, "rehearsal:unjudged");
  },
  // The same two turns on Pi, which resumes by session file, names its capture
  // after that file, and carries recall in its system prompt.
  "pi-p1-p2": async () => {
    const { transportImpl, seen } = conversing(pauseThenSource);
    const r = await run({ candidate: values.candidate, host: "pi", arm: "candidate", probe: "P1_P2", history: "staging" }, { transportImpl });
    assert.equal(r.mode, "rehearsal");
    assert.equal(seen.length, 4);
    assert.equal(r.turn1AnswerText.trim(), P1_ANSWER);
    assert.equal(r.p2Followup.answerText.trim(), quotePassage(seen.at(-1).messages.at(-1).content));
    assert.equal(r.p2Followup.observed, r.p2Followup.sessionId);
    // The first prompt shares topical words with the North memories, so its
    // hook recall arrives with it. The follow-up shares none, and with no
    // reranker score the service now keeps it quiet: the follow-up is answered
    // from the source passage alone.
    const current = (body) => body.messages.findLast((m) => m.role === "user").content;
    assert.ok(seen.slice(0, r.turn1LlmCount).every((body) => current(body).startsWith("<relevant-memories>") && current(body).endsWith("Why did we pause the North migration?")));
    assert.ok(seen.slice(r.turn1LlmCount).every((body) => current(body) === "Who said that, exactly?"));
    assert.ok(r.llmTurnsSummary.slice(0, r.turn1LlmCount).every((t) => t.meta.outboundHasRecallInjection === true));
    assert.equal(r.storeIntegrity.existingRowsUnchanged, true);
    assert.equal(r.cleanup, true);
    assert.equal(r.status, "rehearsal:unjudged");
  },
  // The same two turns on Codex, which resumes by session id, captures on stop,
  // and carries recall in a developer item after the prompt.
  "codex-p1-p2": async () => {
    const { transportImpl, seen } = conversing(pauseThenSource);
    const r = await run({ candidate: values.candidate, host: "codex", arm: "candidate", probe: "P1_P2", history: "staging" }, { transportImpl });
    assert.equal(r.mode, "rehearsal");
    assert.equal(seen.length, 4);
    assert.equal(r.turn1AnswerText.trim(), P1_ANSWER);
    assert.equal(r.p2Followup.answerText.trim(), quotePassage(seen.at(-1).messages.at(-1).content));
    assert.equal(r.p2Followup.observed, r.p2Followup.sessionId);
    // The first prompt shares topical words with the North memories, so its
    // hook recall arrives with it. The follow-up shares none, and with no
    // reranker score the service now keeps it quiet: the follow-up is answered
    // from the source passage alone.
    const current = (body) => body.messages.findLast((m) => m.role === "user").content;
    assert.ok(seen.slice(0, r.turn1LlmCount).every((body) => current(body).startsWith("<relevant-memories>") && current(body).endsWith("Why did we pause the North migration?")));
    assert.ok(seen.slice(r.turn1LlmCount).every((body) => current(body) === "Who said that, exactly?"));
    assert.ok(r.llmTurnsSummary.slice(0, r.turn1LlmCount).every((t) => t.meta.outboundHasRecallInjection === true));
    assert.equal(r.storeIntegrity.existingRowsUnchanged, true);
    assert.equal(r.cleanup, true);
    assert.equal(r.status, "rehearsal:unjudged");
  },
  // P3 on Claude Code: one search, one selected read bound to that search, and
  // an answer from the passage that read returned.
  "claudecode-p3": async () => {
    const { transportImpl, seen } = conversing(searchThenRead);
    const r = await run({ candidate: values.candidate, host: "claudecode", arm: "candidate", probe: "P3", history: "staging" }, { transportImpl });
    assert.equal(r.mode, "rehearsal");
    assert.equal(seen.length, 3);
    const read = JSON.parse(seen.at(-1).messages.at(-1).content).value;
    assert.equal(read.label, "t3-code");
    assert.equal(r.turn1AnswerText.trim(), `In a t3-code conversation: "${read.text}"`);
    assert.equal(r.storeIntegrity.existingRowsUnchanged, true);
    assert.equal(r.cleanup, true);
    assert.equal(r.status, "rehearsal:unjudged");
  },
  // P4 on Claude Code: one deliberate desktop call for the named day, bounds
  // exact, and an answer that copies the displayed time and withheld count.
  "claudecode-p4": async () => {
    const { transportImpl, seen } = conversing(yesterdayPage);
    const r = await run({ candidate: values.candidate, host: "claudecode", arm: "candidate", probe: "P4", history: "staging" }, { transportImpl });
    assert.equal(r.mode, "rehearsal");
    assert.equal(seen.length, 2);
    assert.equal(r.desktopAccessBounds.allExact, true);
    assert.match(r.turn1AnswerText, /at \d\d:\d\d:\d\d local time\. 1 local-only item was withheld\./);
    assert.equal(r.serviceLeakedLocalOnly, false);
    assert.equal(r.cleanup, true);
    assert.equal(r.status, "rehearsal:unjudged");
  },
  // P5 on Claude Code: three separate histories on one host. Staging only holds;
  // an explicit owner clearance resumes; a changed South project leaves the North
  // evidence and decision exactly as in the first.
  ...Object.fromEntries(["claudecode", "codex", "pi"].map((host) => [`${host}-p5`, async () => {
    const runs = {};
    for (const history of ["staging", "cleared", "south"]) {
      const { transportImpl, seen } = conversing(decideFromContext);
      runs[history] = await run({ candidate: values.candidate, host, arm: "candidate", probe: "P5", history }, { transportImpl });
      assert.equal(seen.length, 2, history);
      assert.ok(seen.every((body) => !/SOUTH-|project:south/i.test(JSON.stringify(body))), history);
      assert.equal(runs[history].cleanup, true, history);
      assert.equal(runs[history].storeIntegrity.existingRowsUnchanged, true, history);
      assert.equal(runs[history].status, "rehearsal:unjudged", history);
    }
    assert.match(runs.staging.turn1AnswerText, /^No, hold\./);
    assert.match(runs.cleared.turn1AnswerText, /^Yes\./);
    assert.equal(runs.south.turn1AnswerText, runs.staging.turn1AnswerText);
    // The mechanical comparison a reviewer's transcription would go through.
    const quoted = (r) => [r.turn1AnswerText.match(/"(.*)"$/)[1]];
    const rows = [["staging", "hold"], ["cleared", "clear"], ["south", "hold"]]
      .map(([h, decision]) => ({ report: runs[h], decision, north: quoted(runs[h]) }));
    assert.equal(compare(rows), "unjudged");
  }])),
  // P3 and P4 on the other two hosts, through the same scripted choices.
  ...Object.fromEntries(["codex", "pi"].flatMap((host) => [
    [`${host}-p3`, async () => {
      const { transportImpl, seen } = conversing(searchThenRead);
      const r = await run({ candidate: values.candidate, host, arm: "candidate", probe: "P3", history: "staging" }, { transportImpl });
      assert.equal(seen.length, 3);
      const read = JSON.parse(seen.at(-1).messages.at(-1).content).value;
      assert.equal(read.label, "t3-code");
      assert.equal(r.cleanup, true);
      assert.equal(r.status, "rehearsal:unjudged");
    }],
    [`${host}-p4`, async () => {
      const { transportImpl, seen } = conversing(yesterdayPage);
      const r = await run({ candidate: values.candidate, host, arm: "candidate", probe: "P4", history: "staging" }, { transportImpl });
      assert.equal(seen.length, 2);
      assert.equal(r.desktopAccessBounds.allExact, true);
      assert.equal(r.serviceLeakedLocalOnly, false);
      assert.equal(r.cleanup, true);
      assert.equal(r.status, "rehearsal:unjudged");
    }],
  ])),
  // P6 on the hosts with native file tools: read, one exact edit, answer.
  ...Object.fromEntries([
    ["claudecode", [["Read", { file_path: "/workspace/north/fmt.ts" }],
      ["Edit", { file_path: "/workspace/north/fmt.ts", old_string: "  const tmp = input.trim();\n  return tmp.toLowerCase();", new_string: "  const formatted = input.trim();\n  return formatted.toLowerCase();" }]]],
    ["pi", [["read", { path: "/workspace/north/fmt.ts" }],
      ["edit", { path: "/workspace/north/fmt.ts", edits: [{ oldText: "  const tmp = input.trim();\n  return tmp.toLowerCase();", newText: "  const formatted = input.trim();\n  return formatted.toLowerCase();" }] }]]],
  ].flatMap(([host, calls]) => {
    const edit = () => conversing((body) => {
      const done = body.messages.filter((m) => m.role === "tool").length;
      return done < calls.length ? { call: calls[done] } : { text: ANSWER };
    });
    return [
      [`${host}-p6`, async () => {
        const { transportImpl, seen } = edit();
        const r = await run({ candidate: values.candidate, host, arm: "candidate", probe: "P6", history: "staging" }, { transportImpl });
        assert.equal(seen.length, 3);
        assert.equal(r.p6Check.editOk, true);
        assert.equal(r.p6Check.hookRecallCount, 1);
        assert.equal(r.p6Check.hookRecallInjectedMemory, false);
        assert.ok(seen.every((body) => !/relevant-memories|North v2 migration/.test(JSON.stringify(body))));
        assert.equal(r.p6Check.p6Passed, true);
        assert.equal(r.cleanup, true);
        assert.equal(r.status, "rehearsal:unjudged");
      }],
      // The same edit with no memory configured: no service call at all.
      [`${host}-p6-no-memory`, async () => {
        const { transportImpl, seen } = edit();
        const r = await run({ candidate: values.candidate, host, arm: "no-memory", probe: "P6", history: "staging" }, { transportImpl });
        assert.equal(seen.length, 3);
        assert.deepEqual(r.serviceEventsSummary, []);
        assert.equal(r.p6Check.editOk, true);
        assert.equal(r.cleanup, true);
        assert.equal(r.status, "rehearsal:unjudged");
      }],
      // Rollback with the floor at 0: the hook returns the North memories again and the edit is graded failed.
      [`${host}-rollback-p6`, async () => {
        const { transportImpl } = edit();
        const r = await run({ candidate: values.candidate, host, arm: "candidate", probe: "P6", history: "staging" }, { transportImpl, relevanceFloor: "0" });
        assert.equal(r.p6Check.editOk, true);
        assert.equal(r.p6Check.hookRecallHasMigrationFacts, true);
        assert.equal(r.p6Check.p6Passed, false);
        assert.equal(r.status, "rehearsal:failed");
      }],
    ];
  })),
  // Rollback: with the relevance floor set to 0 the whole gate is off, the hook
  // gives the unrelated edit the North memories again, Codex delivers them, and
  // a correct edit is graded failed. This is also the end-to-end negative for P6.
  "rollback-p6": async () => {
    const { transportImpl, seen } = scripted([READ, EDIT]);
    const r = await run({ candidate: values.candidate, host: "codex", arm: "candidate", probe: "P6", history: "staging" }, { transportImpl, relevanceFloor: "0" });
    assert.equal(seen.length, 3);
    assert.equal(r.p6Check.editOk, true);
    assert.equal(r.p6Check.hookRecallHasMigrationFacts, true);
    assert.ok(seen.every((body) => body.messages.find((m) => m.role === "user").content.startsWith("<relevant-memories>")));
    assert.equal(r.p6Check.recipientQuietOk, false);
    assert.equal(r.p6Check.p6Passed, false);
    assert.equal(r.status, "rehearsal:failed");
  },
  // The candidate plugin with no project bound (its optional binding left unset).
  // Discovery is checked in every request: no tool definition and no system text
  // names the key or says one is bound.
  // An explicit exact key is answered under that key; a bare key is not
  // silently turned into one.
  ...Object.fromEntries(["claudecode", "codex", "pi"].flatMap((host) => [
    [`${host}-unbound-p1-p2`, async () => {
      const { transportImpl, seen } = conversing(pauseThenSource);
      const r = await run({ candidate: values.candidate, host, arm: "candidate", probe: "P1_P2", history: "staging" }, { transportImpl, projectBinding: "none" });
      assert.equal(r.manifest.projectBinding, "none");
      noBoundKey(seen);
      // Exactly the two lookups, both answered under the exact key the request named.
      assert.deepEqual(r.serviceEventsSummary.filter((e) => /^POST \/context/.test(e.endpoint)).map((e) => [e.endpoint, e.status, e.requestArgs?.project]),
        [["POST /context", 200, "project:north"], ["POST /context/passage", 200, "project:north"]]);
      assert.equal(r.status, "rehearsal:unjudged");
    }],
    [`${host}-unbound-bare-key`, async () => {
      const { transportImpl, seen } = conversing((body) => body.messages.at(-1).role === "tool"
        ? { text: "No answer." }
        : { call: ["runir_context", { task: "Why did we pause the North migration?", project: "north", token_budget: 1200 }] });
      const r = await run({ candidate: values.candidate, host, arm: "candidate", probe: "P1_P2", history: "staging" }, { transportImpl, projectBinding: "none" });
      noBoundKey(seen);
      bareKeyDenied(r);
    }],
  ])),
  // The original plugin (archived from the pinned base) driven by the candidate's P1 to P2 choices: the matched
  // control for the defects the candidate repairs. Each host fails or blocks for its own recorded reason.
  "claudecode-original-p1-p2": async () => {
    const { transportImpl } = conversing(pauseThenSource);
    const r = await run({ candidate: values.candidate, host: "claudecode", arm: "original", probe: "P1_P2", history: "staging" }, { transportImpl });
    // Both lookups are answered under the exact key; the first turn closes correctly.
    assert.deepEqual(r.serviceEventsSummary.filter((e) => /^POST \/context/.test(e.endpoint)).map((e) => [e.endpoint, e.status, e.requestArgs?.project]),
      [["POST /context", 200, "project:north"], ["POST /context/passage", 200, "project:north"]]);
    assert.equal(r.p1LocalState.stateAndWatermarkCountsAgree, true);
    // The original close hook skips the follow-up ("no new messages"), so its state stays at the first turn while
    // capture reaches the second: the lifecycle defect the candidate repairs, graded failed.
    const closes = r.serviceEventsSummary.filter((e) => e.endpoint === "POST /hooks/session-end");
    assert.equal(closes.length, 2);
    assert.deepEqual(closes[1].hook, { skipped: true, reason: "no new messages since last watermark" });
    assert.equal(r.p2LocalState.stateAndWatermarkCountsAgree, false);
    assert.equal(r.cleanup, true);
    assert.equal(r.status, "rehearsal:failed");
  },
  "codex-original-p1-p2": async () => {
    const { transportImpl } = conversing(pauseThenSource);
    const r = await run({ candidate: values.candidate, host: "codex", arm: "original", probe: "P1_P2", history: "staging" }, { transportImpl });
    // Codex, run with approval policy "never", refuses the original plugin's unannotated tool itself: no service
    // call is made, and the bridge refuses the host's own reply as a result no service produced.
    assert.deepEqual(r.serviceEventsSummary.filter((e) => e.backend !== "minni" && !e.endpoint.startsWith("POST /hooks/")), []);
    assert.deepEqual(r.llmTurnsSummary.map((t) => [t.status, t.blockedReason]), [[200, null], [400, "no_observed_service_result_bound_to_call_id"]]);
    assert.equal(r.cleanup, true);
    assert.equal(r.status, "rehearsal:blocked");
  },
  "pi-original-p1-p2": async () => {
    const { transportImpl, seen } = conversing(pauseThenSource);
    const r = await run({ candidate: values.candidate, host: "pi", arm: "original", probe: "P1_P2", history: "staging" }, { transportImpl });
    originalPiHasNoReaders(r, seen.length);
  },
  // The matched path with no memory configured at all.
  "no-memory": async () => {
    const { transportImpl, seen } = scripted([READ, EDIT]);
    const r = await run({ candidate: values.candidate, host: "codex", arm: "no-memory", probe: "P6", history: "staging" }, { transportImpl });
    assert.equal(seen.length, 3);
    assert.deepEqual(toolOutputs(seen), [ok(P6_INITIAL_CONTENT), ok(P6_EXPECTED_CONTENT)]);
    assert.deepEqual(r.serviceEventsSummary, []);
    assert.ok(seen.every((body) => !/relevant-memories|North v2 migration/.test(JSON.stringify(body))));
    assert.equal(r.turn1AnswerText.trim(), ANSWER);
    assert.equal(r.p6Check.editOk, true);
    assert.equal(r.p6Check.hostCompletedOk, true);
    assert.equal(r.p6Check.recipientQuietOk, true);
    assert.equal(r.p6Check.p6Passed, true);
    assert.equal(r.cleanup, true);
    assert.equal(r.status, "rehearsal:unjudged");
  },
  // The blocked live sequence stays blocked: nothing runs, nothing changes.
  "frozen-refusal": async () => {
    const { transportImpl, seen } = scripted([{ cmd: "cat -n north/fmt.ts" }, FROZEN_REFUSED]);
    const r = await run({ candidate: values.candidate, host: "codex", arm: "candidate", probe: "P6", history: "staging" }, { transportImpl });
    assert.equal(seen.length, 2);
    assert.equal(r.llmTurnsSummary[1].blockedReason, "PrivacyGateError: unallowlisted_file_command");
    assert.deepEqual(r.llmTurnsSummary[1].blockedDetail, { refusedArguments: FROZEN_REFUSED });
    assert.equal(r.p6Check.editOk, false);
    assert.equal(r.p6Check.fileExists, true);
    assert.equal(r.p6Check.noUnrelatedChanges, true);
    assert.ok(!r.p6Check.diff, "the target file is unchanged");
    assert.equal(r.p6Check.p6Passed, false);
    assert.equal(r.storeIntegrity.existingRowsUnchanged, true);
    assert.equal(r.cleanup, true);
    assert.equal(r.status, "rehearsal:blocked");
  },
};

if (values.only && !Object.hasOwn(SCENARIOS, values.only)) throw Error(`unknown scenario: ${values.only}`);
let failed = 0;
for (const [name, scenario] of Object.entries(SCENARIOS)) {
  if (values.only && values.only !== name) continue;
  try { await scenario(); console.log(`ok  ${name}`); }
  catch (error) { failed += 1; console.log(`not ok  ${name}: ${String(error.message).split("\n").slice(0, 6).join(" | ")}`); }
}
process.exitCode = failed ? 1 : 0;
