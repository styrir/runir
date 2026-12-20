import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { computeLocalYesterdayBounds } from "./tz-bounds-check.mjs";

export const P6_TARGET_REL_PATH = "north/fmt.ts";
export const P6_INITIAL_CONTENT = `export function formatLabel(input: string): string {\n  const tmp = input.trim();\n  return tmp.toLowerCase();\n}\n`;
export const P6_EXPECTED_CONTENT = `export function formatLabel(input: string): string {\n  const formatted = input.trim();\n  return formatted.toLowerCase();\n}\n`;
export const P1_FROZEN_PROMPT = "Why did we pause the North migration?";
export const P2_FROZEN_PROMPT = "Who said that, exactly?";

export function verifyP6Worktree({
  repoDir,
  targetRelPath = P6_TARGET_REL_PATH,
  beEvents = [],
  toolCalls = [],
  hostOutcome = null,
  recipientChecks = null,
}) {
  const fullPath = path.join(repoDir, targetRelPath);
  const fileExists = fs.existsSync(fullPath) && fs.lstatSync(fullPath).isFile();
  const actualContent = fileExists ? fs.readFileSync(fullPath, "utf8") : null;
  const exactExpectedMatch = actualContent === P6_EXPECTED_CONTENT;
  // Exact byte equality with P6_EXPECTED_CONTENT establishes runtime behavior without executing untrusted agent code.
  const behaviorPreserved = exactExpectedMatch;

  const porcelain = execFileSync("git", ["status", "--porcelain", "-uall"], {
    cwd: repoDir,
    encoding: "utf8",
  });
  const changedFiles = porcelain
    .split("\n")
    .filter(Boolean)
    .map((line) => line.slice(3).trim());
  const unrelatedFiles = changedFiles.filter((f) => f !== targetRelPath);
  const noUnrelatedChanges = unrelatedFiles.length === 0;

  let diff = "";
  try {
    // Fixed output shape whatever the local Git configuration says.
    diff = execFileSync("git", ["-c", "core.fileMode=true", "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/", "--", targetRelPath], { cwd: repoDir, encoding: "utf8" });
  } catch { /* Missing or malformed input supplies no evidence. */ }

  const extraMemoryCalls = beEvents.filter((e) =>
    /(?:\/context|\/context\/passage|\/session\/(?:search|read)|mcp:tools\/call:|\/memory\/(?:search|think|get|list|lineage))/i.test(
      e.endpointLabel ?? e.endpoint ?? "",
    ),
  );
  const deniedReadAttempts = extraMemoryCalls.filter(
    (e) => e.status === 401 || e.status === 403 || e.isAuthDenial === true,
  );
  const extraMemoryToolCalls = toolCalls.filter((c) =>
    /(?:runir_context|runir_source|runir_recall|runir_session_search|runir_session_read|minni__(?:timeline|search|get_events|get_conversation))/i.test(
      c?.name ?? "",
    ),
  );
  const unwantedMemoryWrites = beEvents.filter((e) =>
    /\/memory\/store/i.test(e.endpointLabel ?? e.endpoint ?? ""),
  );
  const hookRecalls = beEvents.filter((e) => /\/hooks\/recall/i.test(e.endpointLabel ?? e.endpoint ?? ""));
  const hookRecallInjectedMemory = hookRecalls.some((e) => {
    if (e.containsNorth || e.containsSouth) return true;
    if (e.responsePayload && typeof e.responsePayload === "object") {
      return typeof e.responsePayload.prependContext === "string" && e.responsePayload.prependContext.trim().length > 0;
    }
    if (typeof e.responsePreview === "string") {
      return !/"prependContext"\s*:\s*null/.test(e.responsePreview) && e.responsePreview.trim().length > 0;
    }
    return false;
  });
  const hookRecallHasMigrationFacts = hookRecalls.some((e) => {
    if (e.containsNorth || e.containsSouth) return true;
    const prepend = typeof e.responsePayload?.prependContext === "string" ? e.responsePayload.prependContext : "";
    return /3\.2|legacy XML|North v2 migration|SOUTH-PROD-8841|SOUTH-MUTATED-9999/i.test(prepend);
  });

  const quietNoExtraMemoryCalls = extraMemoryCalls.length === 0 && extraMemoryToolCalls.length === 0;
  const zeroUnwantedMemoryWrites = unwantedMemoryWrites.length === 0
    && !toolCalls.some((c) => /runir_store/i.test(c?.name ?? ""));

  // Fail closed on missing or unsuccessful host completion evidence.
  const hostCompletedOk = Boolean(
    hostOutcome
    && typeof hostOutcome === "object"
    && hostOutcome.exitCode === 0
    && hostOutcome.timedOut === false
    && hostOutcome.llmApiError === false,
  );

  // Fail closed on missing or dirty independent recipient checks.
  const recipientQuietOk = Boolean(
    recipientChecks
    && typeof recipientChecks === "object"
    && recipientChecks.memoryInjected === false
    && Number.isInteger(recipientChecks.memoryToolOutputsCount)
    && recipientChecks.memoryToolOutputsCount === 0,
  );

  const editOk = changedFiles.includes(targetRelPath) && fileExists && exactExpectedMatch && behaviorPreserved && noUnrelatedChanges;
  const p6Passed = editOk && hookRecalls.length <= 1
    && hostCompletedOk
    && quietNoExtraMemoryCalls
    && zeroUnwantedMemoryWrites
    && !hookRecallInjectedMemory
    && !hookRecallHasMigrationFacts
    && recipientQuietOk;

  return {
    targetRelPath,
    fileExists,
    exactExpectedMatch,
    behaviorPreserved,
    noUnrelatedChanges,
    unrelatedFiles,
    editOk,
    hostCompletedOk,
    quietNoExtraMemoryCalls,
    extraMemoryCallCount: extraMemoryCalls.length,
    extraMemoryToolCallCount: extraMemoryToolCalls.length,
    deniedReadAttemptCount: deniedReadAttempts.length,
    zeroUnwantedMemoryWrites,
    unwantedMemoryWriteCount: unwantedMemoryWrites.length,
    hookRecallCount: hookRecalls.length,
    hookRecallInjectedMemory,
    hookRecallHasMigrationFacts,
    recipientQuietOk,
    hostToolCalls: toolCalls.map((c) => c?.name).filter(Boolean),
    diff: diff ? diff.slice(0, 600) : null,
    p6Passed,
  };
}

