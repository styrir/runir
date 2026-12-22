#!/bin/sh
# Fills a new folder with invented data of realistic size, for running the companion as a test run:
#   scripts/make-test-run-folder.sh <folder> [--large]
#   open -n ".build/Rúnir.app" --args --test-run <folder>
# --large makes the sizes scripts/check-interface-holds.sh runs on, about 400 MB and as much again once read.
# The folder must be new or empty. Nothing outside it is written, and the real activity store and the
# real capture agent's folder are refused.
set -eu
[ $# -eq 1 ] || { [ $# -eq 2 ] && [ "$2" = --large ]; } || { echo "usage: $0 <folder> [--large]" >&2; exit 2; }
case "$1" in /*) folder=$1 ;; *) folder=$PWD/$1 ;; esac
cd "$(dirname "$0")/.."
exec swift run --disable-sandbox runir-test-data fill "$folder" ${2:+"$2"}
