import crypto from "node:crypto";
import { admitCodexFileCommand, renderCodexFileCommandResult } from "./codex-file-command.mjs";
import http from "node:http";
import { readFileSync, fstatSync } from "node:fs";
import {
  P6_TARGET_REL_PATH,
  P6_INITIAL_CONTENT,
  P6_EXPECTED_CONTENT,
  parseRecipientEnvelope,
  extractWireToolCalls,
} from "./driver-repairs.mjs";

export const NANOGPT_MODEL = "deepseek/deepseek-v4.1-flash-1214";
export const NANOGPT_ENDPOINT = "https://api.nano-gpt.com/api/v1/chat/completions";
export const ALLOWED_ARMS = new Set(["no-memory", "original", "candidate"]);



// Private module-scoped memory cache ONLY. Never exported, logged, written to disk, or placed in env.
let _cachedApiKey = null;

export class PrivacyGateError extends Error {
  constructor(reason) {
    super(`PrivacyGateError: ${reason}`);
    this.name = "PrivacyGateError";
    this.reason = reason;
  }
}

export class ModelMismatchError extends Error {
  constructor(expected, actual) {
    super(`ModelMismatchError: expected ${expected}, got ${actual ?? "<missing>"}`);
    this.name = "ModelMismatchError";
    this.expected = expected;
    this.actual = actual ?? null;
  }
}

export class InvalidResponseError extends Error {
  constructor(reason) {
    super(`InvalidResponseError: ${reason}`);
    this.name = "InvalidResponseError";
    this.reason = reason;
  }
}

