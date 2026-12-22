#!/bin/zsh
# Fails if a program has anything in it of what times and drives the companion in a test run (HOLD_CHECK in
# Package.swift): its own names, and the calls and selectors that only it uses and that Apple does not document.
#   check-no-hold-check.sh <program>
set -euo pipefail
[[ $# -eq 1 && -f $1 ]] || { print -u2 'Usage: check-no-hold-check.sh <program>'; exit 2; }
names='HoldWatch|TestRunTour|TourRequest|TourStep|TourMark|holds\.log|tour\.json|hold watch'
calls='proc_pidinfo|thread_suspend|thread_get_state|accessibilityPerformPress|AccessibilityEnhancedUserInterface'
contents="$(nm "$1" 2>/dev/null; strings -a "$1")"
# A program whose names cannot be read would pass for the wrong reason.
[[ "$contents" == *TestRunFolder* ]] || { print -u2 "ERROR: the names in ${1:t} cannot be read"; exit 1; }
if found="$(print -r -- "$contents" | grep -Eo "$names|$calls" | sort | uniq -c)"; then
  print -u2 "ERROR: ${1:t} has parts of the interface check in it:"; print -u2 -r -- "$found"; exit 1
fi
