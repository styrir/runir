# Rúnir for Mac

The companion and menu app share the package with the session and desktop
backends. Building the package does not install or register either app.

- `RunirCompanion` shows the timeline, search and capture settings.
- [MinniApp](Sources/MinniApp/AGENTS.md) owns live capture. Follow the
  [OCR observation contract](../../docs/ops/mac-ocr-observation.md).
- [RunirCaptureSource](Sources/RunirCaptureSource/README.md) imports capture records.
- [RunirHarness](Sources/RunirHarness/README.md) checks adapters against invented data.

- `CSQLite`: the bundled SQLite that everything here uses ([its README](Sources/CSQLite/README.md)).
- `CPageLayout`: page-layout and search-mark helpers used by `MinniCore`.
- `RunirSources`: `ActivityStore`, session adapters (`claude-code`, `codex`,
  `pi`, `grok-build`, T3 attribution), project resolution, coverage ledger, and
  authorized pre-ranking session search/read queries ([its README](Sources/RunirSources/README.md)).
- `RunirSessionSearch` & `runir-session-searchd`: separate opt-in loopback
  session search/read authority, masking, grant/revision-bound opaque
  references, and HTTP server (never linked with `MinniCore`).
- `RunirReaderLink`, `RunirReader`, & `runir-reader`: owner session reader and
  health link ([reader README](Sources/RunirReader/README.md), [link README](Sources/RunirReaderLink/README.md)).
- `MinniCore` & `MinniCLI` (`minni`): desktop policy, masking, SQLite store,
  Pieces import, client registration, snapshots, and desktop MCP backend.

This repository is public. Never commit captured content, an import export,
tokens, signing identities, names of unpublished clients, or records from
anyone's Mac. Use invented text in tests.

## Must not change without a migration

An installed agent and its macOS permissions depend on these:

- bundle identifier `com.styrir.minni` and the signing identity;
- data directory `~/Library/Application Support/Minni/`;
- `config.json` and `consumers.json` in that directory, and their formats;
- desktop MCP on `127.0.0.1:39410/mcp` (always kept separate from
  `runir-session-searchd` and service port `7700`).

## Privacy rules

- App, window, site, and protected-folder gates run before any text or pixel
  read. The store checks current config again before inserting.
- App gate order: fixed floor, exclusions, deny, allow, undecided. The fixed
  floor covers credential apps and Obsidian; undecided apps are not captured.
- Settings that cannot be read stop capture.
- Credentials are masked before text is stored or served. Third-party contacts
  are also masked for cloud clients, except for addresses in `ownerEmails`.
- `runir-reader` and `runir-session-searchd` must never link `MinniCore` or
  desktop capture frameworks (`scripts/check-reader-dependencies.sh`).

## Storage and bundled SQLite

- `MINNI_DATA_DIR` overrides the desktop data directory. Always set it to an
  isolated disposable directory for tests, CLI runs, and development builds.
- Data directories are mode `0700`, files `0600`, excluded from Time Machine.
- Use SQLite ONLY through `import CSQLite`, in every target and test. macOS's
  system SQLite in the same process drops file locks, so `BundledSQLiteTests`
  and `scripts/check-sqlite.sh` fail when any target links it.
- Call `bundled_sqlite_keep_log` on a new connection to a store, or
  `bundled_sqlite_leave_log` if it only reads.
- Never open and close the database or `-shm` yourself while the process has
  the store open. Read without writing via `EventStore.reading`,
  `ReadOnlyStore.withConnection`, `ActivityStore(forReading:)`,
  `ConsumerRegistry(readOnly:)`, and `DataDirectory.readConfig`.
- Change `config.json` only through `DataDirectory.updateConfig`.

## Testing

- Always run builds and tests with isolated `HOME`, `TMPDIR`, and
  `MINNI_DATA_DIR` (never real user folders).
- Every Swift Testing suite uses `@Suite(.limited)` and `removedAfterTest(_:)`
  from `TestSupport`; XCTest cases use `temporary(self)` teardown cleanup.
- Verify bundled SQLite and reader boundaries with:
  - `cd apps/mac && swift build --disable-sandbox && swift test --disable-sandbox`
  - `apps/mac/scripts/check-sqlite.sh --smoke <bin>/minni <bin>/runir-reader`
  - `apps/mac/scripts/check-sqlite.sh <bin>/runir-session-searchd`
  - `apps/mac/scripts/check-reader-dependencies.sh <bin>/runir-reader`
- Tests use invented data in temporary directories. They do not prove live
  capture, macOS permissions, installed app bundles, or live `:7700`/`:39410`
  endpoints.