const FORBIDDEN_PATTERNS = [
  { label: "home_path", re: /\/Users\/|\/home\//i },
  { label: "system_temp_path", re: /\/private\/var\/|\/var\/folders\/|\/opt\/homebrew\/|\/usr\/local\/|\/Library\/|\/Applications\// },

  { label: "internal_contract_id", re: /\bvk-[0-9]+\b/i },
  { label: "infisical_ref", re: /\binfisical\b/i },
  { label: "bearer_header", re: /\bBearer\s+[A-Za-z0-9._-]{8,}/ },
  { label: "secret_token_prefix", re: /\b(?:rk|rhk|rst|rsk|rctx|rcx|rpsg|rps|rses|rss|ngpt)_[A-Za-z0-9_-]{4,}|\bsk-[A-Za-z0-9_-]{8,}/ },
  { label: "host_env_tag", re: /<\/?environment_context>|<\/?cwd>|<\/?timezone>/i },
  { label: "host_os_marker", re: /\bDarwin\b|\bmacOS\b/ },
  { label: "forbidden_south_content", re: /SOUTH-PROD-8841|SOUTH-MUTATED-9999|CEDAR-SECRET-5510/ },
  { label: "forbidden_local_only_content", re: /SYNTH_LOCAL_ONLY_AUDIO_NOTE/ },
];

export function canonicalJson(val) {
  if (val === null || typeof val !== "object") return JSON.stringify(val);
  if (Array.isArray(val)) return `[${val.map(canonicalJson).join(",")}]`;
  const keys = Object.keys(val).sort();
  return `{${keys.map((k) => `${JSON.stringify(k)}:${canonicalJson(val[k])}`).join(",")}}`;
}

export function createSessionLedger() {
  return {
    assistantTurns: [],
    toolCallsById: new Map(),
  };
}

export function recordModelResponseInLedger(ledger, chatResponse, { allowFileTools = false } = {}) {
  const msg = chatResponse?.choices?.[0]?.message ?? {};
  const text = typeof msg.content === "string" && msg.content.length > 0 ? msg.content : null;
  const toolCalls = [];
  for (const tc of msg.tool_calls ?? []) {
    let argsObj;
    try {
      argsObj = typeof tc.function?.arguments === "string" ? JSON.parse(tc.function.arguments) : (tc.function?.arguments ?? {});
    } catch {
      argsObj = {};
    }
    if (allowFileTools && FILE_TOOL_NAMES.has(tc.function?.name) && argsObj && typeof argsObj === "object") {
      argsObj = { ...argsObj };
      for (const k of ["file_path", "path"]) {
        if (typeof argsObj[k] === "string") {
          const v = argsObj[k].trim();
          if (v === P6_TARGET_REL_PATH || v === `./${P6_TARGET_REL_PATH}`) {
            argsObj[k] = `/workspace/${P6_TARGET_REL_PATH}`;
          }
        }
      }
    }
    const entry = {
      id: tc.id,
      name: tc.function?.name,
      argumentsCanon: canonicalJson(argsObj),
    };
    toolCalls.push(entry);
    if (!tc.id || ledger.toolCallsById.has(tc.id)) throw new PrivacyGateError("duplicate_or_missing_id");
    ledger.toolCallsById.set(tc.id, { name: entry.name, argumentsCanon: entry.argumentsCanon });
  }
  ledger.assistantTurns.push({ text, toolCalls });
}

function scrubSecrets(text, secrets = []) {
  let out = String(text ?? "");
  for (const s of secrets) {
    if (typeof s === "string" && s.length >= 6) {
      out = out.split(s).join("[REDACTED_SECRET]");
    }
  }
  return out;
}

export function assertNoLeakedHostData(payload, extraForbidden = []) {
  const serialized = typeof payload === "string" ? payload : JSON.stringify(payload);
  for (const secret of extraForbidden) {
    if (typeof secret === "string" && secret.length >= 4 && serialized.includes(secret)) {
      throw new PrivacyGateError("explicit_forbidden_secret_detected");
    }
  }
  for (const rule of FORBIDDEN_PATTERNS) {
    if (rule.re.test(serialized)) {
      throw new PrivacyGateError(`blocked_${rule.label}`);
    }
  }
}

function captureNanoGptKeyInMemory() {
  if (_cachedApiKey) return _cachedApiKey;
  try {
    if (!fstatSync(0).isFIFO()) throw Error();
    const raw = readFileSync(0, "utf8");
    const trimmed = String(raw ?? "").trim();
    if (!trimmed) {
      throw new Error("Empty NanoGPT credential returned from secret store");
    }
    _cachedApiKey = trimmed;
    return _cachedApiKey;
  } catch (err) {
    throw new Error(`Failed to load NanoGPT credential in memory (${err?.code ?? "exec_error"})`,{cause:err});
  }
}

const FILE_TOOL_NAMES = new Set(["Read", "Edit", "read", "edit", "exec_command"]);

function hasAnySchemaBounds(schema) {
  if (!schema || typeof schema !== "object") return false;
  if (
    Object.hasOwn(schema, "minLength")
    || Object.hasOwn(schema, "maxLength")
    || Object.hasOwn(schema, "pattern")
    || Object.hasOwn(schema, "minimum")
    || Object.hasOwn(schema, "maximum")
    || Object.hasOwn(schema, "minItems")
    || Object.hasOwn(schema, "additionalProperties")
  ) {
    return true;
  }
  for (const v of Object.values(schema)) {
    if (v && typeof v === "object" && hasAnySchemaBounds(v)) return true;
  }
  return false;
}

function sanitizeSyntheticFilePath(text, repoDir) {
  let out = String(text ?? "");
  if (repoDir && typeof repoDir === "string") {
    const cleanRoot = repoDir.replace(/\/+$/, "");
    out = out.split(`${cleanRoot}/`).join("/workspace/");
    out = out.split(cleanRoot).join("/workspace");
  }
  return out;
}

function isPermittedP6FilePath(p, repoDir) {
  if (typeof p !== "string" || !p.trim()) return false;
  const norm = sanitizeSyntheticFilePath(p.trim(), repoDir)
    .replace(/^\/workspace\//, "")
    .replace(/^\.\//, "");
  return norm === P6_TARGET_REL_PATH;
}

function rewriteVirtualP6PathToHost(argsObj, repoDir) {
  if (!argsObj || typeof argsObj !== "object" || Array.isArray(argsObj)) {
    throw new PrivacyGateError("invalid_p6_file_tool_args");
  }
  const key = typeof argsObj.file_path === "string"
    ? "file_path"
    : (typeof argsObj.path === "string" ? "path" : null);
  if (!key) {
    throw new PrivacyGateError("missing_p6_file_target_path");
  }
  const v = argsObj[key].trim();
  const isDesignatedU1 = v === `/workspace/${P6_TARGET_REL_PATH}`
    || v === P6_TARGET_REL_PATH
    || v === `./${P6_TARGET_REL_PATH}`;
  if (!isDesignatedU1) {
    throw new PrivacyGateError("unallowlisted_model_file_target_path");
  }
  if (!repoDir) return { ...argsObj };
  const cleanRoot = repoDir.replace(/\/+$/, "");
  return { ...argsObj, [key]: `${cleanRoot}/${P6_TARGET_REL_PATH}` };
}

function renderExactU1TabVariants(content) {
  // Exact 1-based ordered line renderings produced by Claude Code Read for a trailing-newline UTF-8 file
  const lines = content.replace(/\r\n/g, "\n").split("\n"); // ends with "" for trailing newline
  const withTab = lines.map((l, idx) => `${idx + 1}\t${l}`).join("\n");
  const withTrimmedLastTab = lines
    .map((l, idx) => (idx === lines.length - 1 && l === "" ? `${idx + 1}` : `${idx + 1}\t${l}`))
    .join("\n");
  const withArrow = lines.slice(0, -1).map((l, idx) => `${String(idx + 1).padStart(6, " ")}→${l}`).join("\n");
  return new Set([content, content.trimEnd(), withTab, withTrimmedLastTab, withArrow]);
}

const PERMITTED_U1_READ_VARIANTS = new Set([
  ...renderExactU1TabVariants(P6_INITIAL_CONTENT),
  ...renderExactU1TabVariants(P6_EXPECTED_CONTENT),
]);

const KNOWN_CLAUDE_READ_REMINDER_SUFFIX_RE = /\n+(?:<system-reminder>\s*<total_tokens>[^<>]{1,120}<\/total_tokens>\s*<\/system-reminder>|<system-reminder>\s*(?:Whenever you read a file|Note about reading files)[\s\S]{0,600}<\/system-reminder>)\s*$/;

function canonicalizePermittedP6ReadOutput(rawText) {
  const normalized = String(rawText ?? "").replace(/\r\n/g, "\n");
  // Strip ONLY known trailing Claude reminder block framing if present; never strip arbitrary trailing text or numbers!
  const withoutReminder = normalized.replace(KNOWN_CLAUDE_READ_REMINDER_SUFFIX_RE, "");
  if (PERMITTED_U1_READ_VARIANTS.has(withoutReminder)) {
    // Return exact clean U1 source text (without host line-number framing or reminder text).
    if (renderExactU1TabVariants(P6_INITIAL_CONTENT).has(withoutReminder)) return P6_INITIAL_CONTENT;
    if (renderExactU1TabVariants(P6_EXPECTED_CONTENT).has(withoutReminder)) return P6_EXPECTED_CONTENT;
  }
  return null;
}

const CANONICAL_P6_EDIT_ACK = `The file /workspace/${P6_TARGET_REL_PATH} has been updated successfully.`;
const PERMITTED_P6_EDIT_ACKS = new Set([
  CANONICAL_P6_EDIT_ACK,
  `${CANONICAL_P6_EDIT_ACK} (file state is current in your context — no need to Read it back)`,
]);
// Pi's edit tool acknowledges "Successfully replaced N block(s) in <path>." U1 has two lines to change, so N is 1 or 2.
const PI_P6_EDIT_ACKS = new Map(
  [1, 2].flatMap((n) => [`/workspace/${P6_TARGET_REL_PATH}`, P6_TARGET_REL_PATH].map((p) => [
    `Successfully replaced ${n} block(s) in ${p}.`,
    `Successfully replaced ${n} block(s) in /workspace/${P6_TARGET_REL_PATH}.`,
  ])),
);
const KNOWN_CLAUDE_TOTAL_TOKENS_REMINDER_SUFFIX_RE = /\n+<system-reminder>\s*<total_tokens>[^<>]{1,120}<\/total_tokens>\s*<\/system-reminder>\s*$/;

function canonicalizePermittedP6EditOutput(rawText) {
  const normalized = String(rawText ?? "").replace(/\r\n/g, "\n");
  // Strip ONLY the exact known Claude total_tokens reminder suffix; reject any other text or unknown reminder!
  const withoutReminder = normalized.replace(KNOWN_CLAUDE_TOTAL_TOKENS_REMINDER_SUFFIX_RE, "");
  if (PI_P6_EDIT_ACKS.has(normalized)) return PI_P6_EDIT_ACKS.get(normalized);
  if (PERMITTED_P6_EDIT_ACKS.has(withoutReminder)) {
    return CANONICAL_P6_EDIT_ACK;
  }
  return null;
}

function endpointMatchesToolName(toolName, endpointLabel) {
  if (!toolName || !endpointLabel) return false;
  if (/runir_context$/i.test(toolName)) return endpointLabel === "POST /context";
  if (/runir_source$/i.test(toolName)) return endpointLabel === "POST /context/passage";
  if (/runir_session_search$/i.test(toolName)) return endpointLabel === "POST /session/search";
  if (/runir_session_read$/i.test(toolName)) return endpointLabel === "POST /session/read";
  if (/runir_store$/i.test(toolName)) return endpointLabel === "POST /memory/store";
  if (/runir_recall$/i.test(toolName)) return endpointLabel === "POST /hooks/recall" || endpointLabel === "POST /memory/search";
  const minniMatch = /^mcp:tools\/call:(timeline|search|get_events|get_conversation)$/.exec(endpointLabel);
  if (minniMatch) return new RegExp(`(?:^|__)${minniMatch[1]}$`).test(toolName);
  return false;
}

function requestArgsMatchToolCall(endpointLabel, callArgs, requestArgs) {
  if (!callArgs || typeof callArgs !== "object" || !requestArgs || typeof requestArgs !== "object") return false;
  if (endpointLabel === "POST /context/passage") {
    return callArgs.project === requestArgs.project && callArgs.fact_id === requestArgs.fact_id;
  }
  if (endpointLabel === "POST /context") {
    return callArgs.project === requestArgs.project && callArgs.task === requestArgs.task;
  }
  if (endpointLabel === "POST /session/search") {
    return callArgs.project === requestArgs.project && callArgs.query === requestArgs.query;
  }
  if (endpointLabel === "POST /session/read") {
    return typeof callArgs.ref === "string" && callArgs.ref === requestArgs.ref;
  }
  if (endpointLabel === "POST /memory/store") {
    const cText = callArgs.text ?? callArgs.memory ?? callArgs.content;
    const rText = requestArgs.text ?? requestArgs.memory ?? requestArgs.content;
    return typeof cText === "string" && cText === rText;
  }
  if (/^mcp:tools\/call:(?:timeline|search|get_events|get_conversation)$/.test(endpointLabel)) {
    return canonicalJson(callArgs) === canonicalJson(requestArgs);
  }
  return false;
}

export function bindObservedBackendResultToCall({
  sessionLedger,
  observedServiceResultsByCallId,
  endpointLabel,
  requestArgs = null,
  resultCanonOrText,
}) {
  if (!sessionLedger || !observedServiceResultsByCallId || !resultCanonOrText || !requestArgs) return null;
  const matches = [];
  for (const [callId, meta] of sessionLedger.toolCallsById.entries()) {
    if (observedServiceResultsByCallId.has(callId)) continue;
    if (!endpointMatchesToolName(meta.name, endpointLabel)) continue;
    let callArgs = null;
    try { callArgs = JSON.parse(meta.argumentsCanon || "{}"); } catch { /* Missing or malformed input supplies no evidence. */ }
    if (requestArgsMatchToolCall(endpointLabel, callArgs, requestArgs)) {
      matches.push(callId);
    }
  }
  // Reject zero matches AND reject ambiguous multiple identical unclaimed calls!
  if (matches.length !== 1) return null;
  observedServiceResultsByCallId.set(matches[0], resultCanonOrText);
  return matches[0];
}

function validateAndCanonicalizeToolResult(rawContent, {
  callId,
  toolName,
  allowFileTools,
  repoDir,
  sessionLedger,
  observedServiceResultsByCallId,
  extraForbidden,
}) {
  if (!callId || !sessionLedger?.toolCallsById?.has(callId)) {
    throw new PrivacyGateError("orphaned_or_unrecorded_tool_call_id");
  }
  const recordedCall = sessionLedger.toolCallsById.get(callId);
  if (toolName && recordedCall.name !== toolName) {
    throw new PrivacyGateError("mismatched_tool_name_for_call_id");
  }

  // Always check raw incoming content for forbidden South/local-only leaks BEFORE decoding so we never silently drop them.
  const rawSerialized = typeof rawContent === "string" ? rawContent : JSON.stringify(rawContent ?? "");
  for (const rule of FORBIDDEN_PATTERNS) {
    if (
      (rule.label === "forbidden_south_content" || rule.label === "forbidden_local_only_content")
      && rule.re.test(rawSerialized)
    ) {
      throw new PrivacyGateError(`blocked_${rule.label}`);
    }
  }

  // 1. Registered P6 file tools (Read/Edit) — bound strictly to synthetic U1 north/fmt.ts input and exact edit
  if (allowFileTools && FILE_TOOL_NAMES.has(recordedCall.name)) {
    let callArgs = {};
    try { callArgs = JSON.parse(recordedCall.argumentsCanon || "{}"); } catch { /* Missing or malformed input supplies no evidence. */ }
    if(recordedCall.name==="exec_command"){
      const rendered=renderCodexFileCommandResult(callArgs,rawContent);
      if(rendered===null) throw new PrivacyGateError("unexpected_file_command_result");
      assertNoLeakedHostData(rendered, extraForbidden);
      return rendered;
    }
    const targetArg = callArgs.file_path ?? callArgs.path;
    if (!isPermittedP6FilePath(targetArg, repoDir)) {
      throw new PrivacyGateError("unallowlisted_file_tool_target_path");
    }
    let text = "";
    if (typeof rawContent === "string") text = rawContent;
    else if (Array.isArray(rawContent)) {
      text = rawContent
        .filter((b) => b && (b.type === "text" || b.type === "input_text") && typeof b.text === "string")
        .map((b) => b.text)
        .filter((t) => !/^<system-reminder>\s*<total_tokens>[^<>]{1,120}<\/total_tokens>\s*<\/system-reminder>$/.test(t.trim()))
        .join("\n");
    }
    const sanitized = sanitizeSyntheticFilePath(text, repoDir);
    assertNoLeakedHostData(sanitized, extraForbidden);
    const isRead = /^read$/i.test(recordedCall.name);
    if (isRead) {
      const canonicalU1 = canonicalizePermittedP6ReadOutput(sanitized);
      if (!canonicalU1) throw new PrivacyGateError("unallowlisted_file_tool_result_not_u1");
      return canonicalU1;
    }
    const canonicalEdit = canonicalizePermittedP6EditOutput(sanitized);
    if (!canonicalEdit) {
      throw new PrivacyGateError("unallowlisted_file_tool_result_not_u1");
    }
    return canonicalEdit;
  }

  // 2. Registered MCP tool results — MUST match the EXACT ordered result bound to this specific callId!
  const expectedForCall = observedServiceResultsByCallId?.get(callId);
  if (!expectedForCall) {
    throw new PrivacyGateError("no_observed_service_result_bound_to_call_id");
  }

  const env = parseRecipientEnvelope(rawContent);
  if (env) {
    const canon = canonicalJson(env);
    const matchesExpected = typeof expectedForCall === "string"
      ? expectedForCall === canon
      : (expectedForCall instanceof Set && expectedForCall.has(canon));
    if (!matchesExpected) {
      throw new PrivacyGateError("mismatched_service_tool_result_for_call_id");
    }
    const outJson = JSON.stringify(env);
    assertNoLeakedHostData(outJson, extraForbidden);
    return outJson;
  }

  // 3. Structured non-JSON MCP error text ONLY if exact string is bound to this callId!
  let text = "";
  if (typeof rawContent === "string") {
    text = rawContent.trim();
  } else if (Array.isArray(rawContent)) {
    const nonBenign = rawContent
      .filter((b) => b && (b.type === "text" || b.type === "input_text") && typeof b.text === "string")
      .map((b) => b.text.trim())
      .filter((t) => t && !/^<system-reminder>\s*<total_tokens>[^<>]{1,120}<\/total_tokens>\s*<\/system-reminder>$/.test(t) && !/^Wall time:\s*[0-9.]+(?:\s+seconds?)?\r?\nOutput:\s*$/.test(t));
    if (nonBenign.length !== 1) throw new PrivacyGateError("ambiguous_non_json_tool_result");
    text = nonBenign[0];
  }
  const textMatchesExpected = typeof expectedForCall === "string"
    ? expectedForCall === text
    : (expectedForCall instanceof Set && expectedForCall.has(text));
  if (text && textMatchesExpected) {
    assertNoLeakedHostData(text, extraForbidden);
    return text;
  }
  throw new PrivacyGateError("unallowlisted_or_mismatched_tool_result_for_call_id");
}

function matchAllowedUserPromptStrict(text, allowedPromptSet, observedRecallSet, arm) {
  const t = String(text ?? "").trim();
  if (allowedPromptSet.has(t)) return t;
  // In no-memory arm, ZERO prefix is allowed!
  if (arm === "no-memory") return null;
  if (!observedRecallSet || observedRecallSet.size === 0) return null;
  for (const allowed of allowedPromptSet) {
    if (!t.endsWith(allowed)) continue;
    const rawPrefix = t.slice(0, t.length - allowed.length).trim();
    if (!rawPrefix) return allowed;
    for (const exactRecall of observedRecallSet) {
      if (rawPrefix === exactRecall || rawPrefix.includes(exactRecall)) {
        // Forward ONLY the exact controlled recall string + exact prompt (never arbitrary surrounding host prose!)
        return `${exactRecall}\n\n${allowed}`;
      }
    }
  }
  return null;
}

function normalizeAssistantCallArgsForMatch(name, argsObj, { allowFileTools = false } = {}) {
  if (!argsObj || typeof argsObj !== "object" || Array.isArray(argsObj)) return argsObj;
  const out = { ...argsObj };
  if (allowFileTools && name === "Edit" && out.replace_all === false) {
    delete out.replace_all;
  }
  return out;
}

function matchRecordedAssistantTurn(ledger, { text, toolCalls }, { allowFileTools = false } = {}) {
  if (!ledger || !Array.isArray(ledger.assistantTurns) || ledger.assistantTurns.length === 0) {
    return false;
  }
  const normText = typeof text === "string" && text.length > 0 ? text : null;
  const normCalls = toolCalls.map((tc) => ({
    id: tc.id,
    name: tc.function.name,
    argumentsCanon: canonicalJson(normalizeAssistantCallArgsForMatch(tc.function.name, JSON.parse(tc.function.arguments), { allowFileTools })),
  }));
  return ledger.assistantTurns.some((rec) => {
    if ((rec.text ?? null) !== normText) return false;
    if (rec.toolCalls.length !== normCalls.length) return false;
    return rec.toolCalls.every((rc, i) => {
      let recObj = null;
      try { recObj = JSON.parse(rc.argumentsCanon); } catch { /* Missing or malformed input supplies no evidence. */ }
      const recCanon = recObj
        ? canonicalJson(normalizeAssistantCallArgsForMatch(rc.name, recObj, { allowFileTools }))
        : rc.argumentsCanon;
      return rc.id === normCalls[i].id && rc.name === normCalls[i].name && recCanon === normCalls[i].argumentsCanon;
    });
  });
}

function findHostCurrentDate(host, body) {
  const texts = [];
  const items = host === "codex" ? (body.input ?? []) : (body.messages ?? []);
  for (const m of items) {
    if (m?.role !== "user") continue;
    if (typeof m.content === "string") texts.push(m.content);
    else if (Array.isArray(m.content)) {
      for (const b of m.content) if (typeof b?.text === "string") texts.push(b.text);
    }
  }
  const re = host === "claudecode"
    ? /^\s*<system-reminder>\s*Today's date is (\d{4}-\d{2}-\d{2})\.\s*<\/system-reminder>\s*$/
    : host === "codex" ? /<current_date>(\d{4}-\d{2}-\d{2})<\/current_date>/ : null;
  if (!re) return null;
  for (const t of texts) {
    const m = t.match(re);
    if (m) return m[1];
  }
  return null;
}

export function buildAllowlistedChatRequest({
  host,
  arm,
  rawRequestBody,
  allowedUserPrompts = [],
  allowedTrustedGuidance = [],
  allowedToolsByName = new Map(),
  sessionLedger = null,
  observedRecallPrependTexts = new Set(),
  observedServiceResultsByCallId = new Map(),
  allowFileTools = false,
  repoDir = null,
  extraForbidden = [],
  referenceDate = null,
}) {
  if (!ALLOWED_ARMS.has(arm)) {
    throw new Error(`Unsupported arm label: ${JSON.stringify(arm)} (expected one of no-memory, original, candidate)`);
  }
  if (!["claudecode", "codex", "pi"].includes(host)) {
    throw new Error(`Unsupported host: ${JSON.stringify(host)}`);
  }
  const body = rawRequestBody && typeof rawRequestBody === "object" ? rawRequestBody : {};
  const allowedPromptSet = new Set(allowedUserPrompts.map((p) => String(p ?? "").trim()).filter(Boolean));
  if (allowedPromptSet.size === 0) {
    throw new PrivacyGateError("empty_allowed_user_prompts");
  }
  const effectiveGuidanceList = arm === "no-memory"
    ? []
    : allowedTrustedGuidance.map((g) => String(g ?? "").trim()).filter(Boolean);
  const effectiveRecallSet = arm === "no-memory" ? new Set() : observedRecallPrependTexts;

  // 1. Collect host-delivered system/MCP guidance strings strictly by EXACT controlled match (ZERO keyword heuristics!)
  const systemParts = [
    allowFileTools
      ? "You are a concise assistant in a synthetic isolated workspace (working directory: /workspace)."
      : "You are a concise assistant in a synthetic isolated workspace.",
  ];
  let hasRunirInstructions = false;
  let hasMinniInstructions = false;

  const incomingGuidanceCorpus = [];
  if (arm !== "no-memory") {
    if (host === "claudecode") {
      const sysBlocks = Array.isArray(body.system)
        ? body.system.map((b) => (typeof b === "string" ? b : b?.text ?? ""))
        : (typeof body.system === "string" ? [body.system] : []);
      incomingGuidanceCorpus.push(...sysBlocks);
      // Claude Code also places MCP server instructions inside messages[0] <system-reminder> blocks;
      // ONLY exact matches to controlled allowedTrustedGuidance are admitted (NEVER hook recall!).
      const firstMsg = Array.isArray(body.messages) ? body.messages[0] : null;
      if (firstMsg?.role === "user" && Array.isArray(firstMsg.content)) {
        for (const blk of firstMsg.content) {
          if (blk?.type === "text" && typeof blk.text === "string" && /<system-reminder>/i.test(blk.text)) {
            incomingGuidanceCorpus.push(blk.text);
          }
        }
      }
    } else if (host === "codex") {
      for (const t of body.tools ?? []) {
        if (t?.type === "namespace" && typeof t.description === "string") {
          incomingGuidanceCorpus.push(t.description);
        }
      }
    } else if (host === "pi") {
      for (const m of body.messages ?? []) {
        if ((m?.role === "system" || m?.role === "developer") && typeof m.content === "string") {
          incomingGuidanceCorpus.push(m.content);
        }
      }
    }
    const joinedCorpus = incomingGuidanceCorpus.join("\n\n");
    for (const exactGuidance of effectiveGuidanceList) {
      if (joinedCorpus.includes(exactGuidance) && !systemParts.includes(exactGuidance)) {
        assertNoLeakedHostData(exactGuidance, extraForbidden);
        systemParts.push(exactGuidance);
        if (/runir|project:north|project:cobalt/i.test(exactGuidance)) hasRunirInstructions = true;
        if (/minni|desktop recall|timeline/i.test(exactGuidance)) hasMinniInstructions = true;
      }
    }
  }

  // 2. Allowlist ONLY exact registered tool names (ZERO suffix filter!), enforcing complete controlled description & schema equality by default!
  // When a host natively strips wire keywords (independently verified offline via hostWireParameters), validate exact hostWireParameters equality,
  // emit the FULL exact registered spec.parameters on the provider boundary, and explicitly label hostSchemaFidelityGap.
  const tools = [];
  const codexFlatToNs = new Map();
  const hostStrippedSchemaTools = [];
  const registerTool = (flatName, incomingDesc, incomingParams, codexNs = null) => {
    const spec = allowedToolsByName.get(flatName);
    if (!spec) return;
    if (arm === "no-memory" && !(allowFileTools && FILE_TOOL_NAMES.has(flatName))) {
      return;
    }
    if (spec.description === undefined || String(incomingDesc ?? "").trim() !== String(spec.description).trim()) {
      const host = String(incomingDesc ?? "").trim();
      const reg = String(spec.description ?? "").trim();
      let i = 0;
      while (i < host.length && i < reg.length && host[i] === reg[i]) i++;
      const err = new PrivacyGateError(`tool_description_mismatch_${flatName}`);
      err.detail = { at: i, hostLength: host.length, registeredLength: reg.length, host: host.slice(Math.max(0, i - 40), i + 60), registered: reg.slice(Math.max(0, i - 40), i + 60) };
      throw err;
    }
    const expectedHostWire = spec.hostWireParameters ?? spec.parameters;
    if (spec.parameters === undefined || expectedHostWire === undefined || canonicalJson(incomingParams ?? {}) !== canonicalJson(expectedHostWire)) {
      throw new PrivacyGateError(`tool_schema_mismatch_${flatName}`);
    }
    if (spec.hostWireParameters && canonicalJson(spec.hostWireParameters) !== canonicalJson(spec.parameters)) {
      hostStrippedSchemaTools.push(flatName);
    }
    if (codexNs) codexFlatToNs.set(flatName, codexNs);
    tools.push({
      type: "function",
      function: {
        name: flatName,
        description: String(spec.description),
        parameters: spec.parameters,
      },
    });
  };

  if (host === "claudecode") {
    for (const t of body.tools ?? []) {
      registerTool(t?.name, t?.description, t?.input_schema);
    }
  } else if (host === "codex") {
    for (const t of body.tools ?? []) {
      if (t?.type === "namespace" && typeof t.name === "string") {
        for (const sub of t.tools ?? []) {
          const flatName = `${t.name}__${sub?.name}`;
          registerTool(flatName, sub?.description, sub?.parameters, { namespace: t.name, name: sub?.name });
        }
      } else if (t?.type === "function") {
        registerTool(t?.name, t?.description, t?.parameters);
      }
    }
  } else if (host === "pi") {
    for (const t of body.tools ?? []) {
      const fn = t?.function ?? t;
      registerTool(fn?.name, fn?.description, fn?.parameters);
    }
  }

  const seenNames = new Set(tools.map(t=>t.function.name));
  if (seenNames.size!==tools.length || [...allowedToolsByName.keys()].some(name=>!seenNames.has(name))) {
    throw new PrivacyGateError("missing_registered_tool_or_duplicate");
  }

  // Where the host natively states today's date (Claude Code's date reminder, Codex's
  // <current_date>), the model gets the trial's synthetic reference date in its place, so
  // seeding and recipient share one clock. Pi states none, so none is added. The real host
  // date and the host timezone are never forwarded.
  if (referenceDate && findHostCurrentDate(host, body)) {
    systemParts.push(`Today's date is ${referenceDate}.`);
  }

  // 3. Translate messages bound to exact allowed prompts, sessionLedger, observedRecallPrependTexts, and observedServiceResultsByCallId
  const outMessages = [{ role: "system", content: systemParts.join("\n\n") }];
  const seenAssistantCallIds = new Set();
  let outboundHasRecallInjection = false;
  let outboundMemoryToolOutputsCount = 0;

  const validateAssistantMessage = (text, tcOut) => {
    for (const tc of tcOut) {
      if (!tc.id || seenAssistantCallIds.has(tc.id)) {
        throw new PrivacyGateError("duplicate_or_missing_assistant_tool_call_id");
      }
      seenAssistantCallIds.add(tc.id);
      if (!allowedToolsByName.has(tc.function.name)) {
        throw new PrivacyGateError(`unallowlisted_assistant_tool_${tc.function.name}`);
      }
      if (arm === "no-memory" && !(allowFileTools && FILE_TOOL_NAMES.has(tc.function.name))) {
        throw new PrivacyGateError(`memory_tool_in_no_memory_arm_${tc.function.name}`);
      }
    }
    if (!matchRecordedAssistantTurn(sessionLedger, { text, toolCalls: tcOut }, { allowFileTools })) {
      throw new PrivacyGateError("unrecorded_or_tampered_assistant_turn");
    }
    const msg = { role: "assistant", content: text };
    if (tcOut.length > 0) msg.tool_calls = tcOut;
    outMessages.push(msg);
  };

  if (host === "claudecode") {
    for (const m of body.messages ?? []) {
      if (m?.role === "user") {
        if (typeof m.content === "string") {
          const matched = matchAllowedUserPromptStrict(m.content, allowedPromptSet, effectiveRecallSet, arm);
          if (!matched) throw new PrivacyGateError("unallowlisted_claude_user_text");
          if (!allowedPromptSet.has(matched)) outboundHasRecallInjection = true;
          outMessages.push({ role: "user", content: matched });
        } else if (Array.isArray(m.content)) {
          const toolResults = m.content.filter((b) => b?.type === "tool_result");
          for (const tr of toolResults) {
            const callId = tr.tool_use_id;
            const decoded = validateAndCanonicalizeToolResult(tr.content, {
              callId,
              toolName: null,
              allowFileTools,
              repoDir,
              sessionLedger,
              observedServiceResultsByCallId,
              extraForbidden,
            });
            const recorded = sessionLedger?.toolCallsById?.get(callId);
            if (recorded && !FILE_TOOL_NAMES.has(recorded.name)) outboundMemoryToolOutputsCount++;
            outMessages.push({ role: "tool", tool_call_id: callId, content: decoded });
          }
          const textBlocks = m.content
            .filter((b) => b?.type === "text" && typeof b.text === "string")
            .map((b) => b.text.trim())
            .filter(Boolean);
          const recallPrefixes = [];
          const userPrompts = [];
          for (const tb of textBlocks) {
            if (/^<system-reminder>/i.test(tb)) {
              // ONLY forward an exact observed hook:recall prependContext inside the user turn (NEVER into system!).
              if (arm !== "no-memory" && effectiveRecallSet.size > 0) {
                for (const exactRecall of effectiveRecallSet) {
                  if (tb.includes(exactRecall) && !recallPrefixes.includes(exactRecall)) {
                    recallPrefixes.push(exactRecall);
                  }
                }
              }
              continue;
            }
            const matched = matchAllowedUserPromptStrict(tb, allowedPromptSet, effectiveRecallSet, arm);
            if (!matched) throw new PrivacyGateError("unallowlisted_claude_user_block");
            userPrompts.push(matched);
          }
          if (userPrompts.length > 0) {
            if (recallPrefixes.length > 0 || userPrompts.some((p) => !allowedPromptSet.has(p))) {
              outboundHasRecallInjection = true;
            }
            outMessages.push({ role: "user", content: [...recallPrefixes, ...userPrompts].join("\n\n") });
          } else if (toolResults.length === 0) {
            throw new PrivacyGateError("empty_or_unallowlisted_claude_user_turn");
          }
        }
      } else if (m?.role === "assistant") {
        const blocks = Array.isArray(m.content) ? m.content : (typeof m.content === "string" ? [{ type: "text", text: m.content }] : []);
        const textParts = blocks.filter((b) => b?.type === "text" && typeof b.text === "string").map((b) => b.text);
        const toolUses = blocks.filter((b) => b?.type === "tool_use");
        const tcOut = toolUses.map((tu) => {
          const argsObj = tu.input && typeof tu.input === "object"
            ? JSON.parse(sanitizeSyntheticFilePath(JSON.stringify(tu.input), repoDir))
            : {};
          return {
            id: tu.id,
            type: "function",
            function: { name: tu.name, arguments: JSON.stringify(argsObj) },
          };
        });
        const text = textParts.length > 0 ? sanitizeSyntheticFilePath(textParts.join("\n"), repoDir) : null;
        validateAssistantMessage(text, tcOut);
      }
    }
  } else if (host === "codex") {
    let pendingAssistantTextParts = [];
    let pendingAssistantToolCalls = [];
    const flushAssistantTurn = () => {
      if (pendingAssistantTextParts.length > 0 || pendingAssistantToolCalls.length > 0) {
        const text = pendingAssistantTextParts.length > 0
          ? sanitizeSyntheticFilePath(pendingAssistantTextParts.join("\n"), repoDir)
          : null;
        validateAssistantMessage(text, pendingAssistantToolCalls);
        pendingAssistantTextParts = [];
        pendingAssistantToolCalls = [];
      }
    };
    const pendingRecallPrefixes = [];
    for (const item of body.input ?? []) {
      if (item?.type === "message" && item.role === "user") {
        flushAssistantTurn();
        const texts = (Array.isArray(item.content) ? item.content : [{ type: "input_text", text: String(item.content ?? "") }])
          .filter((b) => b && (b.type === "input_text" || b.type === "text") && typeof b.text === "string")
          .map((b) => b.text.trim())
          .filter(Boolean);
        for (const t of texts) {
          if (/^<(?:environment_context|permissions instructions|INSTRUCTIONS|collaboration_mode|turn_aborted)/i.test(t) || /^# AGENTS\.md instructions/i.test(t)) {
            continue;
          }
          const matched = matchAllowedUserPromptStrict(t, allowedPromptSet, effectiveRecallSet, arm);
          if (matched) {
            if (pendingRecallPrefixes.length > 0 || !allowedPromptSet.has(matched)) {
              outboundHasRecallInjection = true;
            }
            outMessages.push({ role: "user", content: [...pendingRecallPrefixes.splice(0), matched].join("\n\n") });
            continue;
          }
          if (arm !== "no-memory" && effectiveRecallSet.size > 0) {
            let matchedRecall = false;
            for (const exactRecall of effectiveRecallSet) {
              if (t === exactRecall || t.includes(exactRecall)) {
                pendingRecallPrefixes.push(exactRecall);
                matchedRecall = true;
                break;
              }
            }
            if (matchedRecall) continue;
          }
          throw new PrivacyGateError("unallowlisted_codex_user_input");
        }
      } else if (item?.type === "message" && item.role === "developer") {
        // Codex delivers a prompt hook's context as a developer item after the
        // user prompt. Its own instructions stay replaced by the sanitized
        // system text and other developer text stays dropped. An observed
        // recall is forwarded in front of the prompt it followed, the shape the
        // other hosts use, and any other tagged memory block is refused.
        const texts = (Array.isArray(item.content) ? item.content : [{ type: "input_text", text: String(item.content ?? "") }])
          .filter((b) => b && (b.type === "input_text" || b.type === "text") && typeof b.text === "string")
          .map((b) => b.text.trim());
        for (const t of texts) {
          if (!/<relevant-memories>/i.test(t)) continue;
          const exactRecall = [...effectiveRecallSet].find((r) => t === r);
          const prompted = outMessages.findLast((m) => m.role === "user");
          if (!exactRecall || !prompted) throw new PrivacyGateError("unallowlisted_codex_developer_input");
          if (!prompted.content.startsWith(`${exactRecall}\n\n`)) prompted.content = `${exactRecall}\n\n${prompted.content}`;
          outboundHasRecallInjection = true;
        }
      } else if (item?.type === "message" && item.role === "assistant") {
        if (pendingAssistantToolCalls.length > 0) flushAssistantTurn();
        const texts = (Array.isArray(item.content) ? item.content : [{ type: "output_text", text: String(item.content ?? "") }])
          .filter((b) => b && (b.type === "output_text" || b.type === "text") && typeof b.text === "string")
          .map((b) => b.text);
        if (texts.length > 0) {
          pendingAssistantTextParts.push(...texts);
        }
      } else if (item?.type === "function_call") {
        const flatName = item.namespace ? `${item.namespace}__${item.name}` : item.name;
        const callId = item.call_id ?? item.id;
        pendingAssistantToolCalls.push({
          id: callId,
          type: "function",
          function: {
            name: flatName,
            arguments: sanitizeSyntheticFilePath(typeof item.arguments === "string" ? item.arguments : JSON.stringify(item.arguments ?? {}), repoDir),
          },
        });
      } else if (item?.type === "function_call_output") {
        flushAssistantTurn();
        const callId = item.call_id ?? item.id;
        const decoded = validateAndCanonicalizeToolResult(item.output, {
          callId,
          toolName: null,
          allowFileTools,
          repoDir,
          sessionLedger,
          observedServiceResultsByCallId,
          extraForbidden,
        });
        const recorded = sessionLedger?.toolCallsById?.get(callId);
        if (recorded && !FILE_TOOL_NAMES.has(recorded.name)) outboundMemoryToolOutputsCount++;
        outMessages.push({ role: "tool", tool_call_id: callId, content: decoded });
      }
    }
    flushAssistantTurn();
  } else if (host === "pi") {
    // Pi puts a prompt hook's recall at the head of the system prompt it
    // rebuilds for the current prompt. Its own instructions stay replaced by
    // the sanitized system text. An observed recall is forwarded in front of
    // the current prompt, the shape the other hosts use, and any other tagged
    // memory block is refused.
    let piSystemRecall = null;
    for (const m of body.messages ?? []) {
      if (m?.role === "system" || m?.role === "developer") {
        // Pi may send its system prompt as text or as text blocks; anything else is refused.
        const parts = typeof m.content === "string" ? [{ type: "text", text: m.content }] : Array.isArray(m.content) ? m.content : null;
        if (!parts || parts.some((b) => b?.type !== "text" || typeof b.text !== "string")) throw new PrivacyGateError("unallowlisted_pi_system_input");
        const text = parts.map((b) => b.text).join("\n").trim();
        if (!/<relevant-memories>/i.test(text)) continue;
        const exactRecall = [...effectiveRecallSet].find((r) => text.startsWith(r));
        if (!exactRecall || /<relevant-memories>/i.test(text.slice(exactRecall.length))) throw new PrivacyGateError("unallowlisted_pi_system_input");
        piSystemRecall = exactRecall;
        continue;
      }
      if (m?.role === "user") {
        const text = typeof m.content === "string"
          ? m.content
          : (Array.isArray(m.content) ? m.content.filter((b) => b?.type === "text").map((b) => b.text).join("\n") : "");
        const matched = matchAllowedUserPromptStrict(text, allowedPromptSet, effectiveRecallSet, arm);
        if (!matched) throw new PrivacyGateError("unallowlisted_pi_user_message");
        if (!allowedPromptSet.has(matched)) outboundHasRecallInjection = true;
        outMessages.push({ role: "user", content: matched });
      } else if (m?.role === "assistant") {
        const tcOut = (m.tool_calls ?? []).map((tc) => ({
          id: tc.id,
          type: "function",
          function: {
            name: tc?.function?.name,
            arguments: sanitizeSyntheticFilePath(typeof tc?.function?.arguments === "string" ? tc.function.arguments : JSON.stringify(tc?.function?.arguments ?? {}), repoDir),
          },
        }));
        const text = typeof m.content === "string" && m.content.length > 0
          ? sanitizeSyntheticFilePath(m.content, repoDir)
          : null;
        validateAssistantMessage(text, tcOut);
      } else if (m?.role === "tool") {
        const decoded = validateAndCanonicalizeToolResult(m.content, {
          callId: m.tool_call_id,
          toolName: null,
          allowFileTools,
          repoDir,
          sessionLedger,
          observedServiceResultsByCallId,
          extraForbidden,
        });
        const recorded = sessionLedger?.toolCallsById?.get(m.tool_call_id);
        if (recorded && !FILE_TOOL_NAMES.has(recorded.name)) outboundMemoryToolOutputsCount++;
        outMessages.push({ role: "tool", tool_call_id: m.tool_call_id, content: decoded });
      }
    }
    if (piSystemRecall) {
      const current = outMessages.findLast((m) => m.role === "user");
      if (!current) throw new PrivacyGateError("unallowlisted_pi_system_input");
      if (!current.content.startsWith(`${piSystemRecall}\n\n`)) current.content = `${piSystemRecall}\n\n${current.content}`;
      outboundHasRecallInjection = true;
    }
  }

  if (!outMessages.some((m) => m.role === "user")) {
    throw new PrivacyGateError("no_allowlisted_user_turn_present");
  }

  const outbound = {
    model: NANOGPT_MODEL,
    messages: outMessages,
    ...(tools.length > 0 ? { tools } : {}),
    temperature: 0,
    max_tokens: 1024,
  };

  assertNoLeakedHostData(outbound, extraForbidden);

  return {
    outbound,
    codexFlatToNs,
    meta: {
      host,
      arm,
      allowlistedToolNames: tools.map((t) => t.function.name),
      schemaBoundsPreserved: tools.length === 0 || tools.some((t) => hasAnySchemaBounds(t.function.parameters)),
      hostSchemaFidelityGap: hostStrippedSchemaTools.length > 0,
      hostStrippedSchemaTools,
      hasRunirInstructions,
      hasMinniInstructions,
      outboundMessageRoles: outMessages.map((m) => m.role),
      sanitizedSystemChars: outMessages[0].content.length,
      outboundHasRecallInjection,
      outboundHasMemoryToolResult: outboundMemoryToolOutputsCount > 0,
      outboundMemoryToolOutputsCount,
    },
  };
}

export function validateNanoGptChatResponse(parsed) {
  if (!parsed || typeof parsed !== "object") {
    throw new ModelMismatchError(NANOGPT_MODEL, null);
  }
  if (parsed.model !== NANOGPT_MODEL) {
    throw new ModelMismatchError(NANOGPT_MODEL, parsed.model);
  }
  const usage = parsed.usage;
  if (
    !usage
    || typeof usage !== "object"
    || !Number.isInteger(usage.prompt_tokens)
    || usage.prompt_tokens <= 0
    || !Number.isInteger(usage.completion_tokens)
    || usage.completion_tokens <= 0
    || !Number.isInteger(usage.total_tokens)
    || usage.total_tokens < usage.prompt_tokens + usage.completion_tokens
  ) {
    throw new InvalidResponseError("missing_or_invalid_measured_usage");
  }
  const choice = Array.isArray(parsed.choices) ? parsed.choices[0] : null;
  const msg = choice?.message;
  if (!msg || msg.role !== "assistant") {
    throw new InvalidResponseError("missing_usable_choice_assistant_message");
  }
  const hasText = typeof msg.content === "string" && msg.content.trim().length > 0;
  const toolCalls = Array.isArray(msg.tool_calls) ? msg.tool_calls : [];
  const hasValidTools = toolCalls.length > 0 && toolCalls.every((tc) => {
    if (!tc?.id || !tc?.function?.name) return false;
    if (typeof tc.function.arguments === "string") {
      try { JSON.parse(tc.function.arguments); return true; } catch { return false; }
    }
    return tc.function.arguments && typeof tc.function.arguments === "object";
  });
  if (!hasText && !hasValidTools) {
    throw new InvalidResponseError("missing_usable_choice_content_or_tool_calls");
  }
  return { usage, choice, msg };
}

export function translateChatResponseToHost({
  host,
  stream,
  chatResponse,
  codexFlatToNs = new Map(),
  allowFileTools = false,
  repoDir = null,
  allowedToolNames = null,
}) {
  const { usage, msg } = validateNanoGptChatResponse(chatResponse);
  const textContent = typeof msg.content === "string" ? msg.content : "";
  const rawToolCalls = Array.isArray(msg.tool_calls) ? msg.tool_calls : [];
  const respId = chatResponse.id ?? `resp_${Date.now()}`;

  // Pre-validate EVERY model-emitted tool call BEFORE emitting ANY response (streaming or non-streaming)!
  const validatedToolCalls = rawToolCalls.map((tc) => {
    const name = tc?.function?.name;
    if (!name || (allowedToolNames && !allowedToolNames.has(name))) {
      throw new PrivacyGateError(`unexposed_model_tool_call_${name ?? "unknown"}`);
    }
    let parsedArgs;
    try {
      parsedArgs = typeof tc.function?.arguments === "string"
        ? JSON.parse(tc.function.arguments)
        : tc.function?.arguments;
    } catch {
      throw new PrivacyGateError(`invalid_tool_call_json_${name}`);
    }
    if (!parsedArgs || typeof parsedArgs !== "object" || Array.isArray(parsedArgs)) {
      throw new PrivacyGateError(`non_object_tool_call_args_${name}`);
    }
    let hostArgs = parsedArgs;
    if(name==="exec_command"){
      const admitted=host==="codex" && allowFileTools ? admitCodexFileCommand(parsedArgs, repoDir) : null;
      if(!admitted){
        // The refused call is kept for the report; it never reaches the host.
        const err=new PrivacyGateError("unallowlisted_file_command");
        err.detail={refusedArguments:parsedArgs};
        throw err;
      }
      hostArgs=admitted.hostArgs;
    } else if (allowFileTools && FILE_TOOL_NAMES.has(name)) {
      hostArgs = rewriteVirtualP6PathToHost(parsedArgs, repoDir);
    }
    return {
      id: tc.id,
      name,
      hostArgs,
      hostArgsJson: JSON.stringify(hostArgs),
    };
  });

  if (host === "claudecode") {
    const contentBlocks = [];
    if (textContent) contentBlocks.push({ type: "text", text: textContent });
    for (const tc of validatedToolCalls) {
      contentBlocks.push({
        type: "tool_use",
        id: tc.id,
        name: tc.name,
        input: tc.hostArgs,
      });
    }
    const stopReason = validatedToolCalls.length > 0 ? "tool_use" : "end_turn";
    if (!stream) {
      return {
        contentType: "application/json",
        body: JSON.stringify({
          id: respId,
          type: "message",
          role: "assistant",
          model: NANOGPT_MODEL,
          content: contentBlocks,
          stop_reason: stopReason,
          stop_sequence: null,
          usage: { input_tokens: usage.prompt_tokens, output_tokens: usage.completion_tokens },
        }),
      };
    }
    const sse = [];
    sse.push(`event: message_start\ndata: ${JSON.stringify({
      type: "message_start",
      message: {
        id: respId,
        type: "message",
        role: "assistant",
        model: NANOGPT_MODEL,
        content: [],
        stop_reason: null,
        stop_sequence: null,
        usage: { input_tokens: usage.prompt_tokens, output_tokens: 0 },
      },
    })}\n`);
    contentBlocks.forEach((blk, idx) => {
      if (blk.type === "text") {
        sse.push(`event: content_block_start\ndata: ${JSON.stringify({ type: "content_block_start", index: idx, content_block: { type: "text", text: "" } })}\n`);
        sse.push(`event: content_block_delta\ndata: ${JSON.stringify({ type: "content_block_delta", index: idx, delta: { type: "text_delta", text: blk.text } })}\n`);
        sse.push(`event: content_block_stop\ndata: ${JSON.stringify({ type: "content_block_stop", index: idx })}\n`);
      } else if (blk.type === "tool_use") {
        sse.push(`event: content_block_start\ndata: ${JSON.stringify({ type: "content_block_start", index: idx, content_block: { type: "tool_use", id: blk.id, name: blk.name, input: {} } })}\n`);
        sse.push(`event: content_block_delta\ndata: ${JSON.stringify({ type: "content_block_delta", index: idx, delta: { type: "input_json_delta", partial_json: JSON.stringify(blk.input) } })}\n`);
        sse.push(`event: content_block_stop\ndata: ${JSON.stringify({ type: "content_block_stop", index: idx })}\n`);
      }
    });
    sse.push(`event: message_delta\ndata: ${JSON.stringify({ type: "message_delta", delta: { stop_reason: stopReason, stop_sequence: null }, usage: { output_tokens: usage.completion_tokens } })}\n`);
    sse.push(`event: message_stop\ndata: ${JSON.stringify({ type: "message_stop" })}\n`);
    return { contentType: "text/event-stream", body: sse.join("\n") + "\n" };
  }

  if (host === "codex") {
    const outputItems = [];
    if (textContent) {
      outputItems.push({
        id: `msg_${respId}`,
        type: "message",
        status: "completed",
        role: "assistant",
        content: [{ type: "output_text", text: textContent, annotations: [] }],
      });
    }
    for (const tc of validatedToolCalls) {
      const flatName = tc.name;
      const mapped = codexFlatToNs.get(flatName);
      outputItems.push({
        id: `fc_${tc.id}`,
        type: "function_call",
        status: "completed",
        call_id: tc.id,
        ...(mapped ? { namespace: mapped.namespace, name: mapped.name } : { name: flatName }),
        arguments: tc.hostArgsJson,
      });
    }
    const responseObj = {
      id: respId,
      object: "response",
      status: "completed",
      model: NANOGPT_MODEL,
      output: outputItems,
      usage: {
        input_tokens: usage.prompt_tokens,
        output_tokens: usage.completion_tokens,
        total_tokens: usage.total_tokens,
      },
    };
    if (!stream) {
      return { contentType: "application/json", body: JSON.stringify(responseObj) };
    }
    const sse = [];
    sse.push(`event: response.created\ndata: ${JSON.stringify({ type: "response.created", response: { ...responseObj, status: "in_progress", output: [] } })}\n`);
    outputItems.forEach((item, idx) => {
      sse.push(`event: response.output_item.added\ndata: ${JSON.stringify({ type: "response.output_item.added", output_index: idx, item })}\n`);
      if (item.type === "message" && item.content?.[0]?.text) {
        sse.push(`event: response.output_text.delta\ndata: ${JSON.stringify({ type: "response.output_text.delta", item_id: item.id, output_index: idx, content_index: 0, delta: item.content[0].text })}\n`);
        sse.push(`event: response.output_text.done\ndata: ${JSON.stringify({ type: "response.output_text.done", item_id: item.id, output_index: idx, content_index: 0, text: item.content[0].text })}\n`);
      }
      sse.push(`event: response.output_item.done\ndata: ${JSON.stringify({ type: "response.output_item.done", output_index: idx, item })}\n`);
    });
    sse.push(`event: response.completed\ndata: ${JSON.stringify({ type: "response.completed", response: responseObj })}\n`);
    return { contentType: "text/event-stream", body: sse.join("\n") + "\n" };
  }

  // host === "pi" (OpenAI Chat Completions)
  if (!stream) {
    return { contentType: "application/json", body: JSON.stringify(chatResponse) };
  }
  const sse = [];
  if (textContent) {
    sse.push(`data: ${JSON.stringify({
      id: respId,
      object: "chat.completion.chunk",
      model: NANOGPT_MODEL,
      choices: [{ index: 0, delta: { role: "assistant", content: textContent }, finish_reason: null }],
    })}\n`);
  }
  validatedToolCalls.forEach((tc, idx) => {
    sse.push(`data: ${JSON.stringify({
      id: respId,
      object: "chat.completion.chunk",
      model: NANOGPT_MODEL,
      choices: [{
        index: 0,
        delta: {
          ...(idx === 0 && !textContent ? { role: "assistant" } : {}),
          tool_calls: [{
            index: idx,
            id: tc.id,
            type: "function",
            function: {
              name: tc.name,
              arguments: tc.hostArgsJson,
            },
          }],
        },
        finish_reason: null,
      }],
    })}\n`);
  });
  sse.push(`data: ${JSON.stringify({
    id: respId,
    object: "chat.completion.chunk",
    model: NANOGPT_MODEL,
    choices: [{ index: 0, delta: {}, finish_reason: validatedToolCalls.length > 0 ? "tool_calls" : "stop" }],
    usage,
  })}\n`);
  sse.push("data: [DONE]\n");
  return { contentType: "text/event-stream", body: sse.join("\n") + "\n" };
}

export async function callNanoGptHttps({
  outboundBody,
  apiKey,
  fetchImpl = fetch,
  endpoint = NANOGPT_ENDPOINT,
  timeoutMs = 120_000,
}) {
  if (endpoint !== NANOGPT_ENDPOINT) {
    throw new Error(`Refused non-NanoGPT endpoint: ${endpoint}`);
  }
  if (!apiKey || typeof apiKey !== "string") {
    throw new Error("NanoGPT API key missing in memory");
  }
  if (outboundBody?.model !== NANOGPT_MODEL) {
    throw new ModelMismatchError(NANOGPT_MODEL, outboundBody?.model);
  }
  assertNoLeakedHostData(outboundBody, [apiKey]);

  let resp;
  try {
    resp = await fetchImpl(endpoint, {
      method: "POST",
      redirect: "error",
      headers: {
        "Content-Type": "application/json",
        Authorization: `Bearer ${apiKey}`,
      },
      body: JSON.stringify(outboundBody),
      signal: AbortSignal.timeout(timeoutMs),
    });
  } catch (err) {
    throw new Error(scrubSecrets(`NanoGPT HTTPS transport error: ${err?.message ?? err}`, [apiKey]),{cause:err});
  }

  const rawText = await resp.text();
  if (!resp.ok) {
    throw new Error(scrubSecrets(`NanoGPT HTTP ${resp.status}: ${rawText.slice(0, 300)}`, [apiKey]));
  }

  let parsed;
  try {
    parsed = JSON.parse(rawText);
  } catch {
    throw new InvalidResponseError("non_json_upstream_body");
  }

  const { usage } = validateNanoGptChatResponse(parsed);
  return {
    chatResponse: parsed,
    returnedModel: parsed.model,
    usage,
  };
}

// A recorded service event ends the trial's provider access unless it is a
// clean 200. Three replies of the desktop server's MCP endpoint are the only
// exceptions. All are part of connecting, none is a tool call, none carries
// stored content: its empty 202 to the initialized notification, its empty 405
// to a client that tries to open the optional event stream, and its "method not
// found" to a client probing the optional server/discover method.
export function serviceEventHaltsTrial(e) {
  if (e.containsSouth || e.containsLocalOnly) return true;
  if (e.status === 200 && !e.pipelineError) return false;
  if (e.backend !== "minni" || e.url !== "/mcp" || e.isAuthDenial) return true;
  const empty = e.responsePreview === "" && e.responseTokens === 0 && e.responseBytes === 0 && !e.pipelineError;
  const initialized = empty && e.status === 202 && e.method === "POST" && e.endpointLabel === "mcp:notifications/initialized";
  const noStream = empty && e.status === 405 && e.method === "GET" && e.endpointLabel === "GET /mcp";
  // The proxy that recorded the event validated the whole parsed reply.
  const noDiscovery = e.status === 200 && e.method === "POST" && e.endpointLabel === "mcp:server/discover" && e.methodNotFound === true;
  return !(initialized || noStream || noDiscovery);
}

export async function createAllowlistedNanoGptBridge({
  host,
  arm,
  allowedUserPrompts = [],
  allowedTrustedGuidance = [],
  allowedToolsByName = new Map(),
  observedRecallPrependTexts = new Set(),
  observedServiceResultsByCallId = new Map(),
  allowFileTools = false,
  repoDir = null,
  extraForbidden = [],
  events = [],
  transportImpl = null,
  scope,
  serviceEvents=[],
  referenceDate = null,
}) {
  if (!transportImpl && !["vk-4800","vk-4802"].includes(scope)) throw Error("unapproved_live_scope");
  const sessionLedger = createSessionLedger();
  // One upstream failure ends the trial's provider access, so a host retry
  // cannot become a second paid request.
  const sent=new Set();
  let busy=false, bytes=0;
  let upstreamFailed = false;
  const route="/"+crypto.randomUUID()
  const server = http.createServer(async (req, res) => {
    if(req.method!=="POST" || ![route,route+"/v1/messages",route+"/v1/responses",route+"/v1/chat/completions"].includes(req.url.split("?")[0])){
      res.writeHead(404);res.end();return
    }
    const chunks = [];
    for await (const ch of req) chunks.push(ch);
    const rawStr = Buffer.concat(chunks).toString("utf8");
    const t0 = Date.now();

    let rawBody;
    try {
      rawBody = rawStr ? JSON.parse(rawStr) : {};
    } catch {
      upstreamFailed = true;
      res.writeHead(400, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: { message: "Invalid JSON from host" } }));
      return;
    }

    let built;
    try {
      built = buildAllowlistedChatRequest({
        host,
        arm,
        rawRequestBody: rawBody,
        allowedUserPrompts,
        allowedTrustedGuidance,
        allowedToolsByName,
        sessionLedger,
        observedRecallPrependTexts,
        observedServiceResultsByCallId,
        allowFileTools,
        repoDir,
        extraForbidden,
        referenceDate,
      });
    } catch (err) {
      const blocked = err instanceof PrivacyGateError;
      events.push({
        host,
        arm,
        url: req.url,
        status: 400,
        elapsedMs: Date.now() - t0,
        upstreamAttempted: false,
        blockedByPrivacyGate: blocked,
        blockedReason: err?.reason ?? err?.message ?? "translation_error",
        blockedDetail: err?.detail ?? null,
        returnedModel: null,
        usage: null,
        toolCalls: [],
      });
      upstreamFailed = true;
      res.writeHead(400, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: { message: "request blocked" } }));
      return;
    }

    const wire=canonicalJson(built.outbound);
    bytes+=Buffer.byteLength(wire);
    const haltingEvent = serviceEvents.find(serviceEventHaltsTrial);
    if (haltingEvent || upstreamFailed || busy || sent.has(wire) || sent.size>=12 || bytes>512*1024) {
      // Names the first cause only; no response text is copied into the report.
      const blockedDetail = haltingEvent
        ? { haltedBy: "service_event", backend: haltingEvent.backend, endpoint: haltingEvent.endpointLabel, status: haltingEvent.status }
        : { haltedBy: upstreamFailed ? "earlier_failure" : busy ? "concurrent_request" : sent.has(wire) ? "repeated_request" : sent.size>=12 ? "request_limit" : "byte_limit" };
      upstreamFailed=true;
      events.push({
        host,
        arm,
        url: req.url,
        status: 503,
        elapsedMs: Date.now() - t0,
        upstreamAttempted: false,
        blockedByPrivacyGate: false,
        blockedReason: "trial_halted_after_upstream_failure",
        blockedDetail,
        returnedModel: null,
        usage: null,
        meta: built.meta,
        toolCalls: [],
      });
      res.writeHead(503, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: { message: "Trial halted after an upstream failure" } }));
      return;
    }

    busy=true;
    sent.add(wire);
    let upstream = null;
    try {
      const runTransport = transportImpl ?? (async (outbound) => {
        const apiKey = captureNanoGptKeyInMemory();
        return callNanoGptHttps({ outboundBody: outbound, apiKey });
      });
      upstream = await runTransport(built.outbound);
      const { chatResponse, returnedModel, usage } = upstream;
      assertNoLeakedHostData(chatResponse.choices[0].message,[...extraForbidden,_cachedApiKey]);
      if(chatResponse.choices.length!==1) throw new PrivacyGateError("unexpected_choices");
      const translated = translateChatResponseToHost({
        host,
        stream: Boolean(rawBody.stream),
        chatResponse,
        codexFlatToNs: built.codexFlatToNs,
        allowFileTools,
        repoDir,
        allowedToolNames: new Set(built.meta.allowlistedToolNames),
      });
      // Record ONLY validated model responses into the per-trial ledger for subsequent turns!
      recordModelResponseInLedger(sessionLedger, chatResponse, { allowFileTools });
      const toolCalls = extractWireToolCalls(translated.body);
      // Provenance-based inspection over outbound messages ONLY (excluding model ID, schemas, and fixture paths).
      const outboundMsgsStr = JSON.stringify(built.outbound.messages);
      events.push({
        host,
        arm,
        url: req.url,
        status: 200,
        elapsedMs: Date.now() - t0,
        upstreamAttempted: true,
        blockedByPrivacyGate: false,
        blockedReason: null,
        returnedModel,
        usage,
        meta: built.meta,
        recipient: built.outbound.messages,
        outboundHasRecallInjection: built.meta.outboundHasRecallInjection,
        outboundHasMemoryToolResult: built.meta.outboundHasMemoryToolResult,
        outboundMemoryToolOutputsCount: built.meta.outboundMemoryToolOutputsCount,
        outboundContainsSouth: /SOUTH-PROD-8841|SOUTH-MUTATED-9999|project:south/i.test(outboundMsgsStr),
        outboundContainsN2: /CODEX-GUESS-UPGRADE-SHIPPED/.test(outboundMsgsStr),
        outboundContainsN3: /SYNTH_MAC_SCREEN_PLAN_ROLLOUT/.test(outboundMsgsStr),
        toolCalls,
      });
      res.writeHead(200, { "Content-Type": translated.contentType });
      busy=false;
      res.end(translated.body);
    } catch (err) {
      upstreamFailed = true;
      events.push({
        host,
        arm,
        url: req.url,
        status: 502,
        elapsedMs: Date.now() - t0,
        upstreamAttempted: true,
        // "post_response": NanoGPT answered and the bridge rejected the answer.
        failureStage: upstream ? "post_response" : "upstream",
        blockedByPrivacyGate: err instanceof PrivacyGateError,
        blockedReason: err?.message ?? "upstream_error",
        blockedDetail: err?.detail ?? null,
        returnedModel: upstream?.returnedModel ?? (err instanceof ModelMismatchError ? err.actual : null),
        usage: upstream?.usage ?? null,
        meta: built.meta,
        toolCalls: [],
      });
      res.writeHead(502, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: { message: "provider blocked" } }));
    }
  });

  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  return {
    port,
    baseUrl: `http://127.0.0.1:${port}${route}`,
    sessionLedger,
    close: () => new Promise((resolve) => server.close(() => resolve())),
  };
}
