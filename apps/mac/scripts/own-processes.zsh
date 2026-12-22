# Sourced by scripts/reader-walkthrough.sh. It never runs by itself.
#
# own_processes <folder> prints the number of every process whose command line says `--test-run <folder>/...`, one per
# line: the app, the readers and the helpers of a test run that lives in that folder. The separator after the folder is
# part of the match, so a folder whose name merely begins the same (<folder>-2) is not taken for this one.
own_processes() {
  ps -axww -o pid=,command= | grep -F -- "--test-run $1/" | grep -vF 'grep -F' | awk '{print $1}'
}
