#!/bin/zsh
# The walk-through: the whole path of the background reader on invented data, one step at a time, with a person watching.
#
#   scripts/reader-walkthrough.sh --steps              lists the steps and does nothing else
#   scripts/reader-walkthrough.sh [--folder <path>]    runs them, in a new folder that it makes itself
#
# It is run once, in the supervised session, with the owner looking. It opens the app, so it needs a logged-in, unlocked
# screen and a terminal to answer in. Nothing in this repository runs it by itself, and no test does: tests only check
# what it refuses and what it lists.
#
# What it uses: runir-test-data (makes and adds invented data), the test-run reader that sits in the built app beside the
# app's own program, runir-reader-status (looks, never writes) and the built app, started with --test-run <folder>. It
# never starts runir-reader, which works on the owner's store, and never touches the capture agent, the real data folders
# or anything that is registered at login. It refuses a path that is, holds or is inside a real data folder, and any
# path where something already is: it works only in a folder that it makes itself.
#
# It ends every process that it started and no other. Those are the processes whose command line names its own new
# folder after --test-run, which nothing else can. It stops, with a plain message, at the first step that does not
# behave, and says what is left behind.
#
# The limits in this script are only where it gives up waiting. They are not what anything is expected to take, and
# nothing in it is timed, benchmarked or measured.
#
# Exit: 0 every step behaved, 1 a step did not, 2 wrong use or a refused folder, 3 it cannot be run here.
set -uo pipefail
here=${0:A:h}
source "$here/refuse-real-folders.zsh"
source "$here/own-processes.zsh"
source "$here/fresh-programs.zsh"

typeset -a title does sees
title[1]='A test run of invented data is made'
does[1]='Makes the new folder, and in it a test run, run-1, filled with invented capture events and invented session records of four sources: Claude Code, Pi, Codex and Grok Build. Nothing outside the new folder is written.'
sees[1]='Nothing on screen. This terminal says how much was made: the capture events, and one line of session records for each of Claude Code, Pi, Codex and Grok Build.'
title[2]='The reader alone fills the store'
does[2]='Starts the test-run reader on run-1 with no window, and waits until it says that it is up to date.'
sees[2]='No window. This terminal tells, in plain words, a reader that a test run started, reading and then up to date, and the store file is there.'
title[3]='The window opens on the filled store'
does[3]='Opens the app on run-1 with --test-run. The reader of step 2 stays where it is and keeps its place.'
sees[3]='A window with the "Test run" badge (the window has no visible title). The Timeline already shows the days with activity when it is first drawn, and none is marked "Not read yet". The top bar says "Up to date". "Reading captured activity…" shows for a while and goes; after that captured activity is there in Capture and Connections. The captures were put in the folder before the window was opened; without that they would show only at a later opening. Some of the invented Pi and Grok Build sessions are linked to T3 Code, as some of the Claude Code and Codex ones name it. In Recollection (Command-1), type request 0-0 and choose the source T3 Code: exactly three items are there, one each from Codex, Pi and Grok Build, and each is still found under its own source. Many Claude Code items name T3 Code too, but none has those words, and a wider word such as "invented" fills the first pages with Claude Code items.'
title[4]='A line is added while the window is closed, and found at the next opening'
does[4]='Asks you to quit the window with Command-Q. Adds one invented line to a new session file, and waits until the reader, alone, has reported again and says it is up to date. Then opens the window again.'
sees[4]='The window goes. This terminal prints the line that was added, and the reader'"'"'s count of reports moves on. In the new window the line is there without anything being read first: search for words of it in Recollection (Command-1). The top bar says "Up to date", not "Reading".'
title[5]='The reader is killed in the middle of a first read, and the next start carries on'
does[5]='Ends the window and the reader of step 2. Makes a second test run, run-2, starts a reader on it, and kills that reader (kill -9) the moment it says it is reading. Then starts a reader on run-2 again.'
sees[5]='No window. This terminal tells the reader reading, then nobody holding the role, then after the new start the reader up to date. The store file of run-2 is there after the kill and is not empty at the end.'
title[6]='The window is killed in the middle of a Forget, and the next window finishes it'
does[6]='Opens the window on run-1 again. Asks you to make a Forget there once "Reading captured activity…" has gone: Capture, Forget…, All apps and sites, All stored activity, Forget activity…, Forget. Watches the mark that a Forget puts down, and kills the window (kill -9) the moment the mark says started. Then opens the window again.'
sees[6]='The first window disappears when the script ends it. The next window says "Finishing a Forget…" and does not ask you anything, then opens with the captured activity gone, and, only when there are such items, a note: "Finished the Forget from <day, time>. N matching items recorded since then were kept." That sentence appears only when something was recorded since the confirmation; without it the Forget was finished all the same, and its absence is not a failure. Only a started Forget is finished without asking; a pending one is asked about. This script waits for started. If the Forget is over before the script can end the window, it says so and stops: run it again.'

