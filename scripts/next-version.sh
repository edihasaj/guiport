#!/usr/bin/env bash
# next-version.sh <current> [requested]
# Prints the version to release: the requested one, or the next patch version.
set -euo pipefail

die() { echo "next-version: $*" >&2; exit 1; }
valid() { [[ "$1" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; }

current="${1:-}"
requested="${2:-}"
valid "$current" || die "current version is not x.y.z: $current"
IFS=. read -r major minor patch <<<"$current"
if [ -z "$requested" ]; then
  echo "$major.$minor.$((patch + 1))"
  exit 0
fi
valid "$requested" || die "requested version is not x.y.z"
IFS=. read -r new_major new_minor new_patch <<<"$requested"
if ((new_major > major || (new_major == major && (new_minor > minor || (new_minor == minor && new_patch > patch))))); then
  echo "$requested"
else
  die "$requested is not higher than $current"
fi