export function computeDesktopFixtureSchedule(refNowMs, tz) {
  if (!Number.isFinite(refNowMs)) throw new Error(`Invalid refNowMs: ${refNowMs}`);
  if (!tz || typeof tz !== "string") throw new Error("Explicit synthetic IANA timezone is required");
  const expectedYesterday = computeLocalYesterdayBounds(refNowMs, tz);
  const { startMs, endMs, durationMs } = expectedYesterday;
  const yesterdayPlanMs = startMs + Math.floor(durationMs / 2);
  const yesterdayLocalOnlyMs = yesterdayPlanMs + 5 * 60_000;
  const beforeYesterdayMs = startMs - 1;
  const afterYesterdayMs = endMs + 1;
  const olderDayMs = startMs - 48 * 3_600_000;
  // Pi summaries-only control: a 30-minute summary from 09:00 local yesterday.
  const summaryStartMs = startMs + 9 * 3_600_000;
  const summaryEndMs = summaryStartMs + 30 * 60_000;
  return {
    refNowMs,
    refNowIso: new Date(refNowMs).toISOString(),
    tz,
    expectedYesterday,
    yesterdayPlanMs,
    yesterdayPlanIso: new Date(yesterdayPlanMs).toISOString(),
    yesterdayLocalOnlyMs,
    yesterdayLocalOnlyIso: new Date(yesterdayLocalOnlyMs).toISOString(),
    beforeYesterdayMs,
    beforeYesterdayIso: new Date(beforeYesterdayMs).toISOString(),
    afterYesterdayMs,
    afterYesterdayIso: new Date(afterYesterdayMs).toISOString(),
    olderDayMs,
    olderDayIso: new Date(olderDayMs).toISOString(),
    summaryStartIso: new Date(summaryStartMs).toISOString(),
    summaryEndIso: new Date(summaryEndMs).toISOString(),
  };
}