print_step() {
  print -r -- ""
  print -r -- "Step $1. $title[$1]"
  print -r -- "  What it does: $does[$1]"
  print -r -- "  What you should see: $sees[$1]"
}

refuse() { print -u2 -r -- "ERROR: $1"; exit ${2:-2} }

# ---- What was asked
listing=false folder=
while [[ $# -gt 0 ]]; do
  case $1 in
    --steps) listing=true; shift ;;
    --folder) [[ $# -ge 2 && -n $2 ]] || refuse 'Usage: reader-walkthrough.sh [--steps] [--folder <path>]'; folder=$2; shift 2 ;;
    *) refuse 'Usage: reader-walkthrough.sh [--steps] [--folder <path>]' ;;
  esac
done

if [[ $listing == true ]]; then
  print -r -- 'The walk-through, in six steps. It is run with a person watching, in a folder of its own that it makes new.'
  for n in {1..6}; do print_step $n; done
  exit 0
fi

# ---- Where: a new folder, and never a real one
if [[ -z $folder ]]; then folder="${TMPDIR:-/tmp}"; folder="${folder%/}/runir-walkthrough-$(date +%Y%m%d-%H%M%S)-$$"; fi
if why=$(real_data_place "$folder"); then
  refuse "$folder is a real data folder ($why). The walk-through never uses one."
fi
[[ ! -e $folder && ! -L $folder ]] || refuse "$folder is not new. The walk-through makes its own folder, so it needs a path where nothing is yet."
base=${folder:a}
[[ -d ${base:h} ]] || refuse "There is no folder ${base:h} to make it in."

# ---- Which programs: all of them, before anything is made
app=${RUNIR_WALKTHROUGH_APP:-$here/../.build/Rúnir.app}
reader=$app/Contents/MacOS/runir-reader-testrun
testdata=${RUNIR_WALKTHROUGH_TEST_DATA-}
lookprog=${RUNIR_READER_STATUS_PROGRAM-}
for built in release debug; do
  [[ -z ${RUNIR_WALKTHROUGH_TEST_DATA+x} && -z $testdata && -x $here/../.build/$built/runir-test-data ]] && testdata=$here/../.build/$built/runir-test-data
  [[ -z ${RUNIR_READER_STATUS_PROGRAM+x} && -z $lookprog && -x $here/../.build/$built/runir-reader-status ]] && lookprog=$here/../.build/$built/runir-reader-status
done
missing=()
[[ -x $app/Contents/MacOS/RunirCompanion ]] || missing+=("the app $app (build it with scripts/build-companion.sh)")
[[ ! -x $app/Contents/MacOS/RunirCompanion || -x $reader ]] || missing+=("the test-run reader $reader (scripts/build-companion.sh puts it there)")
[[ -n $testdata && -x $testdata ]] || missing+=("runir-test-data${testdata:+ at $testdata} (build it with: swift build --disable-sandbox -c release --product runir-test-data)")
[[ -n $lookprog && -x $lookprog ]] || missing+=("runir-reader-status${lookprog:+ at $lookprog} (build it with: swift build --disable-sandbox -c release --product runir-reader-status)")
sources=${RUNIR_SOURCES_DIR:-$here/../Sources}
if newer=$(older_than_sources "$app/Contents/MacOS/RunirCompanion" "$sources" RunirCompanion RunirSources RunirReaderLink RunirTestRun RunirCaptureSource MinniCore); then
  missing+=("the app $app is older than its sources ($newer): build it again with scripts/build-companion.sh")
fi
if newer=$(older_than_sources "$testdata" "$sources" RunirTestRun runir-test-data); then
  missing+=("runir-test-data at $testdata is older than its sources ($newer): build it again with: swift build --disable-sandbox -c release --product runir-test-data")
fi
if newer=$(older_than_sources "$lookprog" "$sources" RunirReaderLink runir-reader-status); then
  missing+=("runir-reader-status at $lookprog is older than its sources ($newer): build it again with: swift build --disable-sandbox -c release --product runir-reader-status")
fi
if (( $#missing )); then
  print -u2 'ERROR: the walk-through cannot start. These are not there, or are older than their sources:'
  for each in $missing; do print -u2 -r -- "  - $each"; done
  print -u2 'Nothing was made.'
  exit 3
fi
export RUNIR_READER_STATUS_PROGRAM=$lookprog

[[ -t 0 ]] || refuse 'The walk-through asks you questions, so it needs a terminal.' 3
screen="$(ioreg -n Root -d1 -a | grep -A1 CGSSessionScreenIsLocked)"
if [[ $screen == *true* ]]; then
  refuse 'The screen is locked, so nothing is drawn and nobody can watch. Unlock it and run this again.' 3
fi

# ---- The folder is made here, by this script, and by nothing else
mkdir -m 700 -- "$base" 2>/dev/null || refuse "$base could not be made as a new folder." 3
run1=$base/run-1 run2=$base/run-2
current=0 giveup=300   # Slices of three seconds: where it gives up waiting for a word, never what it expects.
typeset -a saw=()

# Every process that has --test-run and a folder below this walk-through's folder in its command line, and no other.
ours() { own_processes "$base" }
alive() { [[ -n ${1-} ]] && kill -0 $1 2>/dev/null }
end_ours() {
  local pid i
  for pid in $(ours); do kill -TERM $pid 2>/dev/null; done
  for i in {1..100}; do [[ -z "$(ours)" ]] && return 0; sleep 0.1; done
  for pid in $(ours); do kill -KILL $pid 2>/dev/null; done
}
finish() {
  end_ours
  print -r -- ""
  print -r -- "Left behind: $base (invented data, a few log files). It is the walk-through's own folder."
}
trap finish EXIT
trap 'exit 130' INT TERM HUP

stop() {
  print -u2 ""
  print -u2 -r -- "STOPPED at step $current: $1"
  print -u2 'Nothing further was run, and what this script started has been ended.'
  exit 1
}

begin() { current=$1; print_step $1 }

# The reader's words in plain words, under a heading.
show_words() { "$here/reader-status.sh" "$1" | sed 's/^/    /' }

# until_phase <activity folder> <phase> <pid of the reader, if one is ours> [<report number it must differ from>]
until_phase() {
  local act=$1 phase=$2 pid=${3-} beatnot=${4-} slices=0 code
  local extra=(); [[ -n $beatnot ]] && extra=(--beat-not $beatnot)
  while true; do
    "$lookprog" "$act" --wait-phase $phase 3 $extra > /dev/null; code=$?
    (( code == 0 )) && return 0
    (( code == 2 )) && stop 'runir-reader-status was used wrongly (a fault in this script).'
    [[ -z $pid ]] || alive $pid || stop "the reader ended by itself before it said $phase (its own words are in ${reader_log-its log})."
    (( ++slices < giveup )) || stop "the reader did not say $phase, and this script gives up waiting here."
  done
}

start_reader() { # <run folder> <log name>; sets reader_pid and reader_log
  reader_log=$base/$2.log
  "$reader" --test-run "$1" < /dev/null > $reader_log 2>&1 &
  reader_pid=$!
}

start_window() { # <run folder>; sets app_pid
  app_pid=
  open -n -F "$app" --args --test-run "$1" || stop 'the app could not be opened.'
  local i
  for i in {1..100}; do
    app_pid=$(ps -axww -o pid=,command= | grep -F -- "RunirCompanion --test-run $1" | grep -vF 'grep -F' | awk '{print $1}' | head -1)
    [[ -n $app_pid ]] && return 0
    sleep 0.1
  done
  stop 'the app did not start.'
}

# ask <what to look at>: you answer in words; "n" is a step that did not behave, "q" stops here.
ask() {
  local reply
  print -r -- ""
  print -r -- "  Look now: $1"
  print -rn -- '  Did you see it? Return for yes, n and Return for no, q and Return to stop: '
  read -r reply
  case $reply in
    n*) stop "you did not see: $1" ;;
    q*) stop 'you stopped it.' ;;
  esac
  saw+=("step $current: $1")
}

wait_gone() { # <pid> <what it is>
  local i
  for i in {1..240}; do alive $1 || return 0; sleep 0.5; done
  stop "$2 did not end, and this script gives up waiting here."
}

# ================================================================ the steps
begin 1
"$testdata" fill "$run1" > $base/fill-1.log 2>&1 || stop "runir-test-data could not make run-1 (see $base/fill-1.log)."
[[ -f $run1/test-run.json && -d $run1/Activity ]] || stop 'run-1 is not a complete test run.'
print -r -- "  Made $run1:"
grep -E 'capture events|session records' $base/fill-1.log | sed 's/^ */    /'
for source in 'Claude Code' Pi Codex 'Grok Build'; do
  grep -qE "session records in [0-9]+ sessions of $source\$" $base/fill-1.log || stop "run-1 holds no session records of $source (see $base/fill-1.log)."
done

begin 2
start_reader "$run1" reader-1
reader1=$reader_pid
until_phase "$run1/Activity" current $reader1
[[ -s $run1/Activity/activity.sqlite ]] || stop 'the reader says it is up to date, but the store file is not there.'
show_words "$run1"

begin 3
start_window "$run1"
ask 'a window with the "Test run" badge, a Timeline with days of activity and none marked "Not read yet", and "Up to date" in the top bar. Wait until "Reading captured activity…" has gone, then look in Capture and Connections for captured activity. Then, in Recollection, search request 0-0 under the source T3 Code: one Codex, one Pi and one Grok Build item.'
alive $app_pid || stop 'the app ended by itself.'

begin 4
print -r -- '  Quit the window now: Command-Q in Rúnir.'
wait_gone $app_pid 'the window (after Command-Q)'
before=$("$lookprog" "$run1/Activity" | awk '$1 == "beat" { print $2 }')
"$testdata" grow "$run1" 1 > $base/grow-1.log 2>&1 || stop "runir-test-data could not add the line (see $base/grow-1.log)."
newest=$(print -rl -- $run1/Sessions/claude/*/*.jsonl(.om[1]))
line=$(sed -n 's/.*"content":"\([^"]*\)".*/\1/p' "$newest" | head -1)
[[ -n $line ]] || stop 'the line that was added cannot be found in the new session file.'
print -r -- "  The line that was added: $line"
until_phase "$run1/Activity" current $reader1 $before
show_words "$run1"
start_window "$run1"
ask "the window is open again. Search Recollection for words of: $line"
alive $app_pid || stop 'the app ended by itself.'

begin 5
end_ours
wait_gone $reader1 'the reader of step 2'
"$testdata" fill "$run2" > $base/fill-2.log 2>&1 || stop "runir-test-data could not make run-2 (see $base/fill-2.log)."
start_reader "$run2" reader-2
reader2=$reader_pid
slices=0
until "$lookprog" "$run2/Activity" --wait-phase reading 3 > /dev/null; do
  alive $reader2 || stop "the reader of run-2 ended by itself (its own words are in $reader_log)."
  [[ "$("$lookprog" "$run2/Activity" | awk '$1 == "phase" { print $2 }')" != current ]] \
    || stop 'the reader had read everything before it could be ended. Nothing is wrong with it: run the walk-through again.'
  (( ++slices < giveup )) || stop 'the reader did not say that it is reading, and this script gives up waiting here.'
done
kill -KILL $reader2 2>/dev/null
wait_gone $reader2 'the reader of run-2 (after kill -9)'
size() { local f total=0; for f in $run2/Activity/activity.sqlite $run2/Activity/activity.sqlite-wal(N); do total=$((total + $(stat -f %z $f 2>/dev/null || print 0))); done; print $total }
print -r -- "  The reader was ended while it was reading. Its store files hold $(size) bytes. What the folder says now:"
show_words "$run2"
"$lookprog" "$run2/Activity" --wait-free 10 > /dev/null || stop 'somebody still holds the reader role of run-2 after the kill.'
start_reader "$run2" reader-3
reader3=$reader_pid
until_phase "$run2/Activity" current $reader3
print -r -- "  The next start carried on and says that it is up to date. Its store files hold $(size) bytes."
show_words "$run2"
[[ $(size) -gt 0 ]] || stop 'the store of run-2 is empty after the second start.'
saw+=('step 5: the reader killed in the middle of a first read was followed by one that carried on')
end_ours

begin 6
start_window "$run1"
print -r -- ""
print -r -- '  Wait until "Reading captured activity…" has gone from the window. Then make the Forget:'
print -r -- '  Capture, Forget…, All apps and sites, All stored activity, Forget activity…, Forget.'
print -r -- '  This script watches for the mark of the Forget to say started.'
if ! "$lookprog" "$run1/Activity" --wait-mark started 180 > $base/mark-wait.log; then
  mark=$(awk '$1 == "mark" { $1 = ""; print }' $base/mark-wait.log)
  stop "the mark never said started (it said:${mark:- nothing}). The Forget may have been over before the script could look, or was not made. Run it again."
fi
kill -KILL $app_pid 2>/dev/null
wait_gone $app_pid 'the window (after kill -9)'
print -r -- '  The window was ended while the Forget had started. The folder says:'
show_words "$run1"
"$lookprog" "$run1/Activity" --wait-mark started 5 > /dev/null || stop 'the mark of the Forget is not there after the window was ended.'
"$lookprog" "$run1/Activity" --wait-free 30 > /dev/null || stop 'somebody still holds the reader role after the window was ended.'
start_window "$run1"
ask 'the new window says "Finishing a Forget…" and asks you nothing, then opens with the captured activity gone (the note "Finished the Forget from …" appears only when something was recorded since the confirmation).'
"$lookprog" "$run1/Activity" --wait-mark absent 30 > /dev/null || stop 'the mark of the Forget is still there after the next window finished it.'
alive $app_pid || stop 'the app ended by itself.'
end_ours

print -r -- ""
print -r -- 'Every step behaved. What you confirmed:'
for each in $saw; do print -r -- "  - $each"; done
print -r -- 'What was started has been ended. The folder is left for you; remove it yourself when you no longer need it.'
exit 0
