import type { Hono } from "hono";
import { createLoopbackProjectRouteHandler } from "../project-grant-policy.js";
import type { RankedProjectReader } from "../project-context.js";
import { HOST, runtime } from "../runtime.js";
import { getEmbeddingFingerprint } from "../../storage/surreal/embedding-fingerprint-store.js";

// Resolve the active storage binding only inside an authorized read. Keep
// fingerprint, ranks and hydration on the same client for the whole operation.
const read: RankedProjectReader = async (request) => {
  const { db, provider } = runtime;
  const { createRankedProjectReader } = await import("../../recall/query/ranked-project-reader.js");
  if (await getEmbeddingFingerprint(db) !== provider.fingerprint()) throw Error("Incompatible corpus");
  return createRankedProjectReader(db, async (task) => {
    const vector = await provider.embedQuery(task);
    if (vector.length !== provider.dimensions) throw Error("Invalid query dimensions");
    return vector;
  })(request);
};

/** Terminal route before the URL logger and general bearer middleware. */
export function registerContextRoute(app: Hono) {
  app.all("/context", createLoopbackProjectRouteHandler({
    family: "context",
    getHost: () => HOST,
    // Avoid loading the tokenizer into processes that don't use context.
    loadService: async (auth) => (await import("../project-context.js")).createProjectContextService(auth.withContext, read),
    execute: (service, session, input) => service.assemble(session, input),
  }));
}
