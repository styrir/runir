# Turn-retention evaluation evidence

Sanitized run artifacts behind `docs/ops/turn-retention-evaluation.md`, pinned to product revision `2a09ef2c`.
Every run used isolated synthetic profiles and a disposable service; none used owner data.

`manifest.json` lists each file with its role, what it shows, the SHA-256 of the original run artifact
(`sourceSha256`) and the SHA-256 of the copy here (`sha256`).

Copies differ from the originals only by redaction:
- internal paths, tracker references and owner names are replaced with bracketed placeholders;
- digests of ephemeral credentials are replaced;
- fixture tokens are replaced in plans only, because the same values appear in the results.

The harnesses that produced these files are not part of the product and are not tracked. Each run's plan
and freeze manifest record the harness hash it ran with.

| Folder | Role |
|---|---|
| `claude-continued-session-baseline/` | Live Claude Code three-turn continued session: an ordinary arm and a simulated-incremental arm (stub model, isolated service). Includes the redacted host requests and an offline per-message audit. |
| `same-request-counterfactual/` | Offline matched same-request byte comparison. |
| `offline-retention-controls/` | Fail-closed gate calibration and parity controls. |
| `host-hook-audit/` | Hook-only audit of Claude Code, Codex and Pi, and the three-axis design. |
| `pi-staged-projection/` | In-process Pi staged-projection controls (hook seam only). |
| `service-forget-derived/` | Isolated service: Forget, derived facts, passages and intervening recall (R01–R16), with each request. |
| `service-restart/` | Isolated service restart: persistence, parity and restart-boundary grant withdrawal (SR01–SR16), with each request. |
| `shared-correction-outbound-step1/`, `shared-correction-outbound-step2/` | Results of a shared run from a sibling study: the matched continued pair and the matched fresh-host pair after a named correction. Cited as one shared observation, not independent replication. |
