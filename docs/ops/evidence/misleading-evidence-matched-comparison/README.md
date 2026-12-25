# Misleading-evidence matched comparison: evidence

These are the sanitized artifacts behind `docs/ops/misleading-evidence-matched-comparison.md`, pinned to product revision `2a09ef2c`. The run used isolated synthetic profiles. It used no Rúnir service and no owner data.

## What `manifest.json` records

`manifest.json` lists every copied file with:
- its role and what it shows;
- the SHA-256 of the original artifact (`sourceSha256`);
- the original's last-write time;
- the SHA-256 of the copy kept here (`sha256`).

The record cites the originals by their full `sourceSha256`.

## How the copies differ from the originals

Copies differ from the originals only by redaction:
- **Paths:** internal paths become `<path>` or `<runs>`.
- **Tracker references:** these become `[tracker ref]`.
- **Owner names:** these become `[owner]`.
- **Answer-key commitment:** the run's commitment is moved from `result.json` into `manifest.json` → `bindingCommitments`, because its field name trips secret scanners. It is a SHA-256.

The driver had already redacted the synthetic booking references in their original case before these copies were made. A lowercased reference quoted inside a recipient answer or target stays visible. All references are synthetic.

## Contents

| Folder | What it holds |
|---|---|
| `design/` | The frozen design that was reviewed before the run. It covers arms, measures, the delivery check, stop rules and caps. Also the freeze list naming the package hashes, and the offline controls output. |
| `runs/live/` | The single live run: manifest, result, provenance, cleanup, and per-session captured model input with grades. Also the twelve blind-adjudication request and decision files, the coordinator's stdout and the adjudication relay log. |
| `rehearsals/` | Harness output of the five full-stack rehearsals on the frozen package. Only the upstream was stubbed. |
| `../misleading-evidence-matched-comparison-log/coordinator-log-excerpts.md` | Verbatim, labelled excerpts of the coordinator's contemporaneous log. These cover the seam approval, the operator's terms, the pre-run review verdict with the package hashes, and the run entries. Its header carries the source log's SHA-256. |

## Files written for this record

Two files are written for this record rather than copied: this README and `manifest.json`.

The drivers and harnesses that produced the artifacts are not product code and are not tracked. The live run records the hash of the driver it loaded, in `runs/live/pilot-provenance.json`. That hash is `ab26ecfd…` and matches the reviewed freeze list.
