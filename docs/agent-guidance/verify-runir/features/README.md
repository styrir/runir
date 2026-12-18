# Rúnir verification map

Read this index, then follow the matching feature file. Each recipe states what a user
should see, including where the product does not do that yet.

## Baseline preconditions

- `scripts/verify-runir.mjs up` has printed a run directory, used below as `$RUN`.
- `scripts/verify-runir.mjs doctor "$RUN"` reports `"ok": true`.
- Each recipe starts on a fresh instance. Earlier facts change arbitration and ranking.
- `$IN` stands for `docs/agent-guidance/verify-runir/inputs`.

## Driving conventions

- Send every request through `scripts/verify-runir.mjs call`. It refuses an instance this
  run did not start and saves the evidence.
- Use the input files unchanged. All data is synthetic.
- Wait two seconds between the last capture and a recall that should cite sources. Source
  links are written just after the capture response. If `sourceExcerpts` is missing,
  repeat the recall once before reporting a failure.
- Excerpt text uses an invisible separator (U+2063) instead of spaces. A search for
  `finished upgrading` misses the excerpt. Search for a single word.

## Features

| Feature | Status when last driven |
| --- | --- |
| [Pick up paused work](resume-paused-work.md) | Passes |
| [Correct a recorded value](correct-a-value.md) | Passes |
| [Correct a value with an explicit save](correct-a-value-by-store.md) | Passes, with a named replace. Known gap: a kept-both pair is still shown unmarked at recall until a caller names the old fact. Marking the pair is separate follow-up work |
| [Read the source behind a fact](source-excerpts.md) | Passes |
| [Stay quiet and keep users apart](quiet-recall.md) | Passes |
| [Forget and restore a memory](forget-and-restore.md) | Passes |

Not mapped yet: cited answers (`POST /memory/think`, needs a paid model), the explicit
save tool used by plugins (only its route is mapped), session end, compaction recall and the plugin hooks.

## Feature entry contract

Each file has a title, one paragraph on what the user gets, then four sections:
`Sub-features`, `How to get to it (user POV)`, `Driving it with verify-runir` and
`Gotchas`. Update the recipe in the same change that alters the behavior. A change that
alters a recipe's status updates the table above in that same change.
