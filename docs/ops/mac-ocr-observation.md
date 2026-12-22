# Minni OCR observation contract

This document defines the `screen-ocr/v1` storage sidecar owned by Minni. It
preserves provenance for newly captured Vision OCR without creating a second
text store or making a source-accuracy claim.

## Ownership and storage

`MinniCore` owns one optional `event_observations` row for each newly captured
OCR event. The existing `events` table remains the compatibility view: its
`text`, keyframe/delta flags, FTS index, IDs, anchors and retention behavior
remain the source of raw event recall. The sidecar stores bounded metadata in
`payload_json` and never stores screenshot or thumbnail pixels, candidate text,
alternate candidates, unmasked text or an unmasked hash.

The sidecar is installed atomically with a persistent `AFTER DELETE` trigger.
Its foreign key is `ON DELETE CASCADE`; the trigger also removes the sidecar
when a migrated database is opened by an older connection with foreign-key
enforcement off. New `RestoreCopy` connections enable and read back
`PRAGMA foreign_keys=ON` before `BEGIN IMMEDIATE`, and require a clean
`PRAGMA foreign_key_check` before and after a retraction.

Old events, imported events, malformed payloads, unsupported future schema
versions and old snapshots remain usable. An invalid or unknown sidecar is
omitted as metadata while its base event remains recallable. Old snapshots may
lack the sidecar table; new snapshot verification counts it when present.

## Acquisition and metadata

`OCRObservationAcquisition` is an ephemeral, non-`Codable` input. It may carry
the Vision strings only long enough for Minni to verify that the region and
candidate join, after the common credential and bullet masking transform,
equals the gated capture text. It is never persisted or logged. The stored
`StoredOCRObservationV1` contains:

- channel `screen-ocr`, a SHA-256 of the full credential-masked Vision string,
  and the local wall-clock screenshot interval;
- the effective Apple Vision request engine, revision, recognition level,
  language-correction flag, automatic-language flag and bounded request
  language configuration. These languages are request settings, never a
  detected-language claim;
- capture scope, captured-image pixel size, and each region's pixel size and
  exact crop rectangle in captured-image pixel coordinates;
- region-local Vision normalized lower-left bounding boxes and top-candidate
  scores labeled `vision-candidate-score`, with explicit coverage and omitted
  counts;
- `sourceClipStatus=unknown`, `sourceTextCompleteness=unknown`, explicit
  collector coverage, `identityScope=none`, and
  `timeMeaning=local-capture-interval-not-message-sent-time`.

The metadata does not infer a message, sender, channel, chat or message ID,
reply/edit relation, sent time, text offset, detected language or full-chat
coverage. `storedTextScope` is explicitly
`full-recognized-keyframe-or-novel-lines-delta`, and
`textToObservationMapping` is explicitly `none`. The internal full-text hash
is storage lineage only and is not part of any consumer-facing wire shape.

The sidecar keeps at most 32 regions, 256 text observations, 16 request
language tags of at most 64 UTF-8 bytes each, and 65,536 UTF-8 bytes of JSON.
It retains the deterministic framework-order prefix and records omitted
counts and partial coverage. Invalid geometry/confidence is omitted and marks
partial invalid coverage; values are never clamped or invented.

## Formatting and lineage

Credential masking runs once over the full Vision string before the event
payload, comparison keys and sidecar hash are derived. Keyframes retain the
exact masked Vision string. Deltas choose novelty using whitespace-collapsed
comparison keys but store each selected line exactly as the masked Vision
string returned it, including tabs, leading/trailing spaces and indentation.
The contract preserves what Vision returned; it does not recover source
formatting or prove OCR source accuracy.

The first v1 OCR capture creates a new full keyframe even if a legacy OCR row
has the same text. An exact formatted v1 repeat is a near duplicate. After a
v1 predecessor exists, indentation, blank-line, ordering, removal and repeated
line multiplicity changes create a full keyframe when normalized novelty is
empty; semantic additions remain exact-line deltas. A colliding event ID can
never decorate or replace an existing event with a sidecar.

Before any v1 hash, anchor or delta participates in lineage, Minni reads the
current Minni OCR scope without SQLite JSON extraction and requires every
observable row from the newest keyframe through the current row to have its
event-owned sidecar column at the current schema version and to pass
`StoredOCRObservationV1.decodeSupported`. A malformed, future, wrong-channel,
semantically invalid or missing sidecar is a lineage barrier: the next v1
capture writes a fresh full keyframe and does not walk older lineage or skip
over a later invalid intermediate row. An entirely vanished historical event
has no tombstone in this schema and is outside this observable-gap contract.

## Recall boundary

Timeline and search wire shapes carry no observation metadata. Raw `get_events`
may add an optional metadata-only projection for a supported sidecar, with the
internal hash omitted. This contract introduces no summary, memory ingest or
external route.
