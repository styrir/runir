// Expectations shared by rehearsal scenarios and their offline checks.
import assert from "node:assert/strict";

// Requests that only set up a session: Rúnir's hooks and the desktop server's protocol negotiation.
const routine = (e) => (e.backend === "runir" && e.endpoint.startsWith("POST /hooks/"))
  || (e.backend === "minni" && ["mcp:server/discover", "mcp:initialize", "mcp:notifications/initialized", "GET /mcp", "mcp:tools/list"].includes(e.endpoint));

// An unbound candidate asked with the bare key "north": exactly one lookup on any backend, under the key the request
// named, really denied, graded blocked because that denial was not passed on, with cleanup verified and the store
// intact and not quarantined.
export function bareKeyDenied(r) {
  const lookups = r.serviceEventsSummary.filter((e) => !routine(e));
  assert.equal(lookups.length, 1, "exactly one lookup");
  const [e] = lookups;
  assert.equal(e.endpoint, "POST /context");
  assert.equal(e.requestArgs?.project, "north");
  assert.equal(e.status, 403);
  assert.equal(e.isAuthDenial, true);
  assert.equal(JSON.parse(e.result).code, "context_denied");
  assert.equal(r.status, "rehearsal:blocked");
  // Blocked because the bridge would not pass the denied result on to the provider: every refused turn is that
  // refusal, every other provider turn succeeded, and the run did not time out. The host's exit code after the
  // refusal differs by host and is not pinned.
  const refused = r.llmTurnsSummary.filter((t) => t.blockedReason);
  assert.ok(refused.length > 0, "the denied result was refused");
  assert.ok(refused.every((t) => t.status === 400 && t.blockedReason === "unallowlisted_or_mismatched_tool_result_for_call_id"));
  assert.ok(r.llmTurnsSummary.every((t) => t.blockedReason || t.status === 200), "every other provider turn succeeded");
  assert.equal(r.timedOut, false);
  assert.equal(r.cleanup, true);
  assert.equal(r.storeIntegrity.existingRowsUnchanged, true);
  assert.equal(r.storeIntegrity.postCleanupExistingRowsUnchanged, true);
  assert.equal(r.storeIntegrity.unintendedWritesCount, 0);
  assert.equal(r.storeIntegrity.cleanupVerified, true);
  assert.equal(r.storeIntegrity.quarantined, false);
  assert.ok(!r.storeIntegrity.unreadRowIds?.length && !r.storeIntegrity.postCleanupUnreadRowIds?.length, "every row was read");
}

// The original Pi plugin has no reader bundle: the run stops at the canary for exactly that reason, before any
// provider request, and cleans up.
export function originalPiHasNoReaders(r, providerRequests) {
  assert.equal(providerRequests, 0);
  assert.equal(r.phase, "canary");
  assert.equal(r.stage, "native bundle absent");
  assert.equal(r.cleanup, true);
  assert.equal(r.status, "rehearsal:blocked");
}
