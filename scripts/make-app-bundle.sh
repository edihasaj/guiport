#!/usr/bin/env bash
# Assemble a distribution-signed guiport.app bundle around an already-built CLI
# binary.
#
# Why a bundle: a bare CLI binary has no app identity, so macOS shows the generic
# executable icon in the Privacy & Security panes and keys the TCC grant to a
# per-build ad-hoc identity (lost on every upgrade). Wrapping the binary in a
# real .app — signed with a stable Developer ID — gives guiport its own logo and
# a persistent TCC subject. Installers symlink bin/guiport into
# Contents/MacOS/guiport so the process that actually runs is bundle-associated.
#
# Single source of truth for bundle layout: the release workflow and the local
# install-macos-app.sh both call this, so the packaged and hand-built apps match.
set -euo pipefail

BUNDLE_ID="${BUNDLE_ID:-com.edihasaj.guiport}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

BIN=""
ICON="${ICON:-$ROOT/assets/icon.icns}"
PLIST="${PLIST:-$ROOT/Resources/Info.plist}"
OUT=""
IDENTITY="${IDENTITY:-}"
VERSION="${VERSION:-}"

usage() {
  cat <<'EOF'
make-app-bundle.sh --bin <path> --out <guiport.app> [options]

Assembles a signed guiport.app around the given CLI binary.

Required:
  --bin <path>        built guiport executable to embed
  --out <path>        destination .app path (e.g. dist/guiport.app)

Options:
  --icon <path>       .icns icon        (default: assets/icon.icns)
  --plist <path>      Info.plist source (default: Resources/Info.plist)
  --identity <name>   required "Developer ID Application: …" identity. The
                      distribution bundle is never ad-hoc signed.
  --id <bundle-id>    bundle identifier (default: com.edihasaj.guiport)
  --version <x.y.z>   CFBundle version   (default: `<bin> --version`)
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --bin) BIN="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --icon) ICON="$2"; shift 2 ;;
    --plist) PLIST="$2"; shift 2 ;;
    --identity) IDENTITY="$2"; shift 2 ;;
    --id) BUNDLE_ID="$2"; shift 2 ;;
    --version) VERSION="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage >&2; exit 2 ;;
  esac
done

die() { echo "make-app-bundle: $*" >&2; exit 1; }

[ -n "$BIN" ] && [ -f "$BIN" ] || die "missing --bin (built guiport binary)"
[ -n "$OUT" ] || die "missing --out (destination .app path)"
[ -f "$ICON" ] || die "missing icon: $ICON"
[ -f "$PLIST" ] || die "missing Info.plist: $PLIST"
[ -n "$IDENTITY" ] || die "missing --identity; use a Developer ID Application identity"
[ "$IDENTITY" != "-" ] || die "ad-hoc signing is not permitted for distribution bundles"
case "$IDENTITY" in
  "Developer ID Application: "*) ;;
  *) die "identity must be a Developer ID Application identity" ;;
esac
[ "$BUNDLE_ID" = "com.edihasaj.guiport" ] ||
  die "distribution bundle identifier must be com.edihasaj.guiport"
[ ! -e "$OUT" ] || die "destination already exists; refusing to replace $OUT"

if [ -z "$VERSION" ]; then
  VERSION="$("$BIN" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || echo 0.0.0)"
fi

PB="${PLISTBUDDY:-/usr/libexec/PlistBuddy}"
APP="$OUT"

# Claim a new destination only after every input and signing-identity check
# passes. Never delete or replace an existing app: installers retain the prior
# working bundle until a separately verified release can take its place.
mkdir -p "$(dirname "$APP")"
mkdir "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BIN" "$APP/Contents/MacOS/guiport"
chmod 755 "$APP/Contents/MacOS/guiport"
cp "$ICON" "$APP/Contents/Resources/guiport.icns"

# Start from the checked-in Info.plist (usage strings, LSUIElement) and stamp the
# identity + version so Get Info / the permission panes report the real release.
cp "$PLIST" "$APP/Contents/Info.plist"
plist_set() {
  $PB -c "Set :$1 $2" "$APP/Contents/Info.plist" 2>/dev/null \
    || $PB -c "Add :$1 $3 $2" "$APP/Contents/Info.plist"
}
plist_set CFBundleIdentifier "$BUNDLE_ID" string
plist_set CFBundleExecutable guiport string
plist_set CFBundleIconFile guiport string
plist_set CFBundleShortVersionString "$VERSION" string
plist_set CFBundleVersion "$VERSION" string
plist_set LSMinimumSystemVersion 13.0 string

# The same designated requirement is enforced by the release gate and the
# Swift Login Item association. This rejects Apple Development, ad-hoc, and
# unrelated Developer ID identities before a bundle can be distributed.
REQUIREMENT='anchor apple generic and identifier "com.edihasaj.guiport" and certificate leaf[subject.OU] = "T8J48M4QVY" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate 1[field.1.2.840.113635.100.6.2.6] exists'
# `guiport stream` runs from a second copy. macOS keeps one screen capture
# connection per program path, so a stream and a screenshot taken from the same
# path cancel each other. The identity is the same, so one permission covers both.
STREAM_APP="$APP/Contents/Helpers/guiport-stream.app"
mkdir -p "$STREAM_APP/Contents/MacOS" "$STREAM_APP/Contents/Resources"
cp "$APP/Contents/MacOS/guiport" "$STREAM_APP/Contents/MacOS/guiport"
cp "$APP/Contents/Resources/guiport.icns" "$STREAM_APP/Contents/Resources/guiport.icns"
cp "$APP/Contents/Info.plist" "$STREAM_APP/Contents/Info.plist"

# Inside out: the outer signature seals the inner one.
for bundle in "$STREAM_APP" "$APP"; do
  codesign --force --options runtime --timestamp \
    --sign "$IDENTITY" --identifier "$BUNDLE_ID" "$bundle"
done
codesign --verify --strict --verbose=2 -R="$REQUIREMENT" "$STREAM_APP"
codesign --verify --strict --deep --verbose=2 -R="$REQUIREMENT" "$APP"

echo "built: $APP  (id=$BUNDLE_ID version=$VERSION)"
