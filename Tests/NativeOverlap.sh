#!/bin/bash
# Opt-in only. Requires an unlocked GUI and existing Accessibility and event
# posting permissions. Do not interact with the two temporary windows.
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1-}" in
    ""|--build-only) ;;
    *) echo 'usage: bash Tests/NativeOverlap.sh [--build-only]' >&2; exit 2 ;;
esac
mkdir -p .build
stage=$(mktemp -d .build/native-overlap.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
app="$stage/Fixture.app"
mkdir -p "$app/Contents/MacOS"
bundle="org.example.native-overlap.$(uuidgen)"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>Fixture</string>
<key>CFBundleName</key><string>Overlap Test</string>
<key>CFBundlePackageType</key><string>APPL</string></dict></plist>
PLIST
swiftc Tests/NativeBackground/Fixture.swift -o "$app/Contents/MacOS/Fixture"
codesign -s - --force "$app"
swiftc -parse-as-library Sources/Paneport/{Catalog,RemoteKeys,HostInputRequest,LocalRecords,PeerIdentity,PeerLink,WindowInventory,NativeWindows,HostService,DirectInput}.swift \
    Tests/NativeBackground/Overlap.swift -o "$stage/verify"
if [[ "${1-}" != --build-only ]]; then
    "$stage/verify" "$bundle"
fi
