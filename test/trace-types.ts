import type { TraceLifecycleEvent } from "../src/recall/selection/retrieval-trace.js";

// Compile the public event shapes exhaustively. No runtime fixtures or fake timestamps.
export const events = {
  stage_start: { type: "stage_start", stage: "vector_search", inputCount: 10, tStartedMs: 1 },
  stage_end: { type: "stage_end", stage: "vector_search", outputCount: 8, droppedCount: 2, durationMs: 5 },
  recall_decision: { type: "recall_decision", decision: "accept", entryId: "mem-1" },
  memory_committed: {
    type: "memory_committed",
    memoryId: "mem-1",
    lockKey: { factKey: "fact:f", continuitySubjectKey: "subj:s" },
    outcome: "create",
    committedAtMs: 1,
  },
  memory_indexed: { type: "memory_indexed", memoryId: "mem-1", indexedAtMs: 2 },
} satisfies { [K in TraceLifecycleEvent["type"]]: Extract<TraceLifecycleEvent, { type: K }> };

type Commit = Extract<TraceLifecycleEvent, { type: "memory_committed" }>;
export const outcomes = { create: true, "merge-update": true, supersede: true } satisfies Record<Commit["outcome"], true>;
