#!/bin/zsh -f
setopt no_xtrace err_exit no_unset pipe_fail
usage() {
  print -u2 'Usage: install-runir.sh --checkout <apps/mac> --destination <folder> --commit <full commit> (--migrate <private Minni.app copy> | --update <installed commit>) (--system-tools | --tools <folder>)'
  exit 2
}
(( $# == 9 || $# == 10 )) || usage
[[ $1 == --checkout && $2 == /* && $3 == --destination && $4 == /* && $5 == --commit &&
   $6 =~ '^[0-9a-f]{40}$' &&
   ( ( $7 == --migrate && $8 == /* ) || ( $7 == --update && $8 =~ '^[0-9a-f]{40}$' ) ) ]] || usage
if (( $# == 10 )); then
  [[ $9 == --tools && ${10} == /* ]] || usage
  for tool in codesign ps; do
    [[ -f ${10}/$tool && -x ${10}/$tool && ! -L ${10}/$tool ]] || usage
  done
else
  [[ $9 == --system-tools ]] || usage
fi
zmodload zsh/parameter
keep=(HOME USER LOGNAME TMPDIR PWD SHLVL RUNIR_SIGNING_FINGERPRINT RUNIR_SIGNING_TEAM RUNIR_INSTALLED_FINGERPRINT)
for name in ${(k)parameters[(R)*export*]}; do (( ${keep[(Ie)$name]} )) || unset -- "$name"; done
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
exec /usr/bin/swift -swift-version 6 "${0:A:h}/place-runir.swift" "$@"
