#!/bin/bash
# Opt-in only. Requires a 2x display, a GUI session and existing screen capture permission.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
stage=$(mktemp -d .build/live-inventory.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
app="$stage/Fixture.app"
mkdir -p "$app/Contents/MacOS"
bundle="org.example.window-check.$(uuidgen)"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>Fixture</string>
<key>CFBundleName</key><string>Window Check</string>
<key>CFBundlePackageType</key><string>APPL</string></dict></plist>
PLIST
swiftc Tests/LiveInventory/Fixture.swift -o "$app/Contents/MacOS/Fixture"
codesign -s - --force "$app"
printf '#include <stdint.h>\nvoid paneportCapture(int, uint32_t, int32_t, int, const char *);\n' > "$stage/Capture.h"
for base in Host Video; do
    xcrun clang -fobjc-arc -fblocks -O2 -DPANEPORT_EMBEDDED -target arm64-apple-macosx15.0 \
        -c "Host/$base.m" -o "$stage/$base.o"
done
swiftc -parse-as-library Sources/Paneport/{Catalog,RemoteKeys,HostInputRequest,LocalRecords,PeerIdentity,PeerLink,WindowInventory,NativeWindows,HostService,DirectInput,Video}.swift \
    Tests/LiveInventory/Verify.swift -import-objc-header "$stage/Capture.h" -framework ScreenCaptureKit \
    -framework CoreMedia -framework CoreVideo -framework VideoToolbox -framework ImageIO \
    "$stage/Host.o" "$stage/Video.o" -o "$stage/verify"
"$app/Contents/MacOS/Fixture" &
fixture=$!
# The fixture also exits on its own if the reader times out.
trap 'wait "$fixture" 2>/dev/null || true; rm -rf "$stage"' EXIT
"$stage/verify" "$bundle" "$fixture"
