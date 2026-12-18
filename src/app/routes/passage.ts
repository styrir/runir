import type { Hono } from "hono";
import { createLoopbackProjectRouteHandler } from "../project-grant-policy.js";
import type { ProjectPassageReader } from "../project-passage.js";
import { HOST, runtime } from "../runtime.js";

// Resolve the active storage binding only inside an authorized passage read.
const readPassage: ProjectPassageReader = async ({ scope, factId }) => {
  const { db } = runtime;
  const { readVerifiedProjectPassage } = await import("../../storage/surreal/verified-source-turns.js");
  return readVerifiedProjectPassage(db, factId, { userId: scope.userId, project: scope.project });
};

/** Terminal loopback route before the URL logger and general bearer middleware. */
export function registerPassageRoute(app: Hono) {
  app.all("/context/passage", createLoopbackProjectRouteHandler({
    family: "passage",
    getHost: () => HOST,
    loadService: async (auth) => (await import("../project-passage.js")).createProjectPassageService(auth.withPassage, readPassage),
    execute: (service, session, input) => service.deliver(session, input),
  }));
}
