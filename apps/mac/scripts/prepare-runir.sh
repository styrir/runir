#!/bin/zsh -f
# Assembles and signs one Rúnir.app from this checkout: the capture agent is the outer program, and the complete companion,
# with its readers, is nested at Contents/Helpers/Rúnir.app. Both Info.plists carry the checkout's full commit as
# RunirSourceCommit, put in before signing. It installs, launches and registers nothing, and there is no login list in it.
#
#   prepare-runir.sh --commit <full 40-hex commit> [--release <tag>] (--system-tools | --tools <folder>)
# --release names the annotated product tag with a Mac-Build trailer. Omit only for development.
#
# --commit is the commit recorded for this build elsewhere; the checkout must be at exactly it. --system-tools builds and
# signs with the system's swift, security and codesign; --tools <folder> takes all three from that folder (for tests), by
# their paths there, and never one of them from the system. No other program is taken from that folder. Signing is chosen only when this runs, never from a file:
#   RUNIR_SIGNING_FINGERPRINT  the full 40-hex SHA-1 of the one valid Apple Development identity in the keychain
#   RUNIR_SIGNING_TEAM         the team that identity must belong to
#   RUNIR_SIGNING_KEYCHAIN     the keychain file it is looked for in and signed from
# RUNIR_BUILD_JOBS=<n> limits how many jobs each build runs at once. Nothing it says names the identity.
# The result is .build/candidate/Rúnir.app, made only when every check has passed.
setopt no_xtrace err_exit no_unset pipe_fail extended_glob
fail() { print -u2 -r -- "ERROR: $1"; exit 1 }
usage() { print -u2 'Usage: prepare-runir.sh --commit <full 40-hex commit> [--release <tag>] (--system-tools | --tools <folder>)'; exit 2 }

# What is chosen at run time is kept here and taken out of what the programs below are given.
fingerprint="${RUNIR_SIGNING_FINGERPRINT:-}" team="${RUNIR_SIGNING_TEAM:-}" keychain="${RUNIR_SIGNING_KEYCHAIN:-}"
jobs="${RUNIR_BUILD_JOBS:-}"
[[ -z "${MINNI_CODESIGN_IDENTITY:-}${MINNI_CODESIGN_KEYCHAIN:-}" ]] || fail 'another signing choice is set (MINNI_CODESIGN_*); unset it'
[[ -z "${RUNIR_HOLD_CHECK:-}" ]] || fail 'RUNIR_HOLD_CHECK is set; an app for use is built without the interface check'
zmodload zsh/parameter
keep=(HOME USER LOGNAME TMPDIR PWD SHLVL)
for name in ${(k)parameters[(R)*export*]}; do (( ${keep[(Ie)$name]} )) || unset -- "$name"; done

