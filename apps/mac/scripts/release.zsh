# Shared by preparation and inspection, both run inside the source checkout.
number='(0|[1-9][0-9]*)'
release_pattern="^v$number\.$number\.$number(-(alpha|beta|rc)\.[1-9][0-9]*)?$"

# Only the annotated tag that issued this build may supply its number.
read_mac_release() {
  local record
  [[ $1 =~ $release_pattern ]] || return 1
  release_version="$match[1].$match[2].$match[3]"
  release_channel=${match[5]:-stable}
  record=$(git tag --list --points-at "$2" --format='%(objecttype) %(trailers:key=Mac-Build,valueonly)' "$1") || return 1
  [[ $record =~ '^tag ([1-9][0-9]*)$' ]] || return 1
  release_build=$match[1]
}

field() { plutil -extract "$2" raw -expect string -o - -- "$1/Contents/Info.plist" }
check_release_stamp() {
  [[ $(field "$1" RunirReleaseTag) == "$2" && $(field "$1" RunirReleaseChannel) == "$release_channel" &&
     $(field "$1" CFBundleShortVersionString) == "$release_version" && $(field "$1" CFBundleVersion) == "$release_build" ]]
}
