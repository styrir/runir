#!/bin/zsh -f
# Read local evidence only. No fetch, launch, HTTP request or database access.
setopt err_exit no_unset pipe_fail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
(( $# == 0 )) || { (( $# == 1 )) && [[ $1 == /* ]]; } || { print -u2 'Usage: release-status.sh [absolute app path]'; exit 2 }
app=${1:-/Applications/Rúnir.app}
cd "${0:A:h:h:h:h}"
source apps/mac/scripts/release.zsh

typeset -A latest
tags=$(git tag --list 'v*' --sort=-version:refname)
for tag in ${(f)tags}; do
  [[ $tag =~ $release_pattern ]] || continue
  channel=${match[5]:-stable}
  [[ -n ${latest[$channel]-} ]] || latest[$channel]=$tag
done
for channel in stable rc beta alpha; do
  print -r -- "Highest local $channel tag: ${latest[$channel]:-none}"
done

inspect_app() {
  local inner="$app/Contents/Helpers/Rúnir.app" commit tag channel key comparison
  codesign --verify --deep --strict "$app" || return 1
  [[ $(field "$app" CFBundleIdentifier) == com.styrir.minni &&
     $(field "$inner" CFBundleIdentifier) == com.styrir.runir.companion ]] || return 1
  commit=$(field "$app" RunirSourceCommit) || return 1
  [[ $commit =~ '^[0-9a-f]{40}$' && $(field "$inner" RunirSourceCommit) == "$commit" ]] || return 1
  print -r -- "Mac source: $commit (signature verified)"
  tag=$(field "$app" RunirReleaseTag 2>/dev/null) || tag=''
  if [[ -z $tag ]]; then
    for key in RunirReleaseTag RunirReleaseChannel; do
      if plutil -type "$key" -- "$inner/Contents/Info.plist" &>/dev/null ||
         plutil -type "$key" -- "$app/Contents/Info.plist" &>/dev/null; then return 1; fi
    done
    print -r -- "Mac: untagged (app $(field "$app" CFBundleShortVersionString), companion $(field "$inner" CFBundleShortVersionString))"
  else
    read_mac_release "$tag" "$commit" || return 1
    check_release_stamp "$app" "$tag" && check_release_stamp "$inner" "$tag" || return 1
    print -r -- "Mac: $tag (build $release_build)"
    for channel in stable rc; do
      [[ -n ${latest[$channel]-} ]] || continue
      if [[ $(git tag --list "$latest[$channel]" --format='%(objecttype) %(trailers:key=Mac-From,valueonly)') == "tag $tag" ]]; then
        print -r -- "Same Mac build recorded for $latest[$channel]"
      fi
    done
  fi
  if git diff --quiet "$commit" refs/remotes/origin/main -- apps/mac; then comparison=unchanged
  elif (( $? == 1 )); then comparison=changed
  else comparison=unknown; fi
  print -r -- "apps/mac vs local origin/main: $comparison"
}
result=0
if [[ ! -d $app ]]; then print 'Mac: app not found'; result=1
elif ! inspect_app; then
  print -u2 'Mac: cannot verify signature, both bundle stamps and matching local tag'
  result=1
fi
(( $# == 0 )) || exit $result

pid=$(lsof -nP -t -iTCP:7700 -sTCP:LISTEN 2>/dev/null) || pid=''
directory=unknown
if [[ $pid == <1-> ]]; then
  cwd=$(lsof -nP -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p') || cwd=''
  if [[ ${cwd:h} == "$HOME/.runir/releases" && ${cwd:t} =~ '^[0-9a-f]{7,40}$' ]]; then directory=${cwd:t}; fi
fi
print -r -- "Port 7700 listener release directory: $directory"
daemon="$HOME/.runir/t3-search/runir-session-searchd"
if [[ -f $daemon ]]; then
  digest=$(shasum -a 256 < "$daemon")
  print -r -- "Session search on disk (SHA-256): ${digest%% *}"
else print 'Session search: no binary at default path'; fi
for file in plugins/runir-claudecode/.claude-plugin/plugin.json plugins/runir-codex/.codex-plugin/plugin.json plugins/runir-pi/package.json; do
  print -r -- "Checkout ${${file#plugins/}%%/*}: $(plutil -extract version raw -o - -- "$file")"
done
exit $result
