#!/bin/zsh
# Checks that nothing holds the companion's interface: runs the real app on a large invented folder and fails if its
# main thread is ever held for more than 100 ms. It is a step before a merge, beside `swift test`, and not part of it:
# it needs a logged-in, unlocked screen, about half an hour and 2 GB.
#
#   scripts/check-interface-holds.sh <folder> [holds|reads|endings|all]
#   scripts/check-interface-holds.sh --judge <holds.log>    only says what in such a file fails
#   scripts/check-interface-holds.sh --coverage <tour.log>  only says which steps of a tour did what they were for
#   scripts/check-interface-holds.sh --merged <tour.log> <log of the store>  only says whether an ending merged that log
#
# <folder> is made if it does not exist, and can be used again the same day until its apps have been forgotten.
#   holds    A first read three times with the window on a week of the Timeline all the while, the first with a reader.
#            Then every section the app has, during one more first read, at rest, during a background read and during a Forget,
#            with and without an Accessibility reader. A new section is covered without touching this script: the app
#            goes through its own list (Sources/RunirCompanion/TestRunTour.swift).
#   reads    Only those first reads, in a folder in which nothing has been read yet.
#   endings  Ends the app by menu quit, window close, window close during a Forget and a termination signal, each from
#            a fresh start, and fails if it is still there after 10 seconds. One that is, is stopped by force. One that is
#            gone has to have closed its store: the log beside it held something when it was asked to go, and is empty.
# The watchdog inside the app (Sources/RunirTestRun/HoldWatch.swift) judges processor time plus time blocked. Where the
# clock does not agree with that, or a slow core was used, other work was in the way, and it counts what an undisturbed core would need.
# Each tour ends with a hold made on purpose, which has to be in the file: it shows that the watchdog was at work.
# The app is built here with the watchdog and the tour in it, which an ordinary build does not have. Run
# scripts/build-companion.sh afterwards for an app to use.
# RUNIR_HOLDS_ONLY=<section> goes to one section alone, while working on it.
# RUNIR_HOLDS_SECOND_TIMER=<library> loads another timer into the app, for a second opinion by the clock and by plain
# processor time. It is given a folder in AUDIT_DIR, writes to log.txt there, and what it says is printed and fails nothing.
# The app comes to the front ten times, and four more for the endings. Leave its window open.
# Exit: 0 passed, 1 failed, 2 wrong use, 3 could not be checked.
set -uo pipefail

