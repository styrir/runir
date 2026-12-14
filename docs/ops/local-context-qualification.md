# Local project context qualification · 14 December 2026

**Opt-in only, external SurrealDB 3.1.4, Node 26.13.1, revision 1bc8a03.**
No deployment, source-recall change, remote transport or embedded release.
The replay below checks the legacy recall path; it does not exercise the
new tool. The separate route, ranking and packaged-client checks cover
that boundary. No single test ran a real host session against a live corpus.

## Replay and provenance

Follow [the disposable replay procedure](replay-storage-isolation.md) with
`--source-recall=all`. In the generated `latest-live.json`, 16 scenarios
passed (124 turns in each of off, shadow, on and on-repeat). The shadow → on
comparison had 51 turns with excerpts, 2,892 estimated excerpt tokens and
six exact-detail recoveries. Three positive controls passed. No excerpts
escaped across the 12 ineligible cases (different user, mismatched path,
different session or evidence-only link), no leaks in three correction
cases and no forbidden-fragment hits. These are synthetic data, not a
claim that all historical links are valid.

**Order is not identical across source modes.** Both shadow → on and
off → on reported six unexplained changes; on → on-repeat reported zero.
Across core, client-scoped and prefer-client runs on turns 18 and 23,
positions one and two exchanged the same two generated recent-work facts.
No selected member changed. The harness detects a linked boost only for
a newly selected fact, so an order-only swap cannot get that label.

Control at 45bb777: in a disposable copy replace only the assignment
calling `enrichLinkedExactQaHits` in `src/recall/query/memory-query.ts`
with `const rrfHits = rrf.value;`, then repeat all modes. The observed
changes fell from 6/6/0 to 0/0/0, still with 51 excerpt turns and all
safety checks passing. Restoring the call and rerunning at 1bc8a03
returned 6/6/0. This isolates the pre-existing source-on exact-question
score adjustment, not a change to the context adapter. Do not treat this
as approval to activate source recall. To check the order-only claim:

```js
const { comparison: c } = require("./.styrir/analysis/replay-harness/latest-live.json");
for (const pair of [c.headline, c.secondary]) {
  const swaps = pair.turns.filter(t => t.changedSelection);
  require("node:assert/strict").equal(swaps.length, 6);
  for (const { selectedBefore: [a,b,...rest], selectedAfter } of swaps)
    require("node:assert/strict").deepEqual(selectedAfter, [b,a,...rest]);
}
```

## Context boundaries and rollback

Run with a disposable HOME and no inherited credentials, from the checkout:

```sh
node_modules/.bin/vitest run src/app/context-authority.test.ts \
  src/app/__tests__/context-diagnostics.test.ts src/__tests__/project-context.test.ts \
  src/mcp/__tests__/server-stdio.test.ts test/processing-lineage-query-native.test.ts
```

16/16 passed. Native ranking fixtures checked grant-scoped cuts and
reclassification. Assembly preserved order and source identity at the
serialized Unicode budget boundary. Cross-grant requests returned 403;
invalid fields returned 400 before querying. Expiry during a read withheld
the result. The route's console log/warn/error spies captured zero calls;
the diagnostics snapshot excluded the injected private canary, including
dynamic keys. This checks application diagnostics, not host logging.

The [installed-client matrix and commands](mcp-compatibility.md) at
989106d cover unchanged packages and client harness. Pi and the reference
SDK received the same fixture text and semiote source on both packages,
both revisions, at 128 tokens; 15 returned the empty truncated envelope
and 14 was rejected before HTTP. A dropped connection did not break store.

If a regression or leak appears, disable the service context flag and
restart (route returns 404); remove the adapter enable flag and recipient
token and restart stdio (only store listed). The rollback fixtures verified
store calls still succeeded, legacy routes rejected context credentials
and both local hook contracts passed. Leave existing storage, store keys
and recall settings unchanged.
