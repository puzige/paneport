#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
engine="$(cd "${PANEPORT_ENGINE_DIR:-$PWD/.build/engine}" && pwd -P)"
stage=$(mktemp -d .build/picker-test.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
app="$stage/Paneport.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Resources/Info.plist "$app/Contents/"
plutil -replace CFBundleIdentifier -string "io.paneport.tests.$(uuidgen)" "$app/Contents/Info.plist"
python3 Scripts/link.py "$engine" "$stage" --picker-smoke
codesign --force --sign - "$app"
"$app/Contents/MacOS/Paneport"
