#!/bin/zsh
# Fails if the owner's reader has anything in it but what is written here: the targets it depends on in Package.swift,
# the libraries the built program links, and no module of the capture core or a test run among its names.
# To allow something new, add it here on purpose. No screen, accessibility, recognition or network framework belongs here.
#   check-reader-dependencies.sh <built runir-reader>
set -euo pipefail
[[ $# -eq 1 && -f $1 ]] || { print -u2 'Usage: check-reader-dependencies.sh <built runir-reader>'; exit 2; }
root="$(cd "$(dirname "$0")/.." && pwd)"
targets=(CSQLite RunirReader RunirReaderLink RunirSources)
libraries=(
  /System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation
  /System/Library/Frameworks/CoreServices.framework/Versions/A/CoreServices # File events only.
  /System/Library/Frameworks/CryptoKit.framework/Versions/A/CryptoKit
  /System/Library/Frameworks/Foundation.framework/Versions/C/Foundation
  /usr/lib/{libSystem.B,libobjc.A}.dylib
  /usr/lib/swift/libswift{Core,CoreFoundation,Darwin,Dispatch,IOKit,ObjectiveC,XPC,_Concurrency,_StringProcessing,os}.dylib
)
others='MinniCore|RunirCaptureSource|RunirTestRun'
failed=false
fail() { print -u2 -r -- "ERROR: $1"; failed=true; }

# Every target reached from runir-reader, by any kind of dependency.
package="$(swift package --disable-sandbox --package-path "$root" dump-package)"
reached="$(print -r -- "$package" | jq -r '
  (.targets | map({key: .name, value: [.dependencies[] | to_entries[].value[0]]}) | from_entries) as $all
  | $all["runir-reader"] | until((. + map($all[.] // [] | .[]) | unique) == unique; . + map($all[.] // [] | .[]) | unique) | .[]')"
[[ -n "$reached" ]] || fail 'the targets of runir-reader cannot be read'
for target in ${(f)reached}; do
  (( ${targets[(Ie)$target]} )) || fail "runir-reader depends on $target"
done

linked="$(otool -L "$1" | tail -n +2 | awk '{print $1}')"
[[ -n "$linked" ]] || fail "the libraries of ${1:t} cannot be read"
for library in ${(f)linked}; do
  (( ${libraries[(Ie)$library]} )) || fail "${1:t} links $library"
done

names="$(nm "$1" 2>/dev/null)"
# A program whose names cannot be read would pass for the wrong reason.
[[ "$names" == *RunirReader* ]] || fail "the names in ${1:t} cannot be read"
if found="$(print -r -- "$names" | grep -Eo "$others" | sort | uniq -c)"; then fail "${1:t} has other code in it:"$'\n'"$found"; fi
[[ "$failed" == false ]]
