#!/bin/zsh
# Fails unless a folder is safe to hand a freshly built program as MINNI_DATA_DIR: new, empty, and apart from the capture
# agent's own data folder, which the programs fall back to when the variable is empty. It never looks inside that folder.
#   check-smoke-folder.sh <folder>
#   check-smoke-folder.sh --self-check    tries folders it must refuse, in an invented home
set -euo pipefail
fail() { print -u2 -r -- "ERROR: $1"; exit 1; }

if [[ "${1:-}" == "--self-check" ]]; then
  home="$(mktemp -d "${TMPDIR:-/tmp}/minni-smoke-check.XXXXXXXX")"
  trap 'rm -rf -- "$home"' EXIT
  data="$home/Library/Application Support/Minni"
  mkdir -p -- "$data/inside" "$home/new"
  ln -s -- "$data" "$home/link"
  HOME="$home" "$0" "$home/new" || fail 'a new folder is refused'
  for folder in '' "$data" "$data/inside" "${data:h}" "$home/link"; do
    if HOME="$home" "$0" "$folder" 2>/dev/null; then fail "'${folder#$home/}' is accepted"; fi
  done
  exit 0
fi
[[ $# -eq 1 ]] || { print -u2 'Usage: check-smoke-folder.sh <folder> | --self-check'; exit 2; }
[[ -n "$1" ]] || fail 'the folder for the build checks has no path'
[[ -d "$1" ]] || fail 'the folder for the build checks is not there'
# Links followed. The disk may not tell capitals apart. HOME can name another home than the account's.
folder="${(L)1:A}"
account="$(dscacheutil -q user -a name "$(id -un)" | sed -n 's/^dir: //p')"
[[ -n "$account" ]] || fail 'the home folder of this account cannot be found'
for home in "$HOME" "$account"; do
  data="$home/Library/Application Support/Minni"
  data="${(L)data:A}"
  [[ "$folder/" != "$data/"* && "$data/" != "${folder%/}/"* ]] || fail 'the folder for the build checks meets the data folder of the capture agent'
done
[[ -z "$(ls -A -- "$1")" ]] || fail 'the folder for the build checks is not empty'
