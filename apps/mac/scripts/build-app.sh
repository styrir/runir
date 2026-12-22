#!/bin/zsh
# Builds the capture agent at apps/mac/.build/Minni.app: the menu app, the command-line tool, and the background reader
# with its launch-agent property list. Building registers nothing; only the app can register the reader.
# MINNI_CODESIGN_IDENTITY=<hash from `security find-identity -v -p codesigning`> signs with that identity, else the one
# named in the untracked .codesign-identity. With neither, the signature is ad hoc, and the app says that reading in the
# background is not available. Use install-runir.sh for the combined app.
# RUNIR_BUILD_JOBS=<n> limits how many jobs each build runs at once.
set -euo pipefail
[[ $# -eq 0 ]] || { print -u2 'Usage: build-app.sh (build only). Use install-runir.sh to install Rúnir.'; exit 2; }
minni_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$minni_root"
build_options=(--disable-sandbox -c release)
[[ -z "${RUNIR_BUILD_JOBS:-}" ]] || build_options+=(-j "$RUNIR_BUILD_JOBS")
for product in MinniApp minni runir-reader; do swift build "${build_options[@]}" --product "$product"; done
app="$minni_root/.build/Minni.app"
rm -rf -- "$app"
mkdir -p -- "$app/Contents/MacOS" "$app/Contents/Resources"
cp -f -- "$minni_root/.build/release/MinniApp" "$app/Contents/MacOS/MinniApp"
cp -f -- "$minni_root/.build/release/minni" "$app/Contents/MacOS/minni"
# The menu app and CLI must stay distinct binaries (the filesystem may be case-insensitive).
if cmp -s -- "$app/Contents/MacOS/MinniApp" "$app/Contents/MacOS/minni"; then
  print -u2 "ERROR: MinniApp and minni are the same binary"; exit 1
fi
reader="$app/Contents/MacOS/runir-reader"
cp -f -- "$minni_root/.build/release/runir-reader" "$reader"
"$minni_root/scripts/check-reader-dependencies.sh" "$reader"
# macOS finds the reader through this list: its name must be the label, and its program a path from the app's folder.
agent="$app/Contents/Library/LaunchAgents/com.styrir.runir.reader.plist"
mkdir -p -- "${agent:h}"
cp -f -- "$minni_root/Resources/${agent:t}" "$agent"
plutil -lint -- "$agent"
[[ "$(plutil -extract Label raw -- "$agent").plist" == "${agent:t}" ]] || { print -u2 "ERROR: the label of ${agent:t} is not its name"; exit 1; }
[[ "$app/$(plutil -extract BundleProgram raw -- "$agent")" == "$reader" ]] || { print -u2 "ERROR: ${agent:t} does not start the reader"; exit 1; }
cp -f -- "$minni_root/Resources/Info.plist" "$app/Contents/Info.plist"
identity="${MINNI_CODESIGN_IDENTITY:-}"
# Machine-local fallback: an untracked file naming the signing identity.
if [[ -z "$identity" && -f "$minni_root/.codesign-identity" ]]; then identity="$(<"$minni_root/.codesign-identity")"; fi
if [[ -z "$identity" ]]; then identity="-"; fi
# Optional dedicated signing keychain (kept off the default search list and auto-locking),
# so signing needs the operator to unlock it. Env var or untracked file, as for the identity.
keychain=""
if [[ "$identity" != "-" ]]; then
  keychain="${MINNI_CODESIGN_KEYCHAIN:-}"
  if [[ -z "$keychain" && -f "$minni_root/.codesign-keychain" ]]; then keychain="$(<"$minni_root/.codesign-keychain")"; fi
fi
keychain_args=()
if [[ -n "$keychain" ]]; then
  [[ -f "$keychain" ]] || { print -u2 "ERROR: signing keychain not found: $keychain"; exit 1; }
  keychain_args=(--keychain "$keychain")
fi
# What is inside first: the app's signature covers its programs and the property list. Nothing in it may change afterwards.
if [[ "$identity" == "-" ]]; then
  print -u2 "WARNING: ad-hoc signature. macOS will forget Accessibility and Screen Recording grants after rebuilds until MINNI_CODESIGN_IDENTITY names a stable signing identity."
  codesign --force --options runtime --sign - "$app/Contents/MacOS/minni" "$reader"
  codesign --force --options runtime --sign - "$app"
else
  codesign --force --options runtime "${keychain_args[@]}" --sign "$identity" "$app/Contents/MacOS/minni" "$reader"
  codesign --force --options runtime "${keychain_args[@]}" --sign "$identity" "$app"
fi
codesign --verify --deep --strict "$app"
smoke_dir="$(mktemp -d "${TMPDIR:-/tmp}/minni-build-smoke.XXXXXXXX")"
"$minni_root/scripts/check-smoke-folder.sh" "$smoke_dir"
trap 'rm -rf -- "$smoke_dir"' EXIT
# Run the built programs only in here. One that is not given the checked folder fails, because /dev/null is no folder;
# without any value it would take the owner's.
(
  export MINNI_DATA_DIR=/dev/null
  # All must run on the bundled SQLite, built as recorded, and link no other.
  for program in MinniApp minni runir-reader; do
    MINNI_DATA_DIR="${smoke_dir:?}" "$minni_root/scripts/check-sqlite.sh" --smoke "$app/Contents/MacOS/$program"
  done
  MINNI_DATA_DIR="${smoke_dir:?}" "$app/Contents/MacOS/minni" stats >/dev/null
)
print "App bundle: $app"
