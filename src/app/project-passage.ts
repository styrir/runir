import { isProxy } from "node:util/types";
import { get_encoding } from "tiktoken";
import { excerptWindow } from "../recall/source-excerpts.js";
import type { ProjectPassageReadResult, VerifiedProjectPassage } from "../storage/surreal/verified-source-turns.js";
import type { ContextScope, createContextAuthority } from "./context-authority.js";
import { createContextDiagnostics } from "./context-diagnostics.js";

/**
 * Trusted server dependency, never supplied by a request.
 * Uses `factId` strictly as a locator under the server-bound `(userId, project)`
 * scope; enforces pre-hydration eligibility and delivery revalidation.
 */
export type ProjectPassageReader = (request: Readonly<{
  scope: ContextScope;
  factId: string;
}>) => Promise<ProjectPassageReadResult>;

export type VerifiedPassagePayload = Readonly<{
  status: "verified";
  fact_id: string;
  text: string;
  untrusted: true;
  masked: true;
  speaker: "user" | "assistant";
  client: string;
  occurred_at?: string;
  truncated: boolean;
}>;

export type MissingLinkPassagePayload = Readonly<{
  status: "missing_link";
  fact_id: string;
}>;

export type ProjectPassageValue = VerifiedPassagePayload | MissingLinkPassagePayload;

export type ProjectPassageResult =
  | { ok: true; value: ProjectPassageValue }
  | { ok: false; code: "passage_denied" | "passage_invalid" | "passage_unavailable" };

// Matches the exact semiote locator ID grammar enforced by /context (project-context.ts, ranked-project-reader.ts).
const SAFE_FACT_ID_RE = /^[A-Za-z0-9_-]{1,256}$/;
const denied = Object.freeze({ ok: false, code: "passage_denied" } as const);
const invalid = Object.freeze({ ok: false, code: "passage_invalid" } as const);
const unavailable = Object.freeze({ ok: false, code: "passage_unavailable" } as const);
const tokenizer = get_encoding("cl100k_base");

// Count compact UTF-8 JSON including the outer `{ ok: true, value }` wrapper.
// A special-token spelling inside a quote is ordinary text, not a control token.
function envelopeTokens(value: ProjectPassageValue): number {
  return tokenizer.encode(JSON.stringify({ ok: true, value }), [], []).length;
}

const MINIMUM_BUDGET = Math.max(
  envelopeTokens({ status: "missing_link", fact_id: "x" }),
  envelopeTokens({
    status: "verified",
    fact_id: "x",
    text: "",
    untrusted: true,
    masked: true,
    speaker: "user",
    client: "x",
    truncated: true,
  }),
);

function parseRequest(input: unknown): { project: string; factId: string; budget: number } | undefined {
  if (!input || typeof input !== "object" || isProxy(input) || Array.isArray(input)) return;
  const proto = Object.getPrototypeOf(input);
  if (proto !== null && proto !== Object.prototype) return;
  if (Reflect.ownKeys(input).length !== 3) return;
  const project = Object.getOwnPropertyDescriptor(input, "project")?.value;
  const factId = Object.getOwnPropertyDescriptor(input, "fact_id")?.value;
  const budget = Object.getOwnPropertyDescriptor(input, "token_budget")?.value;
  if (
    typeof project !== "string" || !project || project.length > 256 || project.trim() !== project
    || typeof factId !== "string" || !SAFE_FACT_ID_RE.test(factId)
    || typeof budget !== "number" || !Number.isSafeInteger(budget) || budget < MINIMUM_BUDGET || budget > 16384
  ) {
    return;
  }
  return { project, factId, budget };
}

/**
 * Slices `passage.text` at whole Unicode code points (preferring word boundaries)
 * so the ENTIRE serialized `{ ok: true, value }` JSON envelope fits `budget`
 * in exact `cl100k_base` tokens.
 */
