# Rúnir’s ideal state

**You can pick up work in any agent without explaining it all over again.**
The agent knows what matters for the next decision, can show where that
knowledge came from, and knows when the record runs out.

Today, Rúnir gives agents [per-turn recall, capture and cited answers](README.md#what-it-does).
The standard below describes the experience we want across people, tools and time.
It includes team memory as a design target.

## Imagine coming back to a problem

Weeks after investigating a duplicate charge, you open a different agent and
ask, “Can we retry this write when the connection drops?”

Rúnir brings back the distinction that changes the answer. The team allows a retry
when the request never left the client. If the server may have committed the
write, check the outcome first. You can open the incident that exposed the
risk, the review that rejected unconditional retries and the regression test
that protects the fix.

“Is the fix live?” gets a different answer. The change merged on Tuesday.
There’s no deployment evidence. Production status is unknown.

A teammate joining months later can recover that reasoning from shared work,
even after you leave. Your private conversation about the incident stays yours.

## What must hold

- **Recall earns its place.** Give the agent the smallest amount of context
  that changes what it should do or ask. Keep the evidence available for a
  closer look. When nothing helps, return nothing.
- **Understanding accumulates.** Connect decisions to their reasons, rejected
  alternatives and observed outcomes across sessions. A pattern can suggest
  a lesson. Only an authorized decision can make it a rule.
- **Time changes the answer.** Distinguish what someone proposed, what the
  team decided, what merged and what is running. Preserve enough history to
  explain why yesterday’s answer was different. Surface unresolved conflicts.
- **People control their memory.** Individuals own their personal history
  across tools and jobs. They can inspect, correct, export and delete it.
  Teams build memory from authorized shared records. Access restrictions
  follow the evidence into summaries, inferences and citations.
- **Rúnir supplies context.** The person and their agent decide what to do.
  Remembering a past instruction grants no permission to act today.
- **Your history is ready when you are.** Opening Rúnir shows what it
  already knows at once. Reading, indexing and clean-up happen in the
  background and never make you wait. Anything not read yet is marked as
  such, so a gap never looks like nothing happened.

## How we know we’re closer

Replay the same work in a fresh session with and without Rúnir. Check what
the person had to repeat, what the agent decided and which sources support
the answer. Then change one fact at a time.

| Change to the record | Expected result |
| --- | --- |
| Ask about an unrelated task in the same project. | The retry incident stays out of context. |
| Add a rollout plan, then a deployment receipt. | Only the receipt establishes deployment, and only for the environment it names. |
| Approve retries for writes with idempotency keys. | A keyed write gets the new guidance. An unkeyed write still gets the warning. |
| Correct a mistaken incident date. | The next agent uses the correction without prompting. |
| Revoke access to the sole source of a conclusion. | Neither the conclusion nor a hint about the restricted source appears. |
| Delete a personal note and rebuild memory. | No summary or index brings the note back. |
| Open the app after a week away. | The first screen appears at once. Today is complete within seconds, and older time not yet read is marked. |

A faster answer that invents certainty or exposes private information fails.
When real work reveals a new way to fail, add the case to the
[replay checks](scripts/source-layer/README.md#turn-by-turn-recall-release-check). Revise this standard when
we learn that the desired experience itself has changed.
