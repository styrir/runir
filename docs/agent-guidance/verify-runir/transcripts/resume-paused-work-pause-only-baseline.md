# Paused migration recalled alone, before the fix

On 25 December 2026 the [paused-work recipe](../features/resume-paused-work.md) and its
pause-only variant ran on the starting revision `c6642437`. The variant failed: the pause
came back alone and plain, exactly as in the control, as if nothing had changed.

Each run used a fresh embedded store, fixture facts and local Nomic embeddings with
Node 26.15.1. Doctor reported the commit and no uncommitted product code. Run names
omit the common `.styrir/runs/verify-runir-2026-12-25T` prefix.

| Revision | Journey | Control |
| --- | --- | --- |
| `c6642437` | `13-22-46-113Z` | `13-23-10-895Z` |

## Journey

Every call returned HTTP 200. Identifiers are shortened to eight characters.

```text
POST /hooks/capture  session-1-paused.json              create 9da71bcf
POST /hooks/capture  session-2-upgraded.json            create d35a4746
POST /hooks/recall   session-3-question.json            count 2 (0.8413, 0.5722)
POST /hooks/recall   session-3-question-pause-only.json count 1 (0.8413)
```

The original question returned both lines, marked by the in-list slot rule:

```text
- [Recorded 2026-12-25. A later memory in this list records a change that may bear on this.] The Orders API v2 migration is paused because customer Northwind still runs client 3.2, which needs the XML responses that v2 removes.
- [Recorded 2026-12-25.] Customer Northwind finished upgrading from client 3.2 to client 4.1, which reads JSON.
```

The pause-only question (the same words with `"tags": ["blocker"]`) returned:

```text
- The Orders API v2 migration is paused because customer Northwind still runs client 3.2, which needs the XML responses that v2 removes.
```

Its one source excerpt was the user's pause message. `GET /memory/get/d35a4746` returned
the upgrade. `GET /memory/lineage/9da71bcf` returned one entry, active. Nothing in either
recall said the pause was wrong or that the migration was safe to resume.

Why: capture stored no `kept_both` link. The pause and the upgrade embed at cosine
0.72 to 0.77, and capture linked a kept correction only to a match in the merge band
(0.85). Without a link, a lone endpoint has nothing to note.

Before choosing the variant, 13 rewordings of the question were tried on a separate
instance. All returned both facts, with the upgrade scoring as low as 0.4353. The 0.55
relevance floor judges only the top hit, so in a two-fact store a lone pause comes from a
recall filter (`tags`, `since`, `tier`, `confidence`) or from other facts filling topK.

## Control

```text
POST /hooks/capture  session-1-paused.json              create 970b0d6b
POST /hooks/recall   session-3-question.json            count 1 (0.8413)
POST /hooks/recall   session-3-question-pause-only.json count 1 (0.8413)
- The Orders API v2 migration is paused because customer Northwind still runs client 3.2, which needs the XML responses that v2 removes.
```

Both questions returned the same plain line. `GET /memory/lineage/970b0d6b` returned
one entry, active. Both services were stopped and their temporary homes removed. The
evidence covers service output. No extraction model or host agent ran.
