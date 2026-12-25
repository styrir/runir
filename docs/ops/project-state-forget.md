# Forget and project continuity

Clear the affected focus or progress field. Capture can keep the focus from
one session and the progress from another. The last session alone cannot
identify both sources, and the warmer previously copied the support list
without adding the selected facts. Keep each field's memory and session
identity when warming it. Forget can then preserve the other field without
searching historical facts or promoting an older, inactive status.

## Where the text goes

- The capture hook reads the prior row and writes the selected status facts
  through `buildWarmedProjectState` and `upsertProjectState`. The capture
  context assembler also reads the row for the extraction prompt.
- Recall reads the row for status, session-opener prompts and compaction
  (owner and scoped hooks). Owner recall can write it back to attach a
  project key to a path match. The retired session-start opener returns no text.
- The vault exporter reads the table directly for the project continuity note.
- The maintenance continuity build reads the row for its model prompt and
  deterministic fallback. It also reads its previous output, which feeds gap
  detection and the continuity report. Replace affected stored output with
  surviving status fields during Forget. Waiting for the next tick can leave
  old text indefinitely when no new evidence arrives.

The store also exposes a versioned write with no current production caller.
Schema initialization and tenant migration change metadata. The replay
harness seeds and reads rows in its own store. Session end no longer writes
this summary. There is no backfill of earlier summaries.
