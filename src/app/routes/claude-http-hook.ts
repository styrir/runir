import type { Hono } from "hono";
import {
  CLAUDE_HTTP_HOOK_PATH,
  loadClaudeHttpHookPolicy,
  toScopedRecallAuth,
  type ClaudeHttpHookPolicy,
} from "../claude-http-hook.js";
import { readPeerAddress } from "../scoped-authority.js";
import { HOST, runtime } from "../runtime.js";
import { orchestrateRecall } from "../../recall/orchestrator/recall-orchestrator.js";
import { makeDebugLogger, type DebugLogger } from "../../shared/debug-logger.js";
import type { RetrievalTrace } from "../../recall/selection/retrieval-trace.js";

const MAX_REQUEST_BYTES = 64 * 1024;
const MAX_PROMPT_BYTES = 16 * 1024;
const MAX_ADDITIONAL_CONTEXT_BYTES = 64 * 1024;
const MAX_SESSION_ID_LENGTH = 256;
const MAX_CWD_LENGTH = 1024;

export const REDACTED_CLAUDE_HTTP_AUTH_WARNING =
  "runir claude http hook authentication failed — check scoped RUNIR_CLAUDE_HTTP_HOOK_TOKEN";

/**
 * Rúnir-internal identity/control fields that a genuine Claude Code
 * UserPromptSubmit event never sends and that callers must not forge.
 */
const FORBIDDEN_OVERRIDE_KEYS = new Set([
  "userId",
  "client",
  "provider",
  "project",
  "projectId",
  "projectKey",
  "principalRef",
  "sessionKind",
  "hexisDebug",
  "disableHexis",
  "budgetTokens",
  "sourceExcerptsDisabled",
  "gitRemoteUrl",
  "gitRepoRoot",
  "git",
  "agentId",
  "taskId",
  "workspaceFingerprint",
  "hostId",
  "deviceLabel",
]);

export interface RegisterClaudeHttpHookOptions {
  claudeHttpHookPolicy?: ClaudeHttpHookPolicy | null;
  claudeHttpHookWarn?: (message: string) => void;
}

function readBearerToken(header: string | undefined): string {
  if (!header) return "";
  const match = /^Bearer\s+(\S+)$/i.exec(header.trim());
  return match?.[1] ?? "";
}

function parseControlFreeString(value: string, maxLength: number): string | null {
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i);
    if (code < 0x20 || code === 0x7f) return null;
  }
  const trimmed = value.trim();
  if (!trimmed) return "";
  if (trimmed.length > maxLength) return null;
  return trimmed;
}

function deriveSessionIdFromTranscriptPath(transcriptPath: string): string | undefined {
  const trimmed = transcriptPath.trim();
  if (!trimmed || trimmed.includes("\0")) return undefined;
  const parts = trimmed.split(/[/\\]+/).filter(Boolean);
  const last = parts.at(-1);
  if (!last || last === "." || last === "..") return undefined;
  const stripped = last.endsWith(".jsonl") ? last.slice(0, -".jsonl".length) : last;
  if (!stripped || stripped === "." || stripped === "..") return undefined;
  const checked = parseControlFreeString(stripped, MAX_SESSION_ID_LENGTH);
  return checked ? checked : undefined;
}

async function readBoundedRequestText(request: Request): Promise<{ ok: true; text: string } | { ok: false; status: 400 | 413; error: string }> {
  const body = request.body;
  if (!body) return { ok: true, text: "" };
  const reader = body.getReader();
  const chunks: Uint8Array[] = [];
  let totalBytes = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value) continue;
      totalBytes += value.byteLength;
      if (totalBytes > MAX_REQUEST_BYTES) {
        await reader.cancel().catch(() => {});
        return { ok: false, status: 413, error: "payload_too_large" };
      }
      chunks.push(value);
    }
    return { ok: true, text: new TextDecoder("utf-8", { fatal: true }).decode(Buffer.concat(chunks)) };
  } catch {
    return { ok: false, status: 400, error: "invalid_json" };
  }
}

type ParsedClaudePromptEvent =
  | { ok: true; skip: true }
  | { ok: true; skip: false; prompt: string; sessionId?: string; cwd?: string }
  | { ok: false; status: 400 | 403 | 413; error: string };

