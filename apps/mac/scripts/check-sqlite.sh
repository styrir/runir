#!/bin/zsh
# Fails if a program runs on any SQLite but the bundled one.
#   check-sqlite.sh <program>...           looks at how each program is linked
#   check-sqlite.sh --smoke <program>      also runs `<program> --build-smoke` and compares what it prints
#                                          with Sources/CSQLite/BUILD.txt
#   check-sqlite.sh --record               writes BUILD.txt anew from the sources
#   check-sqlite.sh --strict <program>...  as the first form, and also fails when a program's symbols cannot be read
#                                          (for an app to be installed; scripts/prepare-runir.sh)
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
record="$root/Sources/CSQLite/BUILD.txt"
fail() { print -u2 "ERROR: $1"; exit 1; }

if [[ "${1:-}" == "--record" ]]; then
  cd "$root"
  swift build --disable-sandbox --product minni >/dev/null
  "$(swift build --disable-sandbox --show-bin-path)/minni" --build-smoke > "$record"
  print "Recorded: $record"
  exit 0
fi
smoke=false strict=false
if [[ "${1:-}" == "--smoke" ]]; then smoke=true; shift; elif [[ "${1:-}" == "--strict" ]]; then strict=true; shift; fi
[[ $# -gt 0 ]] || { print -u2 'Usage: check-sqlite.sh [--smoke | --strict] <program>... | --record'; exit 2; }
for binary in "$@"; do
  name="${binary:t}"
  libraries="$(otool -L "$binary")" || fail "cannot read $name"
  if print -r -- "$libraries" | tail -n +2 | grep -Eiq 'sqlite|sqlcipher'; then
    fail "$name links another SQLite: $(print -r -- "$libraries" | grep -Ei 'sqlite|sqlcipher' | head -1)"
  fi
  # A symbol that is used and not defined here would come from another library.
  if [[ "$strict" == true ]]; then
    undefined="$(nm -u "$binary")" || fail "cannot read the symbols of $name"
    [[ "$undefined" != *_sqlite3_* ]] || fail "$name takes SQLite from another library"
  elif nm -u "$binary" 2>/dev/null | grep -q '_sqlite3_'; then fail "$name takes SQLite from another library"; fi
  if [[ "$smoke" == true ]]; then
    "$binary" --build-smoke | diff "$record" - >&2 || fail "$name does not run the recorded SQLite build"
  fi
done
