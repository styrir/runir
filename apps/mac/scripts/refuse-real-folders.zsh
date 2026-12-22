# Sourced by the scripts of the supervised session. It never runs by itself.
#
# real_data_place <path> says, on one line, which of the owner's real data folders the path is, holds or is inside,
# and succeeds if it is any. The real data folders are the activity store's (Runir) and the capture agent's (Minni) in the
# home folder that HOME names and in the one this account has. Everything here is the text of paths: nothing in those
# folders is opened, listed or looked at. Letter case is ignored, as the disk may not tell capitals apart, and links on the
# way to the path are followed, so a link, a different letter case or the /System/Volumes/Data spelling of the same path does not get past it.

# The path with the links of its part that exists followed, also when the path itself is not there yet.
_canonical_path() {
  local rest='' head=${1:a}
  while [[ ! -e $head && $head != / ]]; do rest="/${head:t}$rest"; head=${head:h}; done
  local whole="${head:A}$rest"
  # The same disk is also reached below /System/Volumes/Data, which is not another folder.
  [[ $whole == /System/Volumes/Data/* ]] && whole=${whole#/System/Volumes/Data}
  print -r -- "$whole"
}

real_data_place() {
  local folder=${(L)$(_canonical_path "$1")} home name place account
  local -A what=(Runir 'the real activity store' Minni "the capture agent's real folder")
  account="$(dscacheutil -q user -a name "$(id -un)" 2>/dev/null | sed -n 's/^dir: //p')"
  [[ -n $account ]] || { print -r -- 'the home folder of this account cannot be found'; return 0 }
  for home in "${HOME:-$account}" "$account"; do
    home=$(_canonical_path "$home")
    for name in Runir Minni; do
      place=${(L)home}/library/application\ support/${(L)name}
      if [[ $folder == "$place" || $folder/ == "$place"/* || $place/ == "$folder"/* ]]; then
        print -r -- "it is, holds or is inside the folder of $what[$name]"
        return 0
      fi
    done
  done
  return 1
}