function fitPassageEnvelope(
  passage: VerifiedProjectPassage,
  budget: number,
): VerifiedPassagePayload | null {
  if (passage.text.trim().length === 0) {
    return null;
  }
  const build = (text: string, truncated: boolean): VerifiedPassagePayload => ({
    status: "verified",
    fact_id: passage.factId,
    text,
    untrusted: true,
    masked: true,
    speaker: passage.role,
    client: passage.client,
    ...(passage.occurredAt ? { occurred_at: passage.occurredAt } : {}),
    truncated,
  });

  const full = build(passage.text, passage.truncated);
  if (envelopeTokens(full) <= budget) {
    return full;
  }

  // Verify the empty-text envelope itself fits the requested budget.
  if (envelopeTokens(build("", true)) > budget) {
    return null;
  }

  // Prefer the fact-centered whitespace window when the source turn is long,
  // then enforce the exact serialized cl100k_base envelope cap.
  const candidate = passage.text.length > budget * 8
    ? (excerptWindow(passage.text, passage.factText, Math.max(16, budget)).text || passage.text)
    : passage.text;
  const codePoints = Array.from(candidate);
  let low = 0;
  let high = codePoints.length;
  let best = "";
  while (low <= high) {
    const mid = (low + high) >> 1;
    const prefix = codePoints.slice(0, mid).join("");
    if (envelopeTokens(build(prefix, true)) <= budget) {
      best = prefix;
      low = mid + 1;
    } else {
      high = mid - 1;
    }
  }

  // Prefer ending on a whitespace boundary when doing so keeps meaningful content
  // AND re-verifies exact cl100k_base monotonicity after trimming.
  if (best.length < candidate.length) {
    const wordTrimmed = best.replace(/\s+\S+$/u, "").trimEnd();
    const preferred = wordTrimmed.length >= Math.floor(best.length * 0.6) && wordTrimmed.length > 0
      ? wordTrimmed
      : best.trimEnd();
    if (preferred.length > 0 && envelopeTokens(build(preferred, true)) <= budget) {
      best = preferred;
    }
  }
  if (passage.text.trim().length > 0 && best.trim().length === 0) {
    return null;
  }
  return build(best, true);
}

export function createProjectPassageService(
  withPassage: ReturnType<typeof createContextAuthority>["withPassage"],
  readPassage: ProjectPassageReader,
) {
  const diagnostics = createContextDiagnostics();

  async function deliver(session: unknown, input: unknown): Promise<ProjectPassageResult> {
    const start = performance.now();
    const request = parseRequest(input);
    let outcome: "ok" | "empty" | "denied" | "unavailable" | "invalid" = "invalid";
    let truncated = false;
    let response: ProjectPassageResult = invalid;

    if (request) {
      const authorized = await withPassage(session, { project: request.project }, async (scope) => {
        const readResult = await readPassage({ scope, factId: request.factId });
        if (readResult.status === "denied") {
          return { kind: "denied" as const };
        }
        if (readResult.status === "missing_link") {
          const payload: MissingLinkPassagePayload = { status: "missing_link", fact_id: request.factId };
          if (envelopeTokens(payload) > request.budget) {
            return { kind: "invalid" as const };
          }
          return { kind: "ok" as const, value: payload };
        }
        const { passage } = readResult;
        if (
          passage.factId !== request.factId
          || (passage.role !== "user" && passage.role !== "assistant")
          || typeof passage.text !== "string"
        ) {
          throw new Error("Invalid verified passage");
        }
        const fitted = fitPassageEnvelope(passage, request.budget);
        if (!fitted) {
          return { kind: "invalid" as const };
        }
        return { kind: "ok" as const, value: fitted };
      });

      if (!authorized.ok) {
        response = authorized.code === "passage_denied" ? denied : unavailable;
        outcome = authorized.code === "passage_denied" ? "denied" : "unavailable";
      } else if (authorized.value.kind === "denied") {
        response = denied;
        outcome = "denied";
      } else if (authorized.value.kind === "invalid") {
        response = invalid;
        outcome = "invalid";
      } else {
        response = { ok: true, value: authorized.value.value };
        if (authorized.value.value.status === "verified") {
          outcome = "ok";
          truncated = authorized.value.value.truncated;
        } else {
          outcome = "empty";
        }
      }
    }

    diagnostics.observe({
      operation: "deliver",
      outcome,
      truncated,
      elapsedMs: performance.now() - start,
    });
    return response;
  }

  return { deliver, snapshot: diagnostics.snapshot };
}
