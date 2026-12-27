#!/usr/bin/env bash
# release-highlights.sh <version> [changelog]
# Prints the introduction of that version's changelog section, up to its first
# "###" heading. Prints nothing when the version has no section of its own.
set -euo pipefail

version="${1:?usage: release-highlights.sh <version> [changelog]}"
changelog="${2:-CHANGELOG.md}"
awk -v heading="## [$version]" '
  /^## / { inside = (index($0, heading) == 1); next }
  /^### / { inside = 0 }
  inside { print }
' "$changelog"
