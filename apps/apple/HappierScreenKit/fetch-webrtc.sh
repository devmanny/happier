#!/bin/sh
# WebRTC for HappierScreenKit: stasel/WebRTC 158.0.0, downloaded with curl and checked against the
# SHA-256 its own Package.swift publishes. SwiftPM's downloader asks the keychain for github.com
# credentials and hangs on that prompt (8 Dec 2026), so the package points at this local copy
# (Vendor/, ignored by git) instead of a remote binary target. XcodeGen runs this before generating
# the project (project.yml `preGenCommand`), so build-mac.sh and upload.sh get it too.
# Does nothing when the right version is already there. Offline: HAPPIER_WEBRTC_ZIP=/path/to.zip.
set -eu
VERSION=158.0.0
URL="https://github.com/stasel/WebRTC/releases/download/$VERSION/WebRTC-M158.xcframework.zip"
SHA256=dd26ba28fb9c8dbc82f4be3085e8d112a4e2a4e654e1786a9977a748c24c4912

cd "$(dirname "$0")"
DEST=Vendor/WebRTC.xcframework
STAMP=Vendor/webrtc.version
[ -d "$DEST" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$VERSION $SHA256" ] && exit 0

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
if [ -n "${HAPPIER_WEBRTC_ZIP:-}" ]; then
  cp "$HAPPIER_WEBRTC_ZIP" "$TMP/webrtc.zip"
else
  echo "Downloading WebRTC $VERSION…" >&2
  curl -fsSL --retry 3 -o "$TMP/webrtc.zip" "$URL"
fi
echo "$SHA256  $TMP/webrtc.zip" | shasum -a 256 -c - > /dev/null || { echo "WebRTC $VERSION: checksum mismatch, not using it" >&2; exit 1; }
mkdir "$TMP/x"
ditto -x -k "$TMP/webrtc.zip" "$TMP/x"
[ -d "$TMP/x/WebRTC.xcframework" ] || { echo "WebRTC $VERSION: no WebRTC.xcframework in the archive" >&2; exit 1; }
mkdir -p Vendor
rm -rf "$DEST"
mv "$TMP/x/WebRTC.xcframework" "$DEST"
echo "$VERSION $SHA256" > "$STAMP"
echo "WebRTC $VERSION ready in $(pwd)/$DEST" >&2
