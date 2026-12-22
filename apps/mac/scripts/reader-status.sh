#!/bin/zsh
# Says in plain words what a reader's folder says: who holds the reader's role, what it reports, whether a window's
# change (the turn mark) stands, and whether project checks are allowed. It only looks: it opens no store, pings no
# reader and writes nothing.
#
#   scripts/reader-status.sh <folder>
#   scripts/reader-status.sh --real-data-folder <folder>
#
# <folder> is a test run's folder, or an activity store's folder. The owner's real data folders are refused, also through a
# link, unless --real-data-folder is given. That flag is for the supervised check on the real store, and only there.
# Exit: 0 said, 2 wrong use or a refused folder, 3 could not look.
set -uo pipefail
here=${0:A:h}
source "$here/refuse-real-folders.zsh"
source "$here/fresh-programs.zsh"

real=false
if [[ ${1:-} == --real-data-folder ]]; then real=true; shift; fi
[[ $# -eq 1 && -n $1 ]] || { print -u2 'Usage: reader-status.sh [--real-data-folder] <folder>'; exit 2 }
if [[ $real == false ]] && why=$(real_data_place "$1"); then
  print -u2 -r -- "ERROR: $1 is a real data folder ($why). This script looks at it only with --real-data-folder."
  exit 2
fi
[[ -d $1 ]] || { print -u2 -r -- "ERROR: there is no folder at $1."; exit 2 }
folder=${1:A}
activity=$folder
[[ -e $folder/test-run.json ]] && activity=$folder/Activity

print -r -- "Reader status for: $folder"
if [[ ! -e $activity/activity.reader ]]; then
  print "Reader's role: there is no lock file here, so no reader has prepared this store."
  exit 0
fi

# The program that reads the words: where RUNIR_READER_STATUS_PROGRAM says, else the one this checkout built.
if [[ -n ${RUNIR_READER_STATUS_PROGRAM+x} ]]; then program=$RUNIR_READER_STATUS_PROGRAM
else
  program=
  for built in "$here/../.build/release/runir-reader-status" "$here/../.build/debug/runir-reader-status"; do
    [[ -x $built ]] && { program=$built; break }
  done
fi
if [[ -z $program || ! -x $program ]]; then
  print -u2 'ERROR: the program that reads the reader'"'"'s words, runir-reader-status, is not built. Build it with:'
  print -u2 '  swift build --product runir-reader-status'
  exit 3
fi

if newer=$(older_than_sources "$program" "${RUNIR_SOURCES_DIR:-$here/../Sources}" RunirReaderLink runir-reader-status); then
  print -u2 "ERROR: runir-reader-status at $program is older than its sources ($newer). Build it again with:"
  print -u2 '  swift build --disable-sandbox -c release --product runir-reader-status'
  exit 3
fi

look="$("$program" "$activity")" || { print -u2 -r -- "ERROR: the reader's words in $activity could not be read."; exit 3 }
typeset -A said
while read -r key value; do said[$key]=$value; done <<< "$look"

if [[ ${said[role]} == held ]]; then
  case ${said[origin]:-} in
    login) who='the login job' ;;
    window) who='a window' ;;
    test) who='a test run' ;;
    *) who='something this script does not know' ;;
  esac
  print "Reader's role: held by a reader that $who started."
  case ${said[phase]:-} in
    starting) doing='starting up' ;;
    reading) doing='reading session files' ;;
    current) doing='up to date (it says "current")' ;;
    standingAside) doing="standing aside for a window's change" ;;
    longStep) doing='in a long step (clearing deleted text, or looking up projects)' ;;
    standingBy) doing='standing by: it cannot use the store now' ;;
    stopping) doing='stopping' ;;
    *) doing='saying something this script does not know' ;;
  esac
  print "What it is doing: $doing."
  faults=()
  for flag in ${(s:,:)said[flags]:-none}; do
    case $flag in
      none) ;;
      diskFull) faults+=('the disk is full') ;;
      cannotWrite) faults+=('it cannot write the store') ;;
      newerStore) faults+=('the store is newer than this reader') ;;
      olderWindow) faults+=('an older window has the store open') ;;
      sourceStalled) faults+=('a session folder could not be read as a whole') ;;
      programReplaced) faults+=('its program file was replaced since it started') ;;
      checksNotAllowed) ;; # The owner's choice, said on its own line.
      *) faults+=('a fault this script does not know') ;;
    esac
  done
  print "Faults it reports: ${(j:; :)faults:-none}."
  [[ ${said[flags]:-} == *checksNotAllowed* ]] && print "Project checks: not allowed in the background (the owner's choice, no fault)."
  print "Reports: number ${said[beat]:-?} (a count that goes up with each report; no time is kept, so when the last one was made is not known)."
else
  print "Reader's role: nobody holds it."
fi

if [[ ${said[login]} == none ]]; then
  print "Login job: it has left no word."
else
  words=(${=said[login]})
  print "Login job: it has left a word (instance $words[2], answered $words[4] times, program mark $words[6]). A word can outlive the job, so it alone does not prove that one is running."
fi

markwords=(${=said[mark]})
written=
[[ ${markwords[-2]:-} == written ]] && written="; written $(date -r $markwords[-1] '+%Y-%m-%d %H:%M:%S')"
case ${said[mark]} in
  absent) print "Turn mark: none." ;;
  forget\ pending*) print "Turn mark: a Forget is down, pending (the owner can still cancel it)$written." ;;
  forget\ started*) print "Turn mark: a Forget is down, started (the next window finishes it without asking)$written." ;;
  forget\ void*) print "Turn mark: a Forget is down, void (nothing is left to do)$written." ;;
  turn\ pending*|turn\ started*|turn\ void*) print "Turn mark: a correction or other change is down, $markwords[2] (nothing is left to finish)$written." ;;
  *) print "Turn mark: present but cannot be read here (a window treats it as a Forget it cannot finish)$written." ;;
esac

if [[ ${said[permission]} == there ]]; then
  print "Permission for project checks (background-checks-allowed): there."
else
  print "Permission for project checks (background-checks-allowed): not there."
fi
