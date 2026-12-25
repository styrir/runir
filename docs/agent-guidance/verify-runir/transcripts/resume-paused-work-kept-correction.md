# Paused migration after capture starts linking kept corrections

On 25 December 2026 the [paused-work recipe](../features/resume-paused-work.md)
returned the same lines before and after the [pairing change](../../../ops/change-notice-pairing.md).
The pause was marked, the upgrade dated and the control plain. This checks
an unlinked pair. The Lark route test exercises a stored link.

Each column used a fresh embedded store, fixture facts and local Nomic embeddings
with Node 26.15.1. All Doctor checks passed. The run names below omit the common
`.styrir/runs/verify-runir-2026-12-25T` prefix. The final row identifies the
product diff by the digest reported by Doctor.

| Revision | Journey | Control |
| --- | --- | --- |
| `0dbdb306` | `12-42-47-917Z` | `12-43-09-792Z` |
| `0dbdb306` + `eb6cb92ea4d6` | `12-48-18-962Z` | `12-48-59-271Z` |

## Journey

The final run returned HTTP 200 on each call. Identifiers are shortened to
eight characters and source excerpt separators are shown as spaces.

```text
POST /hooks/capture  session-1-paused.json    create a3982fc5
POST /hooks/capture  session-2-upgraded.json  create e69c3708
POST /hooks/recall   session-3-question.json  count 2
```

The two memory lines from `prependContext` were identical in both runs.
The stored content, order and scores also matched (0.8413 and 0.5722, rounded).

```text
- [Recorded 2026-12-25. A later memory in this list records a change that may bear on this.] The Orders API v2 migration is paused because customer Northwind still runs client 3.2, which needs the XML responses that v2 removes.
- [Recorded 2026-12-25.] Customer Northwind finished upgrading from client 3.2 to client 4.1, which reads JSON.
```

The two source excerpts included the user's message for `e69c3708`.

> Northwind finished upgrading from client 3.2 to client 4.1 this morning. Client 4.1 reads JSON.

`GET /memory/get/e69c3708` returned the upgrade. `GET /memory/lineage/a3982fc5`
returned one active pause. Recall made no claim that resuming was safe.

## Control

```text
POST /hooks/capture  session-1-paused.json    create b0d02750
POST /hooks/recall   session-3-question.json  count 1
- The Orders API v2 migration is paused because customer Northwind still runs client 3.2, which needs the XML responses that v2 removes.
```

Both controls returned only the pause and its source. All four services were
stopped and their temporary homes removed. The evidence covers service output.
No extraction model or host agent ran.
