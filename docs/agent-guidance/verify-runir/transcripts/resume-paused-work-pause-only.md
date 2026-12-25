# Paused migration recalled alone shows a recorded change

On 25 December 2026 the [paused-work recipe](../features/resume-paused-work.md) and its
pause-only variant ran on the submitted product code (`0328d81d`; later commits change
only documentation). The pause recalled alone now says that another memory records a
change. Its reason is unchanged and it stays active. The control stays plain.
The failing run is in the [baseline](resume-paused-work-pause-only-baseline.md).

Setup matched the baseline: fresh embedded stores, fixture facts, local Nomic
embeddings, Node 26.15.1, Doctor reporting the commit and no uncommitted product code.
Run names omit the common `.styrir/runs/verify-runir-2026-12-25T` prefix.

| Revision | Journey | Control |
| --- | --- | --- |
| `0328d81d` | `13-36-45-235Z` | `13-37-08-188Z` |

## Journey

Every call returned HTTP 200. Identifiers are shortened to eight characters.

```text
POST /hooks/capture  session-1-paused.json              create 5e781606
POST /hooks/capture  session-2-upgraded.json            create f5a8f7ad
POST /hooks/recall   session-3-question.json            count 2 (0.8413, 0.5722)
POST /hooks/recall   session-3-question-pause-only.json count 1 (0.8413)
```

Capture kept both facts and linked the upgrade to the pause. The pause was the one
recent fact in the upgrade's slot (`project:orders-api`, `subject:northwind`). The
pause-only question returned:

```text
- [Recorded 2026-12-25. Another memory records a change that may bear on this.] The Orders API v2 migration is paused because customer Northwind still runs client 3.2, which needs the XML responses that v2 removes.
```

The upgrade contributed no text. The one source excerpt was the user's pause message:

> Pause the Orders API v2 migration. Northwind still runs client 3.2, and that client needs the XML responses v2 removes.

With the original question, order and scores matched the baseline. The link adds the
difference sentence to both lines:

```text
- [Recorded 2026-12-25. A later memory in this list records a change that may bear on this. Another memory in this list records a different value.] The Orders API v2 migration is paused because customer Northwind still runs client 3.2, which needs the XML responses that v2 removes.
- [Recorded 2026-12-25. Another memory in this list records a different value.] Customer Northwind finished upgrading from client 3.2 to client 4.1, which reads JSON.
```

`GET /memory/get/f5a8f7ad` returned the upgrade. `GET /memory/lineage/5e781606` returned
one entry, the pause, `active: true`. Nothing in either recall said the pause was wrong
or that the migration was safe to resume.

## Control

```text
POST /hooks/capture  session-1-paused.json              create 1be802ba
POST /hooks/recall   session-3-question.json            count 1 (0.8413)
POST /hooks/recall   session-3-question-pause-only.json count 1 (0.8413)
- The Orders API v2 migration is paused because customer Northwind still runs client 3.2, which needs the XML responses that v2 removes.
```

Both questions returned the same plain line. `GET /memory/lineage/1be802ba` returned
one entry, active. Both services were stopped and their temporary homes removed. The
evidence covers service output. No extraction model or host agent ran.