# What in a file of the watchdog's fails, one line each. What macOS itself does when an app starts takes about 100 ms, so
# a little more is forgiven then. A file or a lock used on the main thread is never forgiven: it has no length.
launch_ms=250
verdict() {
  awk -F'\t' -v most=$launch_ms '
    $2 ~ /^file or lock/ { print; next }
    $3 == "planted" && !found && $1 + 0 >= 200 { found = 1; next }
    $3 == "launch" && $1 + 0 <= most && $1 !~ /not over/ { next }
    $1 + 0 <= 100 && $1 !~ /not over/ { next } # Excused.
    { print }
    END { if (!found) print "no watchdog\tthe hold made on purpose at the end is not in the file" }' $1
}
# What of a tour did not do what it was for, one line each, and how many steps did. Only those count.
coverage() {
  awk -F'\t' '
    $1 == "missed" { print "not covered\t" $2 "\t" $3; said[$2] = 1 }
    $1 == "uncovered" && !($2 in said) { print "not covered\t" $2 "\tit does not say why" }
    $1 == "step" { steps++ }
    $0 == "done" { done = 1 }
    END {
      if (!done) print "not covered\tthe rest\tthe tour did not come to its end"
      print "covered\t" steps + 0
    }' $1
}
# Whether an app that has gone merged its store's log. How large that was it wrote down itself, just before it ended.
merged() {
  local before=$(awk -F'\t' '$1 == "store log" { size = $2 } END { print size + 0 }' $1) after=0
  [[ -e $2 ]] && after=$(stat -f %z $2)
  if ((after)); then print "not merged\t$after of $before bytes are left"
  elif ((before)); then print "merged\t$before bytes"
  else print "not shown\tthe log was empty before, so there was nothing to merge"
  fi
}
if [[ "${1:-}" == --merged && $# -eq 3 ]]; then
  said="$(merged $2 $3)"; print -r -- "$said"
  [[ "$said" == merged* ]]; exit
fi
if [[ "${1:-}" == --coverage && $# -eq 2 ]]; then
  said="$(coverage $2)"; print -r -- "$said"
  [[ "$said" != *"not covered"* ]]; exit
fi
if [[ "${1:-}" == --judge && $# -eq 2 ]]; then
  over="$(verdict $2)"
  [[ -z $over ]] || { print -r -- "$over"; exit 1 }
  exit 0
fi
[[ $# -ge 1 && $# -le 2 && "${2:-all}" == (holds|reads|endings|all) ]] || { print -u2 "usage: $0 <folder> [holds|reads|endings|all]"; exit 2; }
folder=${1:A}; what=${2:-all}
cd "${0:A:h}/.."
app=$PWD/.build/Rúnir.app

locked() { ioreg -n Root -d1 -a | grep -A1 CGSSessionScreenIsLocked | grep -q true }
if locked && [[ -z ${RUNIR_HOLDS_LOCKED_SCREEN:-} ]]; then
  print -u2 "The screen is locked, so nothing is drawn and this cannot be checked. Unlock it and run this again."
  print -u2 "RUNIR_HOLDS_LOCKED_SCREEN=1 runs it all the same; that finds some holds and proves nothing."
  exit 3
fi
# Always, so that what is checked is what is in the checkout.
RUNIR_HOLD_CHECK=1 scripts/build-companion.sh > /dev/null 2>&1 || { print -u2 "The app could not be built."; exit 3 }
[[ -e $folder/test-run.json ]] || scripts/make-test-run-folder.sh "$folder" --large > /dev/null 2>&1 || exit 3
if [[ $(date -r "$folder/test-run.json" +%F) != $(date +%F) ]]; then
  print -u2 "$folder was made on another day, so this week has too little in it. Use a new folder."
  exit 3
fi

log=$folder/tour.log holds=$folder/holds.log failed=0 unseen=0 pid= second=${RUNIR_HOLDS_SECOND_TIMER:+${RUNIR_HOLDS_SECOND_TIMER:A}}
[[ -z $second || -f $second ]] || { print -u2 "There is no $second."; exit 2 }
fail() { print "FAILED  $1"; failed=1 }
alive() { kill -0 $pid 2>/dev/null }
# Never an instance this script did not start.
trap '[[ -n $pid ]] && alive && kill -KILL $pid' EXIT

# start <during> <reader> <ending> <ending only> [section to stay in]
start() {
  print -r -- "{\"during\":\"$1\",\"reader\":$2,\"ending\":\"$3\",\"endingOnly\":$4${5:+,\"stay\":\"$5\"}${RUNIR_HOLDS_ONLY:+,\"only\":\"$RUNIR_HOLDS_ONLY\"}}" > $folder/tour.json
  : > $log; : > $holds
  if [[ -n $second ]]; then mkdir -p $folder/audit; : > $folder/audit/log.txt; fi
  open -n -g -F "$app" ${second:+--env} ${second:+DYLD_INSERT_LIBRARIES=$second} ${second:+--env} ${second:+AUDIT_DIR=$folder/audit} \
    --args --test-run "$folder" || exit 3
  pid=
  for i in {1..100}; do
    pid=$(pgrep -f -- "^[^ ]*/Contents/MacOS/RunirCompanion --test-run $folder\$" | head -1)
    [[ -n $pid ]] && return
    sleep 0.1
  done
  print -u2 "The app did not start."; exit 3
}

# finished <name> <seconds>: waits for the tour to end.
finished() {
  local until=$((SECONDS + $2))
  while ! grep -q '^done$' $log; do
    alive || { fail "$1: the app ended by itself"; return 1 }
    ((SECONDS < until)) || { fail "$1: the tour did not end"; return 1 }
    sleep 0.5
  done
}

gone() {
  for i in {1..100}; do alive || { pid=; return 0 }; sleep 0.1; done
  kill -KILL $pid; pid=
  return 1
}

judge() {
  local name=$1
  if locked; then unseen=1; print "        $name: the screen was locked, so this proves nothing"; fi
  cp $log "$folder/last-${name// /-}.tour.log"; cp $holds "$folder/last-${name// /-}.holds.log"
  local covered="$(coverage $log)"
  if [[ "$covered" == *"not covered"* ]]; then
    failed=1; print -r -- "$covered" | grep '^not covered' | while IFS=$'\t' read -r _ step why; do print -r -- "FAILED  $name: not covered: $step: $why"; done
  fi
  local over="$(verdict $holds)"
  if [[ -n $over ]]; then
    fail "$name: $(print -r -- "$over" | wc -l | tr -d ' ') holds over 100 ms or uses of a file (stacks in last-${name// /-}.holds.log)"
    print -r -- "$over" | cut -f1-4 | sort -rn | sed 's/^/          /'
  fi
  awk -F'\t' -v most=$launch_ms '$3 == "launch" && $1 + 0 > 0 && $1 + 0 <= most {printf "        at launch: %s, %s\n", $1, $4}' $holds
  awk -F'\t' '$3 != "launch" && $1 + 0 > 0 && $1 + 0 <= 100 {printf "        excused, as a core was disturbed: %s, %s, %s\n", $1, $3, $4}' $holds
  if [[ -n $second ]]; then
    cp $folder/audit/log.txt "$folder/last-${name// /-}.second-timer.log"
    print "        the second timer, over 100 ms by the clock (one of about 250 ms without processor time was made on purpose):"
    grep -E '^ *hold ' $folder/audit/log.txt | cut -c1-120 | sed 's/^ */          /'
  fi
  print -r -- "        $name: longest per step, in ms"
  grep '^step' $log | sort -t$'\t' -k3 -rn | head -5 | awk -F'\t' '{printf "          %6.0f  %s (%s)\n", $3, $2, $6}'
  grep '^step' $log | cut -f4 | sort | uniq -c | awk -v n="$name" '{printf "        steps covered, %s: %s\n", $2, $1}'
}

tour() { # <name> <during> <reader> [section to stay in]
  print "\n$1"
  start $2 $3 menu false ${4:-}
  finished "$1" 2400
  alive && { gone || fail "$1: the app was still there 10 s after its menu's Quit" }
  judge "$1"
}

# Beside other work means that every section was opened while it was under way.
busy() { grep -E '^(step|uncovered).*: first look	' $log | grep -v '	busy	' | cut -f2 | while read -r step; do fail "$1: $step: the work it was meant to run beside was over"; done }

if [[ $what != endings ]]; then
  if [[ ! -e $folder/Activity/activity.sqlite ]]; then
    for n in 1 2 3; do
      tour "first read on the Timeline $n" firstRead $([[ $n == 1 ]] && print true || print false) timeline
      # Nothing has been read again. The store that was filled takes the place of the one before it, so there is never
      # more than one to spare.
      mkdir -p "$folder/Activity-read" && mv -f "$folder"/Activity/*(D) "$folder/Activity-read/" || exit 3
    done
    tour "first read" firstRead false; busy "first read"
  elif [[ $what == reads ]]; then
    print -u2 "$folder has been read already."; exit 3
  fi
  for reader in $([[ $what != reads ]] && print true false); do
    with=$([[ $reader == true ]] && print "with a reader" || print "without a reader")
    tour "at rest $with" rest $reader
    swift run --disable-sandbox runir-test-data grow "$folder" ${RUNIR_HOLDS_GROW:-60000} > /dev/null 2>&1 || exit 3
    tour "background read $with" reading $reader; busy "background read $with"
    tour "Forget $with" forget $reader; busy "Forget $with"
  done
fi

if [[ $what == (endings|all) ]]; then
  for ending in menu window windowDuringForget signal; do
    during=$([[ $ending == windowDuringForget ]] && print forget || print rest)
    print "\nending: $ending"
    # Something new to read, so that there is a log to merge.
    swift run --disable-sandbox runir-test-data grow "$folder" 3000 > /dev/null 2>&1 || exit 3
    start $during false $ending true
    finished "ending: $ending" 1200 || { alive && kill -KILL $pid; pid=; continue }
    [[ $ending == signal ]] && kill -TERM $pid
    if [[ $ending == windowDuringForget ]]; then
      # The app stays until the Forget is over, as designed. The 10 seconds count from then, or from when the watchdog
      # says that the main queue is not served any more: an app that hangs cannot say that its Forget is over.
      for i in {1..1800}; do
        alive && ! grep -q '^forgotten$' $log && ! grep -q 'not over' $holds || break
        sleep 0.5
      done
    fi
    if gone; then
      print "        gone"
      said="$(merged $log $folder/Activity/activity.sqlite-wal)"
      [[ "$said" == merged* ]] && print -r -- "        its store's log: $said" || fail "ending: $ending: its store's log: $said"
    else fail "ending: $ending: still there after 10 s, stopped by force"
    fi
    judge "ending $ending"
  done
fi
((failed)) && { print "\nFAILED"; exit 1 }
((unseen)) && { print "\nNothing was found, but the screen was locked for a part of it, which has to be run again."; exit 3 }
print "\nNothing held the interface for more than 100 ms."
