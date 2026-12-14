# Replay storage isolation — 14 December 2026

The service remembers its storage target under HOME. Each live scenario
chooses a new namespace, including the repeated source-on run. At 989106d,
a disposable caller home acquired the first binding; the next service failed
with `storage_conflict` and replay timed out on health. Do not remove the
operator's binding or weaken that check. The harness now creates a home
per launch under the temporary directory and registers it for cleanup before
spawning. On startup failure or normal completion it waits for child exit
before removing the run's directories.

## Disposable reproduction

Use Node 26.13.1 and SurrealDB 3.1.4. Start a private in-memory instance
in a separate terminal on an unused loopback port and stop it after testing:

```sh
surreal start --bind 127.0.0.1:39173 --user root --pass root memory
```

From the repository root with dependencies installed:

```sh
mkdir -p .styrir/tmp
tmp=$(mktemp -d "$PWD/.styrir/tmp/release.XXXXXX")
env -i TMPDIR="$tmp" HOME="$tmp" PATH="$PWD/node_modules/.bin:$PATH" \
  SURREAL_URL=http://127.0.0.1:39173 SURREAL_USER=root SURREAL_PASS=root \
  tsx scripts/turn-by-turn-replay-harness.ts --source-recall=all
test ! -e "$tmp/.runir-storage"
find "$tmp" -name 'runir-replay-home-*'
```

Observed with the fix: 16/16 scenarios passed (496 turns across off,
shadow, on and on-repeat). The binding check passed and find returned
no homes. Repeating with a fresh temporary directory and a deliberately
incorrect fixture password failed startup with an authentication error;
the same cleanup checks passed. The focused replay suite passed 11/11.
These results cover the external test service, not an embedded migration.
