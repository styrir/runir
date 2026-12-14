import { isProxy } from "node:util/types";
import { get_encoding } from "tiktoken";
import { PRIMARY_MEMORY_TABLE } from "../domain/memory/types.js";
import type { ContextScope, createContextAuthority } from "./context-authority.js";
import { createContextDiagnostics } from "./context-diagnostics.js";

type Hit = Readonly<{
  userId: string;
  project: string;
  scope: "user";
  active: true;
  sourceType: "semiote";
  id: string;
  text: string;
  score: number;
}>;

/**
 * Trusted server dependency, never supplied by a request. Apply the exact
 * authorized user/project to EVERY leg and hydration before reading content.
 * Return only delivery-approved facts and their own stable record IDs; throw
 * on failure. Preserve final retrieval scores and break ties before LIMIT.
 * Client/provider identify the recipient, not the writer of the fact.
 *
 * No default adapter: generic hybrid recall hydrates by ID alone, can expand
 * scope and can mask failures as empty. Do not wire it (or substitute a single
 * ranking leg) until a scoped hybrid implementation satisfies this contract.
 */
export type RankedProjectReader = (request: Readonly<{
  scope: ContextScope;
  task: string;
  includeActivity: false;
  expandProjects: false;
  order: "score-desc,id-asc";
  limit: number;
}>) => Promise<{ hits: readonly Hit[]; hasMore: boolean }>;

type Item = { text: string; source: { type: "semiote"; id: string } };
type Context = { items: Item[]; truncated: boolean };
const limit = 50;
const invalid = Object.freeze({ ok: false, code: "context_invalid" } as const);
const tokenizer = get_encoding("cl100k_base");

// Count compact UTF-8 JSON including the success wrapper added by withContext.
// A special-token spelling inside a fact is ordinary text, not a control token.
function size(value: Context) {
  return tokenizer.encode(JSON.stringify({ ok: true, value }), [], []).length;
}
const minimum = Math.max(size({ items: [], truncated: false }), size({ items: [], truncated: true }));

function parse(input: unknown) {
  if (!input || typeof input !== "object" || isProxy(input) || Array.isArray(input)) return;
  const proto = Object.getPrototypeOf(input);
  if (proto !== null && proto !== Object.prototype) return;
  if (Reflect.ownKeys(input).length !== 3) return;
  const task = Object.getOwnPropertyDescriptor(input, "task")?.value;
  const budget = Object.getOwnPropertyDescriptor(input, "token_budget")?.value;
  const project = Object.getOwnPropertyDescriptor(input, "project")?.value;
  if (typeof task !== "string" || task.length > 8192 || !task.trim() ||
      typeof budget !== "number" || !Number.isSafeInteger(budget) || budget < minimum || budget > 16384 ||
      typeof project !== "string" || !project) return;
  return { task, project, budget };
}

function fit(page: Awaited<ReturnType<RankedProjectReader>>, scope: ContextScope, budget: number): Context {
  const { hits, hasMore } = page;
  if (!Array.isArray(hits) || hits.length > limit || typeof hasMore !== "boolean" || (!hits.length && hasMore)) {
    throw Error("Invalid project page");
  }
  const ids = new Set<string>();
  const ranked = Array.from(hits, ({ userId, project, active, scope: visibility, sourceType, id, text, score }: Hit) => {
    if (userId !== scope.userId || project !== scope.project || visibility !== "user" || active !== true ||
        sourceType !== PRIMARY_MEMORY_TABLE || typeof id !== "string" || !/^[A-Za-z0-9_-]{1,256}$/.test(id) ||
        ids.has(id) || typeof text !== "string" || !text.trim() || !Number.isFinite(score)) {
      throw Error("Invalid project hit");
    }
    ids.add(id);
    return { id, text, score, sourceType };
  }).sort((a, b) => b.score - a.score || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0));

  // Grow only a prefix. Never skip an expensive fact to refill from the tail.
  const items: Item[] = [];
  for (const { id, text, sourceType } of ranked) {
    // cl100k_base's longest ordinary token is 128 bytes.
    if (text.length > budget * 128) break;
    items.push({ text, source: { type: sourceType, id } });
    if (size({ items, truncated: hasMore || items.length < ranked.length }) > budget) {
      items.pop();
      break;
    }
  }
  return { items, truncated: hasMore || items.length < ranked.length };
}

export function createProjectContextService(
  withContext: ReturnType<typeof createContextAuthority>["withContext"],
  read: RankedProjectReader,
) {
  const diagnostics = createContextDiagnostics();

  async function assemble(session: unknown, input: unknown) {
    const start = performance.now();
    const request = parse(input);
    const result = !request ? invalid : await withContext(session, { project: request.project }, async scope => {
      const page = await read({ scope, task: request.task, includeActivity: false, expandProjects: false,
        order: "score-desc,id-asc", limit });
      return fit(page, scope, request.budget);
    });
    diagnostics.observe({
      operation: "assemble",
      outcome: result.ok ? (result.value.items.length ? "ok" : "empty")
        : result.code === "context_denied" ? "denied" : result.code === "context_invalid" ? "invalid" : "unavailable",
      truncated: result.ok && result.value.truncated,
      elapsedMs: performance.now() - start,
    });
    return result;
  }
  return { assemble, snapshot: diagnostics.snapshot };
}