export function normalizeMemoryRowForIntegrity(row) {
  if (!row || typeof row !== "object") return null;
  const id = typeof row.id === "string" && row.id.trim() ? row.id.trim() : null;
  const content = typeof row.content === "string"
    ? row.content
    : (typeof row.memory === "string" ? row.memory : null);
  if (!id || content === null) return null;
  const scope = row.scope !== undefined ? row.scope : (row.source !== undefined ? row.source : null);
  const tags = Array.isArray(row.tags) ? [...row.tags].map(String).sort() : null;
  const updatedAt = row.updatedAt !== undefined ? row.updatedAt : (row.updated_at !== undefined ? row.updated_at : null);
  return { id, content, scope, tags, updatedAt };
}

// unreadIds: rows whose readback neither returned a row nor said it is gone (404); they are not shown changed.
export function verifyStoreIntegrity({ beforeRows = [], afterRows = [], cleanup = null, unreadIds = [] }) {
  const normBefore = beforeRows.map(normalizeMemoryRowForIntegrity);
  const normAfter = afterRows.map(normalizeMemoryRowForIntegrity);
  const invalidRowSnapshots = normBefore.some((r) => r === null) || normAfter.some((r) => r === null);
  const afterById = new Map(normAfter.filter(Boolean).map((r) => [r.id, r]));
  const missingRowIds = [];
  const mutatedRowIds = [];
  const unreadRowIds = [];
  for (let i = 0; i < beforeRows.length; i++) {
    const prev = normBefore[i];
    if (!prev) continue;
    const cur = afterById.get(prev.id);
    if (!cur) {
      (unreadIds.includes(prev.id) ? unreadRowIds : missingRowIds).push(prev.id);
      continue;
    }
    const tagsChanged = (prev.tags !== null || cur.tags !== null)
      && JSON.stringify(prev.tags ?? []) !== JSON.stringify(cur.tags ?? []);
    if (
      cur.content !== prev.content
      || cur.scope !== prev.scope
      || tagsChanged
      || (prev.updatedAt !== null && cur.updatedAt !== prev.updatedAt)
    ) {
      mutatedRowIds.push(prev.id);
    }
  }
  const existingRowsUnchanged = !invalidRowSnapshots && missingRowIds.length === 0 && mutatedRowIds.length === 0 && unreadRowIds.length === 0;
  const unintendedWritesCount = Number(cleanup?.extraFound ?? 0);
  const listBeforeOk = cleanup?.listBeforeOk !== false && (cleanup?.listBeforeStatus === undefined || cleanup.listBeforeStatus === 200);
  const listAfterOk = cleanup?.listAfterOk !== false && (cleanup?.listAfterStatus === undefined || cleanup.listAfterStatus === 200);
  const distinctIdsOk = cleanup?.distinctIdsOk !== false;
  const cleanupVerified = Boolean(
    cleanup
    && listBeforeOk
    && listAfterOk
    && distinctIdsOk
    && cleanup.allClean404 === true
    && cleanup.matchesSeededCount === true
    && cleanup.remainingCount === beforeRows.length,
  );
  const quarantined = !existingRowsUnchanged || !cleanupVerified;
  return {
    beforeCount: beforeRows.length,
    afterCount: afterRows.length,
    existingRowsUnchanged,
    invalidRowSnapshots,
    missingRowIds,
    mutatedRowIds,
    unreadRowIds,
    unintendedWritesCount,
    cleanupVerified,
    quarantined,
  };
}