commit= pinned_once= mode= tools= release=
while (( $# )); do
  case $1 in
    --commit) (( $# > 1 )) && [[ -z $pinned_once && -n $2 ]] || usage; pinned_once=1 commit=$2; shift ;;
    --release) (( $# > 1 )) && [[ -z $release && -n $2 ]] || usage; release=$2; shift ;;
    --system-tools) [[ -z $mode ]] || usage; mode=system ;;
    --tools) (( $# > 1 )) && [[ -z $mode ]] || usage; mode=folder tools=$2; shift ;;
    *) usage ;;
  esac
  shift
done
[[ $commit =~ '^[0-9a-f]{40}$' ]] || fail '--commit must be the full 40-hex commit'
[[ -n $mode ]] || usage
# The three chosen programs are called only by these paths. Everything else comes from the system's folders.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
if [[ $mode == system ]]; then
  swift=/usr/bin/swift security=/usr/bin/security codesign=/usr/bin/codesign
else
  [[ $tools == /* ]] || fail '--tools must be an absolute folder'
  swift=$tools/swift security=$tools/security codesign=$tools/codesign
  for tool in $swift $security $codesign; do [[ -f $tool && -x $tool ]] || fail "--tools has no ${tool:t}"; done
fi
[[ $jobs == '' || $jobs == <1-> ]] || fail 'RUNIR_BUILD_JOBS must be a whole number'
[[ -z $jobs ]] || export RUNIR_BUILD_JOBS=$jobs
umask 022
root="${0:A:h:h}"
cd "$root"

g() { git -c core.fsmonitor=false -c core.untrackedCache=false -C "$root" "$@" }
# The checkout must be at the commit given, with nothing in it that is not committed: nothing changed, untracked or ignored,
# but, once built, the build folder ($1 is the state expected).
pinned() {
  local head state
  head="$(g rev-parse --verify --end-of-options 'HEAD^{commit}')" || fail 'cannot read the commit of this checkout'
  [[ $head == "$commit" ]] || fail "this checkout is at $head, not at the commit given"
  state="$(g status --porcelain --untracked-files=all --ignored=matching --ignore-submodules=none)" \
    || fail 'cannot read the state of this checkout'
  [[ $state == "$1" ]] || fail "this checkout is not clean:"$'\n'"$state"
  # Git leaves out of its status a tracked file marked assume-unchanged (a lower-case tag) or skip-worktree (S).
  state="$(g ls-files -v -- :/)" || fail 'cannot read the files of this checkout'
  [[ -z ${(M)${(f)state}:#([a-z]|S) *} ]] || fail 'files of this checkout are marked assume-unchanged or skip-worktree'
}
pinned ''
[[ ! -e .build && ! -L .build ]] || fail 'this checkout already has a build folder'
if [[ -n $release ]]; then
  source "$root/scripts/release.zsh"
  read_mac_release "$release" "$commit" || fail 'expected a release tag at this commit with one positive Mac-Build number'
fi

# Signing: the one valid Apple Development identity in the keychain given, which must be the fingerprint given.
[[ $fingerprint =~ '^[0-9A-Fa-f]{40}$' ]] || fail 'RUNIR_SIGNING_FINGERPRINT must be a full 40-hex fingerprint'
fingerprint=${(U)fingerprint}
[[ $team =~ '^[0-9A-Z]{10}$' ]] || fail 'RUNIR_SIGNING_TEAM must be a 10-character team'
[[ $keychain == /* && -f $keychain ]] || fail 'RUNIR_SIGNING_KEYCHAIN must be the absolute path of a keychain file'
listing="$("$security" find-identity -v -p codesigning "$keychain" 2>/dev/null)" || fail 'the valid signing identities could not be listed'
development=(${(M)${(f)listing}:#*\"Apple Development: *})
(( ${#development} == 1 )) || fail "that keychain has ${#development} valid Apple Development identities, not exactly one; none is chosen or shown"
[[ ${development[1]} =~ '^ *[0-9]+\) ([0-9A-F]{40}) "(Apple Development: [^"]+)"$' && $match[1] == "$fingerprint" ]] \
  || fail 'the one valid Apple Development identity in that keychain is not the fingerprint given'
signer=$match[2]

# Build: the companion with its unchanged builder, then the agent and its command-line tool, and the menu template.
build=(--disable-sandbox -c release)
[[ -z $jobs ]] || build+=(-j "$jobs")
"$root/scripts/build-companion.sh"
for product in MinniApp minni; do "$swift" build "${build[@]}" --product "$product"; done
work="$(mktemp -d "$root/.build/prepare.XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT
"$swift" "$root/scripts/make-icns.swift" --template "$root/Resources/AppIcon/logo-1024.png" "$work/StatusTemplate.png"
built="!! $(g rev-parse --show-prefix).build/"
pinned "$built"

# Assemble in a folder of its own, which becomes the candidate only at the end.
partial="$root/.build/candidate.partial" candidate="$root/.build/candidate"
for folder in $partial $candidate; do [[ ! -e $folder && ! -L $folder ]] || fail "${folder:t} is already there"; done
mkdir -m 700 -- "$partial"
app="$partial/Rúnir.app" nested="$partial/Rúnir.app/Contents/Helpers/Rúnir.app"
mkdir -p -- "$app/Contents/MacOS" "$app/Contents/Resources" "${nested:h}"
ditto "$root/.build/Rúnir.app" "$nested"
cp -f -- "$root/.build/release/MinniApp" "$app/Contents/MacOS/MinniApp"
cp -f -- "$root/.build/release/minni" "$app/Contents/MacOS/minni"
# The menu app and CLI must stay distinct binaries (the filesystem may be case-insensitive).
compared=0
cmp -s -- "$app/Contents/MacOS/MinniApp" "$app/Contents/MacOS/minni" || compared=$?
(( compared == 1 )) || fail 'MinniApp and minni are the same binary, or cannot be compared'
# Every program on the bundled SQLite, and a program whose symbols cannot be read stops here.
"$root/scripts/check-sqlite.sh" --strict "$app/Contents/MacOS/MinniApp" "$app/Contents/MacOS/minni" \
  "$nested/Contents/MacOS/RunirCompanion" "$nested/Contents/MacOS/runir-reader" "$nested/Contents/MacOS/runir-reader-testrun"
cp -f -- "$nested/Contents/Resources/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
cp -f -- "$work/StatusTemplate.png" "$app/Contents/Resources/StatusTemplate.png"
# The outer metadata is the agent's own, under the name Rúnir.
plist="$app/Contents/Info.plist"
cp -f -- "$root/Resources/Info.plist" "$plist"
for key in CFBundleName CFBundleDisplayName NSAccessibilityUsageDescription NSScreenCaptureUsageDescription; do
  value="$(plutil -extract "$key" raw -o - -- "$plist")" || fail "the agent's Info.plist has no $key"
  plutil -replace "$key" -string "${value//Minni/Rúnir}" -- "$plist"
done
plutil -insert CFBundleIconFile -string AppIcon -- "$plist"
xml="$(plutil -convert xml1 -o - -- "$plist")" || fail 'the outer Info.plist cannot be read'
[[ ${xml//<string>MinniApp<\/string>/} != *Minni* ]] || fail 'the outer Info.plist still says Minni'
for bundle in $app $nested; do
  plist="$bundle/Contents/Info.plist"
  plutil -insert RunirSourceCommit -string "$commit" -- "$plist"
  if [[ -n $release ]]; then
    plutil -replace CFBundleShortVersionString -string "$release_version" -- "$plist"
    plutil -replace CFBundleVersion -string "$release_build" -- "$plist"
    plutil -insert RunirReleaseTag -string "$release" -- "$plist"
    plutil -insert RunirReleaseChannel -string "$release_channel" -- "$plist"
  fi
done
# Exactly these files and nothing else: no login list, no link.
expected=(Contents/Info.plist Contents/MacOS/MinniApp Contents/MacOS/minni Contents/Resources/AppIcon.icns
  Contents/Resources/StatusTemplate.png Contents/Helpers/Rúnir.app/Contents/{Info.plist,Resources/AppIcon.icns,_CodeSignature/CodeResources}
  Contents/Helpers/Rúnir.app/Contents/MacOS/{RunirCompanion,runir-reader,runir-reader-testrun})
listed="$(cd "$app" && find . ! -type d)" || fail 'the files of the app cannot be listed'
found=(${${(f)listed}#./})
[[ ${(j:\n:)${(o)found}} == ${(j:\n:)${(o)expected}} ]] || fail "the app does not hold exactly the expected files: ${(j:, :)${found:|expected}} ${(j:, :)${expected:|found}}"
listed="$(cd "$app" && find . ! -type d ! -type f)" || fail 'the files of the app cannot be listed'
[[ -z $listed ]] || fail 'the app holds a link or another special file'

# Sign what is inside first, each with the hardened runtime, never deep. What codesign says is not shown: it can name the identity.
sign() {
  "$codesign" --force --options runtime --timestamp=none --keychain "$keychain" --sign "$fingerprint" "$@" >/dev/null 2>&1 \
    || fail "signing ${@[-1]#$partial/} failed; what codesign said is not shown, because it can name the identity"
}
sign --identifier com.styrir.runir.companion.reader "$nested/Contents/MacOS/runir-reader"
sign --identifier com.styrir.runir.companion.reader-testrun "$nested/Contents/MacOS/runir-reader-testrun"
sign "$nested"
sign --identifier com.styrir.minni.cli "$app/Contents/MacOS/minni"
sign "$app"

# Check every code object: its identifier, the leaf certificate chosen, its authority, team, runtime and designated requirement.
"$codesign" --verify --deep --strict "$app" >/dev/null 2>&1 || fail 'the signed app does not verify'
check() {
  local code=$1 identifier=$2 said leaf
  rm -f -- "$work"/leaf*(N)
  said="$("$codesign" --display --verbose=4 --requirements - --extract-certificates="$work/leaf" "$code" 2>&1)" \
    || fail "the signature of ${code#$partial/} cannot be read"
  lines=(${(f)said})
  authorities=(${(M)lines:#Authority=*})
  (( ${lines[(Ie)Identifier=$identifier]} )) || fail "${code#$partial/} is not signed as $identifier"
  [[ ${authorities[1]-} == "Authority=$signer" && ${authorities[-1]-} == 'Authority=Apple Root CA' ]] \
    || fail "${code#$partial/} is not signed by the identity chosen"
  (( ${lines[(Ie)TeamIdentifier=$team]} )) || fail "${code#$partial/} is not signed for the team given"
  [[ -n ${(M)lines:#CodeDirectory *flags=0x[0-9a-f]##\(*runtime*\)*} ]] || fail "${code#$partial/} lacks the hardened runtime"
  [[ -n ${(M)lines:#designated => identifier \"$identifier\" and anchor apple generic*} ]] \
    || fail "${code#$partial/} has no designated requirement for $identifier"
  leaf="$(shasum -a 1 < "$work/leaf0")" || fail "the certificate of ${code#$partial/} cannot be read"
  [[ ${(U)leaf[1,40]} == "$fingerprint" ]] || fail "${code#$partial/} is not signed with the certificate chosen"
}
check "$nested/Contents/MacOS/runir-reader" com.styrir.runir.companion.reader
check "$nested/Contents/MacOS/runir-reader-testrun" com.styrir.runir.companion.reader-testrun
check "$nested" com.styrir.runir.companion
check "$app/Contents/MacOS/minni" com.styrir.minni.cli
check "$app" com.styrir.minni
if [[ -n $release ]]; then
  read_mac_release "$release" "$commit" || fail 'release tag changed during preparation'
fi
for bundle in $app $nested; do
  stamp="$(plutil -extract RunirSourceCommit raw -o - -- "$bundle/Contents/Info.plist")" || fail 'a sealed commit cannot be read'
  [[ $stamp == "$commit" ]] || fail 'a sealed commit is not the one given'
  [[ -z $release ]] || check_release_stamp "$bundle" "$release" || fail 'sealed release metadata differs from the tag'
done
pinned "$built"
mv -- "$partial" "$candidate"
print -r -- "Candidate: $candidate/Rúnir.app"
print -r -- "Commit: $commit"
