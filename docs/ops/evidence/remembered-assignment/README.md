# Remembered-assignment pilot evidence

These are sanitized run artifacts behind `docs/ops/remembered-assignment-live-edit.md`, pinned to product revision `2a09ef2c`. Every run used isolated synthetic profiles and a disposable service, and none used owner data.

`manifest.json` lists each copied file with:
- its role and what it shows;
- the SHA-256 of the original run artifact (`sourceSha256`);
- the original's last-write time;
- the SHA-256 of the copy kept here (`sha256`).

The record cites the originals by their full `sourceSha256`.

Copies differ from the originals only by redaction:
- internal paths are replaced with `<path>` or `<runs>`;
- tracker references are replaced with `[tracker ref]`;
- owner names are replaced with `[owner]`;
- each run's answer-key commitment, a SHA-256, is moved from the result into `manifest.json` → `bindingCommitments`, because its field name trips secret scanners.

The drivers had already redacted the synthetic booking references in the run artifacts before these copies were made.

Two files here are written for this record rather than copied:
- `freeze.json` gives, for every live attempt, the frozen package hash, the file's last-write time, the review that cleared it and the run's start.
- This README.

The original artifacts stay in the ignored workspace until the Phase 1 closeout. The harnesses and drivers that produced them are not part of the product and are not tracked. Each run records the hash of the driver it loaded.