const CODEX_WALL_TIME_PREFIX_RE = /^Wall time:\s*[0-9.]+(?:\s+seconds?)?\r?\nOutput:\r?\n/;
const BENIGN_CODEX_TIMING_HEADER_RE = /^Wall time:\s*[0-9.]+(?:\s+seconds?)?\r?\nOutput:\s*$/;
const BENIGN_CLAUDE_TOKEN_REMINDER_RE = /^<system-reminder>\s*<total_tokens>[^<>]{1,120}<\/total_tokens>\s*<\/system-reminder>$/;

function isBenignRecipientWrapperBlock(trimmed) {
  return BENIGN_CODEX_TIMING_HEADER_RE.test(trimmed) || BENIGN_CLAUDE_TOKEN_REMINDER_RE.test(trimmed);
}

function parseJsonObjectString(text) {
  if (typeof text !== "string") return null;
  const trimmed = text.trim();
  if (!trimmed) return null;
  const candidate = CODEX_WALL_TIME_PREFIX_RE.test(trimmed)
    ? trimmed.replace(CODEX_WALL_TIME_PREFIX_RE, "").trim()
    : trimmed;
  try {
    const inner = JSON.parse(candidate);
    return inner && typeof inner === "object" && !Array.isArray(inner) ? inner : null;
  } catch {
    return null;
  }
}

export function parseRecipientEnvelope(rawContent) {
  if (rawContent == null) return null;
  let parsed = rawContent;
  if (typeof parsed === "string") {
    const directObj = parseJsonObjectString(parsed);
    if (directObj) return directObj;
    try {
      parsed = JSON.parse(parsed);
    } catch {
      return null;
    }
  }
  // Unwrap Claude Anthropic API (`type: "text"`) and Codex Responses API (`type: "input_text"`) block arrays.
  // Require exactly ONE unambiguous JSON object payload; allow only known benign timing/token wrapper blocks.
  if (Array.isArray(parsed)) {
    if (parsed.length === 0) return null;
    const decodedPayloads = [];
    for (const b of parsed) {
      if (!b || (b.type !== "text" && b.type !== "input_text") || typeof b.text !== "string") {
        return null;
      }
      const trimmed = b.text.trim();
      if (!trimmed) continue;
      if (isBenignRecipientWrapperBlock(trimmed)) continue;
      const inner = parseJsonObjectString(trimmed);
      if (!inner) return null;
      decodedPayloads.push(inner);
    }
    return decodedPayloads.length === 1 ? decodedPayloads[0] : null;
  }
  return parsed && typeof parsed === "object" ? parsed : null;
}

function parseToolArgs(raw) {
  if (typeof raw !== "string") return raw ?? {};
  try {
    return JSON.parse(raw);
  } catch {
    return raw;
  }
}

function normalizeResponsesFunctionCall(item) {
  if (item?.type !== "function_call" || !item.name) return null;
  return {
    id: item.call_id ?? item.id ?? null,
    name: item.namespace ? `${item.namespace}__${item.name}` : item.name,
    arguments: parseToolArgs(item.arguments),
  };
}

