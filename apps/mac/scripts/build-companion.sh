#!/bin/zsh
# Builds the Rúnir companion and assembles an ad-hoc-signed app bundle at
# apps/mac/.build/Rúnir.app. No install step, no signing identity, no keychain.
# The window starts its reader from Contents/MacOS: runir-reader for the owner's store, runir-reader-testrun in a test run.
# RUNIR_BUILD_JOBS=<n> limits how many jobs each build runs at once.
# RUNIR_HOLD_CHECK=1 builds it with the watchdog and the tour of scripts/check-interface-holds.sh in it. Not for use.
set -euo pipefail
[[ $# -eq 0 ]] || { print -u2 'Usage: build-companion.sh'; exit 2; }
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
build_options=(--disable-sandbox -c release)
[[ -z "${RUNIR_BUILD_JOBS:-}" ]] || build_options+=(-j "$RUNIR_BUILD_JOBS")
for product in RunirCompanion runir-reader runir-reader-testrun; do swift build "${build_options[@]}" --product "$product"; done
app="$root/.build/Rúnir.app"
rm -rf -- "$app"
mkdir -p -- "$app/Contents/MacOS" "$app/Contents/Resources"
cp -f -- "$root/.build/release/RunirCompanion" "$app/Contents/MacOS/RunirCompanion"
readers=("$app/Contents/MacOS/runir-reader" "$app/Contents/MacOS/runir-reader-testrun")
for reader in "${readers[@]}"; do cp -f -- "$root/.build/release/${reader:t}" "$reader"; done
"$root/scripts/check-reader-dependencies.sh" "$app/Contents/MacOS/runir-reader"
cp -f -- "$root/Resources/Companion-Info.plist" "$app/Contents/Info.plist"
# The icon is generated here from the one committed logo PNG; no .icns is stored.
swift "$root/scripts/make-icns.swift" "$root/Resources/AppIcon/logo-1024.png" "$app/Contents/Resources/AppIcon.icns"
# What is inside first: the app's signature covers the signatures of its programs.
codesign --force --sign - "${readers[@]}"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
"$root/scripts/check-sqlite.sh" "$app/Contents/MacOS/RunirCompanion" "${readers[@]}"
[[ "${RUNIR_HOLD_CHECK:-}" == 1 ]] || "$root/scripts/check-no-hold-check.sh" "$app/Contents/MacOS/RunirCompanion"
print "App bundle: $app"
