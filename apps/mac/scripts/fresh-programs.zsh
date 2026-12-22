# Sourced by the scripts of the supervised session. It never runs by itself.
#
# older_than_sources <program> <sources folder> <target folder>... says, on one line, the newest source file that is newer
# than the program, and succeeds if there is one: the program was built before its sources changed, so it is not the code
# that is in the checkout. A program that is not there, or a target folder with no files, says nothing.
older_than_sources() {
  local program=$1 sources=$2 dir newest
  shift 2
  [[ -e $program ]] || return 1
  for dir in "$@"; do
    newest=$(print -rl -- $sources/$dir/**/*(.Nom[1]))
    if [[ -n $newest && $program -ot $newest ]]; then print -r -- "${newest#$sources/}"; return 0; fi
  done
  return 1
}