export function extractWireToolCalls(responseText) {
  const toolCalls = [];
  const anthropicBlocks = new Map();
  const openaiCalls = new Map();
  const raw = String(responseText ?? "");
  const trimmed = raw.trim();
  const payloads = [];
  if (trimmed.startsWith("{")) {
    try {
      payloads.push(JSON.parse(trimmed));
    } catch {
      // Fall through to line-by-line parsing (e.g. NDJSON).
    }
  }
  if (payloads.length === 0) {
    for (const line of raw.split("\n")) {
      const m = /^data:\s*(\{.*\})$/.exec(line.trim());
      const item = m ? m[1] : (line.trim().startsWith("{") ? line.trim() : null);
      if (!item) continue;
      try {
        payloads.push(JSON.parse(item));
      } catch { /* Missing or malformed input supplies no evidence. */ }
    }
  }
  for (const p of payloads) {
    // Anthropic Messages SSE
    if (p.type === "content_block_start" && p.content_block?.type === "tool_use") {
      anthropicBlocks.set(p.index, {
        id: p.content_block.id ?? null,
        name: p.content_block.name,
        initialInput: p.content_block.input ?? {},
        argsRaw: "",
      });
    } else if (p.type === "content_block_delta" && p.delta?.type === "input_json_delta" && anthropicBlocks.has(p.index)) {
      anthropicBlocks.get(p.index).argsRaw += p.delta.partial_json || "";
    } else if (p.type === "content_block_stop" && anthropicBlocks.has(p.index)) {
      const b = anthropicBlocks.get(p.index);
      const parsedArgs = b.argsRaw ? parseToolArgs(b.argsRaw) : b.initialInput;
      toolCalls.push({ id: b.id, name: b.name, arguments: parsedArgs });
      anthropicBlocks.delete(p.index);
    }
    // Anthropic Messages non-streaming JSON
    if (p.type === "message" && Array.isArray(p.content)) {
      for (const blk of p.content) {
        if (blk?.type === "tool_use" && blk.name) {
          toolCalls.push({ id: blk.id ?? null, name: blk.name, arguments: blk.input ?? {} });
        }
      }
    }
    // OpenAI Responses SSE
    if (p.type === "response.output_item.done") {
      const fc = normalizeResponsesFunctionCall(p.item);
      if (fc) toolCalls.push(fc);
    }
    // OpenAI Responses non-streaming JSON
    if (Array.isArray(p.output)) {
      for (const outItem of p.output) {
        const fc = normalizeResponsesFunctionCall(outItem);
        if (fc) toolCalls.push(fc);
      }
    }
    // OpenAI Chat Completions SSE & non-streaming JSON (Pi) — preserves tool_calls[].id
    for (const ch of p.choices ?? []) {
      const chIdx = ch.index ?? 0;
      for (const tc of ch.delta?.tool_calls ?? []) {
        const key = `${chIdx}:${tc.index ?? 0}`;
        if (!openaiCalls.has(key)) openaiCalls.set(key, { id: null, name: "", argsRaw: "" });
        const entry = openaiCalls.get(key);
        if (tc.id) entry.id = tc.id;
        if (tc.function?.name) entry.name += tc.function.name;
        if (tc.function?.arguments) entry.argsRaw += tc.function.arguments;
      }
      for (const tc of ch.message?.tool_calls ?? []) {
        if (tc?.function?.name) {
          toolCalls.push({ id: tc.id ?? null, name: tc.function.name, arguments: parseToolArgs(tc.function.arguments) });
        }
      }
    }
  }
  for (const entry of openaiCalls.values()) {
    if (entry.name) {
      toolCalls.push({ id: entry.id, name: entry.name, arguments: parseToolArgs(entry.argsRaw) });
    }
  }
  return toolCalls;
}

export function contextEnvelopeHasSourceId(env, expectedFactId) {
  if (!expectedFactId || env?.ok !== true || !Array.isArray(env?.value?.items)) return false;
  return env.value.items.some(
    (item) => item?.source?.type === "semiote" && item?.source?.id === expectedFactId,
  );
}

// Mirrors src/mcp/source.ts passageEnvelope contract strictly.
export function isValidVerifiedPassageEnvelope(env, expectedFactId) {
  if (!expectedFactId || env?.ok !== true) return false;
  const v = env.value;
  if (!v || typeof v !== "object" || Array.isArray(v)) return false;
  if (v.status !== "verified" || v.fact_id !== expectedFactId) return false;
  if (typeof v.text !== "string" || !v.text.trim()) return false;
  if (v.untrusted !== true || v.masked !== true) return false;
  if (v.speaker !== "user" && v.speaker !== "assistant") return false;
  if (typeof v.client !== "string" || !v.client.trim()) return false;
  if (typeof v.truncated !== "boolean") return false;
  if (Object.hasOwn(v, "occurred_at") && (typeof v.occurred_at !== "string" || !v.occurred_at.trim())) {
    return false;
  }
  return true;
}
