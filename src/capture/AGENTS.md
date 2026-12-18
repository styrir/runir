# Capture DOX - Extraction And Continuity Writes

## Purpose

Capture-side memory ingestion: prompt/context assembly, LLM extraction and segmentation, salience/continuity compression, enrichment, and project-state warming.

## Ownership

- `extraction/capture.ts`: extract facts and route them through write arbitration.
- `continuity/**`: session salience, project-state warming, session diff/compression, continuity prototypes.
- `enrichment/`: memory enrichment and metadata shaping.
- `capture-context-assembler.ts`: request context assembly for capture calls.

## Local Contracts

- Capture creates independently true facts; avoid compounded multi-fact units when extraction granularity matters.
- All durable memory writes must pass through write arbitration; do not bypass `src/storage/writes/write-arbitrator.ts`.
- Preserve raw evidence/spans where existing contracts expect them; do not prettify raw system/model outputs in test artifacts.
- Capture context packets may retain the private processing-lineage carrier on internal `SearchHit` arrays for later governed processors; capture responses and debug summaries serialize only the established counts, timing, IDs, units, and rejection fields.
- Capture can skip quietly for no messages or return a successful empty extraction for no extractable facts. A missing API key without a fixture override returns HTTP 503 with `skipped: true`, `reason: "no capture API key"`, and `retryable: true`; extraction failures must remain retryable without crashing the agent turn.
- Clients may post a backlog again after a timeout. With the source store on, turns whose extraction completed stay out of the extraction and entity prompts; only the opening user message of an exchange with new turns is repeated, shortened and only when the new turns leave room. The entity prompt holds only messages selected for extraction, so `EXTRACT_MAX_CHARS` bounds both.
- Service intelligence stays here/in service modules, never in client plugins.

## Work Guidance

- Trace capture and storage code before changing capture/write flow or write arbitration.
- Check neighboring extraction tests before changing prompt shape, JSON parsing, thresholds, or salience behavior.

## Verification

- Focused capture changes: run relevant `capture`, `session-capture`, `salience`, or `write-arbitrator` tests.
- Any `src/` capture change followed by live `/hooks/capture` probe requires hard service restart first.
- Broad capture behavior changes should include `npm run typecheck` and targeted Vitest coverage.

## Child DOX Index

This subtree has no child AGENTS.md files yet.
