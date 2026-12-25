# Turn-by-turn evidence index: final state

Sanitized copy, 25 December 2026, of the evidence index kept outside the repository. Tracker ids and local paths are
removed; each row names the record and the commit that approved it. Product revision for every record:
`2a09ef2c90e862ea56004ffcc8de5c661a6936af`. The decisions are in
[`../turn-by-turn-memory-decisions.md`](../turn-by-turn-memory-decisions.md).

| Question or prerequisite | Record | Approved commit | State | Decision |
|---|---|---|---|---|
| Shared observation | the one file commit `92304a6e` adds under `docs/ops/` | `92304a6e` | Satisfied | Prerequisite |
| Shared reference labels | the one file commit `5aa655bc` adds under `docs/ops/` | `5aa655bc` | Satisfied | Prerequisite |
| 1 · Work improved | `docs/ops/remembered-assignment-live-edit.md` | `24e625b6` | Satisfied | Not decided: Block 2 and lane reversal unmeasured (follow-up filed) |
| 2 · Misleading evidence | `docs/ops/misleading-evidence-matched-comparison.md` | `a706e967` | Satisfied | Keep current behaviour |
| 3 · Right turn | the one file commit `16a004f5` adds under `docs/ops/` | `16a004f5` | Satisfied | Keep prompt-submit triggers; a later trigger not decided |
| 4 · Silence | `docs/ops/store-scale-silence-evaluation.md` | `4721c385` (corrected on recheck 2026-12-25: offline client-skip split; first approved at `1f00562a`) | Satisfied | Keep the default floor; findings go to the weak-match contract |
| 5 · Repetition and retention | `docs/ops/turn-retention-evaluation.md` | `fe784a31` | Satisfied | Fresh recall every turn, no reuse; Forget gap in project state filed as a code follow-up |
| 6 · Direction changes | `docs/ops/turn-direction-evaluation.md` | `e3de97ea` | Satisfied | Keep current-prompt recall; no switch detector |
| 7 · Correction lag | the one file commit `dadceeef` changes under `docs/ops/`, corrected by `d553b621` | `d553b621` (corrected on recheck 2026-12-25: ambiguity flagging marked not measured; first approved at `dadceeef`) | Satisfied | Keep correction paths; fixes routed to the change-notice and kept-both contracts; ambiguity flagging not measured, follow-up filed |
| 8 · Host cost | `docs/ops/phase1-host-cost-and-pi-cache.md` | `52451888` | Satisfied | Not decided: billed usage and cache unmeasured |

Billing: on 24 December the operator allowed either subscription or paid billing ("You can use either/or on the
subscription or paid plan. Just make it work"), and the goal's acceptance records it. Live model calls by record: 33
(Q1), 18 (Q2), 6 (Q7), 3 (Q5). Each record reports cost 0 or no debit, as the provider recorded it.
