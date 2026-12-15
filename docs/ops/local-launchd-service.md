# Local dogfood service — `com.runir.local` (launchd)

The local Runir instance on **:7700** that we "eat our own dogfood" against is managed by a user LaunchAgent. The plist lives at `~/Library/LaunchAgents/com.runir.local.plist` (NOT in this repo); this doc is the canonical reference + reload procedure.

## The orphan-leak bug (fixed 2026-06-01, `Rúnir-x41m.8`)
The old `ProgramArguments` ran the **Volta node shim** (`~/.volta/bin/node`):
```
/bin/zsh -lc 'cd <repo> && set -a; source .env; set +a; exec <home>/.volta/bin/node --import tsx/esm index.ts'
```
The Volta shim **fork+execs** the real node, so launchd tracked the *shim* while the real server ran as its child. On `kickstart -k`, launchd killed the shim but the child got reparented to init (ppid=1) and kept squatting :7700 → an orphan accumulated on **every restart** (cleaned 20+ across sessions). A second cause: the SIGTERM handler closed the DB but never the HTTP server, so the port lingered until SIGKILL.

## The fix
1. **Plist + wrapper** — launchd executes the machine-local
   `~/Library/Application Support/runir/runir-launchd-wrapper.sh`. The wrapper
   is the operator's own file and is not in this repository. It obtains credentials independently,
   exports the provider key and source HMAC, and `exec`s the real Node binary with
   `--import dotenv/config`.
   - launchd's tracked PID remains the listener PID;
   - the current provider/model profile is pinned in the wrapper; other settings
     come from `RUNIR_ENV_FILE` (default `$RUNIR_ROOT/.env`), explicitly exported as
     `DOTENV_CONFIG_PATH`;
   - credentials come from the operator's secret manager and are never written to disk;
   - logs go to
     `~/Library/Application Support/runir/logs/runir-local-launchd.{out,err}.log`.
2. **Graceful shutdown** (`src/app/shutdown.ts` + `registerShutdownHandlers`) — on SIGTERM/SIGINT: stop consolidation → `server.close()` → `await db.close()` → `exit(0)`, with a force-exit backstop. Releases :7700 promptly so launchd restarts cleanly instead of waiting for SIGKILL.

## Safe reload procedure (after editing the plist)
Do NOT use `kickstart -k` for the *transition off the old broken plist* — it can orphan the child. Use:
```
uid=$(id -u)
launchctl bootout gui/$uid/com.runir.local            # stop current job
lsof -ti tcp:7700 | xargs -r kill -9                   # kill any lingering listener (the orphan)
plutil -lint ~/Library/LaunchAgents/com.runir.local.plist
launchctl bootstrap gui/$uid ~/Library/LaunchAgents/com.runir.local.plist
curl -s --retry 25 --retry-delay 1 --retry-all-errors http://localhost:7700/health
# verify: launchd tracked pid == the :7700 listener pid (no shim in between)
```
Once the fixed plist is installed, ordinary restarts are just `launchctl kickstart -k gui/$uid/com.runir.local` (now clean — no orphan).

## Canonical ProgramArguments
```xml
<key>ProgramArguments</key>
<array>
  <string><home>/Library/Application Support/runir/runir-launchd-wrapper.sh</string>
</array>
```

Pinned plist `EnvironmentVariables`: `PATH`, `PORT`, `RUNIR_ROOT`,
`RUNIR_RECALL_RELEVANCE_FLOOR`, `RUNIR_SUPERSEDE_SHADOW`, and
`RUNIR_VERBATIM_CODE_SHADOW`. The rest of the non-secret service environment
comes from `.env`.

## Writing a wrapper

Keep the wrapper outside the checkout, because it names your secret manager and
your chosen models. It needs to:

1. change to `RUNIR_ROOT` and export `DOTENV_CONFIG_PATH`;
2. export the provider key and `RUNIR_SOURCE_HMAC_KEY` from your secret manager,
   with a time limit on each lookup. Start both as empty strings, so a failed
   lookup cannot fall back to a stale `.env` value;
3. leave secret-manager login values out of the service environment;
4. export the model settings you want to pin;
5. `exec` the real Node binary.

If a lookup fails, print a warning without the value and still start the service.
Reads keep working. A missing source key keeps source writes closed, and a missing
provider key leaves capture to be retried.

After installing a wrapper, use the reload procedure above. Check that launchd's
tracked PID equals the listener PID, that the service is ready, and that a real
hook can capture and recall.

## Model settings

`EXTRACT_MODEL` is capture-only. `RUNIR_THINK_MODEL` selects the `/memory/think` model.

Do not use `RUNIR_EXTRACTOR_MODEL` for a capture-only promotion. It is a legacy
shared fallback and also feeds topic segmentation, entity extraction,
continuity, and `/memory/think`.

## Schema integrity repair during deployment

The [offline repair](../../scripts/repair-schema-integrity.surql) is a separate operator action. Service startup upgrades the session watermark index and enforces graph endpoints. It never runs the offline repair.

1. Drain every source spool, verify there is no queued or in-flight capture, then stop writers. Pending links without a stored turn will become unavailable. Do not run against a partial restore or a database with outstanding spool work.
2. Take a fresh backup and rehearse the transaction on an isolated full restore. Confirm the namespace and database before applying the same file with SurrealDB 3.1.4. Use one connection for the entire file. Check every statement and the commit result. An error requires investigation before proceeding.
3. Review the four counts. The transaction preserves source identity metadata but marks mismatched links unavailable, removes mention edges whose semiote is absent and clears the exact historic self-reference on inactive records. A second run should report all zeros.
4. Start the updated service without older writers. Verify the session-watermarks and entity-tables readiness checks and the unique index on (session_key, user_id). Each pair must retain its greatest message count, with the most recent timestamp breaking ties. The old delete-and-create writer is unsafe alongside the new writer. If reverting the deployment, keep writers stopped while restoring the pre-repair backup.