function parseClaudePromptEvent(rawText: string): ParsedClaudePromptEvent {
  if (Buffer.byteLength(rawText, "utf8") > MAX_REQUEST_BYTES) {
    return { ok: false, status: 413, error: "payload_too_large" };
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(rawText);
  } catch {
    return { ok: false, status: 400, error: "invalid_json" };
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    return { ok: false, status: 400, error: "invalid_json" };
  }
  const proto = Object.getPrototypeOf(parsed);
  if (proto !== Object.prototype && proto !== null) {
    return { ok: false, status: 400, error: "invalid_json" };
  }

  const record = parsed as Record<string, unknown>;
  for (const key of Object.keys(record)) {
    if (FORBIDDEN_OVERRIDE_KEYS.has(key)) {
      return { ok: false, status: 403, error: "forbidden" };
    }
  }

  if (record.hook_event_name !== "UserPromptSubmit") {
    return { ok: false, status: 400, error: "unsupported_hook_event" };
  }

  if (record.prompt !== undefined && typeof record.prompt !== "string") {
    return { ok: false, status: 400, error: "invalid_prompt" };
  }
  const prompt = typeof record.prompt === "string" ? record.prompt.trim() : "";
  if (!prompt) {
    return { ok: true, skip: true };
  }
  if (Buffer.byteLength(prompt, "utf8") > MAX_PROMPT_BYTES) {
    return { ok: false, status: 413, error: "prompt_too_large" };
  }

  let explicitSessionId: string | undefined;
  if (record.session_id !== undefined) {
    if (typeof record.session_id !== "string") {
      return { ok: false, status: 400, error: "invalid_session_id" };
    }
    const checked = parseControlFreeString(record.session_id, MAX_SESSION_ID_LENGTH);
    if (checked === null) {
      return { ok: false, status: 400, error: "invalid_session_id" };
    }
    if (checked) explicitSessionId = checked;
  }

  let fallbackSessionId: string | undefined;
  if (record.transcript_path !== undefined) {
    if (typeof record.transcript_path !== "string") {
      return { ok: false, status: 400, error: "invalid_transcript_path" };
    }
    if (!explicitSessionId) {
      fallbackSessionId = deriveSessionIdFromTranscriptPath(record.transcript_path);
    }
  }
  const sessionId = explicitSessionId ?? fallbackSessionId;

  let cwd: string | undefined;
  if (record.cwd !== undefined) {
    if (typeof record.cwd !== "string") {
      return { ok: false, status: 400, error: "invalid_cwd" };
    }
    const checked = parseControlFreeString(record.cwd, MAX_CWD_LENGTH);
    if (checked === null) {
      return { ok: false, status: 400, error: "invalid_cwd" };
    }
    if (checked) cwd = checked;
  }

  return { ok: true, skip: false, prompt, sessionId, cwd };
}

function wrapRedactedDebugLogger(base: DebugLogger | undefined): DebugLogger {
  if (!base) return makeDebugLogger(false);
  return {
    ...base,
    // Never retain or log raw prompt text for Claude HTTP hook requests.
    recallResults(params) {
      base.recallResults({ ...params, query: "" });
    },
  };
}

function wrapPromptlessRetrievalStats(
  base: Pick<typeof runtime.retrievalStats, "recordQuery"> | undefined,
): Pick<typeof runtime.retrievalStats, "recordQuery"> {
  return {
    recordQuery(trace: RetrievalTrace, source: string) {
      base?.recordQuery({ ...trace, query: "" }, source);
    },
  };
}

