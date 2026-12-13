#!/bin/bash
set -euo pipefail

main() {
  if [[ $# != 2 || ! -d "$1" ]]; then
    echo "Usage: bash optimize.sh <capture-directory> <new-output-directory>" >&2
    exit 1
  fi
  shopt -s nullglob
  local files=("$1"/*.png)
  if (( ${#files[@]} == 0 )); then
    echo "No PNG captures found in $1" >&2
    exit 1
  fi

  xcrun --find pngcrush >/dev/null
  command -v magick >/dev/null || { echo "ImageMagick 7 is required" >&2; exit 1; }
  mkdir "$2"
  local source
  for source in "${files[@]}"; do
    optimize "$source" "$2/${source##*/}"
  done
}

optimize() {
  local source=$1 output=$2 before after original compressed
  if [[ $(magick identify -format '%m %[opaque]' "$source") != 'PNG False' ]]; then
    echo "Expected a transparent PNG: $source" >&2
    exit 1
  fi

  before=$(fingerprint "$source")
  xcrun pngcrush -q -brute -l 9 -rem eXIf -rem text "$source" "$output"
  after=$(fingerprint "$output")
  if [[ "$before" != "$after" ]]; then
    echo "Image or color profile changed: $source" >&2
    exit 1
  fi

  original=$(stat -f %z "$source")
  compressed=$(stat -f %z "$output")
  if (( compressed >= original )); then
    cp "$source" "$output"
    compressed=$original
  fi
  printf '%s  %s -> %s bytes\n' "${source##*/}" "$original" "$compressed"
}

fingerprint() {
  local profiles
  magick identify -format '%wx%h %z ' "$1" || return 1
  magick "$1" -depth 16 rgba:- | shasum -a 256 || return 1
  profiles=$(magick identify -quiet -format '%[profiles]' "$1") || return 1
  if [[ "$profiles" == *icc* ]]; then
    magick "$1" icc:- | shasum -a 256
  fi
}

main "$@"