/** Terminal route before the URL logger and general bearer middleware. */
export function registerClaudeHttpHookRoute(app: Hono, options?: RegisterClaudeHttpHookOptions) {
  const hasInjectedPolicy = options !== undefined && Object.hasOwn(options, "claudeHttpHookPolicy");
  const policy = hasInjectedPolicy
    ? (options.claudeHttpHookPolicy ?? null)
    : loadClaudeHttpHookPolicy(process.env, HOST);
  const warn = options?.claudeHttpHookWarn ?? ((msg: string) => console.warn(msg));

  app.all(CLAUDE_HTTP_HOOK_PATH, async (c) => {
    c.header("Cache-Control", "no-store");
    if (!policy || c.req.method !== "POST") {
      return c.json({ error: "not_found" }, 404);
    }

    const token = readBearerToken(c.req.header("Authorization"));
    const authOutcome = policy.authenticate(
      token,
      readPeerAddress(c),
      {
        forwarded: c.req.header("Forwarded"),
        xForwardedFor: c.req.header("X-Forwarded-For"),
      },
    );
    if (!authOutcome.ok) {
      const refSuffix = authOutcome.principalRef ? ` principal=${authOutcome.principalRef}` : "";
      warn(`[runir] claude-http-hook auth denied status=${authOutcome.status} reason=${authOutcome.reason}${refSuffix}`);
      if (authOutcome.status === 401) {
        return c.json({ error: "unauthorized", warning: REDACTED_CLAUDE_HTTP_AUTH_WARNING }, 401);
      }
      return c.json({ error: "forbidden" }, 403);
    }

    if (c.req.header("Content-Type")?.split(";", 1)[0].trim().toLowerCase() !== "application/json") {
      return c.json({ error: "invalid_content_type" }, 400);
    }
    const contentLength = Number(c.req.header("Content-Length"));
    if (Number.isFinite(contentLength) && contentLength > MAX_REQUEST_BYTES) {
      return c.json({ error: "payload_too_large" }, 413);
    }

    const work = runtime.db?.work;
    if (work?.accepting === false) {
      return c.json({ error: "storage_unavailable" }, 503);
    }

    const serve = async () => {
      const bodyRead = await readBoundedRequestText(c.req.raw);
      if (!bodyRead.ok) {
        return c.json({ error: bodyRead.error }, bodyRead.status);
      }

      const event = parseClaudePromptEvent(bodyRead.text);
      if (!event.ok) {
        return c.json({ error: event.error }, event.status);
      }
      if (event.skip) {
        return c.json({});
      }

      const grant = authOutcome.grant;
      if (!grant.checkActive()) {
        warn(`[runir] claude-http-hook auth denied status=401 reason=revoked_or_expired_pre_recall principal=${grant.principalRef}`);
        return c.json({ error: "unauthorized", warning: REDACTED_CLAUDE_HTTP_AUTH_WARNING }, 401);
      }

      try {
        const { resolveActiveHexis } = await import("../runtime.js");
        const recallBody: Record<string, unknown> = {
          prompt: event.prompt,
          ...(event.cwd ? { path: event.cwd } : {}),
          ...(event.sessionId ? { sessionId: event.sessionId } : {}),
        };
        const result = await orchestrateRecall(
          {
            db: runtime.db,
            provider: runtime.provider,
            overlayRegistry: runtime.overlayRegistry,
            cfg: runtime.cfg,
            debugLogger: wrapRedactedDebugLogger(runtime.debugLogger),
            retrievalStats: wrapPromptlessRetrievalStats(runtime.retrievalStats),
            resolveActiveHexis,
          },
          {
            body: recallBody,
            prompt: event.prompt,
            uid: grant.userId,
            scopedAuth: toScopedRecallAuth(grant),
            callerKind: "auto_hook",
            suppressEntityMissPersistence: true,
          },
        );

        if (!grant.checkActive()) {
          warn(`[runir] claude-http-hook auth denied status=401 reason=revoked_or_expired_in_flight principal=${grant.principalRef}`);
          return c.json({ error: "unauthorized", warning: REDACTED_CLAUDE_HTTP_AUTH_WARNING }, 401);
        }

        if (result.statusCode === 403) {
          warn(`[runir] claude-http-hook recall refused status=403 principal=${grant.principalRef}`);
          return c.json({ error: "forbidden" }, 403);
        }
        if (result.statusCode || result.kind === "error" || result.kind === "embed_error") {
          warn(`[runir] claude-http-hook recall failed status=503 principal=${grant.principalRef}`);
          return c.json({ error: "recall_unavailable" }, 503);
        }
        if (result.kind === "skipped") {
          return c.json({});
        }

        const prependContext = typeof result.body.prependContext === "string" ? result.body.prependContext : "";
        if (!prependContext) {
          return c.json({});
        }
        if (Buffer.byteLength(prependContext, "utf8") > MAX_ADDITIONAL_CONTEXT_BYTES) {
          warn(`[runir] claude-http-hook response exceeded cap principal=${grant.principalRef}`);
          return c.json({ error: "response_too_large" }, 503);
        }

        return c.json({
          hookSpecificOutput: {
            hookEventName: "UserPromptSubmit",
            additionalContext: prependContext,
          },
        });
      } catch {
        warn(`[runir] claude-http-hook recall failed status=503 principal=${grant.principalRef}`);
        return c.json({ error: "recall_unavailable" }, 503);
      }
    };

    return work ? work.run(serve) : serve();
  });
}
